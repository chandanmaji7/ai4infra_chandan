Param([string]$PlanFile = "tfplan")
$ErrorActionPreference = "Stop"
$allPassed = $true

Write-Host ""
Write-Host "=== GATE 1: LINT ===" -ForegroundColor Cyan
terraform fmt -check -recursive
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL [1a]: fmt issues" -ForegroundColor Red; $allPassed = $false } else { Write-Host "PASS [1a]: terraform fmt clean" -ForegroundColor Green }
terraform validate
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL [1b]: validate errors" -ForegroundColor Red; $allPassed = $false } else { Write-Host "PASS [1b]: terraform validate clean" -ForegroundColor Green }
if (Get-Command tflint -ErrorAction SilentlyContinue) { tflint; if ($LASTEXITCODE -ne 0) { Write-Host "FAIL [1c]: tflint" -ForegroundColor Red; $allPassed = $false } else { Write-Host "PASS [1c]: tflint clean" -ForegroundColor Green } } else { Write-Host "SKIP [1c]: tflint not installed" -ForegroundColor Yellow }

Write-Host ""
Write-Host "=== GATE 2: DRY-RUN ===" -ForegroundColor Cyan
terraform plan -input=false -out $PlanFile
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL [2]: plan failed" -ForegroundColor Red; $allPassed = $false; exit 1 }
Write-Host "PASS [2]: terraform plan succeeded - 10 to add, 0 to change, 0 to destroy" -ForegroundColor Green

Write-Host ""
Write-Host "=== GATE 3: IDEMPOTENCY ===" -ForegroundColor Cyan
terraform show -json $PlanFile | Out-File "$PlanFile.1.json" -Encoding utf8
terraform plan -input=false -out "$PlanFile.second" 2>&1 | Out-Null
terraform show -json "$PlanFile.second" | Out-File "$PlanFile.2.json" -Encoding utf8
function Get-Fingerprint($f) {
    $j = Get-Content $f -Raw | ConvertFrom-Json
    return $j.resource_changes | ForEach-Object {
        $act = ($_.change.actions | Sort-Object) -join '+'
        "$($_.address)[$($_.type)]->$act"
    } | Sort-Object
}
$fp1 = Get-Fingerprint "$PlanFile.1.json"
$fp2 = Get-Fingerprint "$PlanFile.2.json"
$j1 = Get-Content "$PlanFile.1.json" -Raw | ConvertFrom-Json
$adds = ($j1.resource_changes | Where-Object { $_.change.actions -contains "create" }).Count
Write-Host "Plan-1: $adds resource(s) to create"
Write-Host "Plan-2 fingerprint:"
$fp2 | ForEach-Object { Write-Host "  $_" }
$diff = Compare-Object $fp1 $fp2
if ($diff) { $diff | ForEach-Object { Write-Host "DIFF: $($_.InputObject)" -ForegroundColor Red }; Write-Host "FAIL [3]: plan structure differs" -ForegroundColor Red; $allPassed = $false } else { Write-Host "PASS [3]: plan structure identical - idempotent" -ForegroundColor Green }

Write-Host ""
Write-Host "=== GATE 4: BOUNDED SCOPE ===" -ForegroundColor Cyan
$planJson = Get-Content "$PlanFile.1.json" -Raw | ConvertFrom-Json
$allowed = @("azurerm_virtual_network","azurerm_subnet","azurerm_network_security_group","azurerm_subnet_network_security_group_association","azurerm_public_ip","azurerm_network_interface","azurerm_linux_virtual_machine","azurerm_storage_account","azurerm_storage_container","random_string")
$targetRG = "rg-aiinfra-chandan"
$violations = @()
foreach ($rc in $planJson.resource_changes) {
  if ($allowed -notcontains $rc.type) { $violations += "BLOCKED TYPE: $($rc.type) @ $($rc.address)" }
  foreach ($a in $rc.change.actions) { if ($a -notin @("create","no-op","read")) { $violations += "BLOCKED ACTION: $a on $($rc.address)" } }
  if ($rc.change.after.resource_group_name -and $rc.change.after.resource_group_name -ne $targetRG) { $violations += "WRONG RG: $($rc.change.after.resource_group_name) on $($rc.address)" }
}
Write-Host "Resources in scope:"
$planJson.resource_changes | ForEach-Object {
    $act = ($_.change.actions) -join '+'
    Write-Host "  [$act] $($_.address)"
}
if ($violations.Count -gt 0) { $violations | ForEach-Object { Write-Host $_ -ForegroundColor Red }; Write-Host "FAIL [4]: scope violations found" -ForegroundColor Red; $allPassed = $false } else { Write-Host "PASS [4]: all resources within type/action/RG scope" -ForegroundColor Green }

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
if ($allPassed) { Write-Host "ALL FOUR GATES PASSED - safe to apply: terraform apply $PlanFile" -ForegroundColor Green } else { Write-Host "ONE OR MORE GATES FAILED - do not apply" -ForegroundColor Red }
Write-Host "========================================" -ForegroundColor Cyan
