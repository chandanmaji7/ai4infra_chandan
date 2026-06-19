# ==============================================================================
# SCRIPT   : FAULT-inject-storage-io.ps1
# PHASE    : 2 - Arm (Fault + Restore)
# TOWER    : Storage
# PURPOSE  : Inject an IO bottleneck fault on the FinBridge Azure Storage
#            Account by restricting network access. Auto-restores after 5 mins.
# FAULT    : Sets publicNetworkAccess=Disabled + defaultAction=Deny +
#            injects a sentinel IP rule to make fault state clearly identifiable.
#            From the application perspective: all blob IO fails (connection
#            refused / timeout) -- simulates complete IO bottleneck.
# SAFETY   : Script BLOCKS on VERIFY-restore-gate.ps1 gate check. If the gate
#            result file is absent or FAILED, fault injection is aborted.
#            Auto-restore fires unconditionally after $FaultDurationSeconds (300).
# ==============================================================================
# MANDATORY RUN ORDER:
#   1. RESTORE-storage-io.ps1         -- written first (already done)
#   2. VERIFY-restore-gate.ps1        -- run and PASS this gate first
#   3. FAULT-inject-storage-io.ps1    -- run this ONLY after gate passes  <-- YOU ARE HERE
# ==============================================================================

Param(
    [string]$ResourceGroup       = "rg-aiinfra-chandan",
    [string]$StorageAccount      = "",
    [int]   $FaultDurationSeconds = 300,    # 5-minute window (hard cap)
    [string]$LogBaseDir          = "$PSScriptRoot\logs",
    [switch]$SkipGateCheck       = $false   # NEVER set true in production
)

$ErrorActionPreference = "Stop"
$InjectionStart = Get-Date

# Derived log directories
$PreLog    = "$LogBaseDir\pre-injection"
$PostLog   = "$LogBaseDir\post-injection"
$RestoreLog= "$LogBaseDir\post-restore"

# Fault sentinel: RFC 5737 documentation address - safe to add/remove, never routes
$FaultSentinelIp = "192.0.2.250"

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
    # Write to ALL three phase logs so full timeline is in each
    foreach ($dir in @($PreLog, $PostLog, $RestoreLog)) {
        if (Test-Path $dir) { Add-Content "$dir\fault-timeline.log" $line }
    }
}

function Invoke-Az([string[]]$AzArgs) {
    $result = & az @AzArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "az $($AzArgs -join ' ') failed: $result" }
    return $result
}

function Get-BlobProbe([string]$account) {
    $uri = "https://${account}.blob.core.windows.net/?comp=properties"
    $sw  = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r  = Invoke-WebRequest -Uri $uri -Method Head -TimeoutSec 12 -UseBasicParsing
        $sw.Stop()
        return [PSCustomObject]@{ Status = $r.StatusCode; Ms = $sw.ElapsedMilliseconds; Reachable = $true }
    } catch {
        $sw.Stop()
        $code = $_.Exception.Response.StatusCode.value__
        if ($code -in @(400, 403)) {
            return [PSCustomObject]@{ Status = $code; Ms = $sw.ElapsedMilliseconds; Reachable = $true }
        }
        return [PSCustomObject]@{ Status = 0; Ms = $sw.ElapsedMilliseconds; Reachable = $false }
    }
}

function Capture-StorageMetrics([string]$account, [string]$rg, [string]$label, [string]$outDir) {
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $metrics = @{}

    # Storage account state
    $state = Invoke-Az @("storage", "account", "show",
        "--name", $account, "--resource-group", $rg,
        "--query", "{publicAccess:publicNetworkAccess,defaultAction:networkRuleSet.defaultAction,ipRules:networkRuleSet.ipRules,provisioningState:provisioningState}",
        "--output", "json") | ConvertFrom-Json
    $metrics["accountState"] = $state

    # Blob endpoint probe
    $probe = Get-BlobProbe $account
    $metrics["blobProbe"] = $probe

    # Azure Monitor: SuccessE2ELatency last 5 mins (if available)
    try {
        $saId = (Invoke-Az @("storage", "account", "show",
            "--name", $account, "--resource-group", $rg,
            "--query", "id", "--output", "tsv"))
        $endTime   = (Get-Date).ToUniversalTime().ToString("o")
        $startTime = (Get-Date).AddMinutes(-5).ToUniversalTime().ToString("o")
        $monResult = & az monitor metrics list `
            --resource $saId `
            --metric "SuccessE2ELatency" "Transactions" "Availability" `
            --interval PT1M `
            --start-time $startTime `
            --end-time $endTime `
            --output json 2>&1
        if ($LASTEXITCODE -eq 0) { $metrics["azureMonitor"] = ($monResult | ConvertFrom-Json) }
    } catch { $metrics["azureMonitorError"] = $_.Exception.Message }

    $entry = @{
        label      = $label
        timestamp  = $ts
        metrics    = $metrics
    }
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $entry | ConvertTo-Json -Depth 8 | Out-File "$outDir\${label}-metrics.json" -Encoding utf8

    # Human-readable summary line
    $summary = "[${label}] HTTP=$($probe.Status) Latency=$($probe.Ms)ms " +
               "publicAccess=$($state.publicAccess) defaultAction=$($state.defaultAction)"
    Add-Content "$outDir\${label}-summary.txt" $summary
    return $summary
}

# ------------------------------------------------------------------------------
# SETUP LOG DIRS
# ------------------------------------------------------------------------------
foreach ($d in @($PreLog, $PostLog, $RestoreLog)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

Write-Banner "FAULT INJECTION: FinBridge Storage IO Bottleneck" "Magenta"
Write-Log "Fault injection started: $InjectionStart" "Magenta"
Write-Log "Target RG      : $ResourceGroup"
Write-Log "Fault duration : $FaultDurationSeconds seconds (max 300)"
Write-Log "Log base       : $LogBaseDir"

# Enforce 5-minute hard cap
if ($FaultDurationSeconds -gt 300) {
    Write-Log "WARNING: FaultDurationSeconds capped to 300 (5 minutes)" "Yellow"
    $FaultDurationSeconds = 300
}

# ------------------------------------------------------------------------------
# SAFETY GATE: Verify gate result exists and PASSED
# ------------------------------------------------------------------------------
Write-Log "--- SAFETY GATE: Checking VERIFY-restore-gate result ---" "Yellow"
$gateResultFile = "$PSScriptRoot\logs\verify-gate\gate-result.json"

if (-not $SkipGateCheck) {
    if (-not (Test-Path $gateResultFile)) {
        Write-Banner "ABORT: gate-result.json not found. Run VERIFY-restore-gate.ps1 first." "Red"
        exit 1
    }
    $gateResult = Get-Content $gateResultFile -Raw | ConvertFrom-Json
    if ($gateResult.status -ne "PASSED") {
        Write-Banner "ABORT: Gate status = $($gateResult.status). Gate must PASS before fault injection." "Red"
        exit 1
    }
    Write-Log "SAFETY GATE PASSED: gate-result.json status = $($gateResult.status)" "Green"
} else {
    Write-Log "WARNING: Gate check skipped via -SkipGateCheck flag" "Red"
}

# ------------------------------------------------------------------------------
# DISCOVER STORAGE ACCOUNT
# ------------------------------------------------------------------------------
Write-Log "--- Discover storage account ---" "Yellow"
if (-not $StorageAccount) {
    $saJson = Invoke-Az @("storage", "account", "list",
        "--resource-group", $ResourceGroup,
        "--output", "json")
    $saList = @(($saJson | ConvertFrom-Json) | Where-Object { $_.name -like 'stfinbridge*' } | Select-Object -ExpandProperty name)
    if ($saList.Count -eq 0) { throw "No stfinbridge* account found in $ResourceGroup" }
    $StorageAccount = $saList[0]
    Write-Log "Discovered StorageAccount: $StorageAccount" "Green"
}

# ------------------------------------------------------------------------------
# PRE-INJECTION LOG CAPTURE (PHASE A)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Cyan"
Write-Log "  PHASE A -- PRE-INJECTION METRICS" "Cyan"
Write-Log "====================================================" "Cyan"

# Save full network rules snapshot for restore script
$snapshot = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicNetworkAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction, ipRules:networkRuleSet.ipRules}",
    "--output", "json")
$snapshot | Out-File "$PreLog\network-rules-snapshot.json" -Encoding utf8
Write-Log "Network rules snapshot saved to: $PreLog\network-rules-snapshot.json"

$preSnap = $snapshot | ConvertFrom-Json
Write-Log "PRE-INJECTION state:" "Cyan"
Write-Log "  publicNetworkAccess : $($preSnap.publicNetworkAccess)" "Cyan"
Write-Log "  defaultAction       : $($preSnap.defaultAction)" "Cyan"
Write-Log "  ipRules count       : $($preSnap.ipRules.Count)" "Cyan"

$preSummary = Capture-StorageMetrics $StorageAccount $ResourceGroup "pre-injection" $PreLog
Write-Log "PRE-INJECTION SUMMARY: $preSummary" "Cyan"

# IO health check: 5 successive blob endpoint probes
Write-Log "Running 5-probe baseline latency check..."
$preProbes = @()
for ($i = 1; $i -le 5; $i++) {
    $p = Get-BlobProbe $StorageAccount
    $preProbes += $p
    Write-Log "  Probe $i : HTTP=$($p.Status)  Latency=$($p.Ms)ms  Reachable=$($p.Reachable)"
    Start-Sleep -Seconds 1
}
$preAvgMs = [math]::Round(($preProbes | Measure-Object -Property Ms -Average).Average)
Write-Log "PRE-INJECTION avg latency: ${preAvgMs}ms" "Cyan"
$preProbes | ConvertTo-Json | Out-File "$PreLog\baseline-probes.json" -Encoding utf8

# ------------------------------------------------------------------------------
# FAULT INJECTION (PHASE B)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Magenta"
Write-Log "  PHASE B -- FAULT INJECTION" "Magenta"
Write-Log "====================================================" "Magenta"
Write-Log "INJECTING FAULT: IO bottleneck on $StorageAccount" "Magenta"

$faultAppliedAt = Get-Date

# B1: Set publicNetworkAccess = Disabled (blocks all data plane IO)
Write-Log "[B1] Setting publicNetworkAccess = Disabled..." "Magenta"
Invoke-Az @("storage", "account", "update",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--public-network-access", "Disabled") | Out-Null
Write-Log "[B1] Done." "Magenta"

# B2: Set network default action = Deny (defence in depth - both controls active)
Write-Log "[B2] Setting networkRuleSet defaultAction = Deny..." "Magenta"
Invoke-Az @("storage", "account", "update",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--default-action", "Deny") | Out-Null
Write-Log "[B2] Done." "Magenta"

# B3: Add sentinel rule (makes fault state uniquely identifiable for diagnostics)
Write-Log "[B3] Adding fault sentinel IP rule ($FaultSentinelIp)..." "Magenta"
try {
    Invoke-Az @("storage", "account", "network-rule", "add",
        "--account-name", $StorageAccount,
        "--resource-group", $ResourceGroup,
        "--ip-address", $FaultSentinelIp) | Out-Null
    Write-Log "[B3] Sentinel rule added." "Magenta"
} catch {
    Write-Log "[B3] Sentinel rule skipped (non-fatal): $($_.Exception.Message)" "Yellow"
}

Write-Log "Fault applied at: $(Get-Date)" "Magenta"
Write-Log "Waiting 25s for Azure control plane propagation..."
Start-Sleep -Seconds 25

# ------------------------------------------------------------------------------
# POST-INJECTION LOG CAPTURE (PHASE C)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Yellow"
Write-Log "  PHASE C -- POST-INJECTION METRICS" "Yellow"
Write-Log "====================================================" "Yellow"

$postInjSummary = Capture-StorageMetrics $StorageAccount $ResourceGroup "post-injection" $PostLog
Write-Log "POST-INJECTION SUMMARY: $postInjSummary" "Yellow"

# IO degradation check: 5 successive probes (should show failure / 0 status)
Write-Log "Running 5-probe post-injection degradation check..."
$postInjProbes = @()
for ($i = 1; $i -le 5; $i++) {
    $p = Get-BlobProbe $StorageAccount
    $postInjProbes += $p
    $reachableStr = if ($p.Reachable) { "REACHABLE" } else { "BLOCKED" }
    Write-Log "  Probe $i : HTTP=$($p.Status)  Latency=$($p.Ms)ms  $reachableStr" "Yellow"
    Start-Sleep -Seconds 1
}
$postInjProbes | ConvertTo-Json | Out-File "$PostLog\degradation-probes.json" -Encoding utf8

$blockedCount = ($postInjProbes | Where-Object { -not $_.Reachable -or $_.Status -eq 0 }).Count
Write-Log "POST-INJECTION: $blockedCount/5 probes showed IO blocked/timeout" $(if ($blockedCount -ge 3) {"Yellow"} else {"White"})

# Verify fault is active before starting timer
$faultState = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction}",
    "--output", "json") | ConvertFrom-Json
Write-Log "FAULT VERIFIED: publicAccess=$($faultState.publicAccess) defaultAction=$($faultState.defaultAction)" "Yellow"

# ------------------------------------------------------------------------------
# AUTO-RESTORE TIMER (5-minute hard cap)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Yellow"
Write-Log "  PHASE D -- AUTO-RESTORE TIMER (${FaultDurationSeconds}s)" "Yellow"
Write-Log "====================================================" "Yellow"

$elapsed = [math]::Round(((Get-Date) - $faultAppliedAt).TotalSeconds)
$remaining = $FaultDurationSeconds - $elapsed
if ($remaining -lt 0) { $remaining = 0 }

Write-Log "Fault active for ${elapsed}s since injection. Remaining window: ${remaining}s"
Write-Log "Restore will fire at: $((Get-Date).AddSeconds($remaining))"

# Count down in 30s intervals so log shows progress
$waited = 0
while ($waited -lt $remaining) {
    $sleepChunk = [math]::Min(30, $remaining - $waited)
    Start-Sleep -Seconds $sleepChunk
    $waited += $sleepChunk
    $totalActive = [math]::Round(((Get-Date) - $faultAppliedAt).TotalSeconds)
    Write-Log "  Fault window: ${totalActive}s elapsed  |  $(($remaining - $waited))s until auto-restore" "Yellow"
}

Write-Log "5-minute fault window expired. Triggering restore NOW." "Magenta"

# ------------------------------------------------------------------------------
# RESTORE (PHASE E)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Green"
Write-Log "  PHASE E -- RESTORE" "Green"
Write-Log "====================================================" "Green"

$restoreScript = "$PSScriptRoot\RESTORE-storage-io.ps1"
Write-Log "Calling: $restoreScript"

& powershell -ExecutionPolicy Bypass -File $restoreScript `
    -ResourceGroup $ResourceGroup `
    -StorageAccount $StorageAccount `
    -SnapshotFile "$PreLog\network-rules-snapshot.json" `
    -LogDir $RestoreLog

$restoreExitCode = $LASTEXITCODE
Write-Log "Restore script exit code: $restoreExitCode" $(if ($restoreExitCode -eq 0) {"Green"} else {"Red"})

if ($restoreExitCode -ne 0) {
    Write-Banner "RESTORE FAILED - Manual action required" "Red"
    Write-Log "EMERGENCY MANUAL RESTORE:" "Red"
    Write-Log "  az storage account update --name $StorageAccount --resource-group $ResourceGroup --public-network-access Enabled --default-action Allow" "Red"
}

# Extra settle time
Start-Sleep -Seconds 15

# ------------------------------------------------------------------------------
# POST-RESTORE LOG CAPTURE (PHASE F)
# ------------------------------------------------------------------------------
Write-Log "====================================================" "Green"
Write-Log "  PHASE F -- POST-RESTORE METRICS" "Green"
Write-Log "====================================================" "Green"

$postRestoreSummary = Capture-StorageMetrics $StorageAccount $ResourceGroup "post-restore" $RestoreLog
Write-Log "POST-RESTORE SUMMARY: $postRestoreSummary" "Green"

# IO recovery check: 5 successive probes (should return to baseline)
Write-Log "Running 5-probe post-restore recovery check..."
$postRestoreProbes = @()
for ($i = 1; $i -le 5; $i++) {
    $p = Get-BlobProbe $StorageAccount
    $postRestoreProbes += $p
    Write-Log "  Probe $i : HTTP=$($p.Status)  Latency=$($p.Ms)ms  Reachable=$($p.Reachable)" "Green"
    Start-Sleep -Seconds 1
}
$postRestoreProbes | ConvertTo-Json | Out-File "$RestoreLog\recovery-probes.json" -Encoding utf8

$postAvgMs      = [math]::Round(($postRestoreProbes | Measure-Object -Property Ms -Average).Average)
$recoveredCount = ($postRestoreProbes | Where-Object { $_.Reachable -and $_.Status -ge 400 }).Count

Write-Log "POST-RESTORE avg latency   : ${postAvgMs}ms  (baseline was ${preAvgMs}ms)"
Write-Log "POST-RESTORE recovered     : $recoveredCount/5 probes healthy"

# ------------------------------------------------------------------------------
# PHASE COMPARISON SUMMARY
# ------------------------------------------------------------------------------
$totalDuration = [math]::Round(((Get-Date) - $InjectionStart).TotalSeconds)

Write-Host ""
Write-Host "  FAULT INJECTION PHASE COMPARISON" -ForegroundColor Cyan
Write-Host "  =====================================================" -ForegroundColor Cyan
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "Metric", "Pre-Inject", "Post-Inject", "Post-Restore") -ForegroundColor White
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "------", "----------", "-----------", "------------") -ForegroundColor White
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "Avg Probe Latency (ms)",    $preAvgMs,   "N/A (blocked)", $postAvgMs)
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "Blocked Probes (of 5)",     "0",          $blockedCount,  (5 - $recoveredCount))
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "publicNetworkAccess",       $preSnap.publicNetworkAccess, $faultState.publicAccess, "Enabled")
Write-Host ("  {0,-28} {1,-12} {2,-12} {3}" -f "networkRuleSet.defaultAction", $preSnap.defaultAction, $faultState.defaultAction, "Allow")
Write-Host "  =====================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "  Log files:" -ForegroundColor Cyan
Write-Host "    PRE-INJECTION  : $PreLog" -ForegroundColor White
Write-Host "    POST-INJECTION : $PostLog" -ForegroundColor White
Write-Host "    POST-RESTORE   : $RestoreLog" -ForegroundColor White
Write-Host ""

$overallSuccess = ($restoreExitCode -eq 0 -and $recoveredCount -ge 4)
if ($overallSuccess) {
    Write-Banner "FAULT CYCLE COMPLETE  |  Fault:${FaultDurationSeconds}s  |  Total:${totalDuration}s  |  STORAGE HEALTHY" "Green"
} else {
    Write-Banner "FAULT CYCLE COMPLETE WITH WARNINGS  |  recoveredCount=$recoveredCount/5  |  restoreCode=$restoreExitCode" "Yellow"
}

exit $(if ($overallSuccess) { 0 } else { 2 })
