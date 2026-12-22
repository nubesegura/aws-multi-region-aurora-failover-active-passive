# ADR 0019: Dev account, `dev` environment, delegated subzone and a reduced bootstrap

- Status: accepted
- Date: 2026-12-18
- Supersedes in part: [ADR 0011](0011-single-environment-trunk-on-main.md) (the environment name) and
  [ADR 0016](0016-organization-github-role-and-account-baseline.md) (the dedicated deploy role and the project artifact buckets)

## Context

The demo is deployed once more, in a new dev account, to run the drill again and then destroy everything. The repository is public and
is read by people who have never seen it, so the templates must be short and contain nothing unused. Three things in the earlier design
did not fit the new account:

- The environment was called `prod`, and so were the names, the SSM paths, the GitHub Environment and the parameter file.
- The `bootstrap` template created a dedicated deploy role that no workflow used, and an artifact bucket in every region. It was also
  larger than the 51,200 byte inline limit of CloudFormation. The account baseline already provides a GitHub deploy role and a SAM
  artifact bucket in each data region.
- The API domain lived in a zone that belongs to someone else. The demo's ACM validation records and weighted records would have been
  written into a zone that also serves other applications.

## Decision

- **Dev account and `dev` environment.** `ENV_TYPE` is `dev`: GitHub Environment `dev`, concurrency group `drdemo-dev-infrastructure`,
  names ending in `-dev`, SSM paths `/drdemo/dev/...`, tag `env-type=dev`. `parameters/dev.json` replaces `parameters/prod.json`; it sets
  `DeletionProtection=false` (Aurora) and `UserPoolDeletionProtection=INACTIVE` (Cognito), and log retention of 7 days. The templates still
  accept `prod` as an `EnvType`, but there is no prod file and no prod deployment.
- **Baseline deploy role.** The workflows assume the account baseline deploy role. The secret `AWS_ROLE_ARN` is created with the value
  `REPLACE_ME` by `scripts/sync-github-env.sh`; the owner replaces it, and the first step of the deploy workflow stops while it is
  still `REPLACE_ME`.
- **Reduced bootstrap.** `templates/bootstrap.yaml` keeps only the CloudFormation execution role and its four managed policies (about 33 KB,
  sent inline). The baseline role cannot create IAM roles, which is why this role stays. The dedicated deploy role, its policies and the
  parameters for them are gone.
- **Baseline artifact buckets.** `sam deploy` uses the baseline SAM artifact bucket of each data region, with the stack name as the S3
  prefix. The execution role can read only that prefix, `deploy.sh` checks that both buckets are reachable, and the destroy deletes only the
  objects under the project's prefixes, never the buckets. In `us-east-1` there is no baseline bucket, so `bootstrap`, `zone` and `dns` are
  sent inline; `scripts/tests/test-template-size.sh` fails if one reaches 51,200 bytes.
- **Delegated subzone.** The new `templates/zone.yaml` creates the public hosted zone `drdemo.nube-segura.com` in `us-east-1`. The API
  domain is `api.drdemo.nube-segura.com`, and all ACM validation and weighted records are written only in that zone. The owner deploys `zone`
  and then `bootstrap` once (bootstrap needs the zone id). The DNS owner of the parent zone adds one NS record with the four name servers
  and removes it at the teardown. `deploy.sh` stops before the `api` step if the public DNS does not delegate the subzone.
- **Teardown order.** Destroy workflow, then the DNS owner removes the NS record, then `scripts/destroy-bootstrap.sh` (it stops if the
  delegation is still visible, deletes the subzone records, then the `zone` and `bootstrap` stacks, and runs a leftover check).

## Consequences

- The parent zone and the applications it serves are never touched by the demo, except for one NS record that exists only while the demo
  does. Removing the record before the zone avoids a dangling delegation.
- Two one-time stacks in `us-east-1` are created and deleted by hand, with the owner's credentials; the workflows never touch them.
- A new account must already have the baseline (OIDC provider and deploy role, API Gateway log roles, artifact buckets).
- Deletion protection is off, so a mistaken destroy is not blocked by it. That is intended for a demo that is destroyed after use; a
  long-lived environment should set both protection values back.
- The measured drill results in [dr-test-report.md](../dr-test-report.md) come from the previous account and the former `prod`
  environment and are kept as history.

## Alternatives considered

- **Cross-account role to the DNS account**, so the API record lives in the parent zone: more IAM to explain, and the demo would write into a
  zone shared with other applications.
- **Another domain** (a registered domain just for the demo): a new cost and a registrar step for a few days of use; a subzone costs about
  USD 0.50 per month while it exists.
- **Keep the dedicated deploy role and project buckets**: two unused or duplicated resources and a template over the inline limit.
