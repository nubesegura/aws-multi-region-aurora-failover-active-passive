# aws-multi-region-aurora-failover-active-passive

An educational, non-production **active-passive disaster recovery demo** on AWS, in the form of a one-account online bank. A
small serverless API applies deposits and withdrawals to an Aurora PostgreSQL Global Database spread over two regions. Clients always
use one custom domain; Route 53 weighted records decide which region answers. Two static sites use the API: an **online banking app**
and a read-only **DR monitoring dashboard**, each on its own address. Two manual GitHub Actions workflows cut the traffic to a region and
move the service to the other region and back, with a ledger consistency check at the end. You create everything for a few hours, run
the drill, and destroy it.

> **Cost warning.** While it runs the demo costs roughly USD 0.54 per hour, USD 13 per day, USD 390 per month. These
> figures are an **unverified estimate** (see [Cost](#cost)). Destroy it when you are done.
>
> The earlier results below (2026-10-14 to 2026-11-11) were measured in a previous AWS account, with the former `prod` environment. The demo
> is now configured for the dev account and the `dev` environment. It was deployed there on 2026-12-20/21, drilled on 2026-12-21
> (planned switchover there and back, no automated runner) and destroyed on 2026-12-22, all with the local runners in
> `.github/workflows-local/` (see [What was and was not verified](#what-was-and-was-not-verified)).
>
> The demo was deployed to one AWS account on 2026-10-14; the Cognito authentication (ADR 0017) was deployed and checked working
> on 2026-11-10; an automated planned switchover drill was measured there and back on 2026-11-11 (one run, see the
> [DR drill test report](docs/dr-test-report.md)). Read
> [What was and was not verified](#what-was-and-was-not-verified) before relying on any of it.

## What it does

- `POST /transactions` applies a `deposit` or `withdrawal` to the single account (it starts at 0.00, never goes negative) and
  stores the movement with its balance after, the region that processed it and a UTC timestamp.
- `GET /account`, `GET /transactions`, `GET /stats`, `GET /consistency`, `GET /health` read it back. Every method except `GET /health`
  needs a Cognito ID token (`Authorization: Bearer ...`); the `OPTIONS` methods of CORS are open because a browser sends them without it.
- Primary region at creation: `us-east-2` (database, API, Cognito user pool, the two sites). Secondary: `us-west-2` (database, API,
  Cognito replica of the user pool). Global components (the `zone`, `bootstrap` and `dns` stacks: the public subzone, the CloudFormation execution role and the Route 53 records): `us-east-1`.
- Sign-in survives the drill: the user pool is replicated to `us-west-2` and the `failover` workflow activates the replica
  before the switchover ([ADR 0017](docs/adr/0017-cognito-multi-region-replication.md)).
- The drill fences `us-east-2` (reserved concurrency 0, nothing is deleted), runs a **planned switchover** to `us-west-2`, moves the
  Route 53 weights, validates, checks that the ledger is consistent, and fails back. The unplanned (real outage) path is documented too,
  as a manual runbook step.

## Architecture in one picture

```mermaid
flowchart LR
    client([Banking app or dashboard]) --> r53{{"Route 53 weighted alias<br/>api.drdemo.nube-segura.com<br/>255 / 0"}}
    r53 ==>|weight 255| apiE["us-east-2<br/>API Gateway + 6 Lambda"] --> dbE[("Aurora writer<br/>us-east-2")]
    r53 -.->|weight 0| apiW["us-west-2<br/>API Gateway + 6 Lambda"] --> dbW[("Aurora reader<br/>us-west-2")]
    dbE -.->|async replication| dbW
    viewer([Viewer]) --> cf{{"2 CloudFront + private S3<br/>banking app, monitoring dashboard"}}
```

More detail, diagrams, the resource inventory and the security summary: [docs/architecture.md](docs/architecture.md). Product
documentation:

| Document | Content |
|---|---|
| [docs/functional.md](docs/functional.md) | What the system does, from a user's point of view |
| [docs/technical.md](docs/technical.md) | Stacks, components, data model, API shapes, configuration, alarms |
| [docs/architecture.md](docs/architecture.md) | Regions, stacks, resource inventory, diagrams, security summary, decisions |
| [docs/dr-runbook.md](docs/dr-runbook.md) | The step-by-step DR and failback drill, with the workflows (Spanish copy: [docs-es/dr-runbook.md](docs-es/dr-runbook.md)) |
| [docs/cost-and-cleanup.md](docs/cost-and-cleanup.md) | Cost estimate, budget alerts, destroy procedure, manual leftovers |
| [docs/adr/](docs/adr/) | Architecture decision records |

## Prerequisites

1. **An AWS account** (here the dev account) where you may create IAM roles, Aurora, VPC, API Gateway, CloudFront and Route 53 records.
   All data stays in this one account. Default service quotas are assumed; a brand-new account can have a low Lambda
   concurrency quota, check it.
2. **The account baseline**, already deployed in the account and **not** created by this project
   ([ADR 0016](docs/adr/0016-organization-github-role-and-account-baseline.md), partly superseded by
   [ADR 0019](docs/adr/0019-dev-account-environment-and-subzone.md)). The demo needs from it:
   - the GitHub OIDC provider and the deploy role the workflows assume (its ARN goes in the secret `AWS_ROLE_ARN`);
   - the API Gateway CloudWatch Logs role in both data regions (`scripts/deploy.sh` stops with a message if it is not set);
   - the SAM artifact bucket of each data region (`us-east-2` and `us-west-2`). `deploy.sh` checks that both are reachable
     before it starts. The demo uploads only under the prefix `<stack name>/` and never creates or deletes the buckets.
3. **A parent DNS zone you can delegate from.** The demo creates its own public subzone `drdemo.nube-segura.com` (stack `zone`) and
   writes every DNS record there, so the parent zone is never changed by the demo except for one NS record that the DNS owner of
   the parent zone adds and later removes. The API domain is `api.drdemo.nube-segura.com`. If you fork this, use a zone name you control.
4. **A GitHub repository** with a GitHub Environment named `dev`. The workflows assume the baseline deploy role through OIDC;
   its ARN is stored as the secret `AWS_ROLE_ARN`.
5. **Owner credentials** (for example SSO administrator) for the one-time setup, for the manual runbook steps (unplanned failover)
   and for the final manual cleanup.
6. **Tools on your workstation** for the scripts and the local checks: AWS CLI v2, `bash` 4+ (Linux, macOS with a newer
   bash, or Git Bash), GNU `date`, `jq`, `curl`. The `deploy` workflow installs its own SAM CLI; locally you also need
   the SAM CLI and the Lambda Python runtime version if you run `scripts/deploy.sh --steps api` yourself.
7. **Aurora PostgreSQL and instance class available for Global Database** in both data regions. The deploy script checks
   this before creating anything (see [ADR 0002](docs/adr/0002-aurora-postgresql-and-instance-class.md)). Manual check:

   ```bash
   aws rds describe-orderable-db-instance-options --region us-east-2 --engine aurora-postgresql \
     --engine-version 16.15 --db-instance-class db.r6g.large \
     --query 'OrderableDBInstanceOptions[?SupportsGlobalDatabases].DBInstanceClass' --output text
   ```

8. **No personal data.** The demo stores only amounts, movement types and times. Enter synthetic values only.

## GitHub Environment `dev`: variables and secrets

Create the Environment under *Settings > Environments > dev*. The workflows read exactly these names and nothing else.
The first step of each workflow fails with a clear message when a required one is missing.

| Name | Kind | Required by | Meaning |
|---|---|---|---|
| `AWS_REGION_PRIMARY` | variable | all four workflows | Region of the primary database and API at creation, for example `us-east-2` |
| `AWS_REGION_SECONDARY` | variable | all four workflows | Region of the secondary database and API at creation, for example `us-west-2` |
| `AWS_REGION_GLOBAL` | variable | all four workflows | Region of the zone, bootstrap and dns stacks, for example `us-east-1`. Must differ from the two data regions |
| `API_DOMAIN_NAME` | variable | deploy, simulate-outage, failover | Custom domain of the API, a host name inside the subzone: `api.drdemo.nube-segura.com` |
| `HOSTED_ZONE_ID` | variable | deploy, simulate-outage, failover (destroy: optional, only used to list ACM records) | Id of the public hosted zone `drdemo.nube-segura.com` (output `HostedZoneId` of the `zone` stack) that contains `API_DOMAIN_NAME` |
| `DB_INSTANCE_CLASS` | variable, optional | deploy | Aurora instance class. Default `db.r6g.large` from `parameters/dev.json`. Never a `db.t*` class |
| `ENGINE_VERSION` | variable, optional | deploy | Aurora PostgreSQL version. Default `16.15` from `parameters/dev.json`. Must support Global Database in both regions |
| `ALERT_EMAIL` | variable, optional | deploy | E-mail subscribed to the alarm topics. Empty means no subscription. AWS sends a confirmation message you must accept |
| `AWS_ROLE_ARN` | **secret** | all four workflows | ARN of the account baseline deploy role that the workflows assume through GitHub OIDC. `scripts/sync-github-env.sh` creates it with the value `REPLACE_ME`; the owner replaces it in GitHub, and the first step of the deploy workflow stops while it is still `REPLACE_ME` |

No Cognito password or token is stored in GitHub: the workflows need none. The two demo users are created once by the owner with
`.github/workflows-local/provision-users/provision_users.py` (see below).

Environment protection rules (required reviewers, deployment branches) are owner-side GitHub settings that no file in this repository can
apply. Here the Environment has no required reviewers; the controls are the typed confirmations and the check that the drill workflows
run from `main`.

## One-time setup

Done once, by hand, with owner credentials. Replace the placeholders.

Run steps 1 to 4 in this order, with the owner's own credentials (the baseline deploy role cannot create IAM roles, which is why the
CloudFormation execution role is created by hand). All commands use placeholders.

**1. Zone stack** (the public subzone, `us-east-1`). It creates the hosted zone `drdemo.nube-segura.com` and outputs `HostedZoneId` and
`NameServers`:

```bash
aws cloudformation deploy \
  --region us-east-1 --profile <owner-profile> \
  --stack-name stk-useast1-drdemo-zone-dev \
  --template-file templates/zone.yaml \
  --tags team-owner=nube-segura project-name=aws-multi-region-aurora-failover-active-passive app-name=dr-demo repo-name=aws-multi-region-aurora-failover-active-passive env-type=dev
aws cloudformation describe-stacks --region us-east-1 --profile <owner-profile> --stack-name stk-useast1-drdemo-zone-dev \
  --query 'Stacks[0].Outputs' --output table
```

**2. NS delegation** in the parent zone. The DNS owner of the parent zone adds one NS record `drdemo.nube-segura.com` (TTL 300) with
the four values of `NameServers`. Command shape, run by that owner with their own profile:

```bash
aws route53 change-resource-record-sets --profile <dns-owner-profile> --hosted-zone-id <parent-zone-id> \
  --change-batch file://<ns-change>.json   # Action UPSERT, Name drdemo.nube-segura.com, Type NS, TTL 300, the four name servers
```

Wait until `dig NS drdemo.nube-segura.com` shows the four name servers. `scripts/deploy.sh` checks this and stops before the `api` step otherwise.

**3. Bootstrap stack** (the CloudFormation execution role only, `us-east-1`). It needs the zone id of step 1. Apply it with a change set and
read it before executing:

```bash
aws cloudformation deploy \
  --region us-east-1 --profile <owner-profile> \
  --stack-name stk-useast1-drdemo-bootstrap-dev \
  --template-file templates/bootstrap.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --no-execute-changeset \
  --tags team-owner=nube-segura project-name=aws-multi-region-aurora-failover-active-passive app-name=dr-demo repo-name=aws-multi-region-aurora-failover-active-passive env-type=dev \
  --parameter-overrides \
    EnvType=dev \
    HostedZoneId=<hosted-zone-id> \
    AwsRegionGlobal=us-east-1 \
    AwsRegionPrimary=us-east-2 \
    AwsRegionSecondary=us-west-2
# review the change set in the CloudFormation console or with describe-change-set, then execute it
```

Notes:

- The stack name must be exactly `stk-useast1-drdemo-bootstrap-dev` (`stk-<global region without dashes>-drdemo-bootstrap-dev`):
  `scripts/deploy.sh` looks it up by that name and passes its output `CfnExecRoleArn` to CloudFormation. If your global region is not
  `us-east-1`, change the region and the name.
- The role may change records only in the hosted zone of step 1, and read only the `<stack name>/` prefix of the baseline artifact buckets.
- Optional parameter `PermissionsBoundaryArn=<policy arn>` applies a permissions boundary to every role.
- The deploy and destroy workflows never touch the `zone` and `bootstrap` stacks; `scripts/destroy-bootstrap.sh` deletes them (see [Destroy everything](#destroy-everything)).
- The template is about 33 KB and is sent inline, so it must stay under the 51,200 byte limit of CloudFormation;
  `scripts/tests/test-template-size.sh` fails when `bootstrap.yaml`, `zone.yaml` or `dns.yaml` reaches it (there is no artifact bucket in `us-east-1`).

**4. GitHub values.** Put the variables of the table above in `.github/workflows-local/dev.env` and run
`bash scripts/sync-github-env.sh` (add `--dry-run` first). It sets the variables and creates the secret `AWS_ROLE_ARN` with the value
`REPLACE_ME`; it never overwrites an existing secret. Then **the owner replaces `AWS_ROLE_ARN`** in *Settings > Environments > dev* with the
ARN of the baseline deploy role. Set the deployment branch of the Environment to `main`.

**5. Demo users** (after the first deploy has created the Cognito stacks): copy
`.github/workflows-local/provision-users/.env.example` to `.env` in the same folder (git-ignored), put your AWS profile, the regions, the
two user e-mails and the two passwords in it, and run:

```bash
python .github/workflows-local/provision-users/provision_users.py
```

It creates `bank-operator` and `dashboard-viewer` in the primary pool in confirmed state (idempotent) and polls the replica region until
they appear there. Details: [.github/workflows-local/README.md](.github/workflows-local/README.md).

## Deploy

Deploy is **manual only** (`workflow_dispatch`); a push never deploys, because the stack costs money while it runs.

1. Define the variables and the secret above in the `dev` Environment (and finish the one-time setup).
2. *Actions > deploy > Run workflow* on branch `main`.
3. The workflow validates the configuration (it stops if `AWS_ROLE_ARN` is still `REPLACE_ME`), then runs `scripts/deploy.sh` in three groups, with a fresh OIDC login
   before each because the role session lasts one hour:
   1. `--steps edge,cognito,network,db-primary`
   2. `--steps db-secondary`
   3. `--steps schema,api,dns,dashboard`
4. The last step prints one `published: https://<id>.cloudfront.net/` line for each site (the monitoring dashboard and the banking app).

Stack layout, per data region: `cognito` (user pool and KMS multi-region key in us-east-2, replica in
us-west-2, deployed in two passes) -> `network` (VPC `10.40.0.0/24` in us-east-2, `10.41.0.0/24` in us-west-2, two
private subnets) -> `database` (KMS key, security groups, Aurora, master secret, alarms) -> `api`; `edge` in us-east-2; global
(`us-east-1`): `zone` and `bootstrap` (both by hand) and `dns`. SAM artifacts go to the baseline bucket of each region. Details: [docs/technical.md](docs/technical.md#stacks).

The same script runs from a workstation with owner credentials (`bash scripts/deploy.sh --dry-run` prints the plan
without calling AWS). It is safe to repeat. It never redeploys the database stacks once a drill or failover swapped the
roles, and it keeps the current Route 53 weights. Details: [docs/technical.md](docs/technical.md#delivery).

## Use it

### Online banking app and monitoring dashboard

Open the two CloudFront addresses printed by the publish step and sign in on each page (`bank-operator` on the banking app,
`dashboard-viewer` on the dashboard; the tokens are kept in `sessionStorage` of that tab only, never published). In the **banking app** choose deposit or withdrawal, enter an amount and press Execute: it shows the result, the new
balance, the region and backend that answered, the database role, the round-trip and server times, and retries by itself (with one
`Idempotency-Key`) for up to 60 seconds if a region fails. The **monitoring dashboard** is read-only: serving region, database role, balance,
movements per region, the latest 50 movements, a banner and timeline when the region changes, its own poll round trips, and a **Verify** button
for the ledger consistency check. To see the addresses later:

```bash
aws cloudformation describe-stacks --region us-east-2 --stack-name stk-useast2-drdemo-edge-dev \
  --query "Stacks[0].Outputs[?OutputKey=='DistributionDomainName' || OutputKey=='BankDistributionDomainName'].[OutputKey,OutputValue]" --output text
```

### Postman

Import `postman/aws-multi-region-aurora-failover-active-passive.postman_collection.json` and `postman/aws-multi-region-aurora-failover-active-passive.postman_environment.json`. In the
environment set `baseUrl` (`https://api.drdemo.nube-segura.com`, no trailing slash) and `cognito_id_token` (secret; an ID token of a demo user, valid
15 minutes). Folders `01 Health`,
`02 Transactions` (deposit, withdrawal, overdraft, validation, idempotent repeat) and `03 Account, consistency and stats` are functional
checks with tests; `04 DR drill` is the set of requests to run before, during and after the drill. Every response carries `X-Served-By-Region`.

### DR drill

Follow [docs/dr-runbook.md](docs/dr-runbook.md). The short version, with the two workflows (*Actions*, branch `main`):

1. `simulate-outage`: `action` = `fence`, `region` = `us-east-2`, `confirm` = `us-east-2` (reserved concurrency 0 on its six functions).
2. `failover`: `direction` = `to-secondary`, `confirm` = `failover` (activates the Cognito replica, planned switchover, weights 0/255, validation).
3. `failover`: `direction` = `to-primary`, `confirm` = `failover` (unfence, switch back, deactivates the Cognito replica, weights 255/0, validation).

The scripts in `scripts/dr/` do the same steps one by one with **your** owner credentials; they read the regions from
`AWS_REGION_PRIMARY`, `AWS_REGION_SECONDARY` and `AWS_REGION_GLOBAL`, and `40-validate.sh` / `45-consistency.sh` also need `API_DOMAIN_NAME`
and, for the authenticated calls, `COGNITO_ID_TOKEN`. The workflow `failover` holds no token, so run `45-consistency.sh` yourself after it.

## Cost

**Unverified estimate.** It was written before the first deployment, from recalled public list prices (us-east, on-demand) and assumed
usage (below one request per second). No bill has been compared with it yet. Check the AWS Pricing Calculator before you rely on it.

| Period (everything running) | Estimate (USD) |
|---|---|
| Per hour | about 0.54 |
| Per day | about 13.0 (budget with USD 15 as a safe upper bound) |
| Per month (730 h) | about 395 (budget with USD 450 as a safe upper bound) |
| An 8-hour drill | about 4.30 |

Main cost driver: two provisioned Aurora `db.r6g.large` instances, about 97 percent of the total (about USD 380 per
month). Everything else (API Gateway, Lambda, logs, KMS, CloudFront, S3, Route 53 records) is under USD 15 per month.
There is no NAT gateway, VPC endpoint, WAF or load balancer. The subzone adds about USD 0.50 per month while it exists. If `db.r5.large` is needed instead, add about USD 44 per month. **The main way to save money is to
run it for hours and destroy it.** Billing data lags by 8 to 24 hours, so the destroy workflow is the real control.
Full breakdown and recommended budget alerts: [docs/cost-and-cleanup.md](docs/cost-and-cleanup.md).

## Destroy everything

1. *Actions > destroy > Run workflow*. Type `destroy-aws-multi-region-aurora-failover-active-passive` in `confirm` and `disable-deletion-protection` in
   `confirm_deletion_protection`. The boolean input `keep_final_snapshots` (default off) keeps the final Aurora cluster snapshots; by default they are
   deleted. Equivalent locally: `bash scripts/destroy.sh` (add `--dry-run` first to see the plan; `--keep-final-snapshots` keeps the snapshots).
2. The order is: deletion protection off (confirmed), dns, api stacks, Cognito stacks (pool deletion protection lifted by a stack update, replica
   first, then both retained KMS keys scheduled for deletion with the 7-day minimum window), detach every global cluster member using the
   **live** roles, database stacks (final snapshots, deleted afterwards) and then the network stacks, edge (both buckets emptied with all versions),
   then the SAM objects of this project (only under the `<stack name>/` prefixes of the baseline buckets; the buckets stay), then a **leftover check**:
   everything tagged `repo-name=aws-multi-region-aurora-failover-active-passive` must be gone, except KMS keys pending deletion and the `zone` and
   `bootstrap` stacks. Anything else fails the run and is listed.
3. **The DNS owner removes the NS record** `drdemo.nube-segura.com` from the parent zone (the same command as in the setup with Action `DELETE`
   and the same values), so no delegation points to a deleted zone.
4. **Then delete the two global stacks locally** with the owner's credentials (the workflow runs under the execution role and cannot delete it):
   `AWS_PROFILE=<owner profile> bash scripts/destroy-bootstrap.sh` (add `--dry-run` first). It stops if the public DNS still delegates the subzone,
   asks for a typed phrase, deletes every record of the subzone except SOA and NS, deletes the `zone` stack and the `bootstrap` stack
   (`stk-useast1-drdemo-zone-dev`, `stk-useast1-drdemo-bootstrap-dev`) and repeats the leftover check, which this time expects nothing.
5. **Delete by hand afterwards** (details and commands in [docs/cost-and-cleanup.md](docs/cost-and-cleanup.md)):
   - any CloudWatch log groups still listed;
   - any Aurora cluster you created by hand during the unplanned-failover rebuild;
   - the GitHub Environment variables and secrets, and your budget alerts, if the demo is over.

The account baseline (OIDC provider, deploy role, API Gateway log role, artifact buckets) is not part of this project and is not removed.

## What was and was not verified

**Deployed and working since 2026-11-10 (ADR 0017).** The Cognito authentication, the region realignment (Cognito primary and the two sites in
`us-east-2`, replica in `us-west-2`, `bootstrap` and `dns` in `us-east-1`) and the two-pass Cognito deploy reached a healthy state in the former `prod` environment
of the previous account after two deploy runs (the first failed on a Cognito encryption setting and was fixed). **Not yet done after that deployment:** a token
issued through the replica has not been checked against the `us-west-2` authorizer's `iss` in a recorded run, and the owner-side
verification of the confirmation of the alert e-mail subscription is open.

**Dev account run (2026-12-20 to 2026-12-22, `dev` environment).** Deploy, drill and teardown used the local runners in
`.github/workflows-local/`; the GitHub workflows were not run for this account, so GitHub deploy and destroy have never run in `dev`.
The drill of 2026-12-21 was a planned switchover: fence 23 s, failover 3 min 37 s (Aurora step 57 s), failback 3 min 15 s (Aurora
step 56 s). In the failback, clients still on `us-west-2` got `503 database_unavailable` for about 1 minute (01:16:56 to 01:17:57 UTC).
The switchover reported no data lost (RPO 0), but no writes were in flight, so this is not
evidence of the RPO. After the failback the operator saw the dashboard's ledger check report the ledger as consistent (the output was
not saved). The automated runner, `scripts/dr/40-validate.sh` and a deployment verification were not run. The teardown ran
on 2026-12-22 from 03:49 to 04:21 UTC (12 stacks); only KMS keys pending deletion were left.

**Cognito-era drill measured (2026-11-11; one run, planned path only).** The automated runner (`scripts/e2e`) drove the fence,
`failover` to-secondary and `failover` to-primary on the deployed environment of the previous account. Verdict PASS; write RTO 196.8 s to-secondary and
82.7 s to-primary; measured RPO 0 (504 of 504 movements stored); replication lag at most 933 ms (`AuroraGlobalDBReplicationLag`).
Details, method and limits (negative DNS convergence, secondary sign-in availability 70 % and 43 %, failover probe deposits skipped
because the workflow has no token): [docs/dr-test-report.md](docs/dr-test-report.md) and [runbook](docs/dr-runbook.md#observed-values).
These write RTO values are not comparable with the 195 s total-workflow figure of 2026-10-14 below.

**Baseline deployed and observed (2026-10-14, previous AWS account, former `prod` environment; API key era).** All 11 project stacks reached `CREATE_COMPLETE` or `UPDATE_COMPLETE`.
The first deployment attempts needed fixes (engine version, security group prefix, execution role permissions, the certificate request, the
schema bootstrap timing, the lag gate; see the git history), and the final layout was created from scratch after the network split.
A read-only verification of the deployed resources against the templates found
no mismatch that needed an IaC change: network ranges, private subnets without internet gateway, NAT or endpoints, security groups, the
global cluster with writer and secondary, instances `db.r6g.large` on engine `16.15`, customer managed keys, IAM authentication on, Data API
off, 1-day backups, six functions per region (`python3.14`, arm64), roles `iamr-*`, API key required on every method except `OPTIONS`, usage
plan (all replaced by Cognito, ADR 0017), custom domain and certificates, weighted records 255/0, private buckets behind CloudFront with the CSP, 14 alarms in OK, no error lines
in two hours, mandatory tags. The unauthenticated `GET /health` answered `403` and both sites answered `200`.

**Drill observed on 2026-10-14 (history, API key era).** A planned drill there and back: fence 41 s; `failover` to-secondary 195 s (switchover 36 s, DNS change about 70 s);
to-primary 170 s (switchover 35 s); writes unavailable about 35 to 40 s per switchover; ledger consistent after both
([runbook](docs/dr-runbook.md#observed-values-2026-10-14-history); values from the workflow runs, one run each). These are total workflow
durations; the last instrumented measurement is the 2026-11-11 drill above.

**Checked offline** (CI runs these commands, except `sam build`; last recorded results are from 2026-10-13, before the network stack split,
and this documentation stage did not re-run them):

- Backend: `ruff check`, `ruff format --check`, `mypy --strict`, `import-linter`, and `pytest` tests with fakes and fake database
  connections (CI coverage gate: 85 percent).
- Both sites: `node --test` and a JavaScript syntax check; both were also exercised against a local mock API (`scripts/dashboard-mock.mjs`).
- Templates: `cfn-lint`, `sam validate --lint` and a grep that forbids internet gateways, NAT and endpoints. No security scanner of
  the templates runs in CI at the moment; the `checkov` skip notes in the templates come from an earlier version.
- Scripts: `shellcheck`, `bash -n`, `--dry-run` of every script, stub tests of the consistency, publish, Cognito deploy and lag-gate scripts.
- Workflows: `actionlint`. Postman and JSON files: syntax only.
- This documentation: names, endpoints, parameters, variables, secrets, scripts and flags it mentions were checked by `grep`
  against the code, templates, scripts and workflows when it was written.

**Not verified** (needs a real run):

- The unplanned failover (`--allow-data-loss`), the measurement of the data gap and the manual rebuild of a secondary in `us-east-2`
  (written from the AWS documentation, never run).
- The GitHub `deploy` and `destroy` workflows in the `dev` account (the teardown of 2026-12-22 used the local runner).
- Deletion protection: `parameters/dev.json` sets it to `false` for Aurora and Cognito (the demo is destroyed after use); the earlier `prod` file set `true`.
- CloudFormation drift of the database stacks after the drill ([ADR 0005](docs/adr/0005-database-stacks-not-redeployed-during-drills.md) says it is
  expected and harmless; drift detection was not run), the permissions of the organization role beyond what the runs used, and the package
  contents of the Lambda functions.
- The cost figures, the "RPO about one second" figure of the unplanned path (a typical value, not a guarantee), the 15-minute RTO as a
  guarantee (one instrumented measurement, on 2026-11-11, planned path only), and the time resolvers and keep-alive connections take to follow a
  weight change.
- That CloudTrail and budget alerts exist in the account (assumed, outside this project).

Accepted risks of a demo (recorded in [docs/adr/](docs/adr/)): local Cognito users without MFA or federation as the only credential, no WAF, one instance per
cluster (not highly available inside a region), one-day backups, default CloudFront certificate, no Lambda reserved
concurrency in the template ([ADR 0012](docs/adr/0012-no-lambda-reserved-concurrency-in-template.md)).

## Known limitations

- Replaying an `Idempotency-Key` with a different payload returns the original result (`200`) and ignores the new payload;
  there is no conflict error.
- The workflows run only a planned switchover. `scripts/dr/20-promote.sh --unplanned` asks for the typed phrase `allow-data-loss <region>`
  only on an interactive terminal; it cannot be passed as a flag or run from a non-interactive job.
- `scripts/dr/10-simulate-outage.sh` is named for the drill but is also the **fence** that protects against split brain
  after an unplanned failover (same mechanism, reserved concurrency 0).
- For live demos, `demo-1-outage`, `demo-2-failover` and `demo-3-failback` run the same steps with no inputs (see the runbook).
- `deploy`, `destroy`, `simulate-outage`, `failover` and the three `demo-*` workflows share one concurrency group; GitHub keeps one pending run per group, so check the run
  list after dispatching (a pending run can silently replace another).
- The global `zone` and `bootstrap` stacks (`stk-useast1-drdemo-zone-dev`, `stk-useast1-drdemo-bootstrap-dev`) are created by hand and deleted with `scripts/destroy-bootstrap.sh` (local, owner credentials); the workflows never touch them.
- The API Gateway `OPTIONS` methods (CORS preflight), `GET /health` and the gateway's own error responses need no token; the gateway errors and preflight answer
  `Access-Control-Allow-Origin: *`; the functions echo only the two site origins.
- The scripts fix the environment to `dev`; the templates also accept `prod`, but there is no prod parameter file ([ADR 0019](docs/adr/0019-dev-account-environment-and-subzone.md)).
- There is one instance per cluster: no reader replica inside a region (a possible later feature).

## Repository layout

```
templates/            zone, bootstrap, cognito, network, edge, database, api, dns (one SAM/CloudFormation template per stack)
parameters/dev.json   the only file with environment-specific values
samconfig.toml        sam build and deploy settings for the api template (and sam validate for the database template)
src/backend/          hexagonal Python package, Lambda handlers, tests
src/bank/             online banking app (static, no build step)
src/dashboard/        read-only monitoring dashboard (static, no build step)
scripts/              deploy.sh, destroy.sh, destroy-bootstrap.sh, init-schema.sh, publish-*.sh, dr/ (drill), lib/, sql/, tests/
postman/              collection and environment
.github/workflows-local/  local runners of the workflows; provision-users/ creates the demo users
docs/ docs-es/        product documentation (English first; Spanish runbook copy)
.github/workflows/    ci.yml, deploy.yml, destroy.yml, simulate-outage.yml, failover.yml
```

Local checks (the same commands as CI) are listed in [src/backend/README.md](src/backend/README.md). Branching is
trunk-based on `main`; there is a single environment, `dev`.
