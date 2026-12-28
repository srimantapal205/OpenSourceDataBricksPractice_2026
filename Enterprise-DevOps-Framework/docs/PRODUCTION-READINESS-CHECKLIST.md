# Production Readiness Checklist

Complete every item before enabling PRD in `framework-config.yaml`.

## Security

- [ ] All four service connections use Workload Identity Federation (OIDC) - no client secrets.
- [ ] Separate plan and apply identities for Terraform in PRD.
- [ ] Every environment Key Vault exists with RBAC authorization + purge protection (PRD).
- [ ] gitleaks, tfsec/checkov, SAST and dependency scanning all pass in CI_Validate.
- [ ] Branch protection active: 2 reviewers, linked work item, no force push, enforced for admins.
- [ ] No secrets anywhere in YAML, scripts, or Terraform code (validator green).
- [ ] All `<PLACEHOLDER>` values in `framework-config.yaml` replaced with real values.

## Agents

- [ ] Each pool in the config has >= minAgents online agents (Install-Agent.ps1 health check green).
- [ ] PRD-Windows-Pool isolated: no PR triggers, restricted egress, hardened ACLs.
- [ ] Agent service runs under the dedicated least-privilege identity (not admin).
- [ ] Tool versions pinned and identical across pools (Terraform 1.9.5, PS7, Python 3.12).
- [ ] Agent heartbeat alerts wired in Azure Monitor.

## Governance

- [ ] ADO environments env-dev/env-int/env-uat/env-prd exist.
- [ ] UAT approvals: QA group configured on env-uat with 24h timeout.
- [ ] PRD approvals: tech + business groups, separation of duties, 72h timeout.
- [ ] PRD gates: changeTicketRequired enforced by the release process.

## Deployment

- [ ] Full DEV -> INT -> UAT promotion succeeded with the immutable artifact.
- [ ] Terraform: apply uses the exact reviewed plan artifact (never re-plans).
- [ ] Terraform state: per-environment keys, AAD auth, no storage keys.
- [ ] Smoke tests configured and passing for every technology in every environment.
- [ ] A rollback drill executed for EVERY technology in UAT (scripts/Invoke-Rollback.ps1).
- [ ] SQL pre-deploy backups taken before every PRD publish.
- [ ] Deployment slots (staging) configured for PRD application deployments.

## Monitoring & audit

- [ ] DeploymentAudit_CL table receiving records with all `monitoring.auditFields`.
- [ ] Alerts live: failed deployment (immediate), rollback (immediate), drift (daily).
- [ ] Entra ID audit + Key Vault diagnostics flowing to Log Analytics.
- [ ] Retention >= auditRetentionDays (400) on the PRD workspace.

## Runbook - Terraform state recovery

1. `terraform force-unlock <LOCK_ID>` if a stale lease blocks the state blob.
2. If state is corrupt: restore the `tfstate` blob from Azure Storage soft
   delete / versioning (state container: `tfstate`).
3. Re-run `terraform plan -detailed-exitcode` - if exit code 2, reconcile drift
   with a corrective plan before the next release.

## Sign-off

- [ ] Platform engineering reviewed this checklist.
- [ ] Security team signed off.
- [ ] Change record raised and approved for first PRD enablement.
