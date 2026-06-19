#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# trend-capture.sh
# Weekly capacity trend capture for vm-app payment service
# Tracks: JVM heap usage, OS memory, DB connection states (TCP level)
# Run as: labadmin (sudo used for metric collection)
# =============================================================================

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="/var/log/payment-trend-capture.log"
readonly JVM_HEAP_HISTORY="/var/log/payment-jvm-heap-history.csv"
readonly DB_CONN_STATES="/var/log/db-connection-states.csv"
readonly DB_HOST="10.0.2.10"
readonly DB_PORT="5432"
readonly PAYMENT_SERVICE_USER="payment"
readonly PAYMENT_PROCESS_PATTERN="java.*payment"
readonly CLOSE_WAIT_WARN_THRESHOLD=5
readonly CLOSE_WAIT_CRIT_THRESHOLD=15

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
log() {
    local level="${1:-INFO}"
    shift
    local message="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local line="[${timestamp}] [${level}] ${message}"
    echo "${line}"
    echo "${line}" | sudo tee -a "${LOG_FILE}" > /dev/null
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }
log_alert() { log "ALERT" "$@"; }

# ---------------------------------------------------------------------------
# Initialize log file
# ---------------------------------------------------------------------------
init_log() {
    sudo touch "${LOG_FILE}"
    sudo chmod 644 "${LOG_FILE}"
}

# ---------------------------------------------------------------------------
# Initialize CSV headers if needed
# ---------------------------------------------------------------------------
init_csv_headers() {
    if [[ ! -f "${JVM_HEAP_HISTORY}" ]]; then
        log_info "Initializing ${JVM_HEAP_HISTORY}"
        echo "timestamp,S0_pct,S1_pct,E_pct,O_pct,M_pct,CCS_pct,YGC_count,YGCT_sec,FGC_count,FGCT_sec,GCT_sec" | sudo tee "${JVM_HEAP_HISTORY}" > /dev/null
        sudo chmod 644 "${JVM_HEAP_HISTORY}"
    fi

    if [[ ! -f "${DB_CONN_STATES}" ]]; then
        log_info "Initializing ${DB_CONN_STATES}"
        echo "timestamp,close_wait_count,established_count,close_wait_ratio,alert_level" | sudo tee "${DB_CONN_STATES}" > /dev/null
        sudo chmod 644 "${DB_CONN_STATES}"
    fi
}

# ---------------------------------------------------------------------------
# Capture JVM heap metrics via jstat
# Returns: success=0, service_not_running=1
# ---------------------------------------------------------------------------
capture_jvm_heap() {
    log_info "Attempting to capture JVM heap metrics..."

    local java_pid
    java_pid="$(pgrep -f "${PAYMENT_PROCESS_PATTERN}" 2>/dev/null || true)"

    if [[ -z "${java_pid}" ]]; then
        log_warn "Payment service (${PAYMENT_PROCESS_PATTERN}) not running; skipping JVM capture"
        return 1
    fi

    # Take 5 samples at 1-second interval to reduce noise
    local jstat_output
    jstat_output="$(jstat -gcutil "${java_pid}" 1000 5 2>/dev/null | tail -1)"

    if [[ -z "${jstat_output}" ]]; then
        log_error "jstat failed for PID ${java_pid}"
        return 1
    fi

    # jstat output (columns): S0 S1 E O M CCS YGC YGCT FGC FGCT GCT
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Append to CSV
    echo "${timestamp},${jstat_output}" | sudo tee -a "${JVM_HEAP_HISTORY}" > /dev/null

    log_info "JVM heap snapshot captured: O(old_gen)=$(echo "${jstat_output}" | awk '{print $4}')%"
    return 0
}

# ---------------------------------------------------------------------------
# Capture DB connection state metrics (CLOSE_WAIT, ESTABLISHED)
# and evaluate early-warning thresholds
# ---------------------------------------------------------------------------
capture_db_conn_states() {
    log_info "Capturing DB connection state metrics..."

    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Count TCP connections in each state
    local established
    local close_wait
    established="$(ss -tan 2>/dev/null | grep ESTABLISHED | grep ":${DB_PORT}" | wc -l || echo 0)"
    close_wait="$(ss -tan 2>/dev/null | grep CLOSE_WAIT | grep ":${DB_PORT}" | wc -l || echo 0)"

    # Compute ratio (avoid division by zero)
    local ratio
    if (( established > 0 )); then
        ratio="$(echo "scale=2; $close_wait / $established" | bc)"
    else
        ratio="0.00"
    fi

    # Determine alert level
    local alert_level="OK"
    if (( close_wait >= CLOSE_WAIT_CRIT_THRESHOLD )); then
        alert_level="CRITICAL"
        log_alert "DB connection leak CRITICAL: CLOSE_WAIT=${close_wait} >= ${CLOSE_WAIT_CRIT_THRESHOLD}"
    elif (( close_wait >= CLOSE_WAIT_WARN_THRESHOLD )); then
        alert_level="WARNING"
        log_warn "DB connection leak suspected: CLOSE_WAIT=${close_wait} >= ${CLOSE_WAIT_WARN_THRESHOLD}"
    fi

    # If ratio exceeds 30%, flag as warning even if absolute count is low
    if (( $(echo "$ratio > 0.30" | bc -l) )); then
        if [[ "${alert_level}" == "OK" ]]; then
            alert_level="WARNING"
            log_warn "DB connection reuse degrading: CLOSE_WAIT/ESTABLISHED ratio=${ratio} > 0.30"
        fi
    fi

    # Append to CSV
    echo "${timestamp},${close_wait},${established},${ratio},${alert_level}" | sudo tee -a "${DB_CONN_STATES}" > /dev/null

    log_info "DB connection states: ESTABLISHED=${established}, CLOSE_WAIT=${close_wait}, ratio=${ratio}, alert=${alert_level}"
}

# ---------------------------------------------------------------------------
# Main capture routine
# ---------------------------------------------------------------------------
main() {
    init_log
    init_csv_headers

    log_info "===== Trend capture cycle starting ====="

    # Capture JVM metrics (non-fatal if service not running)
    capture_jvm_heap || true

    # Capture DB connection state (always attempt)
    capture_db_conn_states

    log_info "===== Trend capture cycle complete ====="
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
main "$@"
