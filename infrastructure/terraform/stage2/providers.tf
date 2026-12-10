terraform {
  required_version = ">= 1.5.0"

  required_providers {
    mssql = {
      source  = "muecahit94/mssql"
      version = "~> 1.8.2"
    }
  }
}

data "terraform_remote_state" "stage1" {
  backend = "azurerm"

  config = {
    resource_group_name  = "rg-tfstate-learning"
    storage_account_name = "sttfstate1795708006"
    container_name       = "tfstate"
    key                  = "stage1.tfstate"
  }
}


provider "mssql" {
  hostname = "${data.terraform_remote_state.stage1.outputs.sql_server_name}.database.windows.net"
  port     = 1433

  azure_auth {}
}
