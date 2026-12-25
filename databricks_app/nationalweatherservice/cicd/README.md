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

Credentials live in GitHub **environments** (Settings → Environments → Dev / INT),
not repository-level secrets. Each job declares its environment, so the same
names resolve per workspace:

| Environment | Variable (plain)                                       | Secret (protected)                                       |
| ----------- | ------------------------------------------------------ | -------------------------------------------------------- |
| `Dev`       | `DATABRICKS_HOST` = Dev workspace URL                   | `DATABRICKS_TOKEN` = Databricks PAT or OAuth SP token     |
| `INT`       | `DATABRICKS_HOST` = `https://dbc-e58a1152-f5bc.cloud.databricks.com` | `DATABRICKS_TOKEN` = PAT created in the **INT workspace** |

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

- It reads the `INT` environment's `DATABRICKS_HOST` variable and
  `DATABRICKS_TOKEN` secret (same names as Dev).
- The INT token's owner must have **CAN MANAGE** on the `nationalweatherservice`
  app in the INT workspace (its creator does — grant it to a service principal
  otherwise).
- `deploy-int` has `needs: deploy`, so it starts only after the Dev deploy
  succeeds; the `INT` environment's required-reviewer rule then holds the job
  until someone approves it on the run page (Review deployments).
- Until the INT environment provides both values, the job skips with a notice
  and stays green; the Dev deploy is never blocked by INT configuration.

## Notifications

Slack messages are posted at three points: when the Dev deploy succeeds, when
the INT deploy is awaiting reviewer approval, and when the INT deploy succeeds.
The optional SMTP email covers only the approval-pending point.

`SLACK_WEBHOOK_URL` must be readable by both jobs: add it to the `Dev` **and**
`INT` environments (same value), or store it once as a repository-level secret
(Settings → Secrets and variables → Actions), which every job can read. The
email secrets are only needed in the `Dev` environment. Every channel
self-skips when its secrets are absent:

| Secret                | Purpose                                                       |
| --------------------- | ------------------------------------------------------------- |
| `SLACK_WEBHOOK_URL`   | Slack Incoming Webhook URL (Slack → Apps → Incoming Webhooks); Dev + INT environments or repository-level |
| `MAIL_SERVER_ADDRESS` | SMTP host, e.g. `smtp.gmail.com`                              |
| `MAIL_SERVER_PORT`    | SMTP port, e.g. `465` (TLS) or `587` (STARTTLS)               |
| `MAIL_USERNAME`       | SMTP username (the sending mailbox)                           |
| `MAIL_PASSWORD`       | SMTP password / app password                                  |
| `MAIL_TO`             | Recipient address                                             |
| `MAIL_FROM`           | Optional sender address (falls back to `MAIL_USERNAME`)       |

Notification steps run with `continue-on-error`, so an outage in either
channel can never fail the deployment itself.

## Notes

- Only `backend/app.py` and `backend/app_logging.py` are required by `app.yaml`;
  deleting them crashes the app at startup (this has happened before).
- The workflow uses `concurrency` to queue deployments so two pushes never
  deploy in parallel; a queued run deploys the latest `main` head anyway.
- To deploy only when the app folder changes, add a `paths:` filter for
  `databricks_app/nationalweatherservice/**` under `on.push`.
