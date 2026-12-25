# CI/CD — National Weather Service Databricks App

Auto-deploys the `nationalweatherservice` Databricks App whenever code is pushed
to the `main` branch of `OpenSourceDataBricksPractice_2026`.

## How it works

- `.github/workflows/deploy-nationalweatherservice.yml` (repo root) triggers on
  every push to `main` (and manual runs via `workflow_dispatch`).
- The workflow runs `cicd/deploy_app.sh`, which calls the Databricks Apps REST API:
  - `POST /api/2.0/apps/nationalweatherservice/deployments` with
    `git_source: { branch: main, source_code_path: databricks_app/nationalweatherservice }`
  - then polls the deployment until it reports `SUCCEEDED`, `FAILED`, or `CANCELLED`.
- Deploys always resolve the branch from GitHub, so the workflow does not upload
  files; it only tells Databricks to deploy the latest `main`.

## One-time setup (required)

The workflow needs credentials to reach Databricks. Add the following
**repository
secrets** in GitHub (Settings → Secrets and variables → Actions → New repository secret):

| Secret                  | Value                                                                 |
| ----------------------- | --------------------------------------------------------------------- |
| `DATABRICKS_HOST`       | Workspace URL, e.g. `https://adb-123.45.azuredatabricks.net`           |
| `DATABRICKS_TOKEN`      | Databricks PAT or OAuth service-principal token (see below)           |
| `DATABRICKS_INT_HOST`   | INT workspace URL: `https://dbc-e58a1152-f5bc.cloud.databricks.com`   |
| `DATABRICKS_INT_TOKEN`  | PAT or service-principal token created in the **INT workspace** (below) |

For `DATABRICKS_TOKEN`, the token's owner (you or a service principal) must be
able to deploy this app — grant the app's **CAN MANAGE** permission to that
principal in Databricks (Workspace → Apps → nationalweatherservice → Edit permissions).

A service principal is recommended over a personal token:

1. Databricks workspace → Settings → Identity & access → Service principals →
   Add service principal (e.g. `github-actions-nws-app`).
2. Generate an OAuth secret for it (or a PAT owned by it) and use that as
   `DATABRICKS_TOKEN`.
3. Grant it CAN MANAGE on the `nationalweatherservice` app.

## Usage

- Push any change to `main` → the app auto-deploys; watch the Actions tab in GitHub.
- Manual deploy: GitHub → Actions → “Deploy National Weather Service Databricks App”
  → Run workflow.
- Deploy a different branch locally: `BRANCH=mybranch bash databricks_app/nationalweatherservice/cicd/deploy_app.sh`
  (with `DATABRICKS_HOST` and `DATABRICKS_TOKEN` exported).

## INT workspace deploy

A second job, `deploy-int`, deploys the same Git source to the
`nationalweatherservice` app in the INT workspace
(`https://dbc-e58a1152-f5bc.cloud.databricks.com`) on every push to `main`.

- It uses the `DATABRICKS_INT_HOST` and `DATABRICKS_INT_TOKEN` secrets.
- The INT token's owner must have **CAN MANAGE** on the `nationalweatherservice`
  app in the INT workspace (its creator does — grant it to a service principal
  otherwise).
- Until both INT secrets are set, the job skips with a notice and stays green;
  the Dev deploy is never blocked by INT configuration.

## Notes

- Only `backend/app.py` and `backend/app_logging.py` are required by `app.yaml`;
  deleting them crashes the app at startup (this has happened before).
- The workflow uses `concurrency` to queue deployments so two pushes never
  deploy in parallel; a queued run deploys the latest `main` head anyway.
- To deploy only when the app folder changes, add a `paths:` filter for
  `databricks_app/nationalweatherservice/**` under `on.push`.
