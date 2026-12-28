# Enterprise Azure DevOps CI/CD Automation Framework

Production-grade, reusable, **config-driven** CI/CD platform for Azure DevOps.
Supports multi-technology deployments (Infrastructure, Data Engineering,
Database, BI, Applications), Terraform IaC, security validation, environment
governance, approvals, monitoring and rollback - all driven by **ONE config
file**.

> **The one rule of this framework: you only ever edit `framework-config.yaml`.**
> Environments, agent pools, technologies, approvals, security and monitoring
> are all data - the pipeline, templates and scripts consume that data.

## How "single-config dynamic" works

```
                     framework-config.yaml   (single source of truth)
                              |
        +---------------------+---------------------+
        |                     |                     |
Validate-Config.py    Generate-Matrix.ps1      Generate-TfVars.ps1
  (schema, x-refs,     (deployment-matrix.json,   (tfvars + backend
   secret-leak gates)   generated/pipeline-        config per env)
                        stages.yml fan-out)
        |                     |                     |
        |          azure-pipelines.yml            terraform/
        |            includes the generated         (OIDC, AAD state,
        |            env x tech stages)              pinned versions)
        |                     |
        |       templates/deploy-technology.yml  (ONE generic job template)
        |                     |
        |       scripts/Invoke-Deployment.ps1    (ONE generic deploy engine)
        |                     |
        |       scripts/Invoke-Rollback.ps1      (ONE generic rollback engine)
```

- Adding a technology = adding one block in the config; the fan-out, pools,
  approvals and rollback wiring appear automatically.
- Adding an environment = adding one block in the config.
- No duplicated deployment logic; no hardcoded environment credentials; the
  immutable artifact is built once and promoted DEV -> INT -> UAT -> PRD.

## Repository layout

```
Enterprise-DevOps-Framework/
  framework-config.yaml          # THE single master config
  azure-pipelines.yml             # root pipeline (no env/tech logic)
  templates/
    deploy-technology.yml         # the only deployment template
  scripts/
    Generate-Matrix.ps1           # config -> matrix + fan-out + tfvars
    Generate-TfVars.ps1            # standalone tfvars generator
    Invoke-Deployment.ps1          # generic deployment engine
    Invoke-Rollback.ps1            # generic rollback engine
    Install-Agent.ps1              # self-hosted agent installer
    Validate-Config.py             # config validator (CI gate)
  terraform/
    backend.tf                    # azurerm backend, OIDC, pinned versions
    variables.tf                  # fed by generated tfvars JSON
    main.tf                        # config-driven landing zone
  generated/                       # committed generated fan-out (auto-checked)
  docs/
    ARCHITECTURE.md
    PRODUCTION-READINESS-CHECKLIST.md
```

## Prerequisites

* Azure DevOps organization + project with Azure Repos Git.
* Self-hosted Windows Server 2022 agents (one or more per pool in the config).
* Entra ID Workload Identity Federation (OIDC) service connections - one per
  environment; **no** client secrets.
* Azure Key Vault per environment; storage account for Terraform state.
* Tools on the Terraform pool: Terraform 1.9.5, PowerShell 7, Python 3.12,
  gitleaks, tflint, tfsec, Azure CLI.

## Installation

1. **Bootstrap the fan-out file** (required once, and after every config change):

   ```powershell
   ./scripts/Generate-Matrix.ps1 -Mode all
   # commits: generated/pipeline-stages.yml + generated/tfvars/*.json
   ```

2. **Install agents** (repeat per pool from the config):

   ```powershell
   ./scripts/Install-Agent.ps1 -PoolName 'DEV-Windows-Pool' -AgentName 'dev-agent-01' `
       -AzureDevOpsUrl 'https://dev.azure.com/<ORG>' -InstallDir 'C:\agents\dev-agent-01' `
       -PatToken (Read-Host -AsSecureString)
   ```

3. **Create service connections** named exactly as in the config
   (`sc-azure-dev`, `sc-azure-int`, ...) using Workload Identity Federation.

4. **Create Azure DevOps environments** named as in the config (`env-dev`, ...)
   and attach the approval policies from `environments.<env>.approvals`.

5. Create the pipeline from `azure-pipelines.yml` and run it.

## Execution & expected outputs

| Step | Command / trigger | Expected output |
| --- | --- | --- |
| Validate config | `python scripts/Validate-Config.py` | `OK: framework-config.yaml is valid (4 environments, 7 technologies, sequence ['dev','int','uat','prd']).` |
| Generate matrix | `./scripts/Generate-Matrix.ps1 -Mode all` | `Config validation passed... Deployment matrix (28 env x technology entries)` |
| Full pipeline | push to `main` | CI_Validate -> Deploy_dev -> Deploy_int -> Deploy_uat -> Deploy_prd, one job per technology |
| Rollback | `./scripts/Invoke-Rollback.ps1 -Environment prd -Technology sql -TargetVersion 20261226-1142 -Reason '...'` | Audited rollback record + restored state |

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `generated/pipeline-stages.yml is stale` | The config changed without regenerating: run `Generate-Matrix.ps1 -Mode pipeline` and commit. |
| `Agent registration failed` | PAT must have **Agent Pools (Read & Manage)** scope; check the pool exists in Project Settings. |
| Terraform `state blob locked` | Another apply is running - wait, or follow state recovery in the checklist. |
| OIDC `AADSTS70021` | Federated credential subject mismatch - re-check the service connection's scope mappings. |
| Approval never prompts | Approvals attach to the **ADO environment object** (`env-uat`...), not the pipeline - verify in Environments > Approvals. |
| Audit record missing | Audit never blocks deployments; check Key Vault `log-analytics-*` secrets and the Log Analytics `DeploymentAudit_CL` table. |

See `docs/ARCHITECTURE.md` for the full architecture and
`docs/PRODUCTION-READINESS-CHECKLIST.md` before enabling PRD.
