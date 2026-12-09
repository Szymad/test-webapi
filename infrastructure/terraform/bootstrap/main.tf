variable "github_actions_client_id" {
  description = "Client ID of the GitHub Actions application"
  type        = string
}

data "azuread_service_principal" "github_actions" {
  client_id = var.github_actions_client_id
}

resource "azurerm_resource_group" "learning" {
  name     = "rg-terraform-learning"
  location = "West US 3"

  tags = {
    environment = "learning"
    managed_by  = "terraform"
  }
}

resource "azurerm_role_assignment" "github_actions_contributor" {
  scope                = azurerm_resource_group.learning.id
  role_definition_name = "Contributor"
  principal_id         = data.azuread_service_principal.github_actions.object_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "github_actions_rbac_admin" {
  scope                = azurerm_resource_group.learning.id
  role_definition_name = "Role Based Access Control Administrator"
  principal_id         = data.azuread_service_principal.github_actions.object_id
  principal_type       = "ServicePrincipal"
}

output "resource_group_name" {
  description = "Resource group name consumed by stage1"
  value       = azurerm_resource_group.learning.name
}

output "resource_group_location" {
  description = "Resource group location consumed by stage1"
  value       = azurerm_resource_group.learning.location
}
