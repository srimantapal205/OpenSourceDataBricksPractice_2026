<#
.SYNOPSIS
    Generates everything dynamic in the platform from the ONE master config:
      - Mode matrix  : deployment-matrix.json (one entry per env x technology)
      - Mode pipeline: generated/pipeline-stages.yml (compile-time fan-out file
                       consumed by azure-pipelines.yml)
      - Mode tfvars  : tfvars/<env>.tfvars.json + <env>.backend.json for Terraform
      - Mode all    : all of the above
.DESCRIPTION
    This script is the ONLY place that translates framework-config.yaml into
    pipeline structure. It validates the config (schema + cross references)
    and fails with a consolidated error list before writing anything.

    Cross-reference rules enforced:
      1. deployment.sequence == keys(environments), in the same order.
      2. Every technologies.<t>.agentPool exists in agentPools.
      3. Every environments.<e> referenced in sequence has terraform state + kv.
      4. approvals.type in { automatic, automatic-after-previous, manual }.
      5. Manual approvals must list at least one approver.

.EXAMPLE
    ./scripts/Generate-Matrix.ps1 -ConfigFile framework-config.yaml -Mode all -OutputDirectory ./generated
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = "$(Join-Path $PSScriptRoot '..\framework-config.yaml')",
    [ValidateSet('matrix', 'pipeline', 'tfvars', 'all')]
    [string]$Mode = 'all',
    [string]$OutputDirectory = "$(Join-Path $PSScriptRoot '..\generated')"
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Load and parse the single master config
# ---------------------------------------------------------------------------
function Import-MasterConfig {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        throw "Config file not found: $Path"
    }
    # powershell-yaml is installed by the pipeline; install on demand locally.
    if (-not (Get-Module -ListAvailable powershell-yaml)) {
        Install-Module powershell-yaml -Scope CurrentUser -Force
    }
    Import-Module powershell-yaml
    $raw = Get-Content $Path -Raw
    return ConvertFrom-Yaml $raw
}

# ---------------------------------------------------------------------------
# Validation: schema + cross references. Returns a list of error strings.
# ---------------------------------------------------------------------------
function Test-MasterConfig {
    param([hashtable]$Config)
    $errors = @()

    $requiredSections = 'metadata', 'deployment', 'environments', 'agentPools', 'technologies', 'security', 'monitoring', 'terraform', 'ci'
    foreach ($section in $requiredSections) {
        if (-not $Config.ContainsKey($section)) { $errors += "Missing required section: '$section'" }
    }
    if ($errors.Count -gt 0) { return $errors }

    $envs = $Config.environments
    $envKeys = @($envs.Keys) | Sort-Object
    $sequence = @($Config.deployment.sequence)

    # Rule 1: sequence must match environment keys exactly, in order.
    if (($sequence -join ',') -ne ($envKeys -join ',')) {
        $errors += "deployment.sequence [$($sequence -join ',')] must equal environments keys [$($envKeys -join ',')] in the same order."
    }

    foreach ($envName in $envKeys) {
        $env = $envs[$envName]
        foreach ($field in 'displayName', 'subscriptionId', 'resourceGroup', 'keyVault', 'serviceConnection', 'adoEnvironment', 'agentPool', 'terraform', 'variables', 'approvals') {
            if (-not $env.ContainsKey($field)) { $errors += "environments.$envName missing field '$field'" }
        }
        # Rule 2: env agent pool must exist.
        if ($env.agentPool -and -not $Config.agentPools.ContainsKey($env.agentPool)) {
            $errors += "environments.$envName.agentPool '$($env.agentPool)' not defined in agentPools."
        }
        # Rule 4: valid approval type.
        $validApprovalTypes = 'automatic', 'automatic-after-previous', 'manual'
        if ($env.approvals.type -and $env.approvals.type -notin $validApprovalTypes) {
            $errors += "environments.$envName.approvals.type '$($env.approvals.type)' invalid. Allowed: $($validApprovalTypes -join ', ')."
        }
        # Rule 5: manual approvals need approvers.
        if ($env.approvals.type -eq 'manual' -and @($env.approvals.approvers).Count -eq 0) {
            $errors += "environments.$envName has manual approval but no approvers listed."
        }
    }

    foreach ($techName in @($Config.technologies.Keys)) {
        $tech = $Config.technologies[$techName]
        foreach ($field in 'displayName', 'category', 'repository', 'agentPool', 'enabled', 'deploy', 'rollback') {
            if (-not $tech.ContainsKey($field)) { $errors += "technologies.$techName missing field '$field'" }
        }
        # Rule 3: technology agent pool must exist.
        if ($tech.agentPool -and -not $Config.agentPools.ContainsKey($tech.agentPool)) {
            $errors += "technologies.$techName.agentPool '$($tech.agentPool)' not defined in agentPools."
        }
    }
    return $errors
}

# ---------------------------------------------------------------------------
# Build the deployment matrix: one entry per (environment x enabled technology)
# ---------------------------------------------------------------------------
function New-DeploymentMatrix {
    param([hashtable]$Config)
    $sequence = @($Config.deployment.sequence)
    $timeout = $Config.deployment.timeoutMinutesPerDeployment
    $matrix = [ordered]@{}

    foreach ($envName in $sequence) {
        $env = $Config.environments[$envName]
        foreach ($techName in @($Config.technologies.Keys)) {
            $tech = $Config.technologies[$techName]
            if ($tech.enabled -ne $true) { continue }
            $matrix["$envName-$techName"] = [ordered]@{
                environment          = $envName
                adoEnvironment       = $env.adoEnvironment
                serviceConnection    = $env.serviceConnection
                agentPool            = $tech.agentPool
                technology           = $techName
                technologyDisplayName= $tech.displayName
                category             = $tech.category
                deployTimeoutMinutes = $timeout
                smokeTestRequired    = [bool]$env.gates.smokeTestRequired
                requiresTerraformPlanArtifact = ($techName -eq 'infrastructure')
                autoRollback         = ($envName -ne 'prd')   # PRD rollback is a human decision
                variables            = $env.variables
                deploy               = $tech.deploy
                rollback             = $tech.rollback
            }
        }
    }
    return $matrix
}

# ---------------------------------------------------------------------------
# Emit the compile-time fan-out file consumed by azure-pipelines.yml.
# Environment stages are chained in deployment.sequence order so DEV -> INT
# -> UAT -> PRD promotion is structural, not scripted.
# ---------------------------------------------------------------------------
function New-PipelineStagesYml {
    param([hashtable]$Config, [hashtable]$Matrix)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("# ===========================================================================")
    [void]$sb.AppendLine("# AUTO-GENERATED by scripts/Generate-Matrix.ps1 from framework-config.yaml.")
    [void]$sb.AppendLine("# DO NOT EDIT BY HAND - edit framework-config.yaml and regenerate.")
    [void]$sb.AppendLine("# ===========================================================================")

    $previousEnv = $null
    foreach ($envName in @($Config.deployment.sequence)) {
        # Deploy stage per environment; every later env depends on the previous,
        # which is what enforces DEV -> INT -> UAT -> PRD promotion.
        $dependsOn = if ($previousEnv) { "[Deploy_$previousEnv]" } else { "CI_Validate" }
        [void]$sb.AppendLine("- stage: Deploy_$envName")
        [void]$sb.AppendLine("  displayName: Deploy - $($Config.environments[$envName].displayName)")
        [void]$sb.AppendLine("  dependsOn: $dependsOn")
        if ($Config.deployment.failureStrategy -eq 'stop-on-first-failure') {
            [void]$sb.AppendLine("  condition: succeeded()")
        }
        [void]$sb.AppendLine("  jobs:")

        foreach ($entry in $Matrix.Values | Where-Object { $_.environment -eq $envName }) {
            [void]$sb.AppendLine("  - template: ../templates/deploy-technology.yml")
            [void]$sb.AppendLine("    parameters:")
            [void]$sb.AppendLine("      environment: $($entry.environment)")
            [void]$sb.AppendLine("      adoEnvironment: $($entry.adoEnvironment)")
            [void]$sb.AppendLine("      serviceConnection: $($entry.serviceConnection)")
            [void]$sb.AppendLine("      agentPool: $($entry.agentPool)")
            [void]$sb.AppendLine("      technology: $($entry.technology)")
            [void]$sb.AppendLine("      technologyDisplayName: $($entry.technologyDisplayName)")
            [void]$sb.AppendLine("      category: $($entry.category)")
            [void]$sb.AppendLine("      deployTimeoutMinutes: $($entry.deployTimeoutMinutes)")
            [void]$sb.AppendLine("      autoRollback: $($entry.autoRollback)")
            [void]$sb.AppendLine("      requiresTerraformPlanArtifact: $($entry.requiresTerraformPlanArtifact)")
            [void]$sb.AppendLine("      smokeTestRequired: $($entry.smokeTestRequired)")
        }
        $previousEnv = $envName
    }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# Emit per-environment tfvars + backend config from the SAME single config.
# ---------------------------------------------------------------------------
function New-TfVars {
    param([hashtable]$Config, [string]$OutDir)
    $tfDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'terraform'
    $outPath = Join-Path $OutDir 'tfvars'
    New-Item -ItemType Directory -Force -Path $outPath | Out-Null

    foreach ($envName in @($Config.deployment.sequence)) {
        $env = $Config.environments[$envName]
        $tfvars = [ordered]@{
            environment      = $envName
            subscription_id  = $env.subscriptionId
            resource_group   = $env.resourceGroup
            location         = $env.location
            key_vault_name   = $env.keyVault
            tags             = @{ environment = $envName; managedBy = 'enterprise-devops-framework' }
        }
        $tfvars | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $outPath "$envName.tfvars.json")

        $backend = [ordered]@{
            resource_group_name  = $Config.terraform.resourceGroupName
            storage_account_name = $Config.terraform.storageAccountName
            container_name       = $env.terraform.stateContainer
            key                  = $env.terraform.stateKey
            use_azuread_auth     = $true
        }
        $backend | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $outPath "$envName.backend.json")
    }
    Write-Host "tfvars + backend config written to $outPath"
}

# ---------------------------------------------------------------------------
# MAIN
# ---------------------------------------------------------------------------
$config = Import-MasterConfig -Path $ConfigFile

$errors = Test-MasterConfig -Config $config
if ($errors.Count -gt 0) {
    Write-Host "##vso[task.logissue type=error]framework-config.yaml validation failed:" -ForegroundColor Red
    $errors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}
Write-Host "Config validation passed: $($config.deployment.sequence.Count) environments, $($config.technologies.Keys.Count) technologies."

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$matrix = New-DeploymentMatrix -Config $config

if ($Mode -in 'matrix', 'all') {
    $matrixPath = Join-Path $OutputDirectory 'deployment-matrix.json'
    $matrix | ConvertTo-Json -Depth 15 | Set-Content $matrixPath
    Write-Host "Deployment matrix ($($matrix.Count) env x technology entries) -> $matrixPath"
}
if ($Mode -in 'pipeline', 'all') {
    $stagesYml = New-PipelineStagesYml -Config $config -Matrix $matrix
    $pipelinePath = Join-Path $OutputDirectory 'pipeline-stages.yml'
    $stagesYml | Set-Content $pipelinePath
    # Also refresh the committed copy that azure-pipelines.yml includes.
    $repoCopy = Join-Path (Split-Path $PSScriptRoot -Parent) 'generated\pipeline-stages.yml'
    New-Item -ItemType Directory -Force -Path (Split-Path $repoCopy -Parent) | Out-Null
    $stagesYml | Set-Content $repoCopy
    Write-Host "Fan-out stages regenerated -> $pipelinePath and $repoCopy"
}
if ($Mode -in 'tfvars', 'all') {
    New-TfVars -Config $config -OutDir $OutputDirectory
}

exit 0
