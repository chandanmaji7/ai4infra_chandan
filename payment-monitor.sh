#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# payment-monitor.sh
# Health-check monitor for Apache on Ubuntu 22.04
# Run as: labadmin (sudo used for systemctl and log creation)
# =============================================================================

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly PIDFILE="/var/run/payment-monitor.pid"
readonly LOCK_DIR="/var/run/payment-monitor.lock"
readonly LOG_FILE="/var/log/payment-monitor.log"
readonly HEALTH_URL="http://localhost:80"
readonly HEALTH_INTERVAL=30          # seconds between checks
readonly LOCK_INIT_RETRIES=20
readonly SERVICE_NAME="apache2"
readonly THREAD_DUMP_DIR="/var/log/apache-thread-dumps"

# ---------------------------------------------------------------------------
# Runtime state
# ---------------------------------------------------------------------------
DRY_RUN=false
RUN_ONCE=false
DAEMON_MODE=false
ORIGINAL_SERVICE_STATE=""           # active | inactive — captured at startup
LOOP_RUNNING=false

# ---------------------------------------------------------------------------
# Logging helper
# ---------------------------------------------------------------------------
log() {
    local level="${1:-INFO}"
    shift
    local message="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local line="[${timestamp}] [${level}] ${message}"
    echo "${line}"
    # Use sudo tee -a so that labadmin can write to /var/log/
    echo "${line}" | sudo tee -a "${LOG_FILE}" > /dev/null
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }
log_dry()   { log "DRY-RUN" "$@"; }

# ---------------------------------------------------------------------------
# Ensure log infrastructure exists (idempotent)
# ---------------------------------------------------------------------------
init_log() {
    sudo mkdir -p "${THREAD_DUMP_DIR}"
    sudo touch "${LOG_FILE}"
    sudo chmod 644 "${LOG_FILE}"
}

# ---------------------------------------------------------------------------
# Idempotency: prevent duplicate instances across daemon and single-run modes
# ---------------------------------------------------------------------------
acquire_lock() {
    if sudo mkdir "${LOCK_DIR}" 2>/dev/null; then
        echo "$$" | sudo tee "${LOCK_DIR}/pid" > /dev/null
        return 0
    fi

    local existing_pid
    local attempts=0
    local lock_mtime
    local lock_age
    local now

    while [[ ! -s "${LOCK_DIR}/pid" ]] && [[ ${attempts} -lt ${LOCK_INIT_RETRIES} ]]; do
        sleep 0.1
        (( attempts++ )) || true
    done

    existing_pid="$(sudo cat "${LOCK_DIR}/pid" 2>/dev/null || echo "")"

    if [[ -n "${existing_pid}" ]] && kill -0 "${existing_pid}" 2>/dev/null; then
        echo "ERROR: ${SCRIPT_NAME} is already running with PID ${existing_pid}. Exiting." >&2
        exit 1
    fi

    if [[ -z "${existing_pid}" ]]; then
        lock_mtime="$(sudo stat -c '%Y' "${LOCK_DIR}" 2>/dev/null || echo "0")"
        now="$(date '+%s')"
        lock_age=$(( now - lock_mtime ))

        if [[ ${lock_age} -lt 5 ]]; then
            echo "ERROR: ${SCRIPT_NAME} is already starting. Exiting." >&2
            exit 1
        fi
    fi

    log_warn "Stale lock found for PID '${existing_pid:-unknown}'. Removing."
    sudo rm -rf "${LOCK_DIR}"

    if sudo mkdir "${LOCK_DIR}" 2>/dev/null; then
        echo "$$" | sudo tee "${LOCK_DIR}/pid" > /dev/null
        return 0
    fi

    echo "ERROR: Unable to acquire monitor lock at ${LOCK_DIR}. Exiting." >&2
    exit 1
}

release_lock() {
    sudo rm -rf "${LOCK_DIR}"
}

# ---------------------------------------------------------------------------
# Write / remove PID file (daemon mode)
# ---------------------------------------------------------------------------
write_pidfile() {
    echo "$$" | sudo tee "${PIDFILE}" > /dev/null
}

remove_pidfile() {
    sudo rm -f "${PIDFILE}"
}

# ---------------------------------------------------------------------------
# Capture apache thread dump (server-status or SIGUSR1 / strace fallback)
# ---------------------------------------------------------------------------
capture_thread_dump() {
    local dump_file
    dump_file="${THREAD_DUMP_DIR}/apache-dump-$(date '+%Y%m%d-%H%M%S')-$$.txt"

    log_info "Capturing Apache thread dump → ${dump_file}"

    if "${DRY_RUN}"; then
        log_dry "Would capture thread dump to ${dump_file}"
        return 0
    fi

    {
        echo "=== Apache Thread Dump — $(date) ==="
        echo ""

        # Method 1: mod_status full server status (preferred)
        echo "--- mod_status (full status) ---"
        if curl -sf --max-time 5 "http://localhost/server-status?full" 2>/dev/null; then
            : # output already printed
        else
            echo "(mod_status not available or did not respond)"
        fi

        echo ""
        echo "--- Process list (apache2 workers) ---"
        ps -eLf | grep "[a]pache2" || echo "(no apache2 processes found)"

        echo ""
        echo "--- systemctl status ---"
        sudo systemctl status "${SERVICE_NAME}" --no-pager || true

    } | sudo tee "${dump_file}" > /dev/null

    log_info "Thread dump saved to ${dump_file}"
}

# ---------------------------------------------------------------------------
# Restart apache (with pre-restart dump)
# ---------------------------------------------------------------------------
restart_apache() {
    log_warn "Apache health check FAILED. Initiating restart sequence."

    capture_thread_dump

    if "${DRY_RUN}"; then
        log_dry "Would execute: sudo systemctl restart ${SERVICE_NAME}"
        return 0
    fi

    log_info "Restarting ${SERVICE_NAME} via systemctl…"
    if sudo systemctl restart "${SERVICE_NAME}"; then
        log_info "${SERVICE_NAME} restarted successfully."
    else
        log_error "Failed to restart ${SERVICE_NAME}. Manual intervention required."
    fi
}

# ---------------------------------------------------------------------------
# Single health check
# ---------------------------------------------------------------------------
check_health() {
    local http_code
    if http_code="$(curl -o /dev/null -s -w "%{http_code}" \
                        --max-time 10 \
                        --connect-timeout 5 \
                        "${HEALTH_URL}" 2>/dev/null)"; then
        :
    else
        http_code="000"
    fi

    if [[ "${http_code}" == "200" ]]; then
        log_info "Health check OK (HTTP ${http_code}) — ${HEALTH_URL}"
    else
        log_warn "Health check FAILED (HTTP ${http_code}) — ${HEALTH_URL}"
        restart_apache
    fi
}

# ---------------------------------------------------------------------------
# Snapshot current service state for rollback
# ---------------------------------------------------------------------------
snapshot_service_state() {
    if sudo systemctl is-active --quiet "${SERVICE_NAME}"; then
        ORIGINAL_SERVICE_STATE="active"
    else
        ORIGINAL_SERVICE_STATE="inactive"
    fi
    log_info "Snapshot: ${SERVICE_NAME} was '${ORIGINAL_SERVICE_STATE}' at monitor start."
}

# ---------------------------------------------------------------------------
# rollback()
# Stops the monitoring loop and restores the original service state.
# Works for both daemon mode and --once mode.
# ---------------------------------------------------------------------------
rollback() {
    log_warn "rollback() triggered — stopping monitor and restoring service state."

    # Stop the daemon loop if running
    LOOP_RUNNING=false

    if "${DRY_RUN}"; then
        log_dry "Would restore ${SERVICE_NAME} to state: ${ORIGINAL_SERVICE_STATE}"
    else
        case "${ORIGINAL_SERVICE_STATE}" in
            active)
                log_info "Restoring: ensuring ${SERVICE_NAME} is started."
                sudo systemctl start "${SERVICE_NAME}" || true
                ;;
            inactive)
                log_info "Restoring: ensuring ${SERVICE_NAME} is stopped."
                sudo systemctl stop "${SERVICE_NAME}" || true
                ;;
            *)
                log_warn "Unknown original state '${ORIGINAL_SERVICE_STATE}' — skipping restore."
                ;;
        esac
    fi

    remove_pidfile
    release_lock
    log_info "Rollback complete. Exiting."
    exit 0
}

# ---------------------------------------------------------------------------
# Signal handlers
# ---------------------------------------------------------------------------
setup_traps() {
    # INT (Ctrl-C), TERM (kill / systemd stop), HUP
    trap 'rollback' INT TERM HUP
}

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Options:
  --daemon       Run as a continuous daemon (loop every ${HEALTH_INTERVAL}s)
  --once         Run a single health check and exit
  --dry-run      Print what would be done without making any changes
  --rollback     Immediately trigger rollback and exit
  -h, --help     Show this help message

Examples:
  ${SCRIPT_NAME} --daemon
  ${SCRIPT_NAME} --daemon --dry-run
  ${SCRIPT_NAME} --once
  ${SCRIPT_NAME} --once --dry-run
  ${SCRIPT_NAME} --rollback
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    local mode_set=false

    if [[ $# -eq 0 ]]; then
        usage
        exit 1
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --daemon)
                DAEMON_MODE=true
                mode_set=true
                ;;
            --once)
                RUN_ONCE=true
                mode_set=true
                ;;
            --dry-run)
                DRY_RUN=true
                ;;
            --rollback)
                # Explicit rollback: restore and exit without checking
                snapshot_service_state
                rollback
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                usage
                exit 1
                ;;
        esac
        shift
    done

    if ! "${mode_set}"; then
        echo "ERROR: You must specify either --daemon or --once." >&2
        usage
        exit 1
    fi

    if "${DAEMON_MODE}" && "${RUN_ONCE}"; then
        echo "ERROR: --daemon and --once are mutually exclusive." >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Daemon loop
# ---------------------------------------------------------------------------
run_daemon() {
    write_pidfile
    setup_traps

    LOOP_RUNNING=true
    log_info "Daemon started (PID $$). Checking ${HEALTH_URL} every ${HEALTH_INTERVAL}s."

    while "${LOOP_RUNNING}"; do
        check_health
        # Sleep in small increments so signal traps fire promptly
        local slept=0
        while [[ ${slept} -lt ${HEALTH_INTERVAL} ]] && "${LOOP_RUNNING}"; do
            sleep 1
            (( slept++ )) || true
        done
    done

    remove_pidfile
    release_lock
    log_info "Daemon loop exited cleanly."
}

# ---------------------------------------------------------------------------
# Single-run mode
# ---------------------------------------------------------------------------
run_once() {
    setup_traps
    log_info "Running single health check (--once mode)."
    check_health
    release_lock
    log_info "Single check complete."
}

# ---------------------------------------------------------------------------
# Main entry point
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"
    init_log

    if "${DAEMON_MODE}" || "${RUN_ONCE}"; then
        acquire_lock
    fi

    snapshot_service_state

    if "${DRY_RUN}"; then
        log_dry "Dry-run mode active — no changes will be made."
    fi

    if "${DAEMON_MODE}"; then
        run_daemon
    elif "${RUN_ONCE}"; then
        run_once
    fi
}

main "$@"
