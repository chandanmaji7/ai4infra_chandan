variable "resource_group_name" {
  description = "Existing resource group name where resources will be deployed."
  type        = string
  default     = "rg-aiinfra-chandan"
}

variable "project_prefix" {
  description = "Short lowercase prefix for naming resources."
  type        = string
  default     = "finbridge"

  validation {
    condition     = can(regex("^[a-z0-9]{3,12}$", var.project_prefix))
    error_message = "project_prefix must be 3-12 chars and only contain lowercase letters and numbers."
  }
}

variable "vnet_address_space" {
  description = "Address space for the VNet."
  type        = list(string)
  default     = ["10.40.0.0/16"]
}

variable "subnet_prefix" {
  description = "CIDR for workload subnet."
  type        = string
  default     = "10.40.1.0/24"
}

variable "allowed_ssh_cidr" {
  description = "CIDR allowed for SSH ingress. Restrict to your public IP if possible."
  type        = string
  default     = "*"
}

variable "vm_name" {
  description = "Name of the Linux VM."
  type        = string
  default     = "vm-finbridge-ops01"
}

variable "vm_size" {
  description = "Azure VM size."
  type        = string
  default     = "Standard_B2s"
}

variable "admin_username" {
  description = "Admin username for SSH login."
  type        = string
  default     = "azureuser"
}

variable "ssh_public_key" {
  description = "SSH public key contents for VM login."
  type        = string
  sensitive   = true
}

variable "storage_account_tier" {
  description = "Storage account performance tier."
  type        = string
  default     = "Standard"
}

variable "storage_replication_type" {
  description = "Storage account replication type."
  type        = string
  default     = "LRS"
}
