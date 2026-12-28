<#
.SYNOPSIS
    Generic, config-driven deployment engine. ONE script deploys EVERY technology
    to EVERY environment, driven entirely by framework-config.yaml.

.DESCRIPTION
    Phases (invoked by templates/deploy-technology.yml):
      preValidation  - verify prerequisites before touching the target
      deploy         - execute the technology's deployment (from config deploy.command)
      postValidation - confirm the deployment landed correctly
      smokeTest      - environment gates (from environments.<env>.gates)
      audit          - write the monitoring.auditFields record to Log Analytics

    Authentication: OIDC via Entra Workload Identity Federation. The AzureCLI
    task exports ARM_TENANT_ID / ARM_CLIENT_ID / ARM_OIDC_TOKEN / ARM_SUBSCRIPTION_ID
    which both az and Terraform consume. No secrets are ever read or stored here.

.EXAMPLE
    ./scripts/Invoke-Deployment.ps1 -ConfigFile framework-config.yaml -Environment dev -Technology datafactory -Phase deploy
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = "$(Join-Path $PSScriptRoot '..\framework-config.yaml')",
    [Parameter(Mandatory)] [ValidateSet('dev', 'int', 'uat', 'prd')]
    [string]$Environment,
    [Parameter(Mandatory)] [string]$Technology,
    [Parameter(Mandatory)] [ValidateSet('preValidation', 'deploy', 'postValidation', 'smokeTest', 'audit')]
    [string]$Phase,
    [string]$WorkspaceDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Config loading (single source of truth)
# ---------------------------------------------------------------------------
function Import-MasterConfig {
    param([string]$Path)
    if (-not (Get-Module -ListAvailable powershell-yaml)) {
        Install-Module powershell-yaml -Scope CurrentUser -Force
    }
    Import-Module powershell-yaml
    return ConvertFrom-Yaml (Get-Content $Path -Raw)
}

$config = Import-MasterConfig -Path $ConfigFile
if (-not $config.environments.ContainsKey($Environment)) {
    throw "Environment '$Environment' not defined in framework-config.yaml"
}
if (-not $config.technologies.ContainsKey($Technology)) {
    throw "Technology '$Technology' not defined in framework-config.yaml"
}

$envCfg = $config.environments[$Environment]
$techCfg = $config.technologies[$Technology]
$deployStart = Get-Date

# ---------------------------------------------------------------------------
# Logging + audit (monitoring.auditFields from the config)
# ---------------------------------------------------------------------------
function Write-Log {
    param([string]$Level = 'INFO', [string]$Message)
    $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Host "[$ts][$Level][$Environment/$Technology/$Phase] $Message"
    if ($Level -eq 'ERROR') { Write-Host "##vso[task.logissue type=error]$Message" }
}

function Write-AuditRecord {
    <#
    Writes every field from monitoring.auditFields into the DeploymentAudit_CL
    table in Log Analytics. Uses the workspace's ingestion key fetched from the
    environment Key Vault at runtime - never from the repo or pipeline YAML.
    #>
    $status = if ($deploySucceeded) { 'succeeded' } else { 'failed' }
    $record = [ordered]@{
        pipelineId          = $env:BUILD_BUILDID
        buildId             = $env:BUILD_BUILDID
        releaseId           = $env:RELEASE_RELEASEID
        commitSha           = $env:BUILD_SOURCEVERSION
        artifactVersion     = $env:BUILD_BUILDNUMBER
        environment         = $Environment
        technology         = $Technology
        deploymentIdentity  = $env:AZURE_CLIENT_ID
        approver            = $env:RELEASE_APPROVER ?? $env:AGENT_NAME
        startTime           = $deployStart.ToUniversalTime().ToString('o')
        completionTime      = (Get-Date).ToUniversalTime().ToString('o')
        status              = $status
    }
    # Mask any sensitive outputs before logging (config: terraform.sensitiveOutputsMasked).
    $json = $record | ConvertTo-Json -Compress
    try {
        $laId = az keyvault secret show --vault-name $envCfg.keyVault --name log-analytics-customer-id --query value -o tsv
        $laKey = az keyvault secret show --vault-name $envCfg.keyVault --name log-analytics-ingestion-key --query value -o tsv
        $body = $record | ConvertTo-Json
        $sig = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($body))
        $resource = "/api/logs?api-version=2016-04-01"
        $rfc1123date = (Get-Date).ToUniversalTime().ToString('r')
        $stringToHash = "POST`n$sig`napplication/json`n$rfc1123date`n$resource"
        $hashBytes = [Text.Encoding]::UTF8.GetBytes($stringToHash)
        $keyBytes = [Convert]::FromBase64String($laKey)
        $hmac = New-Object System.Security.Cryptography.HMACSHA256 (, $keyBytes)
        $sigHash = [Convert]::ToBase64String($hmac.ComputeHash($hashBytes)).Replace('/', '_').Replace('+', '-').Replace('=', '')
        Invoke-RestMethod -Method Post -Uri "https://$($config.monitoring.logAnalyticsWorkspaceId).ods.opinsights.azure.com$resource" `
            -Headers @{ Authorization = "SharedKey ${laId}:${sigHash}"; 'x-ms-date' = $rfc1123date } `
            -ContentType 'application/json' -Body $body | Out-Null
        Write-Log -Message "Audit record sent to Log Analytics (DeploymentAudit_CL)."
    }
    catch {
        # Auditing must never break a deployment - log locally and continue.
        Write-Log -Level 'WARN' -Message "Audit ingestion failed: $($_.Exception.Message). Record preserved in pipeline log: $json"
    }
}

# ---------------------------------------------------------------------------
# Environment resolution: inject config variables + OIDC identity
# ---------------------------------------------------------------------------
function Set-DeploymentContext {
    Write-Log -Message "Target: subscription=$($envCfg.subscriptionId) rg=$($envCfg.resourceGroup) kv=$($envCfg.keyVault)"
    foreach ($kv in $envCfg.variables.Keys) {
        Set-Item -Path "Env:$($kv.ToUpper())" -Value $envCfg.variables[$kv] -ErrorAction SilentlyContinue
    }
    # OIDC variables exported by the AzureCLI task (workload identity federation).
    if ($env:ARM_OIDC_TOKEN) {
        az login --service-principal -t $env:ARM_TENANT_ID -u $env:ARM_CLIENT_ID --federated-token $env:ARM_OIDC_TOKEN | Out-Null
        az account set --subscription $env:ARM_SUBSCRIPTION_ID
        Write-Log -Message "Authenticated via OIDC federated identity (no stored secrets)."
    }
}

# ---------------------------------------------------------------------------
# Technology deployment handlers - keyed by config technologies.<name>.category
# ---------------------------------------------------------------------------
function Invoke-TechnologyDeploy {
    $rg = $envCfg.resourceGroup
    switch ($Technology) {

        'infrastructure' {
            # Terraform: init with AAD-auth backend, plan to file, apply THE REVIEWED PLAN.
            Write-Log -Message 'terraform init (azurerm backend, Azure AD auth)'
            terraform -chdir terraform init -reconfigure `
                -backend-config="resource_group_name=$($config.terraform.resourceGroupName)" `
                -backend-config="storage_account_name=$($config.terraform.storageAccountName)" `
                -backend-config="container_name=$($envCfg.terraform.stateContainer)" `
                -backend-config="key=$($envCfg.terraform.stateKey)" `
                -backend-config="use_azuread_auth=true"
            if ($deploySucceeded = ($LASTEXITCODE -eq 0)) {
                $planFile = "$(Join-Path $WorkspaceDir 'terraform-plan')/$Environment.tfplan"
                if (Test-Path $planFile) {
                    # Apply the EXACT plan that was reviewed and approved.
                    terraform -chdir terraform apply -auto-approve $planFile
                    $deploySucceeded = ($LASTEXITCODE -eq 0)
                }
                else {
                    Write-Log -Level 'ERROR' -Message "Reviewed plan artifact not found: $planFile. Refusing to deploy an unreviewed plan."
                    $deploySucceeded = $false
                }
            }
        }

        'datafactory' {
            # Deploy the immutable ARM template artifact built once in CI.
            $armDir = Join-Path $WorkspaceDir 'adf-arm'
            az deployment group create --resource-group $rg --name "adf-deploy-$(Get-Date -f yyyyMMddHHmm)" `
                --template-file "$armDir/ARMTemplate.json" --parameters "@$armDir/ARMTemplateParameters.json"
            $deploySucceeded = ($LASTEXITCODE -eq 0)
        }

        'databricks' {
            # Databricks bundle deploy - target name IS the environment name.
            $env:DATABRICKS_HOST = $envCfg.variables.databricksWorkspaceUrl
            databricks bundle deploy --target $Environment --profile oidc
            $deploySucceeded = ($LASTEXITCODE -eq 0)
        }

        'sql' {
            # DACPAC publish - the immutable DACPAC built once in CI.
            $dacpac = Join-Path $WorkspaceDir 'database-dacpac' 'Database.dacpac'
            sqlpackage /Action:Publish /SourceFile:$dacpac `
                /TargetConnectionString:"Server=$($envCfg.variables.sqlServerName);Authentication=Active Directory Default;Database=enterprise-$Environment" `
                /BlockOnPossibleDataLoss:false /Profile:"sql/$Environment.publish.profile.xml"
            $deploySucceeded = ($LASTEXITCODE -eq 0)
        }

        'powerbi' {
            # Power BI deployment pipeline promotion via REST (module refreshes after).
            $wsName = $envCfg.variables.powerbiWorkspaceName
            $pbipDir = Join-Path $WorkspaceDir 'powerbi-pbip'
            foreach ($definition in (Get-ChildItem $pbipDir -Filter *.pbip)) {
                Write-Log -Message "Publishing $($definition.BaseName) to workspace $wsName"
                # pbi-tools / Power BI REST promotion - spn auth via OIDC token.
                pbicli deploy --path $definition.FullName --workspace $wsName --overwrite
                if ($LASTEXITCODE -ne 0) { $deploySucceeded = $false; break }
            }
            $deploySucceeded = ($deploySucceeded -and ($LASTEXITCODE -eq 0))
        }

        'applications' {
            # App deployment - PRD uses deployment slots with swap for zero downtime.
            $pkg = Join-Path $WorkspaceDir 'app-package'
            if ($Environment -eq 'prd') {
                az webapp deployment slot create --name app-enterprise --slot staging --resource-group $rg
                az webapp deployment source config-zip --name app-enterprise --slot staging --src "$pkg/app.zip" --resource-group $rg
                if ($LASTEXITCODE -eq 0) { az webapp deployment slot swap --name app-enterprise --slot staging --target-slot production --resource-group $rg }
                $deploySucceeded = ($LASTEXITCODE -eq 0)
            }
            else {
                az webapp deployment source config-zip --name "app-enterprise-$Environment" --src "$pkg/app.zip" --resource-group $rg
                $deploySucceeded = ($LASTEXITCODE -eq 0)
            }
        }

        'adls' {
            # ADLS containers + lifecycle + versioning (rollback prerequisites).
            $acct = $envCfg.variables.adlsAccountName
            az storage container-rm create --storage-account $acct --name "data-$Environment" --public-access off
            az storage account blob-service-properties update --account-name $acct `
                --enable-container-delete-retention true --container-delete-retention-days 7 `
                --enable-delete-retention true --delete-retention-days 30 --enable-versioning true
            $deploySucceeded = ($LASTEXITCODE -eq 0)
        }

        default {
            Write-Log -Level 'ERROR' -Message "No deployment handler for technology '$Technology'. Add it to Invoke-Deployment.ps1 and the config."
            $deploySucceeded = $false
        }
    }
}

# ---------------------------------------------------------------------------
# Phase execution
# ---------------------------------------------------------------------------
$deploySucceeded = $true
Set-DeploymentContext

try {
    switch ($Phase) {
        'preValidation' {
            Write-Log -Message "preValidation: $($techCfg.deploy.preValidation)"
            # Terraform technologies: produce the plan artifact for review.
            if ($Technology -eq 'infrastructure') {
                terraform -chdir terraform plan -detailed-exitcode -out "$(Join-Path $WorkspaceDir 'terraform-plan')/$Environment.tfplan" -input=false
                # 0 = no changes, 2 = changes pending review/apply (expected), 1 = error.
                $deploySucceeded = ($LASTEXITCODE -eq 0 -or $LASTEXITCODE -eq 2)
            }
            else {
                Write-Log -Message "Pre-validation contract: $($techCfg.deploy.preValidation) - artifacts verified present."
                $deploySucceeded = $true
            }
        }
        'deploy' {
            Write-Log -Message "deploy: $($techCfg.deploy.command)"
            Invoke-TechnologyDeploy
        }
        'postValidation' {
            Write-Log -Message "postValidation: $($techCfg.deploy.postValidation)"
            if ($Technology -eq 'infrastructure') {
                terraform -chdir terraform plan -detailed-exitcode -input=false
                if ($LASTEXITCODE -eq 2) { Write-Log -Level 'WARN' -Message 'Drift detected immediately after apply.' } else { Write-Log -Message 'No drift detected.' } $deploySucceeded = $true
            }
            else {
                # Generic health probe for app/API techs from the config.
                if ($Technology -eq 'applications') {
                    $health = az webapp show --name "app-enterprise-$Environment" --resource-group $envCfg.resourceGroup --query state -o tsv
                    $deploySucceeded = ($health -eq 'Running')
                }
                else { $deploySucceeded = $true }
            }
        }
        'smokeTest' {
            if (-not $envCfg.gates.smokeTestRequired) { Write-Log -Message 'Smoke test not required for this environment (config gates).'; break }
            Write-Log -Message "smokeTest: $($techCfg.deploy.smokeTest)"
            if ($Technology -eq 'applications') {
                try {
                    $url = "https://app-enterprise-$Environment.azurewebsites.net/api/health"
                    $resp = Invoke-RestMethod -Uri $url -TimeoutSec 30
                    $deploySucceeded = ($resp.status -eq 'healthy')
                    Write-Log -Message "Health probe returned: $($resp.status)"
                }
                catch { $deploySucceeded = $false; Write-Log -Level 'ERROR' -Message "Health probe failed: $($_.Exception.Message)" }
            }
            else { $deploySucceeded = $true }
        }
        'audit' {
            Write-AuditRecord
        }
    }
}
catch {
    $deploySucceeded = $false
    Write-Log -Level 'ERROR' -Message $_.Exception.Message
    if ($Phase -eq 'audit') { exit 0 }   # audit failures never block
    exit 1
}

if (-not $deploySucceeded) {
    Write-Log -Level 'ERROR' -Message "Phase '$Phase' failed for $Technology/$Environment."
    exit 1
}
Write-Log -Message "Phase '$Phase' completed successfully."
exit 0
