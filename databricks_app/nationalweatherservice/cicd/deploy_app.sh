#!/usr/bin/env bash
# Deploys the nationalweatherservice Databricks App from a Git branch via the
# Databricks Apps REST API, then polls until the deployment reaches a terminal state.
#
# Required environment variables:
#   DATABRICKS_HOST   - workspace URL, e.g. https://adb-123.45.azuredatabricks.net
#   DATABRICKS_TOKEN  - PAT or service principal token with permission to deploy the app
#
# Optional (with defaults):
#   APP_NAME             - Databricks app name            (default: nationalweatherservice)
#   BRANCH               - Git branch to deploy            (default: main)
#   SOURCE_CODE_PATH     - app path inside the repository  (default: databricks_app/nationalweatherservice)
#   TIMEOUT_SECONDS      - max wait for a terminal state   (default: 900)
#   POLL_INTERVAL_SECONDS - seconds between status polls   (default: 15)

set -euo pipefail

APP_NAME="${APP_NAME:-nationalweatherservice}"
BRANCH="${BRANCH:-main}"
SOURCE_CODE_PATH="${SOURCE_CODE_PATH:-databricks_app/nationalweatherservice}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-900}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-15}"

: "${DATABRICKS_HOST:?DATABRICKS_HOST is required (e.g. https://adb-123.45.azuredatabricks.net)}"
: "${DATABRICKS_TOKEN:?DATABRICKS_TOKEN is required}"

auth=(-H "Authorization: Bearer ${DATABRICKS_TOKEN}" -H "Content-Type: application/json")

# curl helper that prints "<body>\n<http_status>" so HTTP errors keep their message.
http() {
  local method="$1" url="$2" data="${3:-}"
  if [ -n "${data}" ]; then
    curl -sS -X "${method}" "${auth[@]}" "${url}" -d "${data}" -w '\n%{http_code}'
  else
    curl -sS -X "${method}" "${auth[@]}" "${url}" -w '\n%{http_code}'
  fi
}

split_response() {
  # Sets REPLY_BODY and REPLY_CODE from a "<body>\n<code>" string.
  REPLY_BODY="$(printf '%s' "$1" | sed '$d')"
  REPLY_CODE="$(printf '%s' "$1" | tail -n 1)"
}

fail() {
  echo "ERROR: $1" >&2
  [ -n "${2:-}" ] && printf '%s\n' "${2}" >&2
  exit 1
}

echo "==> Creating deployment for app '${APP_NAME}' (branch: ${BRANCH}, path: ${SOURCE_CODE_PATH})"

response="$(http POST "${DATABRICKS_HOST}/api/2.0/apps/${APP_NAME}/deployments" \
  "{\"git_source\":{\"branch\":\"${BRANCH}\",\"source_code_path\":\"${SOURCE_CODE_PATH}\"}}")"
split_response "${response}"
[ "${REPLY_CODE}" = "200" ] || fail "deployment creation failed with HTTP ${REPLY_CODE}." "${REPLY_BODY}"

deployment_id="$(printf '%s' "${REPLY_BODY}" | jq -r '.deployment_id // empty')"
[ -n "${deployment_id}" ] || fail "Databricks did not return a deployment_id." "${REPLY_BODY}"
echo "==> Deployment created: ${deployment_id}"

deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))
while :; do
  sleep "${POLL_INTERVAL_SECONDS}"

  response="$(http GET "${DATABRICKS_HOST}/api/2.0/apps/${APP_NAME}/deployments/${deployment_id}")"
  split_response "${response}"
  [ "${REPLY_CODE}" = "200" ] || fail "status check failed with HTTP ${REPLY_CODE}." "${REPLY_BODY}"

  state="$(printf '%s' "${REPLY_BODY}" | jq -r '.status.state // "UNKNOWN"')"
  message="$(printf '%s' "${REPLY_BODY}" | jq -r '.status.message // ""')"
  echo "    state: ${state}${message:+ (${message})}"

  case "${state}" in
    SUCCEEDED)
      echo "==> Deployment ${deployment_id} succeeded."
      exit 0
      ;;
    FAILED|CANCELLED)
      fail "deployment ${deployment_id} ended in state ${state}." "${REPLY_BODY}"
      ;;
  esac

  if [ "$(date +%s)" -ge "${deadline}" ]; then
    fail "timed out after ${TIMEOUT_SECONDS}s waiting for deployment ${deployment_id} (last state: ${state})."
  fi
done
