#!/usr/bin/env bash
# destroy-bootstrap.sh - delete the two one-time stacks of the global region: the public subzone (stack zone) and the
# CloudFormation execution role (stack bootstrap). Run it LOCALLY with the owner's AWS credentials, after the destroy
# workflow finished: the workflow cannot delete the stack that holds the role it passes to CloudFormation.
#
# Order:
#   0. refuses to run while any other stack of the demo still exists (run the destroy workflow first);
#   1. checks that the public DNS no longer delegates the subzone: the owner must remove the NS record from the parent
#      zone BEFORE this script (otherwise the delegation would point to a deleted zone). It stops otherwise;
#   2. typed confirmation "delete-bootstrap-aws-multi-region-aurora-failover-active-passive";
#   3. deletes every record of the subzone except SOA and NS (the zone cannot be deleted while it has other records);
#   4. deletes the zone stack, then the bootstrap stack, and waits for each;
#   5. leftover check (lib/leftovers.sh): nothing tagged repo-name=<project> may remain in the primary, secondary and
#      global regions, except KMS keys pending deletion (7-day minimum window). Anything else: non-zero exit.
# Safe to repeat: a missing zone or stack is skipped, a DELETE_FAILED stack is deleted again.
# UNDO:    none (create the stacks again by hand from templates/zone.yaml and templates/bootstrap.yaml, see the README).
# Usage:   AWS_PROFILE=<owner profile> scripts/destroy-bootstrap.sh [--dry-run]
#          [--confirm delete-bootstrap-aws-multi-region-aurora-failover-active-passive]
#          Without --confirm the phrase is typed interactively.
# Needs:   AWS_REGION_PRIMARY AWS_REGION_SECONDARY AWS_REGION_GLOBAL, and the command dig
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
is_dry_run || require_cmds dig
print_context

bootstrap_stack="$(stack_name "${AWS_REGION_GLOBAL}" bootstrap)"
zone_stack="$(stack_name "${AWS_REGION_GLOBAL}" zone)"
log "plan (in this order):"
log "  0. check that no other stack of the demo exists"
log "  1. check that the NS delegation of the subzone is gone from the public DNS"
log "  2. typed confirmation"
log "  3. delete every record of the subzone except SOA and NS"
log "  4. delete stack ${zone_stack}, then stack ${bootstrap_stack}, in ${AWS_REGION_GLOBAL}"
log "  5. leftover check: nothing tagged repo-name=$(leftover_project) may remain (KMS keys pending deletion excepted)"

# Step 0: the other stacks must be gone, or their deletion would lose its execution role.
log "step 0/5: checking that the other stacks of the demo are gone"
others=()
if ! is_dry_run; then
  for region in "${AWS_REGION_PRIMARY}" "${AWS_REGION_SECONDARY}"; do
    for descriptor in api cognito database network edge; do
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
  log "[dry-run] would check the api, cognito, database, network and edge stacks of ${AWS_REGION_PRIMARY} and ${AWS_REGION_SECONDARY} and the dns stack of ${AWS_REGION_GLOBAL}"
fi

# Step 1: the subzone and its id come from the zone stack. Without that stack there is no zone to check or empty.
zone_id=""
zone_name=""
if is_dry_run; then
  zone_id="<hosted-zone-id>"
  zone_name="<subzone-name>"
  log "[dry-run] would read the subzone from the outputs of ${zone_stack} and check with dig that its NS delegation is gone"
elif [[ -n "$(stack_status "${AWS_REGION_GLOBAL}" "${zone_stack}")" ]]; then
  zone_id="$(stack_output "${AWS_REGION_GLOBAL}" "${zone_stack}" HostedZoneId)"
  zone_name="$(aws route53 get-hosted-zone --id "${zone_id}" --query 'HostedZone.Name' --output text)"
  zone_name="${zone_name%.}"
  log "step 1/5: checking that the public DNS no longer delegates ${zone_name}"
  delegation="$(dig +short NS "${zone_name}")"
  if [[ -n "${delegation}" ]]; then
    die "the public DNS still delegates ${zone_name} (name servers: $(tr '\n' ' ' <<<"${delegation}")). Remove the NS record of the subzone from the parent zone first, wait for it to expire (a few minutes), then run this script again."
  fi
  log "the delegation of ${zone_name} is gone"
else
  log "stack ${zone_stack} not found: no subzone to check or empty"
fi

confirm_typed "${CONFIRM_PHRASE}" "This DELETES the subzone and the stacks ${zone_stack} and ${bootstrap_stack} (public zone, execution role) of the DR demo." "${confirm_arg}"

# Step 3: Route 53 refuses to delete a zone that still has records other than SOA and NS.
log "step 3/5: records of the subzone"
if [[ -n "${zone_id}" ]]; then
  if is_dry_run; then
    log "[dry-run] would delete every record of the subzone except SOA and NS (change-resource-record-sets)"
  else
    work="$(mktemp -d)"
    aws route53 list-resource-record-sets --hosted-zone-id "${zone_id}" --output json |
      jq -c '{Changes: [.ResourceRecordSets[] | select(.Type != "SOA" and .Type != "NS") | {Action: "DELETE", ResourceRecordSet: .}]}' >"${work}/delete.json"
    if [[ "$(jq '.Changes | length' "${work}/delete.json")" == "0" ]]; then
      log "no record to delete"
    else
      aws_write route53 change-resource-record-sets --hosted-zone-id "${zone_id}" --change-batch "file://${work}/delete.json" --query 'ChangeInfo.Status' --output text
    fi
    rm -rf "${work}"
  fi
fi

log "step 4/5: zone stack, then bootstrap stack"
EXEC_ROLE_ARN="" # deleted with the owner's own permissions, never through the execution role the bootstrap stack owns
delete_stack "${AWS_REGION_GLOBAL}" "${zone_stack}"
delete_stack "${AWS_REGION_GLOBAL}" "${bootstrap_stack}"

log "step 5/5: leftover check"
rc=0
LEFTOVER_EXPECT_BOOTSTRAP=0 verify_leftovers || rc=$?
if ((rc != 0)); then
  die "the leftover check found resources that should be gone (see the LEFTOVERS lines above)"
fi
log "KMS keys in PendingDeletion / PendingReplicaDeletion disappear by themselves when their window ends (7 to 30 days)"
log "destroy-bootstrap finished"
