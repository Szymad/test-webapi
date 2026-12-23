# Terraform deployment

Infrastructure is split into three Terraform configurations, followed by the Stage 3 application deployment:

1. `infrastructure/terraform/bootstrap` creates the resource group and grants the GitHub Actions service principal Contributor and Role Based Access Control Administrator roles scoped to that group.
2. `infrastructure/terraform/stage1` creates the Azure resources, SQL server and database, and the App Service system-assigned managed identity. It also assigns a system-assigned identity to the SQL server and grants it Microsoft Entra Directory Readers so Azure SQL can resolve principals created with `FROM EXTERNAL PROVIDER`. It reads the resource group created by bootstrap.
3. `infrastructure/terraform/stage2` creates the SQL user for the App Service managed identity with `CREATE USER ... FROM EXTERNAL PROVIDER WITH OBJECT_ID`, then assigns database reader, writer, and DDL administrator roles. The DDL administrator role lets the app apply EF Core migrations when it starts.
4. `.github/workflows/deploy.yml` builds and deploys the application to the App Service created by stage 1. It reads the App Service name from the stage 1 state.

Bootstrap and stage 1 store their separate state files (`bootstrap.tfstate` and `stage1.tfstate`) in the existing `sttfstate1795708006` storage account. Stage 1 reads the resource group name and location from `bootstrap.tfstate`. Stage 2 uses its existing local state configuration.

Run bootstrap first. The identity running bootstrap must already be allowed to create resource groups and role assignments in the subscription:

```sh
terraform -chdir=infrastructure/terraform/bootstrap init
terraform -chdir=infrastructure/terraform/bootstrap apply \
  -var="github_actions_client_id=$AZURE_CLIENT_ID"
```

The identity applying stage 1 must also be allowed to activate and assign the Microsoft Entra Directory Readers role. For a service principal, grant the required Microsoft Graph application permission (`RoleManagement.ReadWrite.Directory` or `Directory.ReadWrite.All`) with admin consent. Subscription-level Contributor or RBAC Administrator permissions alone do not grant this Entra directory permission.

The Stage 1 workflow first applies the SQL Server identity on its own so Azure can create its principal ID. It then runs the full plan and apply, which assigns Directory Readers to that identity.

Then run stage 1:

```sh
terraform -chdir=infrastructure/terraform/stage1 init
terraform -chdir=infrastructure/terraform/stage1 apply
```

Then run stage 2:

```sh
terraform -chdir=infrastructure/terraform/stage2 init
terraform -chdir=infrastructure/terraform/stage2 apply
```

The App Service applies pending EF Core migrations during startup. Stage 2 must run first so the App Service identity has permission to create or alter database objects.

If SQL public network access is disabled, run stage 1 first to enable it, then apply stage 2 so its GitHub-hosted runner can connect and grant the migration role. After stage 2 succeeds, run stage 3 again to disable public access before deploying the application.

The Stage 2 GitHub Actions workflow temporarily allows the runner's public IPv4 address through the SQL firewall and removes the rule after Terraform completes. It uses the Azure CLI credential established by `azure/login` for the MSSQL Terraform provider.

Stage 1 creates the SQL firewall rules for the Terraform runner IP and Azure services (`0.0.0.0`) only while public network access is enabled. When public network access is disabled, both public firewall rules are removed; the App Service can continue to connect through the SQL private endpoint. Database authentication and permissions are still required.

## Azure AI Foundry settings

The App Service uses Key Vault references for `Foundry:ResponsesEndpoint` and `Foundry:ModelDeploymentName`. Create these Key Vault secrets before deploying the application:

- `FoundryResponsesEndpoint`: the Azure AI Foundry Responses endpoint URI, for example `https://<resource>.services.ai.azure.com/openai/v1/responses`.
- `FoundryModelDeploymentName`: the name of the deployed chat model.

Stage 1 configures the App Service settings as `Foundry__ResponsesEndpoint` and `Foundry__ModelDeploymentName` Key Vault references. App Service resolves them to environment variables using its system-assigned identity; the application does not read these secrets directly.

The existing Foundry account `translate-app-simon-resource` in resource group `az-translate` is referenced as a Terraform data source; Terraform does not create or manage the account itself. Stage 1 assigns the App Service's system-assigned identity the `Foundry User` role on that account so the application can invoke the deployed model.

The identity applying stage 1 must be allowed to create role assignments on the Foundry account. Bootstrap grants GitHub Actions the `Role Based Access Control Administrator` role only on `rg-terraform-learning`; because Foundry is in `az-translate`, grant the deployment identity the required role-assignment permission on the Foundry account (or its resource group) separately. The App Service identity still needs the `Key Vault Secrets User` role on the application Key Vault.

Stage 3 runs on pushes to `main` or can be started manually with `workflow_dispatch`. Run it after stage 1 has created the App Service.

Keep all Terraform state files safe.

## Moving the existing resource group into bootstrap state

When migrating an existing deployment, import the resource group into bootstrap state before applying bootstrap, then remove it from stage 1 state. This avoids recreating the existing resource group:

```sh
terraform -chdir=infrastructure/terraform/bootstrap init
terraform -chdir=infrastructure/terraform/bootstrap import \
  azurerm_resource_group.learning \
  "/subscriptions/8040e115-3fa1-4ec5-988f-1fc4e10a4237/resourceGroups/rg-terraform-learning"
terraform -chdir=infrastructure/terraform/bootstrap apply \
  -var="github_actions_client_id=$AZURE_CLIENT_ID"

terraform -chdir=infrastructure/terraform/stage1 state rm azurerm_resource_group.learning
terraform -chdir=infrastructure/terraform/stage1 apply
```

## Existing state migration

If the current stage 1 state already contains `mssql_azuread_user.saveapi`, detach it before applying the updated stage 1 configuration. This preserves the SQL user while allowing stage 2 to take ownership:

```sh
terraform -chdir=infrastructure/terraform/stage1 state rm mssql_azuread_user.saveapi
terraform -chdir=infrastructure/terraform/stage1 apply
terraform -chdir=infrastructure/terraform/stage2 init
terraform -chdir=infrastructure/terraform/stage2 import \
  mssql_azuread_user.saveapi \
  "sqlserver://sql-tf-learning-20261116.database.windows.net:1433/db-terraform-learning/web-terraform-learning-20261112"
```

After import, use `terraform -chdir=infrastructure/terraform/stage2 plan` to verify the SQL user is managed by stage 2.

If the local stage 2 state tracks an older resource, inspect it and detach only the address that is present before applying the updated script. This prevents Terraform from deleting the working SQL user during the resource change:

```sh
terraform -chdir=infrastructure/terraform/stage2 state list
# If the state lists mssql_azuread_user.saveapi, run:
# terraform -chdir=infrastructure/terraform/stage2 state rm mssql_azuread_user.saveapi
# If it lists mssql_script.saveapi_user, run:
# terraform -chdir=infrastructure/terraform/stage2 state rm mssql_script.saveapi_user
terraform -chdir=infrastructure/terraform/stage2 plan
terraform -chdir=infrastructure/terraform/stage2 apply
```
