#!/usr/bin/env bash
# sync-github-env.sh - Synchronize GitHub Environment variables and secrets from local dev.env
#
# Reads .github/workflows-local/dev.env and uses the GitHub CLI (gh) to populate
# or update variables and secrets in the target GitHub Environment ("dev" by default).
#
# Prerequisites:
#   - GitHub CLI (gh) authenticated (e.g. gh auth status)
#   - .github/workflows-local/dev.env populated locally
#
# Usage:
#   bash scripts/sync-github-env.sh [--env dev] [--repo owner/repo] [--dry-run]
set -euo pipefail

ENV_NAME="dev"
REPO_ARG=""
DRY_RUN=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${REPO_ROOT}/.github/workflows-local/dev.env"

while (($# > 0)); do
  case "$1" in
    --env)
      shift
      ENV_NAME="${1:-dev}"
      ;;
    --repo)
      shift
      REPO_ARG="${1:-}"
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      sed -n '2,/^set -euo pipefail/{/^set -euo/!p;}' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
  shift
done

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Error: Local environment file not found: ${ENV_FILE}" >&2
  echo "Copy .github/workflows-local/config.example.env to ${ENV_FILE} and fill in the values." >&2
  exit 1
fi

GH_CMD=(gh)
if [[ -n "${REPO_ARG}" ]]; then
  GH_CMD+=(--repo "${REPO_ARG}")
fi

echo "Loading configuration from ${ENV_FILE}..."
# Read KEY=VALUE ignoring comments and empty lines without eval
while IFS='=' read -r key value || [[ -n "${key}" ]]; do
  # Trim whitespace
  key="$(echo "${key}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  value="$(echo "${value}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "${key}" || "${key}" =~ ^# ]] && continue
  
  # Remove optional surrounding quotes
  value="${value%\"}"
  value="${value#\"}"
  value="${value%\'}"
  value="${value#\'}"
  
  export "${key}=${value}"
done < "${ENV_FILE}"

echo "Syncing variables to GitHub Environment '${ENV_NAME}'..."

VARIABLES=(
  "API_DOMAIN_NAME"
  "AWS_REGION_GLOBAL"
  "AWS_REGION_PRIMARY"
  "AWS_REGION_SECONDARY"
  "DB_INSTANCE_CLASS"
  "ENGINE_VERSION"
  "HOSTED_ZONE_ID"
  "ALERT_EMAIL"
)

for var in "${VARIABLES[@]}"; do
  val="${!var:-}"
  if [[ -n "${val}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[DRY-RUN] Would set variable: ${var}=${val}"
    else
      echo "Setting variable: ${var}..."
      "${GH_CMD[@]}" variable set "${var}" --env "${ENV_NAME}" --body "${val}"
    fi
  else
    echo "Skipping empty variable: ${var}"
  fi
done

# AWS_ROLE_ARN (the account baseline deploy role) is never read from the local file. The secret is created once with the
# sentinel REPLACE_ME; the owner replaces it with the real role ARN in GitHub. An existing secret is never overwritten.
# The first step of the deploy workflow stops while the value is still REPLACE_ME.
if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "[DRY-RUN] Would create secret AWS_ROLE_ARN=REPLACE_ME if it does not exist yet"
else
  # A failed listing (no permission, no network, unknown Environment) must stop the script: it must not be read as
  # "the secret is missing", because the next step would then overwrite the owner's real value.
  secret_list="$("${GH_CMD[@]}" secret list --env "${ENV_NAME}")" || {
    echo "Error: could not list the secrets of the GitHub Environment '${ENV_NAME}' (gh secret list failed)." >&2
    exit 1
  }
  if cut -f1 <<<"${secret_list}" | grep -qx "AWS_ROLE_ARN"; then
    echo "Secret AWS_ROLE_ARN already exists: left unchanged."
  else
    echo "Creating secret AWS_ROLE_ARN with the value REPLACE_ME (replace it with the baseline deploy role ARN)..."
    echo "REPLACE_ME" | "${GH_CMD[@]}" secret set AWS_ROLE_ARN --env "${ENV_NAME}"
  fi
fi

echo "Done! GitHub Environment '${ENV_NAME}' configuration updated."

