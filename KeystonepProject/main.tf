data "azurerm_resource_group" "target" {
  name = var.resource_group_name
}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

locals {
  name_prefix       = var.project_prefix
  storage_acct_name = substr("st${local.name_prefix}${random_string.suffix.result}", 0, 24)
}

resource "azurerm_virtual_network" "tower_vnet" {
  name                = "vnet-${local.name_prefix}-tower"
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name
  address_space       = var.vnet_address_space
}

resource "azurerm_subnet" "tower_subnet" {
  name                 = "snet-${local.name_prefix}-workload"
  resource_group_name  = data.azurerm_resource_group.target.name
  virtual_network_name = azurerm_virtual_network.tower_vnet.name
  address_prefixes     = [var.subnet_prefix]
}

resource "azurerm_network_security_group" "tower_nsg" {
  name                = "nsg-${local.name_prefix}-workload"
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name

  security_rule {
    name                       = "Allow-SSH-In"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.allowed_ssh_cidr
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "tower_subnet_assoc" {
  subnet_id                 = azurerm_subnet.tower_subnet.id
  network_security_group_id = azurerm_network_security_group.tower_nsg.id
}

resource "azurerm_public_ip" "tower_vm_pip" {
  name                = "pip-${local.name_prefix}-ops01"
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "tower_vm_nic" {
  name                = "nic-${local.name_prefix}-ops01"
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name

  ip_configuration {
    name                          = "ipconfig01"
    subnet_id                     = azurerm_subnet.tower_subnet.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.tower_vm_pip.id
  }
}

resource "azurerm_linux_virtual_machine" "tower_vm" {
  name                = var.vm_name
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name
  size                = var.vm_size
  admin_username      = var.admin_username

  disable_password_authentication = true
  network_interface_ids = [
    azurerm_network_interface.tower_vm_nic.id
  ]

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }
}

resource "azurerm_storage_account" "tower_storage" {
  name                     = local.storage_acct_name
  resource_group_name      = data.azurerm_resource_group.target.name
  location                 = data.azurerm_resource_group.target.location
  account_tier             = var.storage_account_tier
  account_replication_type = var.storage_replication_type
  min_tls_version          = "TLS1_2"

  allow_nested_items_to_be_public = false
}

resource "azurerm_storage_container" "tower_container" {
  name                  = "ops-artifacts"
  storage_account_id    = azurerm_storage_account.tower_storage.id
  container_access_type = "private"
}
