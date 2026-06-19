# Azure Lab Environment — Post-Deployment Readiness Checklist
**Deployment Date:** 2026-06-16  
**Environment:** vm-app (10.0.1.10), vm-db (10.0.2.10 + PostgreSQL 14), vm-win (10.0.1.20)  
**Access:** Azure Bastion Basic (10.0.3.0/27) only  
**Storage:** Standard LRS, 7-day soft delete  

---

## SECURITY CHECKS (Priority: CRITICAL)

### 1. NSG: Verify SSH/RDP Inbound Rules Locked to Bastion Subnet
**Category:** SECURITY  
**Check:** Confirm NSGs on app/db/win subnets deny all inbound except SSH (22) and RDP (3389) from Bastion subnet only

**Command (Azure CLI - run from your machine with `az login`):**
```bash
az network nsg rule list \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --nsg-name "nsg-app" \
  --query "[?access=='Allow' && direction=='Inbound'].{priority:priority, name:name, sourcePrefix:sourceAddressPrefix, protocol:protocol, destinationPort:destinationPortRange}" \
  -o table
```

**Expected:**  
```
Priority  Name       SourcePrefix      Protocol    DestinationPort
---------  ---------  ----------------  ----------  -----------------
100        AllowSSH   10.0.3.0/27       Tcp         22
110        AllowRDP   10.0.3.0/27       Tcp         3389
```
(No rules from 0.0.0.0/0, no public IPs on VMs)

**Tower Note:** Bastion subnet lock-down prevents unauthorized direct access and enforces centralized jump-host architecture. A breach here exposes infrastructure; SSH/RDP from the internet is a CMC-level finding. Verify this at day-one to catch misconfigurations before workloads go live.

---

### 2. VM Network Interfaces: Confirm No Public IPs Assigned
**Category:** SECURITY  
**Check:** Verify all three VMs have private IPs only; no public IP resources attached

**Command (Azure CLI):**
```bash
az vm list-ip-addresses \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "[*].{vmName:virtualMachine.name, privateIP:virtualMachine.network.privateIpAddresses[0].privateIpAddress, publicIP:virtualMachine.network.publicIpAddresses[0].publicIpAddress}" \
  -o table
```

**Expected:**
```
VmName      PrivateIP      PublicIP
----------  ---------------  ---------
vm-app      10.0.1.10      null
vm-db       10.0.2.10      null
vm-win      10.0.1.20      null
```

**Tower Note:** Public IPs bypass Bastion and expose VMs to internet scanning/brute-force. If any vm is showing a public IP here, it's a deployment misconfiguration—rollback and re-apply Terraform with `# resource.public_ip_address_id` unset.

---

### 3. Network Watcher: Verify NSG Flow Logs Are Enabled
**Category:** SECURITY  
**Check:** Confirm flow logs are captured for both nsg-app and nsg-db for security forensics

**Command (Azure CLI):**
```bash
az network watcher flow-log list \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "[].{nsg:targetResourceId, status:enabled, retention:retentionPolicy.days}" \
  -o table
```

**Expected:**  
Flow logs enabled for nsg-app and nsg-db. (If empty, this is not yet configured; add to backlog.)

**Tower Note:** Flow logs are essential for incident response and compliance audits. Without them, you cannot answer "who accessed what when" if a security event occurs. Day-1 baseline capture helps detect anomalies later.

---

### 4. Boot Diagnostics: Confirm Enabled on All VMs
**Category:** SECURITY  
**Check:** Verify boot diagnostics point to storage account (early detection of OS/BIOS-level issues)

**Command (Azure CLI):**
```bash
az vm get-instance-view \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --name "vm-app" \
  --query "bootDiagnostics" -o json
```

**Expected:**
```json
{
  "enabled": true,
  "storageUri": "https://stailabchandan.blob.core.windows.net/"
}
```
(Repeat for vm-db and vm-win.)

**Tower Note:** Boot diagnostics help diagnose VM boot failures and OS-level hangs; a hard-to-debug production incident often traces back to missing diagnostics data. Enabled by Terraform, but verify applied cleanly.

---

### 5. Storage Account: Verify Soft Delete and Container Delete Retention
**Category:** SECURITY / BACKUP  
**Check:** Confirm 7-day soft-delete policy on blobs and containers protects against accidental or malicious deletion

**Command (Azure CLI):**
```bash
az storage account blob-service-properties show \
  --account-name "stailab${PARTICIPANT_NAME}" \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "{deleteRetention:deleteRetentionPolicy, containerDeleteRetention:containerDeleteRetentionPolicy}"
```

**Expected:**
```
deleteRetention: {days: 7, enabled: true}
containerDeleteRetention: {days: 7, enabled: true}
```

**Tower Note:** Without retention, an rm -rf loop or accidental blob delete in PowerShell can wipe years of diagnostics/audit logs. 7 days is minimal; production should be 30+. This is your safety net during incident response.

---

### 6. Resource Group: Verify Tags and Ownership
**Category:** SECURITY / COMPLIANCE  
**Check:** Confirm resource group tags include owner and environment metadata

**Command (Azure CLI):**
```bash
az group show \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "{name:name, tags:tags}" -o json
```

**Expected:**
```json
{
  "name": "rg-ailab-...",
  "tags": {
    "owner": "sathish"
  }
}
```

**Tower Note:** Tags enable cost allocation, compliance reporting, and auditability. Missing tags block org chargeback and risk models. Enforce tagging at day-1 to avoid tag-grooming work later.

---

## CONNECTIVITY CHECKS (Priority: CRITICAL)

### 7. Bastion: Confirm RDP/SSH Session Connectivity
**Category:** CONNECTIVITY  
**Check:** From your local machine, attempt a Bastion session to each VM via the portal or `az network bastion tunnel`

**Command (Azure CLI - open terminal on your machine, not on a VM):**
```bash
# Requires az bastion extension
az network bastion tunnel \
  --name "bastion-ailab" \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --target-resource-id "/subscriptions/{SUBSCRIPTION_ID}/resourceGroups/rg-ailab-${PARTICIPANT_NAME}/providers/Microsoft.Compute/virtualMachines/vm-app" \
  --resource-port 22 \
  --port 50022
```
Then: `ssh -P 50022 labadmin@localhost` (expect SSH prompt with Ubuntu login)

**Expected:**  
SSH banner appears; you can login with admin credentials (from `terraform.tfvars`).

**Tower Note:** Bastion tunnel is the only production access path. If this fails, VMs are isolated and applications cannot be deployed or debugged. Verify day-1 to avoid rollback on day-2 when teams try to SSH.

---

### 8. VM-App: Verify Network Interface and Subnet Assignment
**Category:** CONNECTIVITY  
**Check:** Confirm vm-app NIC is on snet-app (10.0.1.0/24) with correct private IP

**Command (Azure CLI):**
```bash
az vm show \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --name "vm-app" \
  --query "networkProfile.networkInterfaces[0].id" -o tsv | xargs -I {} az network nic show --ids {} --query "{subnet:ipConfigurations[0].subnet.id, privateIP:ipConfigurations[0].privateIpAddress}"
```

**Expected:**
```
subnet: /subscriptions/.../resourceGroups/rg-ailab-.../providers/Microsoft.Network/virtualNetworks/vnet-ailab/subnets/snet-app
privateIP: 10.0.1.10
```

**Tower Note:** Wrong subnet assignment breaks inter-VM routing and bypasses NSG rules. Verify all three VMs have correct subnet+IP before deploying application code.

---

### 9. VM-DB: Verify Network Interface and Subnet Assignment
**Category:** CONNECTIVITY  
**Check:** Confirm vm-db NIC is on snet-db (10.0.2.0/24) with correct private IP

**Command (Azure CLI):**
```bash
az vm show \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --name "vm-db" \
  --query "networkProfile.networkInterfaces[0].id" -o tsv | xargs -I {} az network nic show --ids {} --query "{subnet:ipConfigurations[0].subnet.id, privateIP:ipConfigurations[0].privateIpAddress}"
```

**Expected:**
```
subnet: /subscriptions/.../resourceGroups/rg-ailab-.../providers/Microsoft.Network/virtualNetworks/vnet-ailab/subnets/snet-db
privateIP: 10.0.2.10
```

**Tower Note:** Database isolation requires strict subnet separation. If vm-db lands on snet-app, it bypasses database-layer NSG rules and risks app servers accessing PostgreSQL directly (vs. through a middleware layer).

---

### 10. NSG: Verify DB Inbound Rule (PostgreSQL 5432 from App Subnet Only)
**Category:** CONNECTIVITY / SECURITY  
**Check:** Confirm PostgreSQL port 5432 is open only to snet-app (10.0.1.0/24), not Internet

**Command (Azure CLI):**
```bash
az network nsg rule list \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --nsg-name "nsg-db" \
  --query "[?destinationPortRange=='5432'].{priority:priority, name:name, sourcePrefix:sourceAddressPrefix, protocol:protocol, access:access}" \
  -o table
```

**Expected:**
```
Priority  Name                SourcePrefix     Protocol    Access
---------  -----------------  ---------------  ----------  --------
100       AllowPostgres      10.0.1.0/24      Tcp         Allow
```
(No rule from 0.0.0.0/0 or Internet)

**Tower Note:** PostgreSQL listening on 0.0.0.0:5432 is a major breach vector. If 5432 is open to Internet, it's an immediate critical finding. This check prevents SQL injection at the network perimeter.

---

### 11. Subnet Routing: Verify All Subnets Use Default Route via vnet-ailab
**Category:** CONNECTIVITY  
**Check:** Confirm route tables are minimal (no custom routes causing asymmetric routing)

**Command (Azure CLI):**
```bash
az network route-table list \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "[*].{name:name, routes:routes[*].addressPrefix}" -o json
```

**Expected:**  
Empty or only system routes. (If custom routes exist without planning, flag for review.)

**Tower Note:** Asymmetric routing (traffic out via one path, back via another) can cause packet loss and performance issues. Simple topologies should not need custom routes.

---

## MONITORING & DIAGNOSTICS CHECKS

### 12. Azure Monitor: Verify VM Diagnostics Extension Installed
**Category:** MONITORING  
**Check:** Confirm both Linux VMs have Azure Monitor agent or legacy diagnostics extension

**Command (Azure CLI - for vm-app):**
```bash
az vm extension list \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --vm-name "vm-app" \
  --query "[?type=='Microsoft.Compute/virtualMachines/extensions' && name like 'AMA*' || name like '*Diag*'].{name:name, provisioningState:provisioningState}" \
  -o table
```

**Expected:**  
If empty, diagnostics extension is not yet installed (not a blocker for day-1 validation, but should be added soon). If present, provisioningState should be "Succeeded".

**Tower Note:** Diagnostics extensions feed CPU, memory, disk metrics to Azure Monitor. Without them, you cannot set up alerting or detect runaway processes. Install within 24 hours of deployment.

---

### 13. OS-Level: Verify Ubuntu 22.04 Kernel and Security Updates Current
**Category:** MONITORING / SECURITY  
**Check:** SSH into vm-app and check kernel version and pending updates

**Command (bash on vm-app, via Bastion tunnel):**
```bash
uname -a && apt update && apt list --upgradable
```

**Expected:**
```
Linux vm-app 5.15.x... #x-Ubuntu ... (kernel >= 5.15)
```
No CVE-critical updates pending, or plan update cycle.

**Tower Note:** Ubuntu LTS patches go into -updates pocket; missing patches are compliance violations. Day-1 baseline helps track when/why security updates lag production.

---

### 14. PostgreSQL 14: Verify Service Running and Listening
**Category:** CONNECTIVITY / MONITORING  
**Check:** SSH into vm-db and confirm PostgreSQL is running and listening on 5432/tcp

**Command (bash on vm-db, via Bastion tunnel):**
```bash
sudo systemctl status postgresql && sudo netstat -tlnp | grep 5432
```

**Expected:**
```
● postgresql.service - PostgreSQL 14 Database Server
     Loaded: loaded (...); enabled; vendor preset: enabled
     Active: active (running) since [timestamp]
tcp  0  0 127.0.0.1:5432    0.0.0.0:*    LISTEN    1234/postgres
```

**Tower Note:** PostgreSQL must be listening on localhost only by default (security hardening). If it's listening on 0.0.0.0:5432, update `postgresql.conf` immediately. Verify the systemd unit is enabled (auto-start on reboot).

---

### 15. Windows VM: Verify RDP Port Open and Responding
**Category:** CONNECTIVITY  
**Check:** Bastion RDP to vm-win and verify Windows is fully booted and responsive

**Command (PowerShell, via Bastion RDP tunnel):**
```powershell
Get-NetIPAddress -AddressFamily IPv4 | Where-Object {$_.InterfaceAlias -notmatch "Loopback"}
Get-Service | Where-Object {$_.Status -eq "Running"} | Measure-Object
```

**Expected:**
```
IPAddress: 10.0.1.20
Count: 50+ running services (normal Windows baseline)
```

**Tower Note:** Windows Server can take 5–10 min to fully boot. If RDP hangs or only 10 services are running, the VM is still initializing. Wait and retry, or check boot diagnostics for errors.

---

## PERFORMANCE BASELINE

### 16. CPU/Memory: Baseline Current Usage on All VMs
**Category:** PERFORMANCE  
**Check:** Capture idle CPU, memory, and disk I/O to establish performance baseline for alerting

**Command (bash on vm-app):**
```bash
free -h && df -h && top -bn1 | head -20
```

**Expected:**
```
              total        used        free
Mem:          7.5Gi       1.2Gi       6.2Gi
/dev/sda1     30G         3.5G        26G
CPU idle:   > 80% (on Standard_B2ms, expect idle baseline)
```

**Command (PowerShell on vm-win):**
```powershell
Get-WmiObject -Class Win32_ComputerSystem | Select-Object TotalPhysicalMemory; 
Get-Volume | Select-Object DriveLetter, Size, SizeRemaining;
Get-WmiObject -Class Win32_PerfFormattedData_PerfOS_Processor | Select-Object Name, PercentProcessorTime
```

**Expected:**
```
TotalPhysicalMemory: 8589934592 (8 GB for Standard_B2s)
PercentProcessorTime: < 15% at idle
```

**Tower Note:** Standard_B2ms (2 vCPU, 8 GB RAM) is baseline tier; high idle CPU suggests a runaway process or misconfiguration. Capture this baseline now; in 2 weeks, if CPU doubles, you'll know something changed.

---

## BACKUP & DISASTER RECOVERY

### 17. Storage: Verify Lifecycle Management Policy Applied (7-Year Retention)
**Category:** BACKUP / COMPLIANCE  
**Check:** Confirm blob lifecycle policy is active to archive cold data and enforce 7-year regulatory hold

**Command (Azure CLI):**
```bash
az storage account management-policy show \
  --account-name "stailab${PARTICIPANT_NAME}" \
  --resource-group "rg-ailab-${PARTICIPANT_NAME}" \
  --query "policy.rules[0]" -o json
```

**Expected:**
```json
{
  "name": "blob-lifecycle-policy",
  "enabled": true,
  "filters": { "blobTypes": [ "blockBlob" ], "prefixMatch": [ "container-hot/", ... ] },
  "actions": {
    "baseBlob": {
      "tierToCoolAfterDaysSinceLastAccessTime": 30,
      "tierToArchiveAfterDaysSinceLastAccessTime": 90,
      "deleteAfterDaysSinceModification": 2555
    }
  }
}
```

**Tower Note:** Without lifecycle rules, hot blobs stay expensive indefinitely. The 7-year delete (2555 days) aligns with most regulatory holds (SOX, HIPAA, GDPR). Verify this before going live; auditors will check it.

---

## SUMMARY SIGN-OFF

| Check # | Category | Status | Notes |
|---------|----------|--------|-------|
| 1–6 | SECURITY | [ ] PASS [ ] FAIL | NSG, Public IPs, Soft-Delete, Tags |
| 7–11 | CONNECTIVITY | [ ] PASS [ ] FAIL | Bastion, Subnets, PostgreSQL |
| 12–15 | MONITORING | [ ] PASS [ ] FAIL | Diagnostics, OS Patches, Services |
| 16 | PERFORMANCE | [ ] PASS [ ] FAIL | Baseline CPU/RAM/Disk |
| 17 | BACKUP/DR | [ ] PASS [ ] FAIL | Lifecycle Policy |

**Overall Readiness:** [ ] READY FOR DEPLOYMENT | [ ] BLOCKERS FOUND — DO NOT PROCEED

---

**Completed By:** ___________________  
**Date:** ___________________  
**Sign-Off:** ___________________

