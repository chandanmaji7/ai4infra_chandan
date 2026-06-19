#!/usr/bin/env bash
set -uo pipefail

readonly LOG_FILE="/var/log/connectivity-check.log"
readonly LOCK_DIR="/var/run/connectivity-check.lock"
readonly DEFAULT_GATEWAY="10.0.0.1"
readonly SELF_IP="10.0.0.4"
readonly INTERNET_IP="8.8.8.8"
readonly APP_SERVER_IP="10.0.1.10"
readonly DB_SERVER_IP="10.0.2.10"
readonly POSTGRES_PORT="5432"
readonly APP_HEALTH_PORT="8080"
readonly DNS_NAME="google.com"
readonly IFACE="eth0"
readonly PING_TIMEOUT="5"
readonly NC_TIMEOUT="5"
readonly CHECK_TIMEOUT="5"

DRY_RUN=false
CRITICAL_ONLY=false
ONCE_MODE=false
PASSED=0
FAILED=0
SKIPPED=0
CRITICAL_FAILED=0

init_log() {
    sudo touch "${LOG_FILE}"
    sudo chmod 644 "${LOG_FILE}"
}

acquire_lock() {
    if sudo mkdir "${LOCK_DIR}" 2>/dev/null; then
        echo "$$" | sudo tee "${LOCK_DIR}/pid" > /dev/null
        return 0
    fi

    local existing_pid
    existing_pid="$(sudo cat "${LOCK_DIR}/pid" 2>/dev/null || echo "")"

    if [[ -n "${existing_pid}" ]] && kill -0 "${existing_pid}" 2>/dev/null; then
        echo "ERROR: ${0##*/} is already running with PID ${existing_pid}. Exiting." >&2
        exit 1
    fi

    sudo rm -rf "${LOCK_DIR}"

    if sudo mkdir "${LOCK_DIR}" 2>/dev/null; then
        echo "$$" | sudo tee "${LOCK_DIR}/pid" > /dev/null
        return 0
    fi

    echo "ERROR: Unable to acquire lock at ${LOCK_DIR}. Exiting." >&2
    exit 1
}

release_lock() {
    sudo rm -rf "${LOCK_DIR}"
}

log_line() {
    local status="${1}"
    shift
    local message="${*}"
    local timestamp
    local line

    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    line="[${timestamp}] [${status}] ${message}"

    echo "${line}"
    echo "${line}" | sudo tee -a "${LOG_FILE}" > /dev/null
}

record_pass() {
    PASSED="$((PASSED + 1))"
    log_line "PASS" "${1}"
}

record_fail() {
    local message="${1}"
    local criticality="${2}"

    FAILED="$((FAILED + 1))"
    if [[ "${criticality}" == "critical" ]]; then
        CRITICAL_FAILED="$((CRITICAL_FAILED + 1))"
    fi

    log_line "FAIL" "${message}"
}

record_skip() {
    SKIPPED="$((SKIPPED + 1))"
    log_line "SKIP" "${1}"
}

should_skip_check() {
    local criticality="${1}"
    local label="${2}"
    local planned="${3}"

    if "${DRY_RUN}"; then
        record_skip "${label}: would run ${planned}"
        return 0
    fi

    if "${CRITICAL_ONLY}" && [[ "${criticality}" == "noncritical" ]]; then
        record_skip "${label}: skipped because --critical-only is set"
        return 0
    fi

    return 1
}

check_ping() {
    local target="${1}"
    local label="${2}"
    local criticality="${3}"

    if should_skip_check "${criticality}" "${label}" "ping -c3 -W ${PING_TIMEOUT} ${target}"; then
        return 0
    fi

    if timeout "${CHECK_TIMEOUT}" ping -c3 -W "${PING_TIMEOUT}" "${target}" > /dev/null 2>&1; then
        record_pass "${label}: reachable (${target})"
    else
        record_fail "${label}: unreachable (${target})" "${criticality}"
    fi
}

check_nc_port() {
    local target="${1}"
    local port="${2}"
    local label="${3}"
    local criticality="${4}"

    if should_skip_check "${criticality}" "${label}" "nc -zv -w ${NC_TIMEOUT} ${target} ${port}"; then
        return 0
    fi

    if timeout "${CHECK_TIMEOUT}" nc -zv -w "${NC_TIMEOUT}" "${target}" "${port}" > /dev/null 2>&1; then
        record_pass "${label}: reachable (${target}:${port})"
    else
        record_fail "${label}: unreachable (${target}:${port})" "${criticality}"
    fi
}

check_dns() {
    local label="DNS resolution"
    local criticality="critical"

    if should_skip_check "${criticality}" "${label}" "nslookup ${DNS_NAME}"; then
        return 0
    fi

    if timeout "${CHECK_TIMEOUT}" nslookup "${DNS_NAME}" > /dev/null 2>&1; then
        record_pass "${label}: resolved ${DNS_NAME}"
    else
        record_fail "${label}: failed to resolve ${DNS_NAME}" "${criticality}"
    fi
}

check_default_route() {
    local label="Default route"
    local criticality="critical"

    if should_skip_check "${criticality}" "${label}" "ip route show | grep default"; then
        return 0
    fi

    if ip route show | grep -q '^default'; then
        record_pass "${label}: default route present"
    else
        record_fail "${label}: no default route found" "${criticality}"
    fi
}

check_tc_latency() {
    local label="tc qdisc latency"
    local criticality="critical"
    local tc_output

    if should_skip_check "${criticality}" "${label}" "tc qdisc show dev ${IFACE}"; then
        return 0
    fi

    if ! tc_output="$(timeout "${CHECK_TIMEOUT}" tc qdisc show dev "${IFACE}" 2>&1)"; then
        record_fail "${label}: unable to read qdisc state for ${IFACE}" "${criticality}"
        return 0
    fi

    if printf '%s' "${tc_output}" | grep -Eiq '(^|[[:space:]])netem([[:space:]]|$)|(^|[[:space:]])delay([[:space:]]|$)|latency'; then
        record_fail "${label}: artificial latency detected on ${IFACE}" "${criticality}"
    else
        record_pass "${label}: no artificial latency detected on ${IFACE}"
    fi
}

print_summary() {
    log_line "INFO" "Summary: total passed=${PASSED}, total failed=${FAILED}, total skipped=${SKIPPED}"
    if [[ "${CRITICAL_FAILED}" -gt 0 ]]; then
        log_line "FAIL" "Critical failures detected: ${CRITICAL_FAILED}"
    else
        log_line "PASS" "No critical failures detected"
    fi
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
    --once            Run a single pass (default behavior; accepted for compatibility)
  --dry-run         Print what checks would run without running them
  --critical-only   Skip non-critical checks
  -h, --help        Show this help message
EOF
}

parse_args() {
    while [[ "$#" -gt 0 ]]; do
        case "${1}" in
            --once)
                ONCE_MODE=true
                ;;
            --dry-run)
                DRY_RUN=true
                ;;
            --critical-only)
                CRITICAL_ONLY=true
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: ${1}" >&2
                usage >&2
                exit 1
                ;;
        esac
        shift
    done
}

run_checks() {
    check_ping "${DEFAULT_GATEWAY}" "Gateway ping" "critical"
    check_ping "${SELF_IP}" "Self ping" "critical"
    check_ping "${INTERNET_IP}" "Internet ping" "critical"

    check_ping "${APP_SERVER_IP}" "App server ping" "noncritical"
    check_ping "${DB_SERVER_IP}" "DB server ping" "noncritical"

    check_nc_port "${DB_SERVER_IP}" "${POSTGRES_PORT}" "PostgreSQL port check" "noncritical"
    check_nc_port "${APP_SERVER_IP}" "${APP_HEALTH_PORT}" "App health port check" "noncritical"

    check_dns
    check_default_route
    check_tc_latency
}

main() {
    parse_args "$@"
    acquire_lock
    init_log

    trap 'release_lock' EXIT

    if "${DRY_RUN}"; then
        log_line "INFO" "Dry-run mode enabled; no checks will be executed."
    fi

    run_checks
    print_summary

    if [[ "${CRITICAL_FAILED}" -gt 0 ]]; then
        exit 1
    fi

    exit 0
}

main "$@"