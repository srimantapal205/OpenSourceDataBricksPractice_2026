# ===========================================================================
# Variables - populated by tfvars JSON GENERATED from framework-config.yaml
# (scripts/Generate-Matrix.ps1 -Mode tfvars -> generated/tfvars/<env>.tfvars.json).
#
# Apply pattern:
#   terraform apply -var-file=generated/tfvars/dev.tfvars.json ...
#
# There is exactly ONE place to change an environment: the master config.
# ===========================================================================

variable "environment" {
  description = "Environment key (dev | int | uat | prd) - environments.<key> in framework-config.yaml"
  type        = string

  validation {
    condition     = contains(["dev", "int", "uat", "prd"], var.environment)
    error_message = "environment must be one of: dev, int, uat, prd."
  }
}

variable "subscription_id" {
  description = "Target Azure subscription (environments.<env>.subscriptionId)"
  type        = string
}

variable "resource_group" {
  description = "Landing resource group (environments.<env>.resourceGroup)"
  type        = string
}

variable "location" {
  description = "Azure region (environments.<env>.location)"
  type        = string
}

variable "key_vault_name" {
  description = "Environment Key Vault for runtime secrets (environments.<env>.keyVault)"
  type        = string
}

variable "tags" {
  description = "Mandatory resource tags (deployment.tags + environment)"
  type        = map(string)
  default     = {}
}

variable "enable_monitoring" {
  description = "Provision Azure Monitor / Log Analytics wiring (monitoring.azureMonitorEnabled)"
  type        = bool
  default     = true
}

variable "log_analytics_sku" {
  description = "Log Analytics workspace SKU (PerGB2018)"
  type        = string
  default     = "PerGB2018"
}
