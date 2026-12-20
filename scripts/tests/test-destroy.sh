#!/usr/bin/env bash
# test-destroy.sh - offline verification of the teardown additions (stub aws on the PATH, no network, no AWS call):
#   1. destroy.sh --dry-run: --keep-final-snapshots changes the plan text, nothing calls AWS, the helper flags are known;
#   2. final cluster snapshots: deleted (both regions, only the ones that start with the database stack name) after the
#      database stacks are gone, never while the stack still exists, kept with --keep-final-snapshots;
#   3. leftover check (step 8): KMS keys pending deletion, stale tag entries and the global zone and bootstrap stacks are
#      accepted; any other existing resource makes destroy.sh exit non-zero and be listed;
#   3b. step 7 deletes only the objects under the stack-name prefix of the baseline buckets, never a bucket;
#   4. destroy-bootstrap.sh: refuses while other stacks exist or while the public DNS still delegates the subzone, needs
#      the typed phrase, deletes the subzone records (not SOA/NS), then the zone stack, then the bootstrap stack, and its
#      final check expects NOTHING (a leftover fails it).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin"

cat >"${work}/bin/aws" <<'STUB'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"${STUB_DIR}/calls.log"
region=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[i]}" == "--region" ]] && region="${args[i + 1]}"
done
err() { echo "An error occurred ($1) when calling the operation: $2" >&2; exit 254; }
case "$1 $2" in
  "sts get-caller-identity") printf '123456789012\n' ;;
  "cloudformation describe-stacks")
    stack=""
    for ((i = 0; i < ${#args[@]}; i++)); do
      [[ "${args[i]}" == "--stack-name" ]] && stack="${args[i + 1]}"
    done
    if [[ -n "${STUB_GONE:-}" ]] && grep -qE "${STUB_GONE}" <<<"${stack}"; then err ValidationError "Stack with id ${stack} does not exist"; fi
    if [[ "${stack}" == *"drdemo-bootstrap"* && "${stack}" == *"useast1"* ]] &&
      grep -q "delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-bootstrap-dev" "${STUB_DIR}/calls.log"; then
      err ValidationError "Stack with id ${stack} does not exist"
    fi
    if [[ "$*" == *"StackStatus"* ]]; then
      printf 'CREATE_COMPLETE\n'
    elif [[ "$*" == *"OutputKey=='HostedZoneId'"* ]]; then
      printf 'Z0000000000000\n'
    elif [[ "$*" == *"OutputKey"* ]]; then
      printf 'arn:aws:iam::123456789012:role/iamr-useast1-drdemo-cfnexec-dev\n'
    else
      printf '[]\n'
    fi
    ;;
  "cloudformation delete-stack" | "cloudformation wait" | "cloudformation deploy") exit 0 ;;
  "rds describe-global-clusters") printf '{"GlobalClusters":[]}\n' ;;
  "rds describe-db-cluster-snapshots")
    if [[ "$*" == *"--db-cluster-snapshot-identifier"* ]]; then
      if [[ -n "${STUB_EXISTS:-}" ]] && grep -qE "${STUB_EXISTS}" <<<"$*"; then printf '1\n'; else err DBClusterSnapshotNotFoundFault "gone"; fi
    elif [[ "${region}" == "us-east-2" ]]; then
      printf '[{"id":"stk-useast2-drdemo-database-dev-dbcluster-abc123","repo":"aws-multi-region-aurora-failover-active-passive"},{"id":"stk-useast2-drdemo-database-dev-dbcluster-other","repo":"another-project"},{"id":"manual-drill-snapshot","repo":null}]\n'
    else
      printf '[{"id":"STK-USWEST2-DRDEMO-DATABASE-DEV-DBCLUSTER-def456","repo":"aws-multi-region-aurora-failover-active-passive"}]\n'
    fi
    ;;
  "rds wait" | "rds delete-db-cluster-snapshot") exit 0 ;;
  "resourcegroupstaggingapi get-resources")
    if [[ "$*" == *"--resource-type-filters"* ]]; then
      printf '\n'
    elif [[ -n "${STUB_BAD_TAGS:-}" ]]; then
      printf 'WARNING: not json\n'
    elif [[ -f "${STUB_DIR}/tags-${region}.json" ]]; then
      cat "${STUB_DIR}/tags-${region}.json"
    else
      printf '{"ResourceTagMappingList":[]}\n'
    fi
    ;;
  "kms describe-key")
    if [[ "$*" == *"alias/"* ]]; then err NotFoundException "alias"; fi
    if [[ "$*" == *"pending"* ]]; then printf 'PendingDeletion\n'; else printf 'Enabled\n'; fi
    ;;
  "cognito-idp describe-user-pool") err ResourceNotFoundException "pool" ;;
  "lambda get-function-configuration")
    if [[ -n "${STUB_EXISTS:-}" ]] && grep -qE "${STUB_EXISTS}" <<<"$*"; then printf 'fnc\n'; else err ResourceNotFoundException "fn"; fi
    ;;
  "iam get-role" | "iam get-policy")
    if [[ -n "${STUB_EXISTS:-}" ]] && grep -qE "${STUB_EXISTS}" <<<"$*"; then printf 'role\n'; else err NoSuchEntity "role"; fi
    ;;
  "s3api head-bucket")
    if [[ -n "${STUB_EXISTS:-}" ]] && grep -qE "${STUB_EXISTS}" <<<"$*"; then exit 0; else err 404 "Not Found"; fi
    ;;
  "s3api list-object-versions")
    # the listing is returned until the delete-objects call of that region is logged, then the prefix is empty
    if [[ -n "${STUB_VERSIONS:-}" ]] && ! grep -q "delete-objects --region ${region}" "${STUB_DIR}/calls.log"; then printf '%s\n' "${STUB_VERSIONS}"; else printf '{}\n'; fi
    ;;
  "s3api delete-objects") exit 0 ;;
  "route53 get-hosted-zone")
    if [[ "$*" == *"HostedZone.Name"* ]]; then
      printf 'drdemo.example.com.\n'
    elif [[ -n "${STUB_EXISTS:-}" ]] && grep -qE "${STUB_EXISTS}" <<<"$*"; then
      printf '/hostedzone/Z0000000000000\n'
    else
      err NoSuchHostedZone "zone"
    fi
    ;;
  "route53 list-resource-record-sets")
    printf '{"ResourceRecordSets":[{"Name":"drdemo.example.com.","Type":"SOA"},{"Name":"drdemo.example.com.","Type":"NS"},{"Name":"api.drdemo.example.com.","Type":"A"},{"Name":"_x.drdemo.example.com.","Type":"CNAME"}]}\n'
    ;;
  "route53 change-resource-record-sets") exit 0 ;;
  "logs describe-log-groups" | "secretsmanager list-secrets") printf '\n' ;;
  *)
    echo "stub aws: unexpected call: $*" >&2
    exit 3
    ;;
esac
STUB
chmod +x "${work}/bin/aws"
# dig stub: STUB_DIG_NS lists the name servers that the public DNS still returns for the subzone (empty: delegation gone)
cat >"${work}/bin/dig" <<'STUB'
#!/usr/bin/env bash
[[ -z "${STUB_DIG_NS:-}" ]] || printf '%s\n' "${STUB_DIG_NS}"
STUB
chmod +x "${work}/bin/dig"

export STUB_DIR="${work}"
export PATH="${work}/bin:${PATH}"
export AWS_REGION_PRIMARY=us-east-2 AWS_REGION_SECONDARY=us-west-2 AWS_REGION_GLOBAL=us-east-1
export HOSTED_ZONE_ID=Z0000000000000 GITHUB_REPOSITORY=example/aws-multi-region-aurora-failover-active-passive
unset STUB_GONE STUB_EXISTS

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  failures=$((failures + 1))
}
reset_stub() {
  : >"${work}/calls.log"
  rm -f "${work}"/tags-*.json
  unset STUB_GONE STUB_EXISTS
}
expect_has() { if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi; }
expect_lacks() { if grep -qF -- "$2" <<<"$1"; then fail "$3 (found: $2)"; else pass "$3"; fi; }

CONFIRM=(--confirm destroy-aws-multi-region-aurora-failover-active-passive --confirm-deletion-protection disable-deletion-protection)
destroy() { bash "${REPO_ROOT}/scripts/destroy.sh" "${CONFIRM[@]}" "$@" 2>&1; }
# tags FILE_REGION ARN [STACK_TAG] ... ; writes the tagging API answer of a region
tags_file() {
  local region="$1" entries="" arn stack
  shift
  while (($# > 0)); do
    arn="$1"
    stack="${2:-}"
    shift 2
    entries+="{\"ResourceARN\":\"${arn}\",\"Tags\":[{\"Key\":\"repo-name\",\"Value\":\"aws-multi-region-aurora-failover-active-passive\"}"
    [[ -z "${stack}" ]] || entries+=",{\"Key\":\"aws:cloudformation:stack-name\",\"Value\":\"${stack}\"}"
    entries+="]},"
  done
  printf '{"ResourceTagMappingList":[%s]}\n' "${entries%,}" >"${work}/tags-${region}.json"
}

# 1. dry-run plan and flags
reset_stub
out="$(bash "${REPO_ROOT}/scripts/destroy.sh" --dry-run 2>&1)"
expect_has "${out}" "final snapshots are taken, then DELETED" "default plan: final snapshots deleted"
expect_has "${out}" "leftover check" "plan lists the leftover check"
expect_has "${out}" "snapshots are DELETED too" "the confirmation text says the final snapshots are deleted by default"
expect_has "${out}" "scripts/destroy-bootstrap.sh" "plan points to destroy-bootstrap.sh for the global stack"
out="$(bash "${REPO_ROOT}/scripts/destroy.sh" --dry-run --keep-final-snapshots 2>&1)"
expect_has "${out}" "taken and KEPT (--keep-final-snapshots)" "--keep-final-snapshots changes the plan"
expect_has "${out}" "KEPT (--keep-final-snapshots)." "confirmation text says the snapshots are kept"
expect_lacks "${out}" "delete-db-cluster-snapshot --region" "--keep-final-snapshots: dry-run deletes no snapshot"
out="$(bash "${REPO_ROOT}/scripts/destroy.sh" --dry-run --steps 5 2>&1)"
expect_has "${out}" "delete-db-cluster-snapshot for each" "dry-run step 5 mentions the snapshot deletion"
out="$(bash "${REPO_ROOT}/scripts/destroy-bootstrap.sh" --dry-run 2>&1)"
expect_has "${out}" "delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-bootstrap-dev" "destroy-bootstrap dry-run deletes the global bootstrap stack"
expect_has "${out}" "delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-zone-dev" "destroy-bootstrap dry-run deletes the zone stack"
expect_has "${out}" "delete every record of the subzone except SOA and NS" "destroy-bootstrap dry-run empties the subzone records"
out="$(bash "${REPO_ROOT}/scripts/destroy.sh" --dry-run --steps 7 2>&1)"
expect_has "${out}" "empty all versions and delete markers of s3://bckt-addons-sam-artifacts-org-<account-id>-us-east-2-an/stk-useast2-drdemo-api-dev/" "step 7 dry-run: prefix of the primary region only"
expect_has "${out}" "s3://bckt-addons-sam-artifacts-org-<account-id>-us-west-2-an/stk-uswest2-drdemo-api-dev/" "step 7 dry-run: prefix of the secondary region only"
if [[ ! -s "${work}/calls.log" ]]; then pass "dry-runs made no aws call"; else fail "dry-run called aws: $(cat "${work}/calls.log")"; fi

# 2. final snapshots
reset_stub
export STUB_GONE='drdemo-(database|network)'
out="$(destroy --steps 5 --eni-wait-seconds 0)"
calls="$(cat "${work}/calls.log")"
expect_has "${calls}" "delete-db-cluster-snapshot --region us-east-2 --db-cluster-snapshot-identifier stk-useast2-drdemo-database-dev-dbcluster-abc123" "snapshot of the primary database stack deleted"
expect_has "${calls}" "delete-db-cluster-snapshot --region us-west-2 --db-cluster-snapshot-identifier STK-USWEST2-DRDEMO-DATABASE-DEV-DBCLUSTER-def456" "snapshot of the secondary database stack deleted (case-insensitive prefix)"
expect_lacks "${calls}" "dbcluster-other" "a snapshot with the right prefix but another repo-name tag is not deleted"
expect_lacks "${calls}" "manual-drill-snapshot --query" "a manual snapshot that is not a final snapshot is not deleted"
if grep -c "delete-db-cluster-snapshot" <<<"${calls}" | grep -qx 2; then pass "exactly the two final snapshots are deleted"; else fail "unexpected number of snapshot deletions"; fi

reset_stub
out="$(destroy --steps 5 --eni-wait-seconds 0)"
expect_lacks "$(cat "${work}/calls.log")" "delete-db-cluster-snapshot" "no snapshot is deleted while the database stack still exists"
expect_has "${out}" "still exists" "the guard says why"

reset_stub
out="$(STUB_GONE='drdemo-(database|network)' destroy --steps 5 --eni-wait-seconds 0 --keep-final-snapshots)"
expect_lacks "$(cat "${work}/calls.log")" "delete-db-cluster-snapshot" "--keep-final-snapshots keeps the snapshots"

# 3. leftover check (step 8)
kms_pending="arn:aws:kms:us-east-2:123456789012:key/pending-1111"
kms_west="arn:aws:kms:us-west-2:123456789012:key/pending-2222"
pool="arn:aws:cognito-idp:us-east-2:123456789012:userpool/us-east-2_Stale"
boot_stack="arn:aws:cloudformation:us-east-1:123456789012:stack/stk-useast1-drdemo-bootstrap-dev/11111111"
zone_stack="arn:aws:cloudformation:us-east-1:123456789012:stack/stk-useast1-drdemo-zone-dev/22222222"
zone_arn="arn:aws:route53:::hostedzone/Z0000000000000"
boot_role="arn:aws:iam::123456789012:role/iamr-useast1-drdemo-cfnexec-dev"
reset_stub
tags_file us-east-2 "${kms_pending}" "" "${pool}" ""
tags_file us-west-2 "${kms_west}" ""
tags_file us-east-1 "${boot_stack}" "" "${zone_stack}" "" "${zone_arn}" "" "${boot_role}" stk-useast1-drdemo-bootstrap-dev
export STUB_EXISTS='stack/stk-useast1|Z0000000000000|get-role'
if out="$(destroy --steps 8)"; then pass "workflow check passes with only pending KMS keys, stale entries and the zone and bootstrap stacks left"; else fail "workflow check should pass: ${out}"; fi
expect_has "${out}" "stale tag entries ignored (resource already deleted): 1" "the deleted Cognito pool is ignored as stale"
expect_has "${out}" "expected, pending deletion" "pending KMS keys are reported as expected"
expect_has "${out}" "expected remainder of this run" "the bootstrap stack resources are reported as the expected remainder"
expect_has "${out}" "destroy finished" "destroy finished is printed after a clean check"

tags_file us-east-2 "${kms_pending}" "" "arn:aws:lambda:us-east-2:123456789012:function:fnc-useast2-drdemo-get-health-dev" ""
export STUB_EXISTS='stack/stk-useast1|Z0000000000000|get-role|fnc-useast2-drdemo-get-health'
if out="$(destroy --steps 8)"; then fail "an existing Lambda function must fail the check"; else pass "an existing tagged resource makes destroy.sh exit non-zero"; fi
expect_has "${out}" "LEFTOVERS: 1 resource(s)" "the leftover is counted"
expect_has "${out}" "function:fnc-useast2-drdemo-get-health-dev" "the leftover is listed"
expect_lacks "${out}" "destroy finished" "no 'destroy finished' after a failed check"

# an unparsable listing is never clean
reset_stub
export STUB_BAD_TAGS=1
if out="$(destroy --steps 8)"; then fail "an unparsable tag listing must not pass"; else pass "an unparsable tag listing fails the check"; fi
expect_has "${out}" "the check is NOT clean" "the unreadable region is reported"
unset STUB_BAD_TAGS

# bootstrap resources are NOT accepted by the local script's check, snapshots are accepted only with the keep flag
tags_file us-east-2 "arn:aws:rds:us-east-2:123456789012:cluster-snapshot:stk-useast2-drdemo-database-dev-dbcluster-abc123" ""
tags_file us-east-1
export STUB_EXISTS='cluster-snapshot'
if out="$(destroy --steps 8)"; then fail "a kept-by-mistake snapshot must fail the default check"; else pass "a final snapshot left behind fails the default check"; fi
if out="$(destroy --steps 8 --keep-final-snapshots)"; then pass "--keep-final-snapshots accepts the kept snapshots"; else fail "--keep-final-snapshots should accept the snapshot: ${out}"; fi
unset STUB_EXISTS

# 4. destroy-bootstrap.sh
BOOT=(bash "${REPO_ROOT}/scripts/destroy-bootstrap.sh" --confirm delete-bootstrap-aws-multi-region-aurora-failover-active-passive)
reset_stub
if out="$("${BOOT[@]}" 2>&1)"; then fail "destroy-bootstrap must refuse while other stacks exist"; else pass "destroy-bootstrap refuses while other stacks exist"; fi
expect_has "${out}" "still exist" "the refusal lists the remaining stacks"
expect_lacks "$(cat "${work}/calls.log")" "delete-stack" "nothing is deleted when it refuses"

reset_stub
export STUB_GONE='drdemo-(api|cognito|database|network|edge|dns)|useast2-drdemo-bootstrap|uswest2-drdemo-bootstrap'
if out="$(bash "${REPO_ROOT}/scripts/destroy-bootstrap.sh" --confirm wrong 2>&1)"; then fail "a wrong phrase must stop destroy-bootstrap"; else pass "a wrong phrase stops destroy-bootstrap"; fi
expect_lacks "$(cat "${work}/calls.log")" "delete-stack" "no deletion after a wrong phrase"

reset_stub
export STUB_GONE='drdemo-(api|cognito|database|network|edge|dns)|useast2-drdemo-bootstrap|uswest2-drdemo-bootstrap'
tags_file us-east-1 "${boot_stack}" stk-useast1-drdemo-bootstrap-dev "${boot_role}" stk-useast1-drdemo-bootstrap-dev
tags_file us-east-2 "${kms_pending}" ""
if out="$("${BOOT[@]}" 2>&1)"; then pass "destroy-bootstrap succeeds when only pending KMS keys remain"; else fail "destroy-bootstrap should succeed: ${out}"; fi
calls="$(cat "${work}/calls.log")"
expect_has "${calls}" "cloudformation delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-bootstrap-dev" "destroy-bootstrap deletes the global bootstrap stack"
expect_lacks "${calls}" "--role-arn" "the stack is deleted with the owner's own credentials, not an execution role"
zone_line="$(grep -n "delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-zone-dev" "${work}/calls.log" | head -n 1 | cut -d: -f1)"
boot_line="$(grep -n "delete-stack --region us-east-1 --stack-name stk-useast1-drdemo-bootstrap-dev" "${work}/calls.log" | head -n 1 | cut -d: -f1)"
rec_line="$(grep -n "route53 change-resource-record-sets" "${work}/calls.log" | head -n 1 | cut -d: -f1)"
if [[ -n "${rec_line}" && -n "${zone_line}" && -n "${boot_line}" ]] && ((rec_line < zone_line && zone_line < boot_line)); then
  pass "order: subzone records, then the zone stack, then the bootstrap stack"
else
  fail "order of the global teardown is wrong (records ${rec_line:-?}, zone ${zone_line:-?}, bootstrap ${boot_line:-?})"
fi

# the public DNS still delegates the subzone: stop before anything is deleted
reset_stub
export STUB_GONE='drdemo-(api|cognito|database|network|edge|dns)|useast2-drdemo-bootstrap|uswest2-drdemo-bootstrap'
if out="$(STUB_DIG_NS='ns-1.example.net.' "${BOOT[@]}" 2>&1)"; then fail "destroy-bootstrap must stop while the NS delegation answers"; else pass "destroy-bootstrap stops while the public DNS still delegates the subzone"; fi
expect_has "${out}" "Remove the NS record" "the refusal tells the owner to remove the NS record first"
expect_lacks "$(cat "${work}/calls.log")" "delete-stack" "nothing is deleted while the delegation answers"
expect_lacks "$(cat "${work}/calls.log")" "change-resource-record-sets" "no record is deleted while the delegation answers"

# step 7 of destroy.sh: only keys under the stack-name prefix, never a bucket
reset_stub
export STUB_EXISTS='bckt-addons-sam-artifacts-org'
export STUB_VERSIONS='{"Versions":[{"Key":"stk-useast2-drdemo-api-dev/abc","VersionId":"v1"}]}'
out="$(destroy --steps 7)"
calls="$(cat "${work}/calls.log")"
expect_has "${calls}" "list-object-versions --region us-east-2 --bucket bckt-addons-sam-artifacts-org-123456789012-us-east-2-an --prefix stk-useast2-drdemo-api-dev/" "step 7 lists only the prefix of the primary region"
expect_has "${calls}" "list-object-versions --region us-west-2 --bucket bckt-addons-sam-artifacts-org-123456789012-us-west-2-an --prefix stk-uswest2-drdemo-api-dev/" "step 7 lists only the prefix of the secondary region"
expect_lacks "${calls}" "delete-bucket" "step 7 never deletes a bucket"
unset STUB_VERSIONS STUB_EXISTS
reset_stub

reset_stub
export STUB_GONE='drdemo-(api|cognito|database|network|edge|dns)|useast2-drdemo-bootstrap|uswest2-drdemo-bootstrap'
tags_file us-east-1 "${boot_stack}" stk-useast1-drdemo-bootstrap-dev "arn:aws:lambda:us-east-1:123456789012:function:fnc-useast1-drdemo-x-dev" ""
export STUB_EXISTS='fnc-useast1-drdemo-x'
if out="$("${BOOT[@]}" 2>&1)"; then fail "destroy-bootstrap final check must expect nothing"; else pass "destroy-bootstrap fails when a tagged resource remains"; fi
expect_has "${out}" "LEFTOVERS: 1 resource(s)" "destroy-bootstrap lists the leftover"
unset STUB_GONE STUB_EXISTS

if ((failures > 0)); then
  echo "${failures} case(s) failed"
  exit 1
fi
echo "all cases passed"
