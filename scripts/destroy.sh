#!/usr/bin/env bash
# destroy.sh - remove everything the demo created, in a safe order.
#
# Order (see ADR 0017 for the Cognito part):
#   0. typed confirmation "destroy-aws-multi-region-aurora-failover-active-passive";
#   1. FIRST, confirmed separately ("disable-deletion-protection"): deletion protection off on both clusters and on the
#      global cluster (CLI; the stacks keep DeletionProtection=true on purpose so that nothing else can delete them);
#   2. dns stack, 3. api stacks (both regions at once), then the cognito stacks, in this order:
#        a. the primary stack is UPDATED through CloudFormation with UserPoolDeletionProtection=INACTIVE (all other parameters
#           kept; a direct UpdateUserPool call would overwrite the KMS key configuration and fail),
#        b. replica attachment INACTIVE (update of the us-west-2 stack), c. delete the replica stack (us-west-2),
#        d. delete the primary stack (us-east-2): Cognito needs the replica-region KMS key ENABLED to remove the pool replica,
#           which is why both keys carry DeletionPolicy Retain and CloudFormation never schedules them,
#        e. only then both retained keys are scheduled for deletion with the 7-day minimum window, replica before primary
#           (their ARNs are read before the stacks go; on a rerun they are found again by alias and tags);
#   4. read the LIVE roles (never assume the primary region is the writer), detach EVERY member of the global
#      cluster with remove-from-global-cluster, non-writers first, the writer last (the global cluster must be empty to
#      be deleted; roles may have swapped during drills);
#   5. per data region the database stack (FINAL SNAPSHOT, DeletionPolicy Snapshot) and then its network stack, both
#      regions at once once every member is detached (still attached: one region after the other, former secondary first);
#      when step 6 is selected in the same run, the edge stack is deleted at the same time. Then the final cluster snapshots
#      those stacks created (identifier starts with the database stack name, both regions) are DELETED, unless
#      --keep-final-snapshots is given;
#   6. edge: the dashboard and banking buckets are both emptied INCLUDING every version and delete marker, then the stack is deleted;
#   7. the SAM artifacts of this project are deleted from the account baseline buckets of the two data regions (both at
#      once): only the objects under the prefix <api stack name>/, never the buckets;
#   8. leftover check (lib/leftovers.sh): everything tagged repo-name=<project> in the three regions must be gone, except KMS
#      keys pending deletion and the resources of the global zone and bootstrap stacks; anything else makes the script exit non-zero.
# The zone stack (public subzone) and the bootstrap stack (execution role) of the global region are NOT deleted: the owner
# removes the NS record from the parent zone first and then runs scripts/destroy-bootstrap.sh locally with the owner's
# credentials (AWS_PROFILE).
#
# Safe to repeat from any partial state: missing stacks are skipped, a DELETE_FAILED stack is deleted again, retained keys
# and final snapshots are found again. A stack that fails to delete is reported and the script stops (it never forces).
# Lambda network interfaces can delay the deletion of the VPC for some minutes: rerun if needed.
# UNDO:    none. The final snapshots were the only way back and they are deleted by default (pass --keep-final-snapshots to keep
#          them; their KMS key is deleted after 30 days, so they are usable for 30 days at most, and they stay tagged: delete them
#          by hand with the commands step 8 prints, otherwise the leftover check reports them as kept on purpose).
# Usage:   scripts/destroy.sh [--dry-run] [--confirm destroy-aws-multi-region-aurora-failover-active-passive] [--confirm-deletion-protection disable-deletion-protection]
#          [--eni-wait-seconds N] [--steps 1-8] [--keep-final-snapshots]
#          Without the --confirm flags the phrases are typed interactively. The workflow passes them as flags.
#          --steps limits the run to some of the eight steps (for example 1-3, 4-6, 7-8 or 4): the workflow runs
#          them in three groups because the deploy role session lasts one hour. Every group re-reads the live state.
#          --keep-final-snapshots must be given to every group (steps 5 and 8 read it).
# Needs:   AWS_REGION_PRIMARY AWS_REGION_SECONDARY AWS_REGION_GLOBAL (optional: HOSTED_ZONE_ID to list ACM records)
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/dr.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dr.sh"
# shellcheck source=lib/leftovers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/leftovers.sh"

readonly CONFIRM_PHRASE="destroy-aws-multi-region-aurora-failover-active-passive"
readonly PROTECTION_PHRASE="disable-deletion-protection"
confirm_arg=""
protection_arg=""
eni_wait=180
eni_wait_given=0
steps_arg="1-8"
keep_snapshots=0
while (($# > 0)); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --confirm)
      shift
      confirm_arg="${1:-}"
      ;;
    --confirm-deletion-protection)
      shift
      protection_arg="${1:-}"
      ;;
    --eni-wait-seconds)
      shift
      eni_wait="${1:-}"
      eni_wait_given=1
      ;;
    --steps)
      shift
      steps_arg="${1:-}"
      ;;
    --keep-final-snapshots) keep_snapshots=1 ;;
    -h | --help)
      sed -n '2,/^set -euo pipefail/{/^set -euo/!p;}' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done
[[ "${eni_wait}" =~ ^[0-9]+$ ]] || die "--eni-wait-seconds must be a number"

# Step selection: "N", "N-M" or a comma list of those.
declare -A selected=()
IFS=',' read -r -a step_specs <<<"${steps_arg}"
for spec in "${step_specs[@]}"; do
  if [[ "${spec}" =~ ^([1-8])-([1-8])$ && "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ]]; then
    for ((n = BASH_REMATCH[1]; n <= BASH_REMATCH[2]; n++)); do selected["${n}"]=1; done
  elif [[ "${spec}" =~ ^[1-8]$ ]]; then
    selected["${spec}"]=1
  else
    die "--steps must be a step number 1-8, a range such as 1-3, or a comma list"
  fi
done
want_step() { [[ -n "${selected[$1]:-}" ]]; }

dr_load_config
print_context

EXEC_ROLE_ARN=""
api_deleted=0
declare -a all_regions=("${AWS_REGION_PRIMARY}" "${AWS_REGION_SECONDARY}")

log "plan (in this order):"
log "  1. disable deletion protection on both clusters and the global cluster (separate confirmation)"
log "  2. delete stack $(stack_name "${AWS_REGION_GLOBAL}" dns)"
log "  3. delete stacks $(stack_name "${AWS_REGION_PRIMARY}" api) and $(stack_name "${AWS_REGION_SECONDARY}" api), then the cognito stacks: pool deletion protection off (stack update), replica attachment INACTIVE, delete $(stack_name "${AWS_REGION_SECONDARY}" cognito) before $(stack_name "${AWS_REGION_PRIMARY}" cognito), then schedule both retained KMS keys (7 days, replica first)"
log "  4. read live roles, detach every global cluster member (non-writers first, writer last)"
if ((keep_snapshots == 1)); then
  log "  5. delete the database stacks (former secondary first): final snapshots are taken and KEPT (--keep-final-snapshots)"
else
  log "  5. delete the database stacks (former secondary first): final snapshots are taken, then DELETED once the stacks are gone"
fi
log "  6. empty the dashboard and banking buckets (all versions) and delete stack $(stack_name "${AWS_REGION_PRIMARY}" edge)"
log "  7. delete the SAM artifacts of this project (prefix $(stack_name "${AWS_REGION_PRIMARY}" api)/ and $(stack_name "${AWS_REGION_SECONDARY}" api)/) from the baseline buckets; the buckets stay"
log "  8. leftover check: everything tagged repo-name=$(leftover_project) must be gone (KMS keys pending deletion and the global zone and bootstrap stacks are expected); list log groups, secret, ACM records"
log "  the zone and bootstrap stacks of ${AWS_REGION_GLOBAL} are NOT deleted here: remove the NS record from the parent zone, then run scripts/destroy-bootstrap.sh with the owner's credentials"

if ((keep_snapshots == 1)); then
  snapshot_note="The final Aurora cluster snapshots are KEPT (--keep-final-snapshots)."
else
  snapshot_note="The final Aurora cluster snapshots are DELETED too once the databases are gone (default; --keep-final-snapshots keeps them): there is no way back."
fi
log "${snapshot_note}"
confirm_typed "${CONFIRM_PHRASE}" "This DELETES the whole DR demo (databases, API, dashboard and banking sites, DNS records). ${snapshot_note}" "${confirm_arg}"

# Execution role passed to CloudFormation (stored on the stacks anyway; explicit when the bootstrap stack is readable).
if ! is_dry_run; then
  if [[ -n "$(stack_status "${AWS_REGION_GLOBAL}" "$(stack_name "${AWS_REGION_GLOBAL}" bootstrap)")" ]]; then
    EXEC_ROLE_ARN="$(stack_output "${AWS_REGION_GLOBAL}" "$(stack_name "${AWS_REGION_GLOBAL}" bootstrap)" CfnExecRoleArn)"
  fi
fi

# delete_stack REGION STACK is in lib/common.sh (it uses EXEC_ROLE_ARN).

cluster_exists() { # region
  aws rds describe-db-clusters --region "$1" --db-cluster-identifier "$(cluster_identifier "$1")" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------------------------
log "reading the live state of the global cluster (read-only)"
GLOBAL_FOUND=0
if discover_global_cluster soft; then
  GLOBAL_FOUND=1
  print_members
else
  log "no global cluster with the project clusters was found (already detached or never created)"
fi

if want_step 1; then
  log "step 1/8: deletion protection (explicit, confirmed)"
  confirm_typed "${PROTECTION_PHRASE}" "Deletion protection will be switched OFF on both clusters and on the global cluster." "${protection_arg}"
  for region in "${all_regions[@]}"; do
    if is_dry_run || cluster_exists "${region}"; then
      aws_write rds modify-db-cluster --region "${region}" --db-cluster-identifier "$(cluster_identifier "${region}")" \
        --no-deletion-protection --apply-immediately --query 'DBCluster.DeletionProtection' --output text
    else
      log "cluster $(cluster_identifier "${region}") not found in ${region}: skipped"
    fi
  done
  if is_dry_run; then
    aws_write rds modify-global-cluster --region "${AWS_REGION_PRIMARY}" --global-cluster-identifier "<global-cluster-id>" --no-deletion-protection
  elif ((GLOBAL_FOUND == 1)); then
    aws_write rds modify-global-cluster --region "${AWS_REGION_PRIMARY}" --global-cluster-identifier "${GLOBAL_ID}" --no-deletion-protection ||
      aws_write rds modify-global-cluster --region "${AWS_REGION_SECONDARY}" --global-cluster-identifier "${GLOBAL_ID}" --no-deletion-protection
  fi

fi

if want_step 2; then
  log "step 2/8: dns stack"
  delete_stack "${AWS_REGION_GLOBAL}" "$(stack_name "${AWS_REGION_GLOBAL}" dns)"

fi

# Jobs for run_parallel (lib/common.sh): one argument each, independent of each other.
delete_api_region() { delete_stack "$1" "$(stack_name "$1" api)"; }
# delete_data_region REGION ; database stack, then the network stack of the same region (the VPC needs the database gone)
delete_data_region() {
  delete_stack "$1" "$(stack_name "$1" database)"
  delete_stack "$1" "$(stack_name "$1" network)"
}
delete_edge() {
  local kind
  ensure_account
  for kind in "${SITE_BUCKET_DESCRIPTORS[@]}"; do
    log "bucket ${kind}: $(bucket_name "${AWS_REGION_PRIMARY}" "${kind}" | sanitize)"
    empty_bucket "${AWS_REGION_PRIMARY}" "$(bucket_name "${AWS_REGION_PRIMARY}" "${kind}")"
  done
  delete_stack "${AWS_REGION_PRIMARY}" "$(stack_name "${AWS_REGION_PRIMARY}" edge)"
}
# delete_artifacts_region REGION ; the SAM objects of this project in the baseline bucket of the region: only the keys
# under the prefix "<api stack name>/" (the prefix deploy.sh gives to sam deploy), never the bucket itself
delete_artifacts_region() {
  empty_bucket "$1" "$(baseline_bucket "$1")" "$(stack_name "$1" api)/"
}
edge_deleted=0
verify_rc=0

# cognito_key_arns REGION STACK OUTPUT_KEY ; prints the ARNs (one per line) of the Cognito KMS key of REGION: from the stack
# output while the stack exists, from the alias, and from the tags. The key is retained when its stack is deleted but the
# alias is not, so on a rerun after the stack is gone only the tag lookup (Name tag of the key) still finds it.
cognito_key_arns() {
  local region="$1" stack="$2" output="$3" arn rc status
  rc="$(region_code "${region}")"
  status="$(stack_status "${region}" "${stack}")"
  if [[ -n "${status}" ]]; then
    arn="$(stack_output "${region}" "${stack}" "${output}" 2>/dev/null)" || arn=""
    [[ -z "${arn}" ]] || printf '%s\n' "${arn}"
  fi
  arn="$(aws kms describe-key --region "${region}" --key-id "alias/kms-${rc}-drdemo-cognito-${ENV_TYPE}" --query KeyMetadata.Arn --output text 2>/dev/null)" || arn=""
  [[ -z "${arn}" || "${arn}" == "None" ]] || printf '%s\n' "${arn}"
  aws resourcegroupstaggingapi get-resources --region "${region}" --resource-type-filters kms:key \
    --tag-filters "Key=repo-name,Values=$(leftover_project)" "Key=Name,Values=kms-${rc}-drdemo-cognito-${ENV_TYPE}" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null | tr '\t' '\n' || true
}

# schedule_key_deletion REGION ARN ; 7-day minimum window. A key already pending deletion (or gone) is left alone. Fails loudly.
schedule_key_deletion() {
  local region="$1" arn="$2" state
  [[ -n "${arn}" && "${arn}" != "None" ]] || return 0
  state="$(aws kms describe-key --region "${region}" --key-id "${arn}" --query 'KeyMetadata.KeyState' --output text 2>/dev/null)" || state=""
  case "${state}" in
    "") log "KMS key ${arn##*/} not found in ${region}: nothing to schedule" ;;
    PendingDeletion | PendingReplicaDeletion) log "KMS key ${arn##*/} in ${region} is already ${state}" ;;
    *) aws_write kms schedule-key-deletion --region "${region}" --key-id "${arn}" --pending-window-in-days 7 ;;
  esac
}

# cognito_check_updatable REGION STACK ; sets COGNITO_UPDATABLE to 1 when the cognito stack exists and CloudFormation can
# update it, 0 when it is gone or is being deleted / failed to delete (then it is only deleted again). Called as a plain
# statement (no `if`), so that an unreadable stack stops the script instead of being taken for "not found".
COGNITO_UPDATABLE=0
cognito_check_updatable() {
  local status
  COGNITO_UPDATABLE=1
  is_dry_run && return 0
  status="$(stack_status "$1" "$2")"
  case "${status}" in
    "")
      log "stack $2 not found in $1: nothing to update"
      COGNITO_UPDATABLE=0
      ;;
    DELETE_FAILED | DELETE_IN_PROGRESS)
      log "stack $2 in $1 is ${status}: not updated, only deleted again"
      COGNITO_UPDATABLE=0
      if [[ "${status}" == "DELETE_FAILED" && "$1" == "${AWS_REGION_PRIMARY}" ]]; then
        cognito_assert_pool_unprotected "$1" "$2"
      fi
      ;;
  esac
  return 0
}

# cognito_assert_pool_unprotected REGION STACK ; a primary stack in DELETE_FAILED cannot be updated, so if its user pool still has
# DeletionProtection ACTIVE the delete would fail again: stop with the exact manual recovery instead of looping.
cognito_assert_pool_unprotected() {
  local region="$1" stack="$2" pool_id protection
  pool_id="$(aws ssm get-parameter --region "${region}" --name "/drdemo/${ENV_TYPE}/cognito/UserPoolId" --query Parameter.Value --output text 2>/dev/null)" || pool_id=""
  [[ -n "${pool_id}" && "${pool_id}" != "None" ]] || return 0
  protection="$(aws cognito-idp describe-user-pool --region "${region}" --user-pool-id "${pool_id}" --query UserPool.DeletionProtection --output text 2>/dev/null)" || protection=""
  if [[ "${protection}" == "ACTIVE" ]]; then
    warn "stack ${stack} is DELETE_FAILED and its user pool still has DeletionProtection ACTIVE: CloudFormation cannot update a failed-delete stack."
    warn "Manual recovery (owner credentials), then rerun this script:"
    warn "  1. aws kms describe-key --region ${region} --key-id alias/kms-$(region_code "${region}")-drdemo-cognito-${ENV_TYPE} --query KeyMetadata.Arn --output text   (the primary key ARN; if the alias is gone, find it by its Name tag)"
    warn "  2. aws cognito-idp update-user-pool --region ${region} --user-pool-id ${pool_id} --deletion-protection INACTIVE --user-pool-tier ESSENTIALS --key-configuration KeyType=CUSTOMER_MANAGED_KEY,KmsKeyArn=<arn from 1>"
    warn "     (UpdateUserPool resets every setting you do not repeat; the key configuration is mandatory for a replicated pool. Check the exact option spelling with: aws cognito-idp update-user-pool help)"
    die "not retrying a delete that cannot succeed"
  fi
}

# cognito_teardown ; see the header (step 3). Rerun-safe from any partial state.
cognito_teardown() {
  local stack_primary stack_secondary arn
  local -a replica_keys=() primary_keys=()
  stack_primary="$(stack_name "${AWS_REGION_PRIMARY}" cognito)"
  stack_secondary="$(stack_name "${AWS_REGION_SECONDARY}" cognito)"
  # The key ARNs are read BEFORE any stack is deleted.
  if ! is_dry_run; then
    mapfile -t replica_keys < <(cognito_key_arns "${AWS_REGION_SECONDARY}" "${stack_secondary}" ReplicaKmsKeyArn | sort -u)
    mapfile -t primary_keys < <(cognito_key_arns "${AWS_REGION_PRIMARY}" "${stack_primary}" KmsKeyArn | sort -u)
  fi
  cognito_check_updatable "${AWS_REGION_PRIMARY}" "${stack_primary}"
  if ((COGNITO_UPDATABLE == 1)); then
    log "lifting the deletion protection of the Cognito user pool through the stack ${stack_primary}"
    CFN_EXEC_ROLE_ARN="${EXEC_ROLE_ARN}" cognito_stack_set_parameter "${AWS_REGION_PRIMARY}" UserPoolDeletionProtection INACTIVE
  fi
  cognito_check_updatable "${AWS_REGION_SECONDARY}" "${stack_secondary}"
  if ((COGNITO_UPDATABLE == 1)); then
    log "ensuring the Cognito replica regional attachment is INACTIVE in ${AWS_REGION_SECONDARY}"
    CFN_EXEC_ROLE_ARN="${EXEC_ROLE_ARN}" cognito_replica_set_status INACTIVE
  fi
  delete_stack "${AWS_REGION_SECONDARY}" "${stack_secondary}"
  delete_stack "${AWS_REGION_PRIMARY}" "${stack_primary}"
  # Both stacks are gone (the replica was removed while its key was still enabled): schedule the retained keys, replica first.
  if is_dry_run; then
    aws_write kms schedule-key-deletion --region "${AWS_REGION_SECONDARY}" --key-id "<replica-kms-key-id>" --pending-window-in-days 7
    aws_write kms schedule-key-deletion --region "${AWS_REGION_PRIMARY}" --key-id "<primary-kms-key-id>" --pending-window-in-days 7
    return 0
  fi
  ((${#replica_keys[@]} > 0)) || log "no Cognito KMS key found in ${AWS_REGION_SECONDARY} (stack output, alias or tags): nothing to schedule there; the leftover check reports any that remain"
  ((${#primary_keys[@]} > 0)) || log "no Cognito KMS key found in ${AWS_REGION_PRIMARY} (stack output, alias or tags): nothing to schedule there; the leftover check reports any that remain"
  for arn in "${replica_keys[@]}"; do
    schedule_key_deletion "${AWS_REGION_SECONDARY}" "${arn}"
  done
  for arn in "${primary_keys[@]}"; do
    schedule_key_deletion "${AWS_REGION_PRIMARY}" "${arn}"
  done
}

# delete_final_snapshots_region REGION ; deletes the final cluster snapshots of the database stack of REGION (the identifier
# starts with the stack name), once that stack is gone. Fails loudly.
delete_final_snapshots_region() {
  local region="$1" stack prefix listing status id
  local -a ids=()
  stack="$(stack_name "${region}" database)"
  prefix="${stack}-"
  if is_dry_run; then
    log "[dry-run] aws rds describe-db-cluster-snapshots --region ${region} --snapshot-type manual (identifiers starting with ${prefix}), then delete-db-cluster-snapshot for each"
    return 0
  fi
  status="$(stack_status "${region}" "${stack}")"
  if [[ -n "${status}" ]]; then
    warn "stack ${stack} still exists in ${region} (${status}): no final snapshot was deleted there"
    return 0
  fi
  # Only snapshots of this project: identifier starts with the database stack name AND the repo-name tag matches (CopyTagsToSnapshot).
  # shellcheck disable=SC2016  # the backticks are a JMESPath literal, not a command substitution
  listing="$(aws rds describe-db-cluster-snapshots --region "${region}" --snapshot-type manual --output json \
    --query 'DBClusterSnapshots[].{id:DBClusterSnapshotIdentifier,repo:TagList[?Key==`repo-name`].Value|[0]}')"
  mapfile -t ids < <(jq -r --arg p "${prefix}" --arg r "$(leftover_project)" '.[] | select((.id | ascii_downcase | startswith($p)) and .repo == $r) | .id' <<<"${listing}")
  if ((${#ids[@]} == 0)); then
    log "no final cluster snapshot starting with ${prefix} in ${region}"
    return 0
  fi
  for id in "${ids[@]}"; do
    log "deleting final cluster snapshot ${id} in ${region}"
    aws rds wait db-cluster-snapshot-available --region "${region}" --db-cluster-snapshot-identifier "${id}"
    aws_write rds delete-db-cluster-snapshot --region "${region}" --db-cluster-snapshot-identifier "${id}" \
      --query 'DBClusterSnapshot.Status' --output text
    aws rds wait db-cluster-snapshot-deleted --region "${region}" --db-cluster-snapshot-identifier "${id}"
  done
}

if want_step 3; then
  log "step 3/8: api stacks (both regions at once), then cognito stacks (replica before primary)"
  for region in "${all_regions[@]}"; do
    if [[ -n "$(stack_status "${region}" "$(stack_name "${region}" api)")" ]]; then
      api_deleted=1
    fi
  done
  run_parallel "${AWS_REGION_PRIMARY}" delete_api_region "${AWS_REGION_PRIMARY}" \
    "${AWS_REGION_SECONDARY}" delete_api_region "${AWS_REGION_SECONDARY}"

  # Cognito teardown: see cognito_teardown above and the header.
  cognito_teardown
fi

if want_step 4; then
  log "step 4/8: detach every global cluster member (live roles)"
  writer_region="${AWS_REGION_PRIMARY}"
  former_secondary_region="${AWS_REGION_SECONDARY}"
  if is_dry_run; then
    log "[dry-run] would read the live writer with describe-global-clusters, then for each non-writer member:"
    log "[dry-run] aws rds remove-from-global-cluster --region <member region> --global-cluster-identifier <id> --db-cluster-identifier <member arn>"
    log "[dry-run] (wait until the member is gone), then the same for the writer, last"
  elif ((GLOBAL_FOUND == 1)); then
    discover_global_cluster soft || true # fresh roles after step 1
    writer_arn="$(jq -r '[.GlobalClusterMembers[] | select(.IsWriter)] | .[0].DBClusterArn // ""' <<<"${GLOBAL_JSON}")"
    mapfile -t nonwriters < <(jq -r '.GlobalClusterMembers[] | select(.IsWriter | not) | .DBClusterArn' <<<"${GLOBAL_JSON}")
    if [[ -n "${writer_arn}" ]]; then
      writer_region="$(cut -d: -f4 <<<"${writer_arn}")"
    fi
    if [[ "${writer_region}" == "${AWS_REGION_PRIMARY}" ]]; then
      former_secondary_region="${AWS_REGION_SECONDARY}"
    else
      former_secondary_region="${AWS_REGION_PRIMARY}"
    fi
    log "live writer region: ${writer_region} (the original roles may have swapped)"

    # detach_member ARN ; returns 1 when the API refuses
    detach_member() {
      local arn="$1" member_region tries=0
      member_region="$(cut -d: -f4 <<<"${arn}")"
      aws_write rds remove-from-global-cluster --region "${member_region}" --global-cluster-identifier "${GLOBAL_ID}" \
        --db-cluster-identifier "${arn}" || return 1
      while ((tries < 40)); do
        discover_global_cluster soft || return 0 # global cluster already gone
        if [[ "$(member_state "${arn}")" == "absent" ]]; then
          log "  member in ${member_region} detached"
          return 0
        fi
        tries=$((tries + 1))
        sleep 15
      done
      return 1
    }
    for arn in "${nonwriters[@]}"; do
      [[ -n "${arn}" ]] || continue
      detach_member "${arn}" || die "could not detach the non-writer member in $(cut -d: -f4 <<<"${arn}"); nothing else was deleted after this point"
    done
    if [[ -n "${writer_arn}" ]]; then
      log "detaching the writer last, so that the global cluster is empty and can be deleted with its stack"
      detach_member "${writer_arn}" || warn "the writer could not be detached; the stack deletion will show whether CloudFormation can remove the last member"
    fi
  else
    log "no global cluster membership found: nothing to detach"
  fi

fi

if want_step 5; then
  log "step 5/8: database stacks (former secondary first, then the former writer), then the network stacks"
  if (((api_deleted == 1) || (eni_wait_given == 1))) && ((eni_wait > 0)) && ! is_dry_run; then
    log "pausing ${eni_wait} s: Lambda network interfaces of the deleted functions are released asynchronously and can block the VPC deletion"
    sleep "${eni_wait}"
  elif is_dry_run; then
    log "[dry-run] would pause ${eni_wait} s after deleting the api stacks (Lambda network interfaces) before the database stacks"
  fi
  # With both clusters detached (no global cluster holds a project cluster any more) the two regions are independent:
  # each deletes its database and then its network at the same time as the other, and the edge (step 6, when selected)
  # runs alongside. If a member is still attached (the writer could not be detached in step 4), the original order is
  # kept: former secondary first, then the former writer, one after the other.
  if is_dry_run || ! discover_global_cluster soft; then
    data_jobs=("${AWS_REGION_PRIMARY}" delete_data_region "${AWS_REGION_PRIMARY}"
      "${AWS_REGION_SECONDARY}" delete_data_region "${AWS_REGION_SECONDARY}")
    if want_step 6; then
      log "the edge stack (step 6) is deleted at the same time"
      data_jobs+=(edge delete_edge -)
      edge_deleted=1
    fi
    run_parallel "${data_jobs[@]}"
  else
    warn "a cluster is still a member of ${GLOBAL_ID}: deleting the regions one after the other (former secondary first)"
    delete_data_region "${former_secondary_region}"
    delete_data_region "${writer_region}"
  fi

  if ((keep_snapshots == 1)); then
    log "final cluster snapshots kept (--keep-final-snapshots); they stay tagged and usable for 30 days at most"
  else
    for region in "${all_regions[@]}"; do
      delete_final_snapshots_region "${region}"
    done
  fi

fi

if want_step 6; then
  if ((edge_deleted == 1)); then
    log "step 6/8: edge already deleted together with step 5"
  else
    log "step 6/8: edge (dashboard and banking buckets emptied including all versions)"
    delete_edge
  fi

fi

if want_step 7; then
  log "step 7/8: SAM artifacts of this project in the baseline buckets (both data regions at once, objects under the stack-name prefix only)"
  ensure_account
  run_parallel "${AWS_REGION_PRIMARY}" delete_artifacts_region "${AWS_REGION_PRIMARY}" \
    "${AWS_REGION_SECONDARY}" delete_artifacts_region "${AWS_REGION_SECONDARY}"

# ---------------------------------------------------------------------------------------------
fi

if want_step 8; then
  log "step 8/8: leftover check, then items to review by hand (the listings are best effort: a missing permission is only a warning)"
  if is_dry_run; then
    log "[dry-run] would check that the dashboard and banking buckets of ${AWS_REGION_PRIMARY} are gone, list the log groups, the RDS master secret and the ACM validation records, and run the leftover check"
    LEFTOVER_EXPECT_BOOTSTRAP=1 KEEP_FINAL_SNAPSHOTS="${keep_snapshots}" verify_leftovers
  else
    ensure_account soft
    for kind in "${SITE_BUCKET_DESCRIPTORS[@]}"; do
      site_bucket="$(bucket_name "${AWS_REGION_PRIMARY}" "${kind}")"
      if aws s3api head-bucket --region "${AWS_REGION_PRIMARY}" --bucket "${site_bucket}" >/dev/null 2>&1; then
        warn "the ${kind} bucket still exists: $(sanitize <<<"${site_bucket}") (the edge stack was not deleted; rerun step 6)"
      else
        log "-- ${AWS_REGION_PRIMARY}: ${kind} bucket is gone"
      fi
    done
    for region in "${all_regions[@]}"; do
      if ((keep_snapshots == 1)); then
        log "-- ${region}: final cluster snapshots KEPT (usable only until their KMS key is deleted, 30 days)"
        aws rds describe-db-cluster-snapshots --region "${region}" --snapshot-type manual \
          --query "DBClusterSnapshots[?contains(DBClusterSnapshotIdentifier, 'drdemo')].[DBClusterSnapshotIdentifier,Status]" --output text 2>&1 |
          sanitize | while IFS= read -r line; do
          [[ -n "${line}" ]] && log "   ${line%%[[:space:]]*}  delete: aws rds delete-db-cluster-snapshot --region ${region} --db-cluster-snapshot-identifier ${line%%[[:space:]]*}"
        done || warn "could not list snapshots in ${region}"
      fi
      log "-- ${region}: log groups (ones left behind keep their retention; check before deleting, some prefixes are shared)"
      for prefix in "/aws/lambda/fnc-$(region_code "${region}")-drdemo-" "/aws/rds/cluster/rdsc-$(region_code "${region}")-drdemo-" \
        "/aws/apigateway/apig-$(region_code "${region}")-drdemo-" "API-Gateway-Execution-Logs_"; do
        aws logs describe-log-groups --region "${region}" --log-group-name-prefix "${prefix}" --query 'logGroups[].logGroupName' --output text 2>/dev/null |
          tr '\t' '\n' | while IFS= read -r group; do
          [[ -n "${group}" ]] && log "   ${group}  delete: aws logs delete-log-group --region ${region} --log-group-name '${group}'"
        done || true
      done
    done
    log "-- ${AWS_REGION_PRIMARY}: RDS managed master secret (normally removed with the cluster; shows planned deletions too)"
    aws secretsmanager list-secrets --region "${AWS_REGION_PRIMARY}" --include-planned-deletion --filters Key=name,Values=rds!cluster \
      --query 'SecretList[].[Name,DeletedDate]' --output text 2>&1 | sanitize | while IFS= read -r line; do
      [[ -n "${line}" ]] && log "   ${line}"
    done || warn "could not list secrets"
    if [[ -n "${HOSTED_ZONE_ID:-}" ]]; then
      log "-- hosted zone: ACM DNS validation records are not removed by CloudFormation (scripts/destroy-bootstrap.sh deletes every record of the subzone)"
      aws route53 list-resource-record-sets --hosted-zone-id "${HOSTED_ZONE_ID}" \
        --query "ResourceRecordSets[?Type=='CNAME' && contains(ResourceRecords[0].Value, 'acm-validations.aws')].Name" --output text 2>/dev/null |
        tr '\t' '\n' | while IFS= read -r name; do
        [[ -n "${name}" ]] && log "   ${name}"
      done || warn "could not list the hosted zone records"
    fi
    LEFTOVER_EXPECT_BOOTSTRAP=1 KEEP_FINAL_SNAPSHOTS="${keep_snapshots}" verify_leftovers || verify_rc=$?
  fi
fi

log "manual items that remain:"
log "  - the NS record of the subzone in the parent zone: the owner removes it BEFORE the next item"
log "  - stacks $(stack_name "${AWS_REGION_GLOBAL}" zone) and $(stack_name "${AWS_REGION_GLOBAL}" bootstrap) in ${AWS_REGION_GLOBAL} (public subzone, execution role): run scripts/destroy-bootstrap.sh locally with the owner's credentials (AWS_PROFILE)"
log "  - KMS keys in PendingDeletion / PendingReplicaDeletion (the two Cognito keys and the database keys): they disappear by themselves when the window ends (7 to 30 days); nothing to do"
log "  - API Gateway account setting of ${AWS_REGION_PRIMARY} and ${AWS_REGION_SECONDARY}: kept on purpose (it belongs to the account baseline, repository nubesegura-accounts-baseline, and other APIs of the account use it)"
log "  - the GitHub variables and secrets of the dev environment, if the demo is over"
if ((verify_rc != 0)); then
  die "the leftover check found resources that should be gone (see the LEFTOVERS lines above): delete them, or rerun the matching step, and run the check again with --steps 8"
fi
log "destroy finished"
