#!/usr/bin/env bash
# ==============================================================================
# SCRIPT   : vm-io-probe.sh
# PHASE    : 2 - Arm (Fault + Restore)
# TOWER    : Storage
# PURPOSE  : Run on the FinBridge Linux VM (vm-finbridge-ops01) to measure
#            Azure Blob Storage IO health from the data-plane perspective.
#            Called automatically by the fault/restore cycle or manually via SSH.
# USAGE    :
#   # Copy to VM first:
#   scp -i ~/.ssh/finbridge_key vm-io-probe.sh azureuser@<vm_public_ip>:/tmp/
#   # Run on VM (pass phase label and storage account name):
#   ssh -i ~/.ssh/finbridge_key azureuser@<vm_public_ip> \
#       "bash /tmp/vm-io-probe.sh --phase pre-injection --account <stfinbridge...>"
# ==============================================================================
# PHASES (--phase argument):
#   pre-injection   : Baseline IO health before fault
#   post-injection  : IO degradation evidence during fault
#   post-restore    : Recovery confirmation after restore
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# DEFAULTS AND ARGUMENT PARSING
# ------------------------------------------------------------------------------
PHASE="unknown"
STORAGE_ACCOUNT=""
CONTAINER="ops-artifacts"
LOG_DIR="/tmp/finbridge-io-probe"
PROBE_ROUNDS=5

usage() {
    echo "Usage: $0 --phase <pre-injection|post-injection|post-restore> --account <storage-account-name>"
    echo "       [--container <container-name>] [--logdir <path>]"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --phase)     PHASE="$2";           shift 2 ;;
        --account)   STORAGE_ACCOUNT="$2"; shift 2 ;;
        --container) CONTAINER="$2";       shift 2 ;;
        --logdir)    LOG_DIR="$2";         shift 2 ;;
        *)           usage ;;
    esac
done

[[ -z "$STORAGE_ACCOUNT" ]] && { echo "ERROR: --account is required"; usage; }
[[ "$PHASE" == "unknown"  ]] && { echo "ERROR: --phase is required";   usage; }

BLOB_ENDPOINT="https://${STORAGE_ACCOUNT}.blob.core.windows.net"
PHASE_DIR="${LOG_DIR}/${PHASE}"
TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')
LOG_FILE="${PHASE_DIR}/probe-${PHASE}-${TIMESTAMP}.log"

mkdir -p "$PHASE_DIR"

# ------------------------------------------------------------------------------
# HELPERS
# ------------------------------------------------------------------------------
log() {
    local color="$1"; shift
    local msg="$*"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    local line="[$ts] $msg"
    case "$color" in
        RED)    echo -e "\033[0;31m${line}\033[0m" ;;
        GREEN)  echo -e "\033[0;32m${line}\033[0m" ;;
        YELLOW) echo -e "\033[0;33m${line}\033[0m" ;;
        CYAN)   echo -e "\033[0;36m${line}\033[0m" ;;
        *)      echo "$line" ;;
    esac
    echo "$line" >> "$LOG_FILE"
}

banner() {
    local bar
    bar=$(printf '%0.s=' {1..70})
    log CYAN "$bar"
    log CYAN "  $*"
    log CYAN "$bar"
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: HTTP reachability + latency
# ------------------------------------------------------------------------------
probe_blob_endpoint() {
    local round="$1"
    local start_ns
    start_ns=$(date +%s%N)

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 \
        --connect-timeout 5 \
        "${BLOB_ENDPOINT}/?comp=properties" 2>/dev/null || echo "000")

    local end_ns
    end_ns=$(date +%s%N)
    local latency_ms=$(( (end_ns - start_ns) / 1000000 ))

    # HTTP 400 = unauthenticated request reached the endpoint (healthy)
    # HTTP 403 = request reached endpoint but auth denied (healthy - endpoint alive)
    # HTTP 000 = connection refused / timeout (IO blocked)
    local status
    case "$http_code" in
        400|403) status="REACHABLE" ;;
        000)     status="BLOCKED"   ;;
        *)       status="DEGRADED (HTTP $http_code)" ;;
    esac

    echo "  Probe ${round}: HTTP=${http_code}  Latency=${latency_ms}ms  Status=${status}" | tee -a "$LOG_FILE"
    echo "$http_code $latency_ms $status"
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: DNS resolution for blob endpoint
# ------------------------------------------------------------------------------
probe_dns() {
    local fqdn="${STORAGE_ACCOUNT}.blob.core.windows.net"
    log CYAN "DNS probe: $fqdn"
    if command -v dig &>/dev/null; then
        local result
        result=$(dig +short "$fqdn" 2>&1 | head -3)
        log CYAN "  DNS result: $result"
    elif command -v nslookup &>/dev/null; then
        local result
        result=$(nslookup "$fqdn" 2>&1 | grep -E "Address|Name" | head -4)
        log CYAN "  DNS result: $result"
    else
        log YELLOW "  DNS probe: dig/nslookup not available"
    fi
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: TCP connectivity to port 443
# ------------------------------------------------------------------------------
probe_tcp() {
    local fqdn="${STORAGE_ACCOUNT}.blob.core.windows.net"
    log CYAN "TCP probe: $fqdn:443"
    local start_ns
    start_ns=$(date +%s%N)
    if timeout 8 bash -c "echo > /dev/tcp/${fqdn}/443" 2>/dev/null; then
        local end_ns
        end_ns=$(date +%s%N)
        local ms=$(( (end_ns - start_ns) / 1000000 ))
        log GREEN "  TCP port 443: OPEN  (${ms}ms)"
    else
        log RED   "  TCP port 443: CLOSED/TIMEOUT (connection blocked)"
    fi
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: Blob upload / download test (requires az cli on VM)
# ------------------------------------------------------------------------------
probe_blob_io() {
    if ! command -v az &>/dev/null; then
        log YELLOW "az CLI not installed on VM -- skipping authenticated blob IO test"
        log YELLOW "Install: curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash"
        return
    fi

    local test_file="/tmp/finbridge-io-test-${PHASE}.bin"
    local test_blob="io-probe/${PHASE}-${TIMESTAMP}.bin"

    # Create 1MB test file
    log CYAN "Generating 1MB test blob..."
    dd if=/dev/urandom of="$test_file" bs=1024 count=1024 2>/dev/null

    # Upload test
    log CYAN "Testing blob UPLOAD (1MB)..."
    local up_start
    up_start=$(date +%s%N)
    if az storage blob upload \
        --account-name "$STORAGE_ACCOUNT" \
        --container-name "$CONTAINER" \
        --name "$test_blob" \
        --file "$test_file" \
        --auth-mode login \
        --output none 2>>"$LOG_FILE"; then
        local up_end
        up_end=$(date +%s%N)
        local up_ms=$(( (up_end - up_start) / 1000000 ))
        log GREEN "  UPLOAD:   OK  ${up_ms}ms  (throughput: $(( 1024000 * 1000 / up_ms / 1024 )) KB/s)"
    else
        log RED   "  UPLOAD:   FAILED (storage IO blocked or auth error)"
    fi

    # Download test
    log CYAN "Testing blob DOWNLOAD (1MB)..."
    local dl_start
    dl_start=$(date +%s%N)
    if az storage blob download \
        --account-name "$STORAGE_ACCOUNT" \
        --container-name "$CONTAINER" \
        --name "$test_blob" \
        --file "/tmp/finbridge-dl-${PHASE}.bin" \
        --auth-mode login \
        --output none 2>>"$LOG_FILE"; then
        local dl_end
        dl_end=$(date +%s%N)
        local dl_ms=$(( (dl_end - dl_start) / 1000000 ))
        log GREEN "  DOWNLOAD: OK  ${dl_ms}ms  (throughput: $(( 1024000 * 1000 / dl_ms / 1024 )) KB/s)"
    else
        log RED   "  DOWNLOAD: FAILED (storage IO blocked or auth error)"
    fi

    # Cleanup
    rm -f "$test_file" "/tmp/finbridge-dl-${PHASE}.bin"
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: System IO stats snapshot
# ------------------------------------------------------------------------------
probe_system_io() {
    log CYAN "System IO snapshot:"
    if command -v iostat &>/dev/null; then
        local io
        io=$(iostat -x 1 1 2>/dev/null | tail -n +4 | head -10)
        log CYAN "  iostat (extended):"
        echo "$io" | while IFS= read -r line; do log CYAN "    $line"; done
    else
        log YELLOW "  iostat not available (install: sudo apt-get install -y sysstat)"
    fi

    # Free memory snapshot (swap pressure can cause IO bottleneck)
    if command -v free &>/dev/null; then
        local mem
        mem=$(free -h | grep -E "Mem|Swap")
        log CYAN "  Memory:"
        echo "$mem" | while IFS= read -r line; do log CYAN "    $line"; done
    fi

    # Load average
    log CYAN "  Load average: $(cat /proc/loadavg 2>/dev/null || echo 'unavailable')"
}

# ------------------------------------------------------------------------------
# PROBE FUNCTION: Network interface stats
# ------------------------------------------------------------------------------
probe_network_if() {
    log CYAN "Network interface stats (eth0):"
    if [[ -f /sys/class/net/eth0/statistics/rx_bytes ]]; then
        local rx tx
        rx=$(cat /sys/class/net/eth0/statistics/rx_bytes)
        tx=$(cat /sys/class/net/eth0/statistics/tx_bytes)
        log CYAN "  RX bytes: $rx  ($(( rx / 1024 / 1024 )) MB)"
        log CYAN "  TX bytes: $tx  ($(( tx / 1024 / 1024 )) MB)"
    else
        if command -v ip &>/dev/null; then
            local stats
            stats=$(ip -s link show eth0 2>/dev/null | grep -A2 "RX\|TX")
            echo "$stats" | while IFS= read -r line; do log CYAN "  $line"; done
        fi
    fi
}

# ==============================================================================
# MAIN EXECUTION
# ==============================================================================
banner "vm-io-probe.sh  |  Phase: ${PHASE}  |  Account: ${STORAGE_ACCOUNT}"
log CYAN "Probe started : $(date)"
log CYAN "VM hostname   : $(hostname)"
log CYAN "VM IP         : $(hostname -I | awk '{print $1}')"
log CYAN "Log file      : $LOG_FILE"

# --- Block 1: DNS ---
banner "BLOCK 1: DNS Resolution"
probe_dns

# --- Block 2: TCP connectivity ---
banner "BLOCK 2: TCP Connectivity (port 443)"
probe_tcp

# --- Block 3: HTTP endpoint reachability (multi-round) ---
banner "BLOCK 3: HTTP Endpoint Probes (${PROBE_ROUNDS} rounds)"
TOTAL_HTTP=0
BLOCKED_COUNT=0
LATENCIES=()

for i in $(seq 1 $PROBE_ROUNDS); do
    read -r http_code latency_ms status_str <<< "$(probe_blob_endpoint $i)"
    LATENCIES+=("$latency_ms")
    TOTAL_HTTP=$(( TOTAL_HTTP + latency_ms ))
    [[ "$http_code" == "000" ]] && BLOCKED_COUNT=$(( BLOCKED_COUNT + 1 ))
    sleep 1
done

AVG_LATENCY=$(( TOTAL_HTTP / PROBE_ROUNDS ))
log CYAN "HTTP probe summary:"
log CYAN "  Rounds:          $PROBE_ROUNDS"
log CYAN "  Blocked (HTTP 0): $BLOCKED_COUNT"
log CYAN "  Avg latency:      ${AVG_LATENCY}ms"

# --- Block 4: Blob IO (upload/download) ---
banner "BLOCK 4: Blob IO Test (az CLI)"
probe_blob_io

# --- Block 5: System IO stats ---
banner "BLOCK 5: System IO Stats"
probe_system_io

# --- Block 6: Network interface stats ---
banner "BLOCK 6: Network Interface Stats"
probe_network_if

# --- Block 7: Summary ---
banner "PROBE SUMMARY  |  Phase: ${PHASE}"
log CYAN "  PHASE             : $PHASE"
log CYAN "  TIMESTAMP         : $TIMESTAMP"
log CYAN "  STORAGE ACCOUNT   : $STORAGE_ACCOUNT"
log CYAN "  BLOB ENDPOINT     : $BLOB_ENDPOINT"
log CYAN "  PROBES (HTTP)     : ${PROBE_ROUNDS} rounds"
log CYAN "  BLOCKED           : ${BLOCKED_COUNT}/${PROBE_ROUNDS}"
log CYAN "  AVG LATENCY       : ${AVG_LATENCY}ms"

if [[ "$PHASE" == "pre-injection" ]]; then
    if [[ "$BLOCKED_COUNT" -eq 0 ]] && [[ "$AVG_LATENCY" -lt 2000 ]]; then
        log GREEN "  BASELINE STATUS   : HEALTHY (expected for pre-injection)"
    else
        log YELLOW "  BASELINE STATUS   : DEGRADED BEFORE FAULT (investigate)"
    fi
elif [[ "$PHASE" == "post-injection" ]]; then
    if [[ "$BLOCKED_COUNT" -ge 3 ]]; then
        log YELLOW "  FAULT STATUS      : IO BOTTLENECK CONFIRMED (expected)"
    else
        log YELLOW "  FAULT STATUS      : PARTIAL DEGRADATION (propagation may be in progress)"
    fi
elif [[ "$PHASE" == "post-restore" ]]; then
    if [[ "$BLOCKED_COUNT" -eq 0 ]] && [[ "$AVG_LATENCY" -lt 3000 ]]; then
        log GREEN "  RESTORE STATUS    : IO RECOVERED (healthy)"
    else
        log RED   "  RESTORE STATUS    : IO NOT FULLY RECOVERED  blocked=$BLOCKED_COUNT  avg=${AVG_LATENCY}ms"
    fi
fi

log CYAN "Log saved to: $LOG_FILE"
log CYAN "Probe complete: $(date)"
