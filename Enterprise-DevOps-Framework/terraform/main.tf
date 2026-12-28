# ===========================================================================
# Config-driven seed infrastructure.
#
# Every value flows from framework-config.yaml through generated tfvars JSON.
# Richer resources (VNet/subnets/NSG, ADLS Gen2, Databricks, ADF, SQL,
# private endpoints) hang off this landing zone as modules in modules/,
# all reading the same variable set.
#
# Authentication: OIDC - the AzureCLI task exports ARM_* variables consumed
# by the provider's use_oidc block. No client secrets anywhere.
# ===========================================================================

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_key_vaults = true
    }
  }

  subscription_id                 = var.subscription_id
  use_oidc_token                  = true   # Entra Workload Identity Federation
  prevent_nested_items_allowed_on_destroy = false
}

# ---------------------------------------------------------------------------
# Landing resource group (one per environment, from environments.<env>)
# ---------------------------------------------------------------------------
resource "azurerm_resource_group" "landing" {
  name     = var.resource_group
  location = var.location
  tags     = var.tags
}

# ---------------------------------------------------------------------------
# Environment Key Vault (secret management - security.secretManagement)
# RBAC authorization, no access policies; secrets never in Terraform state
# as values - only names/references.
# ---------------------------------------------------------------------------
resource "azurerm_key_vault" "env" {
  name                          = var.key_vault_name
  location                      = azurerm_resource_group.landing.location
  resource_group_name           = azurerm_resource_group.landing.name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "premium"        # HSM-backed keys for production
  enable_rbac_authorization     = true
  purge_protection_enabled      = var.environment == "prd" ? true : false
  soft_delete_retention_days    = 90
  tags                          = var.tags
}

data "azurerm_client_config" "current" {}

# ---------------------------------------------------------------------------
# Monitoring wiring (monitoring section of the master config)
# ---------------------------------------------------------------------------
resource "azurerm_log_analytics_workspace" "env" {
  count              = var.enable_monitoring ? 1 : 0
  name               = "log-${var.environment}-enterprise"
  location           = azurerm_resource_group.landing.location
  resource_group_name = azurerm_resource_group.landing.name
  sku                = var.log_analytics_sku
  retention_in_days  = var.environment == "prd" ? 400 : 90   # deployment.auditRetentionDays
  tags               = var.tags
}

# Diagnostic settings for the Key Vault - flows to Log Analytics (audit).
resource "azurerm_monitor_diagnostic_setting" "kv" {
  count              = var.enable_monitoring ? 1 : 0
  name               = "kv-diagnostics"
  target_resource_id = azurerm_key_vault.env.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.env[0].id

  enabled_log { category = "AuditEvent" }
  enabled_log { category = "AzurePolicyEvaluationDetails" }
}

# ---------------------------------------------------------------------------
# Outputs - sensitive values masked per terraform.sensitiveOutputsMasked.
# ---------------------------------------------------------------------------
output "resource_group_name" {
  value = azurerm_resource_group.landing.name
}

output "key_vault_name" {
  value = azurerm_key_vault.env.name
}

output "log_analytics_workspace_id" {
  value = var.enable_monitoring ? azurerm_log_analytics_workspace.env[0].workspace_id : null
}

output "deployment_identity_object_id" {
  description = "OIDC deployment identity - for granting least-privilege RBAC on new resources"
  value       = data.azurerm_client_config.current.object_id
}
