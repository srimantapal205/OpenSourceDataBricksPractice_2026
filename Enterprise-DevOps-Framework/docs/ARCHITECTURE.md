# Architecture - Enterprise DevOps Framework

## 1. End-to-end flow

```
Developer
   -> Azure Repos Git
   -> Pull Request + Code Review (branch protection: 2 reviewers, linked item)
   -> Azure DevOps CI (CI_Validate)
        secret scan | config validation | matrix generation
        terraform fmt/validate/tflint/tfsec | app/SQL/Python validation
   -> Build & Publish IMMUTABLE artifacts (adf-arm, database-dacpac,
        powerbi-pbip, app-package, databricks-bundle, terraform-plan)
   -> Deploy DEV  (automatic)
   -> Deploy INT  (automatic after DEV validation)
   -> Deploy UAT  (QA approval on env-uat)
   -> Deploy PRD  (technical + business approval, separation of duties,
                   change ticket required)
   -> Smoke testing (config: environments.<env>.gates)
   -> Monitoring & Audit (DeploymentAudit_CL in Log Analytics)
```

## 2. The single-config principle

`framework-config.yaml` is the only place where the platform is described.
Everything else is a consumer:

| Consumer | What it takes from the config |
| --- | --- |
| `Validate-Config.py` | schema, sequence, cross-refs, PRD pool PR-policy, secret-leak rules |
| `Generate-Matrix.ps1` | env x technology matrix, fan-out stages, tfvars + backend config |
| `azure-pipelines.yml` | validation steps, tool pinning (via config parity check) |
| `deploy-technology.yml` | all job parameters arrive from the generated fan-out |
| `Invoke-Deployment.ps1` | target env, variables, deploy commands, gates, audit fields |
| `Invoke-Rollback.ps1` | per-technology rollback strategy and steps |
| `terraform/` | tfvars JSON + backend config (state container/key per env) |

A **stale-fanout guard** in CI fails the build if `generated/pipeline-stages.yml`
does not match a fresh regeneration from the config - the committed fan-out can
never silently drift.

## 3. Environments & governance

Four isolated environments (DEV, INT, UAT, PRD), each with its own subscription
or resource group, OIDC service connection, Key Vault, Terraform state key and
agent pool. Promotion is structural: the generated stage for each environment
`dependsOn` the previous one, and the immutable artifact is never rebuilt between
stages.

Approval matrix (from `environments.<env>.approvals`):

| Env | Type | Approvers | Extra gates |
| --- | --- | --- | --- |
| DEV | automatic | - | smoke test |
| INT | automatic-after-previous | - | smoke test |
| UAT | manual | QA group (24h timeout) | smoke test |
| PRD | manual | Tech + Business groups (72h), separation of duties | smoke test + change ticket |

Approvals/checks attach to the Azure DevOps **environment objects** (`env-dev` ...
`env-prd`) which the deployment jobs target - the protected-resource level, not
the YAML.

## 4. Agent architecture

| Pool | Workloads | Runs PR code? |
| --- | --- | --- |
| DEV-Windows-Pool | CI + non-PRD deploy | yes (isolated from PRD) |
| INT / UAT-Windows-Pool | non-PRD deploy | no |
| PRD-Windows-Pool | PRD deploy only | **never** (validated by CI gate) |
| Terraform-Pool | CI validation + IaC | no |

Agents are Windows Server 2022, installed by `Install-Agent.ps1` with pinned
tools, machine-scoped PATH, Windows service registration, health checks, and
least-privilege service identity. Untrusted pull-request code never executes on
production agents - enforced by pool policy and the config validator.

## 5. Security architecture

* **Entra Workload Identity Federation (OIDC)** for every service connection -
  no client secrets exist anywhere in the platform.
* **Separate plan and apply identities** for Terraform (`security.authentication`).
* **Key Vault per environment** holds runtime secrets (Log Analytics ingestion
  key, SQL auth context); pipelines reference names only.
* **Scanners**: gitleaks (secrets), SonarQube (SAST), dependency/pip/npm audit,
  tfsec + checkov (IaC).
* **Terraform**: only the exact reviewed plan is applied; sensitive outputs are
  masked; state uses Azure AD auth (no storage keys).
* **Branch protection**: 2 reviewers, linked work items, no force push,
  enforced for admins.

## 6. Rollback matrix

| Technology | Strategy (from config) | Mechanism |
| --- | --- | --- |
| Terraform | revert-and-replan | revert commit -> corrective plan -> review -> apply |
| ADF | redeploy-previous-artifact | previous ARM template artifact redeployed |
| Databricks | redeploy-previous-bundle | previous bundle version redeployed |
| SQL | backup-restore-migration | point-in-time restore + down-migrations |
| Power BI | redeploy-previous-artifact | previous semantic model/report artifact |
| Applications | slot-swap-or-previous-package | deployment slot swap / previous immutable package |
| ADLS | versioning-soft-delete-recovery | blob versioning + soft delete + backup |

Non-PRD environments roll back automatically on failure; PRD rollback is always
an explicit human decision (operator runs `Invoke-Rollback.ps1`).

## 7. Monitoring & audit

Every deployment writes a `DeploymentAudit_CL` record to Log Analytics with the
exact fields from `monitoring.auditFields` (pipeline/build/release IDs, commit
SHA, artifact version, environment, technology, identity, approver, start/
completion time, status). Alerts: failed deployment (immediate), rollback
executed (immediate), infrastructure drift (daily). Sources also include
Application Insights, ADO pipeline logs, Entra ID audit logs and Key Vault
diagnostics (wired in `terraform/main.tf`).
