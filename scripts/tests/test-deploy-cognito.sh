#!/usr/bin/env bash
# test-deploy-cognito.sh - Offline verification of Cognito multi-region deployment, API parameter passing,
# teardown sequence, and local workflow runners against stubbed AWS and SAM CLIs (no network, no AWS calls).
#
# Asserts:
#   1. scripts/deploy.sh step order includes cognito before api.
#   2. scripts/deploy.sh --steps cognito deploys in two passes: the primary stack in AWS_REGION_PRIMARY (us-east-2)
#      with EnableReplica=false, the replica-side stack in AWS_REGION_SECONDARY (us-west-2) with EnableReplica=false
#      (KMS ReplicaKey), the primary with EnableReplica=true, the replica side with EnableReplica=true, and finally the
#      primary with UserPoolDeletionProtection=INACTIVE (the value of parameters/dev.json); PrimaryKeyArn, PrimaryUserPoolId, BankClientId and
#      DashboardClientId come from the primary stack outputs.
#   3. scripts/deploy.sh --steps api reads /drdemo/dev/cognito/{UserPoolArn,BankClientId,DashboardClientId}
#      from SSM (us-east-2 for the us-east-2 API; us-west-2 for the us-west-2 API) and passes them to sam deploy,
#      and NEVER reads /drdemo/dev/api-key or passes ApiKeyValue.
#   4. scripts/destroy.sh --steps 3 deletes the API stacks before the Cognito stacks, lifts DeletionProtection on
#      the primary user pool THROUGH A STACK UPDATE (never update-user-pool), deactivates the replica attachment,
#      deletes the replica Cognito stack before the primary Cognito stack, and only then schedules both retained KMS
#      keys with a 7-day window (replica first); reruns: stacks already gone (keys found by tag), primary stack in
#      DELETE_FAILED (not updated, deleted again), key already pending deletion (left alone).
#   5. .github/workflows-local/{deploy,destroy,simulate-outage,failover}.sh --help and --dry-run succeed cleanly.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin"

if ! command -v jq >/dev/null 2>&1; then
  cat >"${work}/bin/jq" <<'JQSTUB'
#!/usr/bin/env bash
py_bin="python"
python --version >/dev/null 2>&1 || py_bin="python3"
null_input=0
expr=""
file=""
declare -a kv_args=()
while (($# > 0)); do
  case "$1" in
    -r | -c | -e) ;;
    -n) null_input=1 ;;
    --arg)
      kv_args+=("$2=$3")
      shift 2
      ;;
    *)
      if [[ -z "${expr}" ]]; then
        expr="$1"
      else
        file="$1"
      fi
      ;;
  esac
  shift
done
if ((null_input == 1)); then
  "${py_bin}" -c '
import json, sys
sys.stdout.reconfigure(newline="\n")
d = dict(a.split("=", 1) for a in sys.argv[1:])
print(json.dumps({"apiBaseUrl": d.get("url", "")}))
' "${kv_args[@]}"
elif [[ -n "${file}" ]]; then
  "${py_bin}" -c '
import json, re, sys
sys.stdout.reconfigure(newline="\n")
expr = sys.argv[1]
raw = sys.stdin.read()
data = json.loads(raw) if raw.strip() else {}
m = re.match(r"^\.([A-Za-z0-9_]+)\.([A-Za-z0-9_]+)\s*\|\s*to_entries\[\]", expr)
if m:
    sub = data.get(m.group(1), {}).get(m.group(2), {})
    for k, v in sub.items():
        print(f"{k}={v}")
elif "GlobalClusters" in expr:
    print("")
else:
    print(json.dumps(data))
' "${expr}" <"${file}"
else
  "${py_bin}" -c '
import json, re, sys
sys.stdout.reconfigure(newline="\n")
expr = sys.argv[1]
raw = sys.stdin.read()
data = json.loads(raw) if raw.strip() else {}
if "GlobalClusters" in expr:
    print("")
else:
    print(json.dumps(data))
' "${expr}"
fi
JQSTUB
  chmod +x "${work}/bin/jq"
fi

cat >"${work}/bin/aws" <<'STUB'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"${STUB_DIR}/calls.log"
case "$1 $2" in
  "sts get-caller-identity")
    if [[ "$*" == *"Arn"* ]]; then
      printf 'arn:aws:iam::123456789012:role/stub\n'
    else
      printf '123456789012\n'
    fi
    ;;
  "apigateway get-account")
    printf 'arn:aws:iam::123456789012:role/apigw-cw-role\n'
    ;;
  "cloudformation describe-stacks")
    region=""
    stack=""
    args=("$@")
    for ((i=0; i<${#args[@]}; i++)); do
      [[ "${args[i]}" == "--region" ]] && region="${args[i+1]}"
      [[ "${args[i]}" == "--stack-name" ]] && stack="${args[i+1]}"
    done
    if [[ -n "${STUB_GONE:-}" ]] && grep -qE "${STUB_GONE}" <<<"${stack}"; then
      echo "An error occurred (ValidationError) when calling the DescribeStacks operation: Stack with id ${stack} does not exist" >&2
      exit 254
    fi
    if [[ "$*" == *"StackStatus"* ]]; then
      if [[ -n "${STUB_FAILED:-}" ]] && grep -qE "${STUB_FAILED}" <<<"${stack}"; then
        printf 'DELETE_FAILED\n'
      else
        printf 'CREATE_COMPLETE\n'
      fi
    elif [[ "$*" == *"OutputKey"* ]]; then
      key="$(grep -oE "OutputKey=='[A-Za-z0-9]+'" <<<"$*" | head -n 1 | cut -d"'" -f2)"
      case "${key}" in
        CfnExecRoleArn) printf 'arn:aws:iam::123456789012:role/iamr-useast1-drdemo-cfnexec-dev\n' ;;
        DistributionDomainName) printf 'mon.example.net\n' ;;
        BankDistributionDomainName) printf 'bank.example.net\n' ;;
        DbClusterEndpoint) printf 'db.example.internal\n' ;;
        DbClusterResourceId) printf 'cluster-ABCDEFGHIJKLMN\n' ;;
        PrivateSubnetIds) printf 'subnet-11111111,subnet-22222222\n' ;;
        LambdaSecurityGroupId) printf 'sg-11111111\n' ;;
        KmsKeyArn) printf 'arn:aws:kms:us-east-2:123456789012:key/11111111-2222-3333-4444-555555555555\n' ;;
        ReplicaKmsKeyArn) printf 'arn:aws:kms:us-west-2:123456789012:key/11111111-2222-3333-4444-555555555555\n' ;;
        AlertTopicArn) printf 'arn:aws:sns:us-east-2:123456789012:sns-topic\n' ;;
        UserPoolId) printf 'us-east-2_StubPool123\n' ;;
        BankClientId) printf 'bankclientstub12345\n' ;;
        DashboardClientId) printf 'dashclientstub12345\n' ;;
        *) printf 'stub-output-%s\n' "${key}" ;;
      esac
    elif [[ "$*" == *"ParameterKey=='EnableReplica'"* ]]; then
      printf '%s\n' "${STUB_ENABLE_REPLICA:-None}"
    elif [[ "$*" == *"Stacks[0].Parameters"* ]]; then
      printf '[{"ParameterKey":"EnvType","ParameterValue":"dev"},{"ParameterKey":"PrimaryUserPoolId","ParameterValue":"us-east-2_StubPool123"},{"ParameterKey":"ReplicaAttachmentStatus","ParameterValue":"ACTIVE"}]\n'
    else
      printf '[]\n'
    fi
    ;;
  "cloudformation deploy" | "cloudformation delete-stack" | "cloudformation wait")
    exit 0
    ;;
  "ssm get-parameter")
    region=""
    name=""
    args=("$@")
    for ((i=0; i<${#args[@]}; i++)); do
      [[ "${args[i]}" == "--region" ]] && region="${args[i+1]}"
      [[ "${args[i]}" == "--name" ]] && name="${args[i+1]}"
    done
    case "${name}" in
      /drdemo/dev/cognito/UserPoolId) printf 'us-east-2_StubPool123\n' ;;
      /drdemo/dev/cognito/UserPoolArn)
        printf 'arn:aws:cognito-idp:%s:123456789012:userpool/us-east-2_StubPool123\n' "${region}"
        ;;
      /drdemo/dev/cognito/BankClientId) printf 'bankclientstub12345\n' ;;
      /drdemo/dev/cognito/DashboardClientId) printf 'dashclientstub12345\n' ;;
      *) echo "stub aws: unexpected ssm parameter ${name}" >&2; exit 254 ;;
    esac
    ;;
  "s3api head-bucket") exit 0 ;;
  "route53 get-hosted-zone")
    if [[ "$*" == *"HostedZone.Name"* ]]; then printf 'drdemo.example.com.\n'; else printf 'ns-1.example.net.\tns-2.example.net.\n'; fi
    ;;
  "cognito-idp update-user-pool")
    exit 0
    ;;
  "kms describe-key")
    if [[ "$*" == *"alias/"* ]]; then
      echo "An error occurred (NotFoundException) when calling the DescribeKey operation: Alias not found" >&2
      exit 254
    fi
    printf '%s\n' "${STUB_KEY_STATE:-Enabled}"
    ;;
  "cognito-idp describe-user-pool")
    printf '%s\n' "${STUB_PROTECTION:-INACTIVE}"
    ;;
  "resourcegroupstaggingapi get-resources")
    if [[ "$*" == *"us-west-2"* ]]; then
      printf '%s\n' "${STUB_TAG_KEY_WEST:-}"
    else
      printf '%s\n' "${STUB_TAG_KEY_EAST:-}"
    fi
    ;;
  "kms schedule-key-deletion")
    exit 0
    ;;
  "rds describe-global-clusters")
    printf '{"GlobalClusters":[]}\n'
    ;;
  *)
    echo "stub aws: unexpected call: $*" >&2
    exit 3
    ;;
esac
STUB

cat >"${work}/bin/sam" <<'STUB'
#!/usr/bin/env bash
printf 'sam %s\n' "$*" >>"${STUB_DIR}/calls.log"
exit 0
STUB

# dig stub: the public DNS answers with the name servers of the stub hosted zone (STUB_DIG_EMPTY=1: no delegation)
cat >"${work}/bin/dig" <<'STUB'
#!/usr/bin/env bash
[[ -n "${STUB_DIG_EMPTY:-}" ]] || printf 'ns-2.example.net.\nns-1.example.net.\n'
STUB

chmod +x "${work}/bin/aws" "${work}/bin/sam" "${work}/bin/dig"

export STUB_DIR="${work}"
export PATH="${work}/bin:${PATH}"
export AWS_REGION_PRIMARY=us-east-2 AWS_REGION_SECONDARY=us-west-2 AWS_REGION_GLOBAL=us-east-1
export API_DOMAIN_NAME="api.example.com" HOSTED_ZONE_ID=Z0000000000000 GITHUB_REPOSITORY=example/aws-multi-region-aurora-failover-active-passive

failures=0
reset_stub() { rm -f "${work}/calls.log"; touch "${work}/calls.log"; }
pass() { printf 'ok   %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  failures=$((failures + 1))
}
check() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
expect_has() {
  if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi
}

# Ensure global bundle exists or create temporary dummy if absent
bundle_created=0
if [[ ! -f "${REPO_ROOT}/src/backend/certs/global-bundle.pem" ]]; then
  mkdir -p "${REPO_ROOT}/src/backend/certs"
  printf 'stub-cert\n' >"${REPO_ROOT}/src/backend/certs/global-bundle.pem"
  bundle_created=1
fi
cleanup_all() {
  ((bundle_created == 1)) && rm -f "${REPO_ROOT}/src/backend/certs/global-bundle.pem"
  rm -rf "${REPO_ROOT}/.github/workflows-local/.runs" "${REPO_ROOT}/.github/workflows-local/.locks"
  rm -rf "${work}"
}
trap cleanup_all EXIT

# 1. deploy.sh --dry-run step order includes cognito before api and never references api-key
reset_stub
out="$(bash "${REPO_ROOT}/scripts/deploy.sh" --dry-run 2>&1)"
expect_has "${out}" "steps: edge cognito network db-primary db-secondary schema api dns dashboard" \
  "deploy.sh default step order includes cognito before api"
expect_has "${out}" "would check the baseline artifact bucket bckt-addons-sam-artifacts-org-<account-id>-us-east-2-an" \
  "deploy.sh --dry-run names the baseline artifact bucket of the primary region"
expect_has "${out}" "bckt-addons-sam-artifacts-org-<account-id>-us-west-2-an" "deploy.sh --dry-run names the baseline artifact bucket of the secondary region"
expect_has "${out}" "--s3-bucket bckt-addons-sam-artifacts-org-<account-id>-us-east-2-an --s3-prefix stk-useast2-drdemo-api-dev" \
  "the api step uses the baseline bucket with the stack name as prefix"
expect_has "${out}" "would check that the public DNS delegates" "deploy.sh --dry-run checks the subzone delegation"
if grep -vE '^\[(dashboard|bank)\]' <<<"${out}" | grep -qi "api-key\|ApiKeyValue"; then
  fail "deploy.sh --dry-run still references api-key or ApiKeyValue"
else
  pass "deploy.sh --dry-run does not reference api-key or ApiKeyValue"
fi

# 2. deploy.sh --steps cognito (live stubbed): two passes, then deletion protection from parameters/dev.json (INACTIVE)
reset_stub
out="$(bash "${REPO_ROOT}/scripts/deploy.sh" --steps cognito 2>&1)"
calls="$(cat "${work}/calls.log")"
expect_has "${calls}" "aws cloudformation deploy --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev"   "cognito step deploys primary stack in us-east-2"
expect_has "${calls}" "aws cloudformation deploy --region us-west-2 --stack-name stk-uswest2-drdemo-cognito-dev"   "cognito step deploys replica stack in us-west-2"
expect_has "${calls}" "PrimaryUserPoolId=us-east-2_StubPool123"   "cognito replica stack receives PrimaryUserPoolId from primary stack"
expect_has "${calls}" "BankClientId=bankclientstub12345"   "cognito replica stack receives BankClientId from primary stack"
expect_has "${calls}" "DashboardClientId=dashclientstub12345"   "cognito replica stack receives DashboardClientId from primary stack"
expect_has "${calls}" "PrimaryRegion=us-east-2" "cognito stacks receive PrimaryRegion=us-east-2"

# Sequence of the deploy calls: east(false) -> west(false) -> east(true) -> west(true) -> east(INACTIVE)
mapfile -t cog_calls < <(grep "cloudformation deploy .*drdemo-cognito-dev" "${work}/calls.log")
seq_ok=1
if ((${#cog_calls[@]} != 5)); then
  seq_ok=0
else
  [[ "${cog_calls[0]}" == *"--region us-east-2"* && "${cog_calls[0]}" == *"EnableReplica=false"* && "${cog_calls[0]}" == *"UserPoolDeletionProtection=INACTIVE"* ]] || seq_ok=0
  [[ "${cog_calls[1]}" == *"--region us-west-2"* && "${cog_calls[1]}" == *"EnableReplica=false"* ]] || seq_ok=0
  [[ "${cog_calls[2]}" == *"--region us-east-2"* && "${cog_calls[2]}" == *"EnableReplica=true"* && "${cog_calls[2]}" == *"UserPoolDeletionProtection=INACTIVE"* ]] || seq_ok=0
  [[ "${cog_calls[3]}" == *"--region us-west-2"* && "${cog_calls[3]}" == *"EnableReplica=true"* ]] || seq_ok=0
  [[ "${cog_calls[4]}" == *"--region us-east-2"* && "${cog_calls[4]}" == *"EnableReplica=true"* && "${cog_calls[4]}" == *"UserPoolDeletionProtection=INACTIVE"* ]] || seq_ok=0
fi
if ((seq_ok == 1)); then
  pass "cognito order: east(false) -> west(false, ReplicaKey) -> east(true, replica) -> west(true) -> east(deletion protection INACTIVE from dev.json)"
else
  fail "cognito two-pass order wrong (${#cog_calls[@]} deploy calls)"
fi

# 2b. an existing primary stack with EnableReplica=true skips pass 1 (false would delete the replica)
reset_stub
STUB_ENABLE_REPLICA=true bash "${REPO_ROOT}/scripts/deploy.sh" --steps cognito >/dev/null 2>&1
mapfile -t cog_calls < <(grep "cloudformation deploy .*drdemo-cognito-dev" "${work}/calls.log")
if ((${#cog_calls[@]} == 3)) && ! grep "cloudformation deploy .*drdemo-cognito-dev" "${work}/calls.log" | grep -q "EnableReplica=false"; then
  pass "cognito step skips pass 1 when the replica is already enabled"
else
  fail "cognito step must not deploy EnableReplica=false over an enabled replica (${#cog_calls[@]} deploy calls)"
fi

# 2c. a step that writes records in the subzone stops before any stack when the public DNS does not delegate the subzone
reset_stub
if out="$(STUB_DIG_EMPTY=1 bash "${REPO_ROOT}/scripts/deploy.sh" --steps api 2>&1)"; then
  fail "deploy.sh must stop when the subzone is not delegated"
else
  expect_has "${out}" "does not delegate" "deploy.sh stops with a message about the delegation"
fi
if grep -q "cloudformation deploy" "${work}/calls.log"; then fail "a stack was deployed without the delegation"; else pass "no stack is deployed without the delegation"; fi

# 3. deploy.sh --steps api reads regional Cognito SSM parameters and never reads /drdemo/dev/api-key
reset_stub
out="$(bash "${REPO_ROOT}/scripts/deploy.sh" --steps api 2>&1)"
calls="$(cat "${work}/calls.log")"
expect_has "${calls}" "ssm get-parameter --region us-east-2 --name /drdemo/dev/cognito/UserPoolArn" \
  "api step reads primary UserPoolArn from us-east-2 SSM for us-east-2 API"
expect_has "${calls}" "ssm get-parameter --region us-west-2 --name /drdemo/dev/cognito/UserPoolArn" \
  "api step reads replica UserPoolArn from us-west-2 SSM for us-west-2 API"
expect_has "${calls}" "CognitoUserPoolArn=arn:aws:cognito-idp:us-east-2:123456789012:userpool/us-east-2_StubPool123" \
  "us-east-2 API receives us-east-2 CognitoUserPoolArn"
expect_has "${calls}" "CognitoUserPoolArn=arn:aws:cognito-idp:us-west-2:123456789012:userpool/us-east-2_StubPool123" \
  "us-west-2 API receives us-west-2 CognitoUserPoolArn"
expect_has "${calls}" "CognitoBankClientId=bankclientstub12345" \
  "API stacks receive CognitoBankClientId"
expect_has "${calls}" "CognitoDashboardClientId=dashclientstub12345" \
  "API stacks receive CognitoDashboardClientId"
if grep -q "api-key\|ApiKeyValue" "${work}/calls.log"; then
  fail "api step still queried api-key or passed ApiKeyValue"
else
  pass "api step never queries api-key or passes ApiKeyValue"
fi

# 4. destroy.sh --steps 3: api stacks, protection lifted by stack update, replica attachment, replica stack, primary stack, keys
destroy3() { bash "${REPO_ROOT}/scripts/destroy.sh" --steps 3 --confirm destroy-aws-multi-region-aurora-failover-active-passive --confirm-deletion-protection disable-deletion-protection 2>&1; }
line_of() { grep -n -- "$1" "${work}/calls.log" | head -n 1 | cut -d: -f1; }
reset_stub
out="$(destroy3)"
calls="$(cat "${work}/calls.log")"
if grep -q "cognito-idp update-user-pool" <<<"${calls}"; then
  fail "destroy must not call cognito-idp update-user-pool (it overwrites the KMS key configuration)"
else
  pass "destroy never calls cognito-idp update-user-pool"
fi
expect_has "${calls}" "cloudformation deploy --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev" \
  "destroy updates the primary Cognito stack through CloudFormation"
expect_has "${calls}" "UserPoolDeletionProtection=INACTIVE" "destroy sets UserPoolDeletionProtection=INACTIVE on the stack"
expect_has "${calls}" "EnvType=dev" "destroy keeps the current stack parameters"
expect_has "${calls}" "ReplicaAttachmentStatus=INACTIVE" "destroy sets Cognito replica regional attachment to INACTIVE"
expect_has "${calls}" "cloudformation delete-stack --region us-west-2 --stack-name stk-uswest2-drdemo-cognito-dev" "destroy deletes replica Cognito stack in us-west-2"
expect_has "${calls}" "cloudformation delete-stack --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev" "destroy deletes primary Cognito stack in us-east-2"
expect_has "${calls}" "kms schedule-key-deletion --region us-west-2" "destroy schedules replica KMS key deletion"
expect_has "${calls}" "kms schedule-key-deletion --region us-east-2" "destroy schedules primary KMS key deletion"
expect_has "${calls}" "--pending-window-in-days 7" "destroy uses the 7-day minimum window"

del_api="$(grep -n "delete-stack.*drdemo-api-dev" "${work}/calls.log" | tail -n 1 | cut -d: -f1)"
upd_east="$(line_of "deploy --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev")"
upd_west="$(line_of "deploy --region us-west-2 --stack-name stk-uswest2-drdemo-cognito-dev")"
del_west="$(line_of "delete-stack --region us-west-2 --stack-name stk-uswest2-drdemo-cognito-dev")"
del_east="$(line_of "delete-stack --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev")"
key_west="$(line_of "schedule-key-deletion --region us-west-2")"
key_east="$(line_of "schedule-key-deletion --region us-east-2")"
if [[ -n "${del_api}" && -n "${upd_east}" && -n "${upd_west}" && -n "${del_west}" && -n "${del_east}" && -n "${key_west}" && -n "${key_east}" ]] &&
  ((del_api < upd_east && upd_east < upd_west && upd_west < del_west && del_west < del_east && del_east < key_west && key_west < key_east)); then
  pass "destroy order: api -> primary stack update (protection off) -> replica attachment INACTIVE -> delete replica stack -> delete primary stack -> schedule replica key -> schedule primary key"
else
  fail "destroy cognito order wrong (api=${del_api:-} upd_east=${upd_east:-} upd_west=${upd_west:-} del_west=${del_west:-} del_east=${del_east:-} key_west=${key_west:-} key_east=${key_east:-})"
fi

# 4b. rerun with both cognito stacks already gone: the retained keys are found by tag and still scheduled, nothing updated
reset_stub
out="$(STUB_GONE='cognito' STUB_TAG_KEY_WEST='arn:aws:kms:us-west-2:123456789012:key/aaaaaaaa-2222-3333-4444-555555555555' \
  STUB_TAG_KEY_EAST='arn:aws:kms:us-east-2:123456789012:key/bbbbbbbb-2222-3333-4444-555555555555' destroy3)"
calls="$(cat "${work}/calls.log")"
if grep -q "cloudformation deploy .*cognito" <<<"${calls}"; then
  fail "rerun with the stacks gone must not update them"
else
  pass "rerun with the stacks gone updates nothing"
fi
expect_has "${calls}" "schedule-key-deletion --region us-west-2 --key-id arn:aws:kms:us-west-2:123456789012:key/aaaaaaaa" "rerun: replica key found by tag and scheduled"
expect_has "${calls}" "schedule-key-deletion --region us-east-2 --key-id arn:aws:kms:us-east-2:123456789012:key/bbbbbbbb" "rerun: primary key found by tag and scheduled"

# 4c. replica stack gone and primary stack DELETE_FAILED: the failed stack is not updated, it is deleted again
reset_stub
out="$(STUB_GONE='uswest2-drdemo-cognito' STUB_FAILED='useast2-drdemo-cognito' destroy3)"
calls="$(cat "${work}/calls.log")"
if grep -q "cloudformation deploy .*cognito" <<<"${calls}"; then
  fail "a DELETE_FAILED primary stack must not be updated"
else
  pass "DELETE_FAILED primary stack is not updated"
fi
expect_has "${calls}" "cloudformation delete-stack --region us-east-2 --stack-name stk-useast2-drdemo-cognito-dev" "DELETE_FAILED primary stack is deleted again"

# 4c2. same partial state but the pool protection is still ACTIVE: stop with the manual recovery, never loop
reset_stub
if out="$(STUB_GONE='uswest2-drdemo-cognito' STUB_FAILED='useast2-drdemo-cognito' STUB_PROTECTION=ACTIVE destroy3)"; then
  fail "DELETE_FAILED primary stack with protection ACTIVE must stop the destroy"
else
  pass "DELETE_FAILED primary stack with protection ACTIVE stops the destroy"
fi
expect_has "${out}" "update-user-pool" "the stop message gives the manual recovery command"
if grep -q "delete-stack.*cognito" "${work}/calls.log"; then fail "no delete must be retried when it cannot succeed"; else pass "no delete is retried when the pool is still protected"; fi

# 4d. a key already pending deletion is not scheduled again
reset_stub
out="$(STUB_KEY_STATE=PendingReplicaDeletion destroy3)"
if grep -q "schedule-key-deletion" "${work}/calls.log"; then
  fail "a key already pending deletion must not be scheduled again"
else
  pass "keys already pending deletion are left alone"
fi

# 5. Local workflow runners (--help and --dry-run)
for runner in deploy.sh destroy.sh simulate-outage.sh failover.sh; do
  if bash "${REPO_ROOT}/.github/workflows-local/${runner}" --help >/dev/null 2>&1; then
    pass ".github/workflows-local/${runner} --help"
  else
    fail ".github/workflows-local/${runner} --help failed"
  fi
done

if out="$(bash "${REPO_ROOT}/.github/workflows-local/failover.sh" --direction to-secondary --confirm failover --dry-run --force 2>&1)"; then
  expect_has "${out}" "ReplicaAttachmentStatus=ACTIVE" \
    "failover.sh to-secondary activates Cognito replica in us-west-2"
else
  fail "failover.sh to-secondary --dry-run failed: ${out}"
fi

if out="$(bash "${REPO_ROOT}/.github/workflows-local/failover.sh" --direction to-primary --confirm failover --dry-run --force 2>&1)"; then
  expect_has "${out}" "ReplicaAttachmentStatus=INACTIVE" \
    "failover.sh to-primary deactivates Cognito replica in us-west-2"
else
  fail "failover.sh to-primary --dry-run failed: ${out}"
fi

if ((failures > 0)); then
  echo "${failures} case(s) failed"
  exit 1
fi
echo "all cases passed"
