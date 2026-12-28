
# ==================================================
# Stage 1: Infrastructure, networking and database
# ==================================================

# --------------------------------------------------
# Variables
# --------------------------------------------------

variable "github_actions_client_id" {
  description = "Client ID of the github-actions-saveapi application"
  type        = string
}

variable "external_api_key" {
  description = "External API key stored in Key Vault"
  type        = string
  sensitive   = true
}

variable "terraform_client_ip" {
  description = "Public IP address allowed to connect to Azure SQL"
  type        = string
}

variable "public_network_access_enabled" {
  description = "Whether public network access to Azure SQL is enabled"
  type        = bool
  default     = true
}

# --------------------------------------------------
# Current Azure identities
# --------------------------------------------------

data "azurerm_client_config" "current" {}

data "azuread_client_config" "current" {}

data "azuread_service_principal" "github_actions" {
  client_id = var.github_actions_client_id
}

data "azurerm_cognitive_account" "foundry" {
  name                = "translate-app-simon-resource"
  resource_group_name = "az-translate"
}

# --------------------------------------------------
# SQL administrators group
# --------------------------------------------------

resource "azuread_group" "sql_admins" {
  display_name     = "SQL-Production-Administrators"
  security_enabled = true
  mail_enabled     = false
}

resource "azuread_group_member" "current_user" {
  group_object_id  = azuread_group.sql_admins.object_id
  member_object_id = data.azuread_client_config.current.object_id
}

# --------------------------------------------------
# Virtual Network
# --------------------------------------------------

resource "azurerm_virtual_network" "main" {
  name                = "testing-virtual"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location

  address_space = ["10.20.0.0/16"]
}

# --------------------------------------------------
# Subnets
# --------------------------------------------------

resource "azurerm_subnet" "vm" {
  name                 = "vnet-vm"
  resource_group_name  = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.2.0/24"]
}

resource "azurerm_subnet" "private_endpoints" {
  name                 = "snet-private-endpoints"
  resource_group_name  = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.1.0/24"]

  private_endpoint_network_policies = "Disabled"
}

resource "azurerm_subnet" "appservice" {
  name                 = "snet-appservice"
  resource_group_name  = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.4.0/26"]

  delegation {
    name = "appservice-delegation"

    service_delegation {
      name = "Microsoft.Web/serverFarms"

      actions = [
        "Microsoft.Network/virtualNetworks/subnets/action"
      ]
    }
  }
}

# --------------------------------------------------
# Private DNS
# --------------------------------------------------

resource "azurerm_private_dns_zone" "sql" {
  name                = "privatelink.database.windows.net"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
}

resource "azurerm_private_dns_zone_virtual_network_link" "sql" {
  name                  = "sql-private-dns-link"
  resource_group_name   = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.sql.name
  virtual_network_id    = azurerm_virtual_network.main.id

  registration_enabled = false
}

# --------------------------------------------------
# App Service Plan
# --------------------------------------------------

resource "azurerm_service_plan" "api_plan" {
  name                = "asp-terraform-learning"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location

  os_type  = "Linux"
  sku_name = "B1"
}

# --------------------------------------------------
# Key Vault
# --------------------------------------------------

resource "azurerm_key_vault" "learning" {
  name                = "kv-tf-20261113"
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name

  tenant_id = data.azurerm_client_config.current.tenant_id

  sku_name = "standard"

  rbac_authorization_enabled = true

  soft_delete_retention_days = 7
  purge_protection_enabled   = true
}

resource "azurerm_role_assignment" "terraform_secrets_officer" {
  scope                = azurerm_key_vault.learning.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# --------------------------------------------------
# Azure SQL Server
# --------------------------------------------------

resource "azurerm_mssql_server" "learning" {
  name                = "sql-tf-learning-20261116"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location

  version             = "12.0"
  minimum_tls_version = "1.2"

  # Public access remains enabled for GitHub Actions in stage2.
  public_network_access_enabled = var.public_network_access_enabled

  identity {
    type = "SystemAssigned"
  }

  azuread_administrator {
    login_username              = azuread_group.sql_admins.display_name
    object_id                   = azuread_group.sql_admins.object_id
    azuread_authentication_only = true
  }
}

resource "azuread_directory_role" "directory_readers" {
  display_name = "Directory Readers"
}

resource "azuread_directory_role_assignment" "sql_server_directory_readers" {
  role_id             = azuread_directory_role.directory_readers.template_id
  principal_object_id = azurerm_mssql_server.learning.identity[0].principal_id
}

# --------------------------------------------------
# Azure SQL Database
# --------------------------------------------------

resource "azurerm_mssql_database" "learning" {
  name      = "db-terraform-learning"
  server_id = azurerm_mssql_server.learning.id

  sku_name    = "Basic"
  max_size_gb = 2
}

# --------------------------------------------------
# SQL Firewall
# --------------------------------------------------

moved {
  from = azurerm_mssql_firewall_rule.terraform_client
  to   = azurerm_mssql_firewall_rule.terraform_client[0]
}

moved {
  from = azurerm_mssql_firewall_rule.azure_services
  to   = azurerm_mssql_firewall_rule.azure_services[0]
}

resource "azurerm_mssql_firewall_rule" "terraform_client" {
  count = var.public_network_access_enabled ? 1 : 0

  name      = "Allow-Terraform-Client"
  server_id = azurerm_mssql_server.learning.id

  start_ip_address = var.terraform_client_ip
  end_ip_address   = var.terraform_client_ip
}

resource "azurerm_mssql_firewall_rule" "azure_services" {
  count = var.public_network_access_enabled ? 1 : 0

  name      = "Allow-Azure-Services"
  server_id = azurerm_mssql_server.learning.id

  start_ip_address = "0.0.0.0"
  end_ip_address   = "0.0.0.0"
}

# --------------------------------------------------
# SQL Private Endpoint
# --------------------------------------------------

resource "azurerm_private_endpoint" "sql" {
  name                = "pe-sql-learning"
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name

  subnet_id = azurerm_subnet.private_endpoints.id

  private_service_connection {
    name                           = "sql-private-connection"
    private_connection_resource_id = azurerm_mssql_server.learning.id
    subresource_names              = ["sqlServer"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name = "default"

    private_dns_zone_ids = [
      azurerm_private_dns_zone.sql.id
    ]
  }
}

# --------------------------------------------------
# AppInsights
# --------------------------------------------------

resource "azurerm_log_analytics_workspace" "main" {
  name                = "law-saveapi-learning"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location
  sku                 = "PerGB2018"
  retention_in_days   = 30
}

resource "azurerm_application_insights" "main" {
  name                = "appi-saveapi-learning"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location
  workspace_id        = azurerm_log_analytics_workspace.main.id
  application_type    = "web"
}

# --------------------------------------------------
# App Service
# --------------------------------------------------

resource "azurerm_linux_web_app" "api_app" {
  name                = "web-terraform-learning-20261113"
  resource_group_name = data.terraform_remote_state.bootstrap.outputs.resource_group_name
  location            = data.terraform_remote_state.bootstrap.outputs.resource_group_location
  service_plan_id     = azurerm_service_plan.api_plan.id

  # Outbound VNet Integration
  virtual_network_subnet_id = azurerm_subnet.appservice.id

  app_settings = {
    "KeyVault__Uri" = azurerm_key_vault.learning.vault_uri

    "Foundry__ResponsesEndpoint"   = "@Microsoft.KeyVault(SecretUri=${azurerm_key_vault.learning.vault_uri}secrets/FoundryResponsesEndpoint/)"
    "Foundry__ModelDeploymentName" = "@Microsoft.KeyVault(SecretUri=${azurerm_key_vault.learning.vault_uri}secrets/FoundryModelDeploymentName/)"

    "ConnectionStrings__DefaultConnection" = "Server=tcp:${azurerm_mssql_server.learning.name}.database.windows.net,1433;Initial Catalog=${azurerm_mssql_database.learning.name};Authentication=Active Directory Managed Identity;Encrypt=True;TrustServerCertificate=False;Connection Timeout=30;"

    "APPLICATIONINSIGHTS_CONNECTION_STRING" = azurerm_application_insights.main.connection_string

  }

  site_config {
    application_stack {
      dotnet_version = "10.0"
    }
  }

  identity {
    type = "SystemAssigned"
  }
}

# --------------------------------------------------
# App Service Managed Identity permissions
# --------------------------------------------------

resource "azurerm_role_assignment" "webapp_key_vault_access" {
  scope                = azurerm_key_vault.learning.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_linux_web_app.api_app.identity[0].principal_id
}

resource "azurerm_role_assignment" "webapp_foundry_access" {
  scope                = data.azurerm_cognitive_account.foundry.id
  role_definition_name = "Foundry User"
  principal_id         = azurerm_linux_web_app.api_app.identity[0].principal_id
}

resource "azurerm_key_vault_secret" "api_key" {
  name         = "ExternalApiKey"
  value        = var.external_api_key
  key_vault_id = azurerm_key_vault.learning.id

  depends_on = [
    azurerm_role_assignment.terraform_secrets_officer
  ]
}

# --------------------------------------------------
# Outputs
# --------------------------------------------------

output "sql_server_name" {
  description = "Azure SQL server name consumed by the managed-identity stage"
  value       = azurerm_mssql_server.learning.name
}

output "sql_database_name" {
  description = "Azure SQL database name consumed by the managed-identity stage"
  value       = azurerm_mssql_database.learning.name
}

output "app_service_name" {
  description = "App Service name used as the SQL managed identity's display name"
  value       = azurerm_linux_web_app.api_app.name
}

output "app_service_principal_id" {
  description = "System-assigned managed identity object ID"
  value       = azurerm_linux_web_app.api_app.identity[0].principal_id
}

output "virtual_network_id" {
  description = "Virtual Network ID consumed by other stages"
  value       = azurerm_virtual_network.main.id
}

output "sql_private_endpoint_id" {
  description = "SQL Private Endpoint ID"
  value       = azurerm_private_endpoint.sql.id
}

output "appservice_subnet_id" {
  description = "App Service integration subnet ID"
  value       = azurerm_subnet.appservice.id
}
