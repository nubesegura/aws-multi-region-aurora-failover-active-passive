#!/usr/bin/env bash
# Leftover check of the teardown scripts (destroy.sh step 8 and destroy-bootstrap.sh). Source after lib/common.sh.
#
# verify_leftovers lists everything tagged repo-name=<project> through the Resource Groups Tagging API in the primary,
# the secondary and the global region, and sorts it:
#   - stale:    the tag index still lists a resource that no longer exists (it lags): ignored, only counted;
#   - pending:  KMS keys in PendingDeletion / PendingReplicaDeletion, secrets scheduled for deletion: expected (the 7-day
#               minimum window of a key cannot be shortened);
#   - expected: LEFTOVER_EXPECT_BOOTSTRAP=1 -> the resources of the global zone and bootstrap stacks (the subzone and the
#               execution role are removed later, locally, by destroy-bootstrap.sh); KEEP_FINAL_SNAPSHOTS=1 -> the final
#               Aurora cluster snapshots;
#   - anything else is a leftover. The function returns 1 when there is a leftover or a region could not be read.
# A resource type this file cannot probe is treated as existing (it is listed, never silently ignored).
# shellcheck shell=bash

PROBE_OUT=""

# _probe AWS_ARGS... ; runs aws, keeps stdout and stderr in PROBE_OUT, returns the aws exit code
_probe() {
  if PROBE_OUT="$(aws "$@" 2>&1)"; then
    return 0
  fi
  return 1
}

# _probe_failed PATTERN ; after a failed _probe: "gone" when the error text matches PATTERN, else "unknown"
_probe_failed() {
  if grep -qE "$1" <<<"${PROBE_OUT}"; then
    printf 'gone'
  else
    printf 'unknown'
  fi
}

# leftover_project ; the value of the repo-name tag (the project marker)
leftover_project() {
  local tag
  for tag in "${TAGS[@]}"; do
    if [[ "${tag}" == repo-name=* ]]; then
      printf '%s' "${tag#repo-name=}"
      return 0
    fi
  done
}

# resource_state REGION ARN ; prints exists | gone | pending | unknown
resource_state() {
  local region="$1" arn="$2" service rest kind id name ec2_rc
  service="$(cut -d: -f3 <<<"${arn}")"
  rest="$(cut -d: -f6- <<<"${arn}")"
  case "${service}" in
    kms)
      if _probe kms describe-key --region "${region}" --key-id "${rest#key/}" --query KeyMetadata.KeyState --output text; then
        case "${PROBE_OUT}" in
          PendingDeletion | PendingReplicaDeletion) printf 'pending' ;;
          *) printf 'exists' ;;
        esac
      else
        _probe_failed 'NotFoundException'
      fi
      ;;
    cognito-idp)
      if _probe cognito-idp describe-user-pool --region "${region}" --user-pool-id "${rest#userpool/}" --query UserPool.Id --output text; then
        printf 'exists'
      else
        _probe_failed 'ResourceNotFoundException'
      fi
      ;;
    rds)
      kind="${rest%%:*}"
      id="${rest#*:}"
      case "${kind}" in
        cluster-snapshot)
          if _probe rds describe-db-cluster-snapshots --region "${region}" --db-cluster-snapshot-identifier "${id}" --query 'length(DBClusterSnapshots)' --output text; then
            printf 'exists'
          else
            _probe_failed 'DBClusterSnapshotNotFound'
          fi
          ;;
        cluster)
          if _probe rds describe-db-clusters --region "${region}" --db-cluster-identifier "${id}" --query 'length(DBClusters)' --output text; then
            printf 'exists'
          else
            _probe_failed 'DBClusterNotFound'
          fi
          ;;
        db)
          if _probe rds describe-db-instances --region "${region}" --db-instance-identifier "${id}" --query 'length(DBInstances)' --output text; then
            printf 'exists'
          else
            _probe_failed 'DBInstanceNotFound'
          fi
          ;;
        subgrp)
          if _probe rds describe-db-subnet-groups --region "${region}" --db-subnet-group-name "${id}" --query 'length(DBSubnetGroups)' --output text; then
            printf 'exists'
          else
            _probe_failed 'DBSubnetGroupNotFound'
          fi
          ;;
        cluster-pg)
          if _probe rds describe-db-cluster-parameter-groups --region "${region}" --db-cluster-parameter-group-name "${id}" --query 'length(DBClusterParameterGroups)' --output text; then
            printf 'exists'
          else
            _probe_failed 'DBParameterGroupNotFound'
          fi
          ;;
        *) printf 'unknown' ;;
      esac
      ;;
    s3)
      if _probe s3api head-bucket --region "${region}" --bucket "${rest}"; then
        printf 'exists'
      else
        _probe_failed 'Not Found|404|NoSuchBucket'
      fi
      ;;
    cloudformation)
      if _probe cloudformation describe-stacks --region "${region}" --stack-name "${arn}" --query 'Stacks[0].StackStatus' --output text; then
        if [[ "${PROBE_OUT}" == "DELETE_COMPLETE" ]]; then printf 'gone'; else printf 'exists'; fi
      else
        _probe_failed 'does not exist'
      fi
      ;;
    cloudfront)
      if _probe cloudfront get-distribution --id "${rest#distribution/}" --query Distribution.Id --output text; then
        printf 'exists'
      else
        _probe_failed 'NoSuchDistribution'
      fi
      ;;
    acm)
      if _probe acm describe-certificate --region "${region}" --certificate-arn "${arn}" --query Certificate.CertificateArn --output text; then
        printf 'exists'
      else
        _probe_failed 'ResourceNotFoundException'
      fi
      ;;
    apigateway)
      kind="$(cut -d/ -f2 <<<"${rest}")"
      id="$(cut -d/ -f3 <<<"${rest}")"
      if [[ "${kind}" == "restapis" && -n "${id}" ]]; then
        if _probe apigateway get-rest-api --region "${region}" --rest-api-id "${id}" --query id --output text; then
          printf 'exists'
        else
          _probe_failed 'NotFoundException'
        fi
      else
        printf 'unknown'
      fi
      ;;
    cloudwatch)
      if _probe cloudwatch describe-alarms --region "${region}" --alarm-names "${rest#alarm:}" --query 'length(MetricAlarms)' --output text; then
        if [[ "${PROBE_OUT}" == "0" ]]; then printf 'gone'; else printf 'exists'; fi
      else
        printf 'unknown'
      fi
      ;;
    sns)
      if _probe sns get-topic-attributes --region "${region}" --topic-arn "${arn}" --query 'Attributes.TopicArn' --output text; then
        printf 'exists'
      else
        _probe_failed 'NotFound'
      fi
      ;;
    logs)
      name="${rest#log-group:}"
      name="${name%:\*}"
      if _probe logs describe-log-groups --region "${region}" --log-group-name-prefix "${name}" --query "length(logGroups[?logGroupName=='${name}'])" --output text; then
        if [[ "${PROBE_OUT}" == "0" ]]; then printf 'gone'; else printf 'exists'; fi
      else
        printf 'unknown'
      fi
      ;;
    lambda)
      name="${rest#function:}"
      if _probe lambda get-function-configuration --region "${region}" --function-name "${name%%:*}" --query FunctionName --output text; then
        printf 'exists'
      else
        _probe_failed 'ResourceNotFoundException'
      fi
      ;;
    route53)
      # The hosted zone of the demo (global service; the tagging API lists it in us-east-1).
      if _probe route53 get-hosted-zone --id "${rest#hostedzone/}" --query HostedZone.Id --output text; then
        printf 'exists'
      else
        _probe_failed 'NoSuchHostedZone'
      fi
      ;;
    ssm)
      if _probe ssm get-parameter --region "${region}" --name "/${rest#parameter/}" --query Parameter.Name --output text; then
        printf 'exists'
      else
        _probe_failed 'ParameterNotFound'
      fi
      ;;
    secretsmanager)
      if _probe secretsmanager describe-secret --region "${region}" --secret-id "${arn}" --query DeletedDate --output text; then
        if [[ "${PROBE_OUT}" == "None" ]]; then printf 'exists'; else printf 'pending'; fi
      else
        _probe_failed 'ResourceNotFoundException'
      fi
      ;;
    iam)
      kind="${rest%%/*}"
      case "${kind}" in
        role)
          if _probe iam get-role --role-name "${rest##*/}" --query Role.RoleName --output text; then
            printf 'exists'
          else
            _probe_failed 'NoSuchEntity'
          fi
          ;;
        policy)
          if _probe iam get-policy --policy-arn "${arn}" --query Policy.PolicyName --output text; then
            printf 'exists'
          else
            _probe_failed 'NoSuchEntity'
          fi
          ;;
        *) printf 'unknown' ;;
      esac
      ;;
    ec2)
      kind="${rest%%/*}"
      id="${rest#*/}"
      ec2_rc=0
      case "${kind}" in
        vpc) _probe ec2 describe-vpcs --region "${region}" --vpc-ids "${id}" --output json || ec2_rc=1 ;;
        subnet) _probe ec2 describe-subnets --region "${region}" --subnet-ids "${id}" --output json || ec2_rc=1 ;;
        security-group) _probe ec2 describe-security-groups --region "${region}" --group-ids "${id}" --output json || ec2_rc=1 ;;
        route-table) _probe ec2 describe-route-tables --region "${region}" --route-table-ids "${id}" --output json || ec2_rc=1 ;;
        *)
          printf 'unknown'
          return 0
          ;;
      esac
      if ((ec2_rc == 0)); then
        printf 'exists'
      else
        _probe_failed 'NotFound'
      fi
      ;;
    *) printf 'unknown' ;;
  esac
}

# _is_expected_remainder REGION ARN STACK_TAG ; 0 when the resource is part of the expected remainder of this run
_is_expected_remainder() {
  local region="$1" arn="$2" stack_tag="$3" descriptor stack
  if [[ "${LEFTOVER_EXPECT_BOOTSTRAP:-0}" == "1" && "${region}" == "${AWS_REGION_GLOBAL}" ]]; then
    for descriptor in bootstrap zone; do
      stack="$(stack_name "${AWS_REGION_GLOBAL}" "${descriptor}")"
      if [[ "${stack_tag}" == "${stack}" || "${arn}" == *":stack/${stack}/"* ]]; then
        return 0
      fi
    done
    # The hosted zone itself, in case the tagging API does not show the stack tag on it.
    if [[ "${arn}" == arn:aws:route53:::hostedzone/* ]]; then
      return 0
    fi
  fi
  if [[ "${KEEP_FINAL_SNAPSHOTS:-0}" == "1" && "${arn,,}" == *":cluster-snapshot:stk-"*"-drdemo-database-"* ]]; then
    return 0
  fi
  return 1
}

# verify_leftovers ; see the header. Returns 0 when nothing unexpected remains, 1 otherwise.
verify_leftovers() {
  local project region listing rows errfile arn stack_tag state line
  local -a regions=("${AWS_REGION_PRIMARY}" "${AWS_REGION_SECONDARY}")
  local -a leftovers=() pending=() expected=() unreadable=()
  local stale=0
  [[ "${AWS_REGION_GLOBAL}" == "${AWS_REGION_PRIMARY}" || "${AWS_REGION_GLOBAL}" == "${AWS_REGION_SECONDARY}" ]] || regions+=("${AWS_REGION_GLOBAL}")
  project="$(leftover_project)"
  if is_dry_run; then
    log "[dry-run] would list everything tagged repo-name=${project} in ${regions[*]} (resourcegroupstaggingapi get-resources), ignore keys pending deletion and stale entries, and fail on anything else"
    return 0
  fi
  ensure_account soft
  log "leftover check: everything tagged repo-name=${project} in ${regions[*]}"
  errfile="$(mktemp)"
  for region in "${regions[@]}"; do
    # stdout only (a CLI warning on stderr must not corrupt the JSON); the answer must parse and carry the list, else the
    # region counts as unreadable: an unreadable listing is never reported as clean.
    if ! listing="$(aws resourcegroupstaggingapi get-resources --region "${region}" \
      --tag-filters "Key=repo-name,Values=${project}" --output json 2>"${errfile}")"; then
      unreadable+=("${region}: $(sanitize <<<"$(head -c 300 "${errfile}")")")
      continue
    fi
    if ! rows="$(jq -r '.ResourceTagMappingList | if type == "array" then .[] | [.ResourceARN, ([.Tags[]? | select(.Key == "aws:cloudformation:stack-name") | .Value] | .[0] // "")] | @tsv else error("no list") end' <<<"${listing}" 2>/dev/null)"; then
      unreadable+=("${region}: the answer is not a valid tagged-resource listing")
      continue
    fi
    while IFS=$'\t' read -r arn stack_tag; do
      [[ -n "${arn}" ]] || continue
      state="$(resource_state "${region}" "${arn}")"
      case "${state}" in
        gone)
          stale=$((stale + 1))
          continue
          ;;
        pending)
          pending+=("${region} ${arn}")
          continue
          ;;
      esac
      if _is_expected_remainder "${region}" "${arn}" "${stack_tag}"; then
        expected+=("${region} ${arn}")
      elif [[ "${state}" == "unknown" ]]; then
        leftovers+=("${region} ${arn} (existence not verified: unsupported type or no permission)")
      else
        leftovers+=("${region} ${arn}")
      fi
    done <<<"${rows}"
  done
  rm -f "${errfile}"
  log "  stale tag entries ignored (resource already deleted): ${stale}"
  for line in "${pending[@]}"; do
    log "  expected, pending deletion (KMS key or secret; the 7-day minimum window cannot be shortened): $(sanitize <<<"${line}")"
  done
  for line in "${expected[@]}"; do
    log "  expected remainder of this run: $(sanitize <<<"${line}")"
  done
  if ((${#unreadable[@]} > 0)); then
    for line in "${unreadable[@]}"; do
      warn "cannot list the tagged resources in ${line} (the role needs tag:GetResources in the three regions); the check is NOT clean"
    done
  fi
  if ((${#leftovers[@]} > 0)); then
    warn "LEFTOVERS: ${#leftovers[@]} resource(s) tagged repo-name=${project} still exist:"
    for line in "${leftovers[@]}"; do
      warn "  $(sanitize <<<"${line}")"
    done
  fi
  if ((${#leftovers[@]} > 0 || ${#unreadable[@]} > 0)); then
    return 1
  fi
  log "leftover check passed: nothing tagged repo-name=${project} remains except the expected items above"
}
