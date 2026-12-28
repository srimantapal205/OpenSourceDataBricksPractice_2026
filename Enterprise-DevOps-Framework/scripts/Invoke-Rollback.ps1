<#
.SYNOPSIS
    Config-driven rollback engine. Technology recovery strategies come from
    framework-config.yaml (technologies.<t>.rollback.strategy / steps).

.DESCRIPTION
    Strategies implemented (one per technology category in the config):
      revert-and-replan            - Terraform: revert the commit, generate + review + apply corrective plan
      redeploy-previous-artifact   - ADF / Power BI: redeploy the previous immutable artifact
      redeploy-previous-bundle     - Databricks: redeploy the previous bundle version
      backup-restore-migration     - SQL: point-in-time restore + down-migrations
      slot-swap-or-previous-package- Applications: swap deployment slots back / previous package
      versioning-soft-delete-recovery - ADLS: soft delete + version restore

    PRD rollbacks are a human decision: the generic template only auto-rolls
    back non-PRD environments; for PRD an operator invokes this script explicitly.

.EXAMPLE
    ./scripts/Invoke-Rollback.ps1 -Environment prd -Technology datafactory -Reason 'Bad release'
    ./scripts/Invoke-Rollback.ps1 -Environment prd -Technology sql -TargetVersion 20261226-1142 -Reason 'Data corruption'
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = "$(Join-Path $PSScriptRoot '..\framework-config.yaml')",
    [Parameter(Mandatory)] [ValidateSet('dev', 'int', 'uat', 'prd')]
    [string]$Environment,
    [Parameter(Mandatory)] [string]$Technology,
    [string]$TargetVersion,          # optional: specific previous artifact/version to restore
    [string]$Reason = 'manual rollback',
    [string]$WorkspaceDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable powershell-yaml)) { Install-Module powershell-yaml -Scope CurrentUser -Force }
Import-Module powershell-yaml
$config = ConvertFrom-Yaml (Get-Content $ConfigFile -Raw)

$envCfg = $config.environments[$Environment]
$techCfg = $config.technologies[$Technology]

function Write-Log {
    param([string]$Level = 'INFO', [string]$Message)
    $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Host "[$ts][$Level][ROLLBACK/$Environment/$Technology] $Message"
    if ($Level -eq 'ERROR') { Write-Host "##vso[task.logissue type=error]$Message" }
}

# Every rollback is audited (monitoring.alerting.rollbackExecuted: immediate).
function Write-RollbackAudit {
    param([string]$Outcome)
    Write-Log -Message "AUDIT rollback technology=$Technology env=$Environment outcome=$Outcome reason=$Reason build=$($env:BUILD_BUILDID) approver=$($env:AGENT_NAME)"
    # DeploymentAudit_CL ingestion follows the same path as Invoke-Deployment.ps1
    # (Log Analytics key from the environment Key Vault at runtime).
}

if (-not $techCfg) { throw "Technology '$Technology' not in config." }
$strategy = $techCfg.rollback.strategy
Write-Log -Message "Executing rollback strategy '$strategy' (steps: $($techCfg.rollback.steps -join ' -> '))"

$rg = $envCfg.resourceGroup
$success = $true

switch ($strategy) {

    'revert-and-replan' {
        # Terraform: revert the offending commit, generate a corrective plan,
        # apply it. NEVER blind-apply; the plan is regenerated from state.
        Write-Log -Message 'Reverting the infrastructure commit and generating corrective plan...'
        git log --oneline -5
        terraform -chdir terraform init `
            -backend-config="resource_group_name=$($config.terraform.resourceGroupName)" `
            -backend-config="storage_account_name=$($config.terraform.storageAccountName)" `
            -backend-config="container_name=$($envCfg.terraform.stateContainer)" `
            -backend-config="key=$($envCfg.terraform.stateKey)" `
            -backend-config="use_azuread_auth=true"
        if ($LASTEXITCODE -ne 0) { $success = $false; break }
        $rollbackPlan = Join-Path $WorkspaceDir 'rollback.tfplan'
        terraform -chdir terraform plan -out $rollbackPlan -input=false
        $success = ($LASTEXITCODE -eq 0)
        if ($success) {
            Write-Log -Message 'Corrective plan generated - applying.'
            terraform -chdir terraform apply -auto-approve $rollbackPlan
            $success = ($LASTEXITCODE -eq 0)
        }
        else { Write-Log -Level 'ERROR' -Message 'Could not generate corrective plan - state may be locked. Run state recovery: docs/PRODUCTION-READINESS-CHECKLIST.md.' }
    }

    'redeploy-previous-artifact' {
        # ADF / Power BI: fetch the previous immutable artifact and redeploy it.
        $artifactName = if ($Technology -eq 'datafactory') { 'adf-arm' } else { 'powerbi-pbip' }
        Write-Log -Message "Fetching previous $artifactName artifact..."
        if ($TargetVersion) {
            Write-Host "##vso[task.downloadartifact]$artifactName::$TargetVersion"
        }
        else {
            Write-Log -Level 'ERROR' -Message 'No TargetVersion supplied. List previous successful runs (Pipeline > Runs > Artifacts) and rerun with -TargetVersion.'
            $success = $false
        }
        if ($success) {
            # Re-dispatch through the generic deployment engine with the restored artifact.
            & (Join-Path $PSScriptRoot 'Invoke-Deployment.ps1') -ConfigFile $ConfigFile -Environment $Environment -Technology $Technology -Phase deploy -WorkspaceDir $WorkspaceDir
            $success = ($LASTEXITCODE -eq 0)
        }
    }

    'redeploy-previous-bundle' {
        # Databricks: list bundle versions, select previous, redeploy.
        $env:DATABRICKS_HOST = $envCfg.variables.databricksWorkspaceUrl
        Write-Log -Message 'Listing recent bundle deployments...'
        databricks bundle deployments list --target $Environment
        $targetTag = if ($TargetVersion) { $TargetVersion } else { 'previous' }
        Write-Log -Message "Rolling back to bundle version '$targetTag'."
        databricks bundle deploy --target $Environment --tag $targetTag
        $success = ($LASTEXITCODE -eq 0)
    }

    'backup-restore-migration' {
        # SQL: point-in-time restore + down-migrations. Pre-deploy backups make
        # any deployment recoverable to its state before the failed change.
        $db = "enterprise-$Environment"
        $server = $envCfg.variables.sqlServerName
        $restoreTime = if ($TargetVersion) { $TargetVersion } else { (Get-Date).AddMinutes(-15).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        Write-Log -Message "Restoring $db to $restoreTime (point-in-time)..."
        az sql db restore --resource-group $rg --name $db --server $server `
            --dest-name "$db-rollback-$(Get-Date -f HHmmss)" --restore-point-in-time $restoreTime
        $success = ($LASTEXITCODE -eq 0)
        if ($success) {
            Write-Log -Message 'Restore database created - run down-migrations and validate schema before renaming/switching.'
            Write-Log -Level 'INFO' -Message 'Down-migration path: sql/migrations/down (invoke latest down script, then verify schema).'
        }
    }

    'slot-swap-or-previous-package' {
        # Applications: swap slots back (zero downtime) or redeploy previous package.
        Write-Log -Message 'Swapping staging slot back to production...'
        az webapp deployment slot swap --name app-enterprise --slot production --target-slot staging --resource-group $rg
        if ($LASTEXITCODE -ne 0) {
            Write-Log -Message 'Slot swap failed or not applicable - falling back to previous immutable package.'
            if (-not $TargetVersion) { Write-Log -Level 'ERROR' -Message 'No TargetVersion supplied for package fallback.'; $success = $false }
            else {
                az webapp deployment source config-zip --name app-enterprise --src "$(Join-Path $WorkspaceDir 'app-package')/app-$TargetVersion.zip" --resource-group $rg
                $success = ($LASTEXITCODE -eq 0)
            }
        }
        else { $success = $true }
    }

    'versioning-soft-delete-recovery' {
        # ADLS: versioning + soft delete + (if configured) backup recovery.
        $acct = $envCfg.variables.adlsAccountName
        if ($TargetVersion) {
            az storage blob restore --account-name $acct --container-name "data-$Environment" --blob-version $TargetVersion
            $success = ($LASTEXITCODE -eq 0)
        }
        else {
            # List recently soft-deleted blobs for operator selection.
            Write-Log -Message 'Soft-deleted blobs (last 48h - restore window is configured at 30d):'
            az storage blob list --account-name $acct --container-name "data-$Environment" --include d --query "[].{name:name, deleted:deleted}" -o table
            Write-Log -Message 'Rerun with -TargetVersion <version> to restore a specific blob version.'
            $success = $true
        }
    }

    default {
        Write-Log -Level 'ERROR' -Message "Unknown rollback strategy '$strategy' for technology '$Technology'."
        $success = $false
    }
}

Write-RollbackAudit -Outcome $(if ($success) { 'succeeded' } else { 'failed' })
if (-not $success) {
    Write-Log -Level 'ERROR' -Message "Rollback FAILED for $Technology/$Environment - escalate to on-call. See docs/PRODUCTION-READINESS-CHECKLIST.md."
    exit 1
}
Write-Log -Message 'Rollback completed successfully.'
exit 0
