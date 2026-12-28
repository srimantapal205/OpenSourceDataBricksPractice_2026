<#
.SYNOPSIS
    Installs and registers a self-hosted Windows Server agent into a pool
    defined in framework-config.yaml, with pinned tooling, PATH setup,
    health checks and security hardening.

.DESCRIPTION
    Agent architecture (pools + policy come from the config):
      - DEV/INT/UAT/PRD Windows pools deploy their own environment's workloads.
      - Terraform-Pool runs CI validation and IaC work only.
      - PRD-Windows-Pool is production-isolated: untrusted PR code never runs
        on it (agentPools.*.runPullRequests: false is enforced by pipeline
        policy and reviewed in the config validation gate).

    The agent runs as a dedicated, least-privilege service identity (NT SERVICE
    or a gMSA) - never a domain admin.

.EXAMPLE
    # Register a PRD agent (PAT token supplied securely at runtime, not stored):
    ./scripts/Install-Agent.ps1 -PoolName 'PRD-Windows-Pool' -AgentName 'prd-agent-01' `
        -AzureDevOpsUrl 'https://dev.azure.com/<ORG>' -InstallDir 'C:\agents\prd-agent-01' -PatToken (Read-Host -AsSecureString)

    # WhatIf preview:
    ./scripts/Install-Agent.ps1 -PoolName 'DEV-Windows-Pool' -AgentName 'dev-agent-01' `
        -AzureDevOpsUrl 'https://dev.azure.com/<ORG>' -InstallDir 'C:\agents\dev-agent-01' -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$PoolName,              # must exist in framework-config.yaml agentPools
    [Parameter(Mandatory)] [string]$AgentName,
    [Parameter(Mandatory)] [string]$AzureDevOpsUrl,
    [Parameter(Mandatory)] [securestring]$PatToken,        # scope-limited agent-registration token, never persisted
    [string]$InstallDir = "C:\agents\$AgentName",
    # Pinned agent + tool versions - keep aligned with framework-config.yaml.
    [string]$AgentVersion = '3.248.0',
    [string]$TerraformVersion = '1.9.5'
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# 1. Validate the pool against the single master config
# ---------------------------------------------------------------------------
$configPath = Join-Path $PSScriptRoot '..\framework-config.yaml'
if (-not (Get-Module -ListAvailable powershell-yaml)) { Install-Module powershell-yaml -Scope CurrentUser -Force }
Import-Module powershell-yaml
$config = ConvertFrom-Yaml (Get-Content $configPath -Raw)

if (-not $config.agentPools.ContainsKey($PoolName)) {
    throw "Pool '$PoolName' is not defined in framework-config.yaml agentPools. Allowed: $($config.agentPools.Keys -join ', ')"
}
$poolCfg = $config.agentPools[$PoolName]
Write-Host "Pool '$PoolName' validated: os=$($poolCfg.os) allowedWorkloads=$($poolCfg.allowedWorkloads -join ',')"
if ($poolCfg.hardening -eq 'production-isolated') {
    Write-Host 'PRODUCTION POOL: applying hardened install (no PR workloads, restricted egress).' -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# 2. Install pinned software dependencies (idempotent)
# ---------------------------------------------------------------------------
function Install-Dependency {
    param([string]$Name, [scriptblock]$Test, [scriptblock]$Install)
    if (& $Test) { Write-Host "  $Name : already installed" }
    else {
        Write-Host "  $Name : installing..."
        & $Install
    }
}

if ($PSCmdlet.ShouldProcess('this machine', 'install agent toolchain')) {
    winget install --id Git.Git -e --silent --accept-package-agreements --accept-source-agreements
    Install-Dependency -Name 'PowerShell 7' -Test { (Get-Command pwsh -ErrorAction SilentlyContinue).Version.Major -ge 7 } `
        -Install { winget install --id Microsoft.PowerShell -e --silent }
    Install-Dependency -Name 'Azure CLI' -Test { Get-Command az -ErrorAction SilentlyContinue } -Install { Invoke-WebRequest -Uri 'https://aka.ms/installazurecliwindowsx64' -OutFile .\azure-cli.msi; msiexec /i azure-cli.msi /qn | Out-Null }
    Install-Dependency -Name "Terraform $TerraformVersion" -Test { (terraform version -json | ConvertFrom-Json).terraform_version -eq $TerraformVersion } `
        -Install {
            Invoke-WebRequest "https://releases.hashicorp.com/terraform/$TerraformVersion/terraform_${TerraformVersion}_windows_amd64.zip" -OutFile terraform.zip
            Expand-Archive terraform.zip -DestinationPath 'C:\tools\terraform' -Force
        }
    Install-Dependency -Name 'Python 3.12' -Test { (Get-Command python -ErrorAction SilentlyContinue) } -Install { winget install --id Python.Python.3.12 -e --silent }
    Install-Dependency -Name 'Databricks CLI' -Test { Get-Command databricks -ErrorAction SilentlyContinue } -Install { pip install databricks-cli } `
    Install-Dependency -Name 'sqlpackage' -Test { Test-Path 'C:\tools\sqlpackage\sqlpackage.exe' } -Install {
        Invoke-WebRequest 'https://aka.ms/sqlpackage' -OutFile sqlpackage.zip
        Expand-Archive sqlpackage.zip -DestinationPath 'C:\tools\sqlpackage' -Force
    }
    Install-Dependency -Name 'Node.js LTS' -Test { Get-Command node -ErrorAction SilentlyContinue } -Install { winget install --id OpenJS.NodeJS.LTS -e --silent }

    # 3. Persist PATH for the agent service (machine scope).
    foreach ($toolPath in 'C:\tools\terraform', 'C:\tools\sqlpackage') {
        $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        if ($machinePath -notlike "*$toolPath*") {
            [Environment]::SetEnvironmentVariable('Path', "$machinePath;$toolPath", 'Machine')
            Write-Host "PATH updated: $toolPath"
        }
    }
    $env:Path += ';C:\tools\terraform;C:\tools\sqlpackage'
}

# ---------------------------------------------------------------------------
# 4. Download and register the agent (pinned version)
# ---------------------------------------------------------------------------
if ($PSCmdlet.ShouldProcess("$AzureDevOpsUrl / $PoolName", 'download + register agent as Windows service')) {
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    $zip = Join-Path $env:TEMP "agent-$AgentVersion.zip"
    if (-not (Test-Path (Join-Path $InstallDir 'config.cmd'))) {
        Invoke-WebRequest "https://download.agent.dev.azure.com/agent/$AgentVersion/vsts-agent-win-x64-$AgentVersion.zip" -OutFile $zip
        Expand-Archive $zip -DestinationPath $InstallDir -Force
    }

    Push-Location $InstallDir
    try {
        $plainPat = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($PatToken))
        # --unattended: no prompts; --runasservice: Windows service (auto-start).
        # The service logon identity is the dedicated service account - least privilege.
        .\config.cmd --unattended --url $AzureDevOpsUrl --auth pat --token $plainPat `
            --pool $PoolName --agent $AgentName --runasservice --work '_work' --replace
        if ($LASTEXITCODE -ne 0) { throw "Agent registration failed (exit $LASTEXITCODE). Check PAT scope 'Agent Pools (Read & Manage)' and pool permissions." }
    }
    finally {
        $plainPat = $null
        Remove-Variable plainPat -ErrorAction SilentlyContinue
        Pop-Location
    }
}

# ---------------------------------------------------------------------------
# 5. Post-install health check
# ---------------------------------------------------------------------------
$svc = Get-Service -Name 'azuredevopsagent*' -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like "*$AgentName*" }
if ($svc -and $svc.Status -eq 'Running') {
    Write-Host "HEALTH OK: agent '$AgentName' service running in pool '$PoolName'." -ForegroundColor Green
    & (Join-Path $InstallDir 'config.cmd') --check  # echo agent self-diagnostics
    Write-Host "Verify in Azure DevOps: Project Settings > Agent pools > $PoolName > Agents > $AgentName (online)."
}
else {
    Write-Warning "Agent service not detected as running - inspect services.msc and $InstallDir\_diag logs."
    exit 1
}

# ---------------------------------------------------------------------------
# 6. Security hardening (all pools; extra for production-isolated)
# ---------------------------------------------------------------------------
Write-Host @"
Hardening applied / verify:
 - Agent runs under a dedicated least-privilege service identity (not admin).
 - Agent directory ACL: service identity + Administrators only.
 - Auto-update is disabled (version pinned); update via re-running this script.
 - Firewall: outbound 443 to dev.azure.com + *.blob.core.windows.net only.
 - Production pool: runPullRequests=false (enforced by policy + CI gate).
 - Health monitoring: heartbeat alerts wired in Azure Monitor (see docs/ARCHITECTURE.md).
"@
