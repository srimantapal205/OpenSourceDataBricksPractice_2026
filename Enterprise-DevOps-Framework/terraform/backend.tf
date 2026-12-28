# ===========================================================================
# Terraform backend - Azure Storage remote state with Azure AD (OIDC) auth.
#
# The backend values (resource group, storage account, container, state key)
# come from framework-config.yaml and are injected at `terraform init` time
# by scripts/Invoke-Deployment.ps1 / scripts/Generate-Matrix.ps1 via
# generated <env>.backend.json - NEVER hardcoded here and NEVER via storage keys.
#
# init is always executed as:
#   terraform init -reconfigure \
#     -backend-config=generated/tfvars/<env>.backend.json
# with use_azuread_auth = true (OIDC federated credential).
#
# State locking is provided natively by Azure Storage blob leases; state
# recovery procedure: docs/PRODUCTION-READINESS-CHECKLIST.md
# ===========================================================================

terraform {
  required_version = "= 1.9.5"   # pinned - matches framework-config.yaml terraform.version

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.116"        # pinned provider version
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 2.47"
    }
  }

  backend "azurerm" {
    # All values supplied via -backend-config (generated from the master config):
    #   resource_group_name, storage_account_name, container_name, key,
    #   use_azuread_auth = true
    use_azuread_auth = true
  }
}
