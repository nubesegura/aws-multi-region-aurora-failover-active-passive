#!/usr/bin/env bash
# test-template-size.sh - the templates of the global region (us-east-1) are sent inline to CloudFormation, because there
# is no baseline artifact bucket in that region. CloudFormation accepts at most 51,200 bytes inline, so this check fails
# when bootstrap.yaml, zone.yaml or dns.yaml is 51,200 bytes or larger. It also proves the check itself: a padded copy of
# a template must be rejected. No AWS call.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly LIMIT=51200
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
# too_big FILE ; succeeds when the file is at the limit or above it
too_big() { (($(wc -c <"$1") >= LIMIT)); }

for name in bootstrap zone dns; do
  file="${REPO_ROOT}/templates/${name}.yaml"
  size="$(wc -c <"${file}")"
  if too_big "${file}"; then
    printf 'FAIL templates/%s.yaml is %s bytes (limit: below %s)\n' "${name}" "${size}" "${LIMIT}"
    failures=$((failures + 1))
  else
    printf 'ok   templates/%s.yaml is %s bytes\n' "${name}" "${size}"
  fi
done

# The check must fail on a template that is too large.
cp "${REPO_ROOT}/templates/zone.yaml" "${work}/padded.yaml"
head -c "${LIMIT}" /dev/zero | tr '\0' '#' | sed 's/^/# /' >>"${work}/padded.yaml"
if too_big "${work}/padded.yaml"; then
  echo "ok   a padded copy is rejected"
else
  echo "FAIL a padded copy was accepted"
  failures=$((failures + 1))
fi

if ((failures > 0)); then
  echo "${failures} case(s) failed"
  exit 1
fi
echo "all cases passed"
