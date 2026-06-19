# ==============================================================================
# SCRIPT   : VERIFY-restore-gate.ps1
# PHASE    : 2 - Arm (Fault + Restore)
# TOWER    : Storage
# PURPOSE  : GRADED GATE - Proves the restore script works BEFORE running
#            the real fault injection. Injects a minimal controlled fault,
#            runs the restore, and asserts success. This gate MUST PASS before
#            FAULT-inject-storage-io.ps1 is permitted to run.
# OUTPUT   : gate-result.json with status PASSED or FAILED + evidence
# ==============================================================================
# GATE SEQUENCE (mandatory):
#   1. RESTORE-storage-io.ps1     -- written first (done above)
#   2. VERIFY-restore-gate.ps1    -- run this to prove restore works  <-- YOU ARE HERE
#   3. FAULT-inject-storage-io.ps1 -- only run after this gate passes
# ==============================================================================

Param(
    [string]$ResourceGroup  = "rg-aiinfra-chandan",
    [string]$StorageAccount = "",
    [string]$LogDir         = "$PSScriptRoot\logs\verify-gate"
)

$ErrorActionPreference = "Stop"
$GateStart = Get-Date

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
    Add-Content -Path "$LogDir\gate-run.log" -Value $line
}

function Invoke-Az([string[]]$AzArgs) {
    $result = & az @AzArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "az $($AzArgs -join ' ') failed: $result" }
    return $result
}

function Get-BlobEndpointStatus([string]$account) {
    $uri = "https://${account}.blob.core.windows.net/?comp=properties"
    try {
        $r = Invoke-WebRequest -Uri $uri -Method Head -TimeoutSec 10 -UseBasicParsing
        return $r.StatusCode
    } catch {
        if ($_.Exception.Response.StatusCode.value__ -in @(400, 403)) {
            return $_.Exception.Response.StatusCode.value__
        }
        return 0
    }
}

# ------------------------------------------------------------------------------
# SETUP
# ------------------------------------------------------------------------------
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
"" | Out-File "$LogDir\gate-run.log" -Encoding utf8

Write-Banner "GRADED GATE: VERIFY-restore-gate -- Proving restore works before fault" "Cyan"
Write-Log "Gate started at: $GateStart"

# ------------------------------------------------------------------------------
# PRE-GATE CHECK 1: Restore script must exist
# ------------------------------------------------------------------------------
Write-Log "--- CHECK 1: Restore script existence ---" "Yellow"
$restoreScript = "$PSScriptRoot\RESTORE-storage-io.ps1"
if (-not (Test-Path $restoreScript)) {
    Write-Banner "GATE BLOCKED: RESTORE-storage-io.ps1 not found at $restoreScript" "Red"
    exit 1
}
Write-Log "PASS: RESTORE-storage-io.ps1 found at $restoreScript" "Green"

# ------------------------------------------------------------------------------
# PRE-GATE CHECK 2: az cli logged in and has access to RG
# ------------------------------------------------------------------------------
Write-Log "--- CHECK 2: Azure CLI auth and RG access ---" "Yellow"
try {
    $whoami = Invoke-Az @("account", "show", "--query", "{user:user.name, subscription:name}", "--output", "json") | ConvertFrom-Json
    Write-Log "Logged in as : $($whoami.user)" "Green"
    Write-Log "Subscription : $($whoami.subscription)" "Green"
} catch {
    Write-Banner "GATE BLOCKED: Azure CLI not logged in. Run: az login" "Red"
    exit 1
}

# ------------------------------------------------------------------------------
# PRE-GATE CHECK 3: Discover storage account
# ------------------------------------------------------------------------------
Write-Log "--- CHECK 3: Discover storage account ---" "Yellow"
if (-not $StorageAccount) {
    $saJson = Invoke-Az @("storage", "account", "list",
        "--resource-group", $ResourceGroup,
        "--output", "json")
    $saList = @(($saJson | ConvertFrom-Json) | Where-Object { $_.name -like 'stfinbridge*' } | Select-Object -ExpandProperty name)
    if ($saList.Count -eq 0) { throw "No stfinbridge* storage account found in $ResourceGroup" }
    $StorageAccount = $saList[0]
    Write-Log "Auto-discovered StorageAccount: $StorageAccount" "Green"
}

# ------------------------------------------------------------------------------
# STEP 1: CAPTURE BASELINE STATE (pre-gate)
# ------------------------------------------------------------------------------
Write-Log "--- STEP 1: Capture baseline state ---" "Yellow"

$baseline = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction, ipRules:networkRuleSet.ipRules}",
    "--output", "json")
$baselineObj = $baseline | ConvertFrom-Json
$baseline | Out-File "$LogDir\baseline-state.json" -Encoding utf8

Write-Log "Baseline publicNetworkAccess : $($baselineObj.publicAccess)"
Write-Log "Baseline defaultAction       : $($baselineObj.defaultAction)"
Write-Log "Baseline ipRules count       : $($baselineObj.ipRules.Count)"

# Probe baseline endpoint reachability
$baselineHttp = Get-BlobEndpointStatus $StorageAccount
Write-Log "Baseline blob endpoint HTTP  : $baselineHttp  (>=400 = reachable)" $(if ($baselineHttp -ge 400) {"Green"} else {"Red"})

# ------------------------------------------------------------------------------
# STEP 2: INJECT MINIMAL CONTROLLED FAULT (same mechanism as real fault, smaller scope)
# ------------------------------------------------------------------------------
Write-Log "--- STEP 2: Inject minimal controlled fault ---" "Yellow"
Write-Log "Setting publicNetworkAccess = Disabled (minimal controlled fault)..."

Invoke-Az @("storage", "account", "update",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--public-network-access", "Disabled") | Out-Null

Write-Log "Fault applied. Waiting 20s for propagation..."
Start-Sleep -Seconds 20

# Verify fault is visible
$faultedState = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction}",
    "--output", "json") | ConvertFrom-Json

$faultedHttp = Get-BlobEndpointStatus $StorageAccount
Write-Log "POST-FAULT publicNetworkAccess : $($faultedState.publicAccess)" "Yellow"
Write-Log "POST-FAULT blob endpoint HTTP  : $faultedHttp  (0 or 403 = fault active)" "Yellow"

$faultConfirmed = ($faultedState.publicAccess -eq "Disabled")
if ($faultConfirmed) {
    Write-Log "Fault confirmed active: publicNetworkAccess=Disabled" "Yellow"
} else {
    Write-Log "WARNING: Fault may not have propagated yet" "Yellow"
}

# ------------------------------------------------------------------------------
# STEP 3: INVOKE THE RESTORE SCRIPT
# ------------------------------------------------------------------------------
Write-Log "--- STEP 3: Invoke RESTORE-storage-io.ps1 ---" "Yellow"
Write-Log "Calling restore script now..."

$restoreResult = & powershell -ExecutionPolicy Bypass -File $restoreScript `
    -ResourceGroup $ResourceGroup `
    -StorageAccount $StorageAccount `
    -LogDir "$LogDir\restore-output" `
    -CalledFromVerify
$restoreExitCode = $LASTEXITCODE

Write-Log "Restore script exit code: $restoreExitCode" $(if ($restoreExitCode -eq 0) {"Green"} else {"Red"})

# ------------------------------------------------------------------------------
# STEP 4: VERIFY RESTORE OUTCOME
# ------------------------------------------------------------------------------
Write-Log "--- STEP 4: Verify restore outcome ---" "Yellow"
Start-Sleep -Seconds 15   # additional settle time after restore returns

$postRestoreState = Invoke-Az @("storage", "account", "show",
    "--name", $StorageAccount,
    "--resource-group", $ResourceGroup,
    "--query", "{publicAccess:publicNetworkAccess, defaultAction:networkRuleSet.defaultAction}",
    "--output", "json") | ConvertFrom-Json

$postRestoreHttp = Get-BlobEndpointStatus $StorageAccount

Write-Log "POST-RESTORE publicNetworkAccess : $($postRestoreState.publicAccess)"
Write-Log "POST-RESTORE defaultAction       : $($postRestoreState.defaultAction)"
Write-Log "POST-RESTORE blob endpoint HTTP  : $postRestoreHttp"

$accessRestored  = ($postRestoreState.publicAccess  -eq $baselineObj.publicAccess)
$actionRestored  = ($postRestoreState.defaultAction -eq $baselineObj.defaultAction)
$endpointHealthy = ($postRestoreHttp -ge 400)
$restoreScriptOk = ($restoreExitCode -eq 0)

# ------------------------------------------------------------------------------
# STEP 5: WRITE GATE RESULT FILE
# ------------------------------------------------------------------------------
Write-Log "--- STEP 5: Write gate-result.json ---" "Yellow"

$gateDurationSec = [math]::Round(((Get-Date) - $GateStart).TotalSeconds)
$allChecks = $accessRestored -and $actionRestored -and $endpointHealthy -and $restoreScriptOk

$gateResult = [ordered]@{
    gate              = "VERIFY-restore-gate"
    timestamp         = (Get-Date).ToString("o")
    durationSeconds   = $gateDurationSec
    status            = if ($allChecks) { "PASSED" } else { "FAILED" }
    storageAccount    = $StorageAccount
    resourceGroup     = $ResourceGroup
    checks = [ordered]@{
        restoreScriptExists       = $true
        azCliLoggedIn             = $true
        baselineHttpStatus        = $baselineHttp
        faultApplied              = $faultConfirmed
        restoreScriptExitCode     = $restoreExitCode
        accessRestoredToBaseline  = $accessRestored
        defaultActionRestored     = $actionRestored
        endpointReachableAfter    = $endpointHealthy
        postRestoreHttpStatus     = $postRestoreHttp
    }
    nextStep = if ($allChecks) {
        "GATE PASSED -- safe to run FAULT-inject-storage-io.ps1"
    } else {
        "GATE FAILED -- do NOT run fault script. Fix restore script first."
    }
}

$gateResult | ConvertTo-Json -Depth 5 | Out-File "$LogDir\gate-result.json" -Encoding utf8
Write-Log "Gate result saved to: $LogDir\gate-result.json"

# Print evidence table
Write-Host ""
Write-Host "  GATE EVIDENCE SUMMARY" -ForegroundColor Cyan
Write-Host "  -------------------------------------------------------" -ForegroundColor Cyan
Write-Host ("  Restore script found     : PASS") -ForegroundColor Green
Write-Host ("  Azure CLI auth           : PASS") -ForegroundColor Green
Write-Host ("  Baseline HTTP status     : $baselineHttp") -ForegroundColor White
Write-Host ("  Fault applied (Disabled) : $(if ($faultConfirmed) {'CONFIRMED'} else {'UNCONFIRMED'})") -ForegroundColor $(if ($faultConfirmed) {"Yellow"} else {"Red"})
Write-Host ("  Restore exit code        : $restoreExitCode  $(if ($restoreScriptOk) {'PASS'} else {'FAIL'})") -ForegroundColor $(if ($restoreScriptOk) {"Green"} else {"Red"})
Write-Host ("  Access restored          : $(if ($accessRestored) {'PASS'} else {'FAIL'})  ($($postRestoreState.publicAccess))") -ForegroundColor $(if ($accessRestored) {"Green"} else {"Red"})
Write-Host ("  Default action restored  : $(if ($actionRestored) {'PASS'} else {'FAIL'})  ($($postRestoreState.defaultAction))") -ForegroundColor $(if ($actionRestored) {"Green"} else {"Red"})
Write-Host ("  Endpoint healthy (HTTP)  : $(if ($endpointHealthy) {'PASS'} else {'FAIL'})  (HTTP $postRestoreHttp)") -ForegroundColor $(if ($endpointHealthy) {"Green"} else {"Red"})
Write-Host "  -------------------------------------------------------" -ForegroundColor Cyan

if ($allChecks) {
    Write-Banner "GRADED GATE PASSED  |  Duration: ${gateDurationSec}s  |  Restore is proven safe" "Green"
    Write-Log "GRADED GATE: PASSED" "Green"
    exit 0
} else {
    Write-Banner "GRADED GATE FAILED  |  Fix restore script before running fault injection" "Red"
    Write-Log "GRADED GATE: FAILED" "Red"
    exit 1
}
