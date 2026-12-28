<#
.SYNOPSIS
    Standalone tfvars generator - converts framework-config.yaml environments
    into Terraform tfvars JSON + backend config JSON.

.DESCRIPTION
    Thin wrapper over Generate-Matrix.ps1 -Mode tfvars so developers can
    generate tfvars locally without producing the full matrix. The pipeline
    calls the same code path, so there is exactly ONE implementation.

.EXAMPLE
    # All environments:
    ./scripts/Generate-TfVars.ps1
    # One environment (after editing its section in the config):
    ./scripts/Generate-TfVars.ps1 -Environment prd
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = "$(Join-Path $PSScriptRoot '..\framework-config.yaml')",
    [string]$Environment,   # optional: limit to one environment
    [string]$OutputDirectory = "$(Join-Path $PSScriptRoot '..\generated\tfvars')"
)

$ErrorActionPreference = 'Stop'

# Delegate to the single implementation in Generate-Matrix.ps1.
$matrix = Join-Path $PSScriptRoot 'Generate-Matrix.ps1'
& $matrix -ConfigFile $ConfigFile -Mode tfvars -OutputDirectory (Split-Path $OutputDirectory -Parent)

if ($Environment) {
    $expected = Join-Path $OutputDirectory "$Environment.tfvars.json"
    if (-not (Test-Path $expected)) {
        Write-Error "Expected tfvars for environment '$Environment' were not generated - is it defined in the config?"
        exit 1
    }
    Write-Host "tfvars ready: $expected"
    Write-Host ""
    Write-Host "Terraform usage:"
    Write-Host "  terraform init -reconfigure -backend-config=`"$($OutputDirectory)\$Environment.backend.json`""
    Write-Host "  terraform plan  -var-file=`"$expected`" -out=$Environment.tfplan"
    Write-Host "  terraform apply $Environment.tfplan   # the exact reviewed plan"
}
exit $LASTEXITCODE
