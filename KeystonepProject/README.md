# FinBridge Storage Tower - Phase 1 Terraform

This stack deploys into the existing resource group `rg-aiinfra-chandan` and creates:
- VNet + subnet
- NSG + subnet association
- Public IP + NIC + Linux VM (SSH)
- Storage account + private blob container

## 1) Prerequisites
- Terraform >= 1.6
- Azure CLI logged in (`az login`)
- Optional: TFLint for extra lint gate

## 2) Configure variables
```powershell
Copy-Item .\terraform.tfvars.example .\terraform.tfvars
# Edit terraform.tfvars and set ssh_public_key + allowed_ssh_cidr
```

## 3) Initialize
```powershell
terraform init -input=false
```

## 4) Run four gates before apply
```powershell
.\run-gates.ps1
```

Equivalent manual commands:
```powershell
# Gate 1: Lint
terraform fmt -check -recursive
terraform validate
# optional
# tflint

# Gate 2: Dry-Run
terraform plan -out tfplan

# Gate 3: Idempotency signal (deterministic re-plan)
terraform show -json tfplan | Out-File tfplan.1.json
terraform plan -out tfplan.second | Out-Null
terraform show -json tfplan.second | Out-File tfplan.2.json
Get-FileHash tfplan.1.json -Algorithm SHA256
Get-FileHash tfplan.2.json -Algorithm SHA256

# Gate 4: Bounded Scope
# run-gates.ps1 performs strict type/action/RG checks
```

## 5) Apply only if gates pass
```powershell
terraform apply tfplan
```

## 6) Useful outputs
```powershell
terraform output
```
