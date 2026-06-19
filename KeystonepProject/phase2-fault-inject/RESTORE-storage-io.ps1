# ==============================================================================
# SCRIPT   : RESTORE-storage-io.ps1
# PHASE    : 2 - Arm (Fault + Restore)
# TOWER    : Storage
# PURPOSE  : Restore Azure Storage Account network access after IO bottleneck
#            fault injection. MUST be written and verified BEFORE the fault
#            script is executed (graded gate requirement).
# WRITTEN  : Before FAULT-inject-storage-io.ps1 -- mandatory ordering
# SAFE TO  : Re-run multiple times (idempotent restore)
# ==============================================================================
# WHAT THIS SCRIPT DOES:
#   1. Reads the pre-injection network-rules snapshot saved by the fault script
#      (or uses safe defaults if snapshot is absent - defensive restore path).
#   2. Re-enables public network access on the storage account.
#   3. Restores original network default action (Allow or Deny + original rules).
#   4. Removes any IP-deny rules injected by the fault script.
#   5. Waits for propagation and runs a connectivity health probe.
#   6. Captures post-restore logs with timestamps.
#   7. Prints a clear RESTORE PASSED / RESTORE FAILED banner.
# ==============================================================================

Param(
    [string]$ResourceGroup    = "rg-aiinfra-chandan",
    [string]$StorageAccount   = "",          # auto-discovered if empty
    [string]$SnapshotFile     = "$PSScriptRoot\logs\pre-injection\network-rules-snapshot.json",
    [string]$LogDir           = "$PSScriptRoot\logs\post-restore",
    [switch]$CalledFromVerify = $false       # suppresses banner when called from gate script
)

$ErrorActionPreference = "Stop"
$ScriptStart = Get-Date

# ------------------------------------------------------------------------------
# HELPERS
# ------------------------------------------------------------------------------
function Write-Banner([string]$msg, [string]$color = "Cyan") {
    $bar = "=" * 72
    Write-Host $bar -ForegroundColor $color
    Write-Host "  $msg" -ForegroundColor $color
    Write-Host $bar -ForegroundColor $color
}

function Write-Log([string]$msg, [string]$color = "White") {
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] $msg"
    Write-Host $line -ForegroundColor $color
    Add-Content -Path "$LogDir\restore-run.log" -Value $line
}

function Invoke-Az([string[]]$AzArgs) {
    $result = & az @AzArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "az $($AzArgs -join ' ') failed: $result" }
    return $result
}

# ------------------------------------------------------------------------------
# SETUP LOG DIRECTORY
# ------------------------------------------------------------------------------
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$logFile = "$LogDir\restore-run.log"
"" | Out-File $logFile -Encoding utf8   # start fresh log

Write-Banner "RESTORE: FinBridge Storage IO Bottleneck -- Starting Restore" "Cyan"
Write-Log "Restore script started" "Cyan"
Write-Log "ResourceGroup  : $ResourceGroup"
Write-Log "SnapshotFile   : $SnapshotFile"
Write-Log "LogDir         : $LogDir"

# ------------------------------------------------------------------------------
# STEP 1 - DISCOVER STORAGE ACCOUNT NAME
# ------------------------------------------------------------------------------
Write-Log "--- STEP 1: Discover storage account name ---" "Yellow"

if (-not $StorageAccount) {
    Write-Log "StorageAccount not specified. Auto-discovering from RG..."
    $saJson = Invoke-Az @("storage", "account", "list",
        "--resource-group", $ResourceGroup,
        "--output", "json")
    $saList = @(($saJson | ConvertFrom-Json) | Where-Object { $_.name -like 'stfinbridge*' } | Select-Object -ExpandProperty name)
    if ($saList.Count -eq 0) { throw "No storage account starting with 'stfinbridge' found in $ResourceGroup" }
    $StorageAccount = $saList[0]
    Write-Log "Auto-discovered StorageAccount: $StorageAccount" "Green"
} else {
    Write-Log "Using provided StorageAccount: $StorageAccount"
}

# ------------------------------------------------------------------------------
# STEP 2 - CAPTURE CURRENT (FAULTED) STATE BEFORE RESTORE
# ------------------------------------------------------------------------------
Write-Log "--- STEP 2: Capture current (faulted) state ---" "Yellow"

$faultedState = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction, ipRules:networkRuleSet.ipRules}",
    "--output", "json")

$faultedState | Out-File "$LogDir\faulted-state-before-restore.json" -Encoding utf8
Write-Log "Faulted state captured:" "Yellow"
Write-Log $faultedState "Yellow"

# ------------------------------------------------------------------------------
# STEP 3 - LOAD PRE-INJECTION SNAPSHOT (or use safe defaults)
# ------------------------------------------------------------------------------
Write-Log "--- STEP 3: Load pre-injection snapshot ---" "Yellow"

$useSnapshot = $false
if (Test-Path $SnapshotFile) {
    $snapshot = Get-Content $SnapshotFile -Raw | ConvertFrom-Json
    $useSnapshot = $true
    Write-Log "Snapshot found. Restoring to original config." "Green"
    Write-Log "  Original publicNetworkAccess : $($snapshot.publicNetworkAccess)"
    Write-Log "  Original defaultAction       : $($snapshot.defaultAction)"
    Write-Log "  Original ipRules count       : $($snapshot.ipRules.Count)"
} else {
    Write-Log "WARNING: Snapshot file not found at $SnapshotFile" "Yellow"
    Write-Log "Using SAFE DEFAULT restore: publicNetworkAccess=Enabled, defaultAction=Allow" "Yellow"
    $snapshot = [PSCustomObject]@{
        publicNetworkAccess = "Enabled"
        defaultAction       = "Allow"
        ipRules             = @()
    }
}

# ------------------------------------------------------------------------------
# STEP 4 - RESTORE PUBLIC NETWORK ACCESS
# ------------------------------------------------------------------------------
Write-Log "--- STEP 4: Restore public network access ---" "Yellow"

Write-Log "Setting publicNetworkAccess to: $($snapshot.publicNetworkAccess)"
Invoke-Az @("storage", "account", "update",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--public-network-access", $snapshot.publicNetworkAccess) | Out-Null

Write-Log "Public network access restored." "Green"

# ------------------------------------------------------------------------------
# STEP 5 - RESTORE NETWORK DEFAULT ACTION
# ------------------------------------------------------------------------------
Write-Log "--- STEP 5: Restore network default action ---" "Yellow"

Write-Log "Setting network default action to: $($snapshot.defaultAction)"
Invoke-Az @("storage", "account", "update",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--default-action", $snapshot.defaultAction) | Out-Null

Write-Log "Network default action restored." "Green"

# ------------------------------------------------------------------------------
# STEP 6 - REMOVE FAULT-INJECTED IP DENY RULES
# ------------------------------------------------------------------------------
Write-Log "--- STEP 6: Remove fault-injected network rules ---" "Yellow"

# Remove the sentinel fault rule injected by the fault script
$faultIp = "192.0.2.250"   # RFC 5737 documentation address used as fault sentinel
try {
    Invoke-Az @("storage", "account", "network-rule", "remove",
        "--account-name", $StorageAccount,
        "--resource-group", $ResourceGroup,
        "--ip-address", $faultIp) | Out-Null
    Write-Log "Removed fault-injected sentinel rule ($faultIp)." "Green"
} catch {
    Write-Log "Sentinel rule not present or already removed (safe to ignore)." "Yellow"
}

# Restore original IP rules from snapshot if any existed
if ($useSnapshot -and $snapshot.ipRules.Count -gt 0) {
    Write-Log "Re-adding $($snapshot.ipRules.Count) original IP rule(s) from snapshot..."
    foreach ($rule in $snapshot.ipRules) {
        Invoke-Az @("storage", "account", "network-rule", "add",
            "--account-name", $StorageAccount,
            "--resource-group", $ResourceGroup,
            "--ip-address", $rule.ipAddressOrRange) | Out-Null
        Write-Log "  Restored rule: $($rule.ipAddressOrRange)" "Green"
    }
}

# ------------------------------------------------------------------------------
# STEP 7 - WAIT FOR AZURE CONTROL PLANE PROPAGATION
# ------------------------------------------------------------------------------
Write-Log "--- STEP 7: Waiting 30s for Azure control plane propagation ---" "Yellow"
Start-Sleep -Seconds 30
Write-Log "Propagation wait complete." "Green"

# ------------------------------------------------------------------------------
# STEP 8 - POST-RESTORE CONNECTIVITY HEALTH PROBE
# ------------------------------------------------------------------------------
Write-Log "--- STEP 8: Post-restore health probe ---" "Yellow"

$probeStart = Get-Date

# Probe 1: Retrieve storage account properties (control plane reachability)
$postState = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction, provisioningState:provisioningState}",
    "--output", "json")

$postObj = $postState | ConvertFrom-Json
$postState | Out-File "$LogDir\post-restore-state.json" -Encoding utf8
Write-Log "Post-restore state:" "Cyan"
Write-Log "  publicNetworkAccess : $($postObj.publicAccess)" "Cyan"
Write-Log "  defaultAction       : $($postObj.defaultAction)" "Cyan"
Write-Log "  provisioningState   : $($postObj.provisioningState)" "Cyan"

# Probe 2: Test blob endpoint HTTP reachability (unauthenticated HEAD = 400 is healthy, 0/timeout = blocked)
$blobEndpoint = "https://${StorageAccount}.blob.core.windows.net/?comp=properties"
Write-Log "Probing blob endpoint: $blobEndpoint"
try {
    $probeResult = Invoke-WebRequest -Uri $blobEndpoint -Method Head -TimeoutSec 15 -UseBasicParsing
    $httpStatus = $probeResult.StatusCode
} catch {
    # 400 Bad Request (missing auth) is expected and proves endpoint is REACHABLE
    if ($_.Exception.Response.StatusCode.value__ -eq 400) {
        $httpStatus = 400
    } else {
        $httpStatus = 0
        Write-Log "Probe exception: $($_.Exception.Message)" "Red"
    }
}
$probeMs = [math]::Round(((Get-Date) - $probeStart).TotalMilliseconds)

Write-Log "Blob endpoint HTTP status : $httpStatus  (400=reachable/healthy, 0=blocked)" $(if ($httpStatus -ge 400) {"Green"} else {"Red"})
Write-Log "Probe round-trip latency  : ${probeMs}ms"

# Probe 3: List containers (authenticated - requires storage key)
Write-Log "Probing authenticated blob list operation..."
try {
    $listResult = Invoke-Az @("storage", "container", "list",
        "--account-name", $StorageAccount,
        "--auth-mode", "login",
        "--output", "json")
    Write-Log "Container list succeeded: $($($listResult | ConvertFrom-Json).Count) container(s)" "Green"
    $authProbePass = $true
} catch {
    Write-Log "Container list failed (may need RBAC role on caller): $($_.Exception.Message)" "Yellow"
    $authProbePass = $false
}

# ------------------------------------------------------------------------------
# STEP 9 - DETERMINE RESTORE OUTCOME
# ------------------------------------------------------------------------------
Write-Log "--- STEP 9: Evaluate restore outcome ---" "Yellow"

$restorePass = (
    $postObj.publicAccess -eq "Enabled" -and
    $postObj.defaultAction -eq "Allow" -and
    $httpStatus -ge 400
)

$duration = [math]::Round(((Get-Date) - $ScriptStart).TotalSeconds)

if ($restorePass) {
    Write-Banner "RESTORE PASSED  |  Duration: ${duration}s  |  HTTP: $httpStatus  |  Propagation: complete" "Green"
    Write-Log "RESTORE PASSED" "Green"
    $exitCode = 0
} else {
    Write-Banner "RESTORE FAILED  |  publicAccess=$($postObj.publicAccess)  defaultAction=$($postObj.defaultAction)  HTTP=$httpStatus" "Red"
    Write-Log "RESTORE FAILED - manual intervention may be required" "Red"
    Write-Log "Manual fix: az storage account update --name $StorageAccount --resource-group $ResourceGroup --public-network-access Enabled --default-action Allow" "Red"
    $exitCode = 1
}

Write-Log "Restore log saved to: $logFile"
Write-Log "Post-restore state saved to: $LogDir\post-restore-state.json"

exit $exitCode
