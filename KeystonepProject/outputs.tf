output "resource_group" {
  description = "Target existing resource group."
  value       = data.azurerm_resource_group.target.name
}

output "vm_public_ip" {
  description = "Public IP of the ops VM."
  value       = azurerm_public_ip.tower_vm_pip.ip_address
}

output "ssh_command" {
  description = "SSH command for quick login."
  value       = "ssh ${var.admin_username}@${azurerm_public_ip.tower_vm_pip.ip_address}"
}

output "storage_account_name" {
  description = "Storage account deployed for Storage tower."
  value       = azurerm_storage_account.tower_storage.name
}

output "storage_container_name" {
  description = "Private blob container for operational artifacts."
  value       = azurerm_storage_container.tower_container.name
}
