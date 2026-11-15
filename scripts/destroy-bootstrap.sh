#!/usr/bin/env bash
# destroy-bootstrap.sh - delete the GLOBAL bootstrap stack of the demo (deploy and CloudFormation execution roles, policies,
# global artifact bucket). Run it LOCALLY with the owner's AWS credentials, after the destroy workflow finished: the
# workflow runs under the role this stack owns, so it cannot delete it.
#
# Order:
#   0. refuses to run while any other stack of the demo still exists (run the destroy workflow first);
#   1. typed confirmation "delete-bootstrap-aws-multi-region-aurora-failover-active-passive";
#   2. the global artifact bucket is emptied INCLUDING every version and delete marker;
#   3. the bootstrap stack of the global region is deleted and the script waits for it;
#   4. leftover check (lib/leftovers.sh): nothing tagged repo-name=<project> may remain in the primary, secondary and
#      global regions, except KMS keys pending deletion (7-day minimum window). Anything else: non-zero exit.
# Safe to repeat: a missing bucket or stack is skipped, a DELETE_FAILED stack is deleted again.
# UNDO:    none (the roles and the bucket are recreated by applying templates/bootstrap.yaml by hand, see the README).
# Usage:   AWS_PROFILE=<owner profile> scripts/destroy-bootstrap.sh [--dry-run]
#          [--confirm delete-bootstrap-aws-multi-region-aurora-failover-active-passive]
#          Without --confirm the phrase is typed interactively.
# Needs:   AWS_REGION_PRIMARY AWS_REGION_SECONDARY AWS_REGION_GLOBAL
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/dr.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dr.sh"
# shellcheck source=lib/leftovers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/leftovers.sh"

readonly CONFIRM_PHRASE="delete-bootstrap-aws-multi-region-aurora-failover-active-passive"
confirm_arg=""
while (($# > 0)); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --confirm)
      shift
      confirm_arg="${1:-}"
      ;;
    -h | --help)
      sed -n '2,/^set -euo pipefail/{/^set -euo/!p;}' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

dr_load_config
print_context

bootstrap_stack="$(stack_name "${AWS_REGION_GLOBAL}" bootstrap)"
log "plan (in this order):"
log "  0. check that no other stack of the demo exists"
log "  1. typed confirmation"
log "  2. empty the artifact bucket $(bucket_name "${AWS_REGION_GLOBAL}" artifacts | sanitize) (all versions)"
log "  3. delete stack ${bootstrap_stack} in ${AWS_REGION_GLOBAL}"
log "  4. leftover check: nothing tagged repo-name=$(leftover_project) may remain (KMS keys pending deletion excepted)"

# Step 0: the other stacks must be gone, or their deletion would lose its execution role.
log "step 0/4: checking that the other stacks of the demo are gone"
others=()
if ! is_dry_run; then
  for region in "${AWS_REGION_PRIMARY}" "${AWS_REGION_SECONDARY}"; do
    for descriptor in api cognito database network edge bootstrap; do
      name="$(stack_name "${region}" "${descriptor}")"
      status="$(stack_status "${region}" "${name}")"
      [[ -z "${status}" ]] || others+=("${name} (${region}, ${status})")
    done
  done
  name="$(stack_name "${AWS_REGION_GLOBAL}" dns)"
  status="$(stack_status "${AWS_REGION_GLOBAL}" "${name}")"
  [[ -z "${status}" ]] || others+=("${name} (${AWS_REGION_GLOBAL}, ${status})")
  if ((${#others[@]} > 0)); then
    printf '  %s\n' "${others[@]}" >&2
    die "the stacks above still exist: run the destroy workflow (or scripts/destroy.sh) first"
  fi
else
  log "[dry-run] would check the api, cognito, database, network, edge and bootstrap stacks of ${AWS_REGION_PRIMARY} and ${AWS_REGION_SECONDARY} and the dns stack of ${AWS_REGION_GLOBAL}"
fi

confirm_typed "${CONFIRM_PHRASE}" "This DELETES the global bootstrap stack ${bootstrap_stack} (roles, policies, artifact bucket) of the DR demo." "${confirm_arg}"

log "step 2/4: artifact bucket"
ensure_account
empty_bucket "${AWS_REGION_GLOBAL}" "$(bucket_name "${AWS_REGION_GLOBAL}" artifacts)"

log "step 3/4: bootstrap stack"
EXEC_ROLE_ARN="" # deleted with the owner's own permissions, never through the execution role this stack owns
delete_stack "${AWS_REGION_GLOBAL}" "${bootstrap_stack}"

log "step 4/4: leftover check"
rc=0
LEFTOVER_EXPECT_BOOTSTRAP=0 verify_leftovers || rc=$?
if ((rc != 0)); then
  die "the leftover check found resources that should be gone (see the LEFTOVERS lines above)"
fi
log "KMS keys in PendingDeletion / PendingReplicaDeletion disappear by themselves when their window ends (7 to 30 days)"
log "destroy-bootstrap finished"
