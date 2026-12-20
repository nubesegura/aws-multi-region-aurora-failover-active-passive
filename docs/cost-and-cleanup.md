# Cost and cleanup

> **Every cost figure here is an unverified estimate.** It comes from FinOps reviews written before the first deployment: the prices
> are mostly recollections of public on-demand list prices (us regions) and the usage is assumed (below one request per second, a few
> hundred movements). The demo was deployed on 2026-10-14 and extended with Cognito on 2026-11-10, but no bill or Cost Explorer figure has been compared with the estimate yet.
> Re-check in the AWS Pricing Calculator before relying on them.

## Estimated cost while everything runs (730 hours a month)

| Period | Estimate (USD) | Safe upper bound for budgeting |
|---|---|---|
| Per hour | about 0.54 | |
| Per day | about 13.0 | about 15 |
| Per month | about 395 | about 450 |
| An 8-hour drill | about 4.30 | |

By stack:

| Stack | USD per month | USD per day |
|---|---|---|
| zone and bootstrap (`us-east-1`), edge (two sites, `us-east-2`), dns (`us-east-1`); network stacks (VPC, subnets, route tables: no charge) | about 0 | about 0 |
| cognito (`us-east-2` pool and KMS multi-region key, `us-west-2` replica key; Essentials tier, 2 demo users) | about 2.1 (two KMS keys about 2.00, replication a cent or so; FinOps pre-deploy estimate, unverified) | about 0.07 |
| database `us-east-2` (writer instance 189.80, storage, I/O, replicated I/O, KMS key, master secret, alarms) | about 196.40 | about 6.46 |
| database `us-west-2` (reader instance 189.80, storage, I/O, KMS key, alarms) | about 195.00 | about 6.41 |
| api `us-east-2` (Lambda, API Gateway, logs, alarms) | about 0.37 | about 0.01 |
| api `us-west-2` | about 0.37 | about 0.01 |
| **Total** | **about 395** | **about 13.0** |

The per-stack figures are the original estimate; the banking-ledger change (two more functions per region, more alarm metrics, a second
site) was estimated at about USD 0.95 per month more, and Cognito (pool, two KMS keys, replication, one more alarm) at about USD 2.1 more, so the total is about USD 395 per month (FinOps pre-deploy review of 2026-11-10, no bill compared). The split of the database and api rows was not redone.

### Cost drivers

- **Two provisioned Aurora instances (`db.r6g.large`) are about 97 percent of the cost** (about USD 380 per month in total).
  Each is billed per hour from creation until deletion, whether or not anyone uses it.
- Storage, I/O and cross-region replication traffic are small for a demo.
- Everything else (API Gateway, Lambda, logs, KMS keys, SNS, CloudFront, S3, Route 53 alias records) is under USD 15 per month.
- Eight alarms exist per data region (16 alarms; the errors and throttles alarms use one metric per function, about 36 alarm metrics in
  total at about USD 0.10 each per month, unverified).
- There is **no** NAT gateway, VPC endpoint, WAF (accepted risk), load balancer or public IPv4 address, which would each add a fixed monthly
  charge.
- The subzone `drdemo.nube-segura.com` adds about USD 0.50 per month while it exists (zero after `scripts/destroy-bootstrap.sh`).
- Not included: the parent domain, data
  transfer from your own clients, and anything outside this project.
- Fallback instance class `db.r5.large` adds about USD 44 per month (about USD 14.33 per day in total).

### How to keep it low

- **Run it for hours, then destroy it.** That is the only large lever. Burstable (`db.t*`) classes are not supported by
  Global Database, and a cluster in a global database cannot simply be stopped as far as is known (verify in the RDS
  documentation before relying on it).
- Reserved instances do not pay off for a demo.
- Billing data lags by 8 to 24 hours, so budget alerts are late warnings; the destroy workflow is the real control.

### Recommended budget alerts (owner action, outside this repository)

| Alert | Setting |
|---|---|
| Monthly budget filtered by tag `project-name=aws-multi-region-aurora-failover-active-passive` | USD 75, notify at 50 %, 80 %, 100 % and forecast 100 % |
| Daily safety budget | USD 15 |
| "After destroy" watch | USD 2 per month on the same tag, to catch leftovers |
| Cost Anomaly Detection | By service, threshold USD 10 |

The tag must be activated as a cost allocation tag in the Billing console before it can filter a budget.

## Destroy everything

Destroying is irreversible: the databases and their data are deleted. A final cluster snapshot is taken for each cluster
(`DeletionPolicy: Snapshot`) and, by default, **deleted again** once the database stacks are gone, so that nothing tagged for the project is
left (`DeletionPolicy` cannot be driven by a parameter of this template, so this is done by the script). To keep them, run the workflow with
`keep_final_snapshots` on (or `scripts/destroy.sh --keep-final-snapshots`): their encryption key is itself scheduled for deletion after
30 days, so they are usable for 30 days at most, and the leftover check reports them as kept on purpose.

The goal is that, after the destroy workflow **plus** one local command (`scripts/destroy-bootstrap.sh`), nothing tagged
`repo-name=aws-multi-region-aurora-failover-active-passive` remains, except KMS keys in `PendingDeletion` / `PendingReplicaDeletion` (the 7-day minimum window
cannot be shortened; they disappear by themselves).

### With the workflow

1. *Actions > destroy > Run workflow* on `main`. The Environment `dev` must define `AWS_REGION_PRIMARY`,
   `AWS_REGION_SECONDARY`, `AWS_REGION_GLOBAL` and the secret `AWS_ROLE_ARN` (the account baseline deploy role; and, optionally,
   `HOSTED_ZONE_ID`, used only to list the ACM validation records). `destroy` shares the concurrency group
   `drdemo-dev-infrastructure` with deploy, simulate-outage and failover.
2. Type `destroy-aws-multi-region-aurora-failover-active-passive` in `confirm` and `disable-deletion-protection` in `confirm_deletion_protection`.
3. The workflow runs `scripts/destroy.sh` in three groups with a fresh OIDC login before each (the role session lasts one hour):
   `--steps 1-3`, `--steps 4-6` (databases, networks and edge at the same time), `--steps 7-8`. The workflow input `keep_final_snapshots`
   (default off) is passed to every group as `--keep-final-snapshots`.
4. The run ends with the leftover check (step 8): it fails, listing them, if anything tagged for the project still exists apart from KMS keys
   pending deletion and the global `zone` and `bootstrap` stacks.
5. The DNS owner removes the NS record `drdemo.nube-segura.com` from the parent zone (before the next step, so no delegation points to a deleted zone).
6. Then, locally, with the owner's credentials: `AWS_PROFILE=<owner profile> bash scripts/destroy-bootstrap.sh` (see below).

The teardown needs the current `templates/bootstrap.yaml`: if the `bootstrap` stack was created from an older copy, update it by hand (change set, owner credentials) before the destroy.

If a previous run left the primary Cognito stack in `DELETE_FAILED` with the user pool still protected, the script stops and prints the manual recovery (a full `update-user-pool` with the KMS key configuration, then rerun); other stuck states (`ROLLBACK_COMPLETE`, `UPDATE_ROLLBACK_FAILED`) need a read-only investigation of the stack events first.

### From a workstation

```bash
export AWS_REGION_PRIMARY=us-east-2 AWS_REGION_SECONDARY=us-west-2 AWS_REGION_GLOBAL=us-east-1
bash scripts/destroy.sh --dry-run     # prints the whole ordered plan, calls no AWS API
bash scripts/destroy.sh               # asks you to type both phrases
```

Options: `--confirm destroy-aws-multi-region-aurora-failover-active-passive`, `--confirm-deletion-protection disable-deletion-protection` (to pass the phrases
as flags), `--steps 1-8` (or `1-3`, `4-6`, `7-8`, `4`), `--eni-wait-seconds N` (pause before the database stacks, default 180),
`--keep-final-snapshots` (keep the final snapshots; give it to every group).

### Order

| Step | What happens |
|---|---|
| 0 | You type `destroy-aws-multi-region-aurora-failover-active-passive` |
| 1 | You type `disable-deletion-protection`; deletion protection is switched off on both clusters and on the global cluster (in `parameters/dev.json` `DeletionProtection` is `false`, so this step only matters for a long-lived environment where it is `true`; the primary Cognito user pool has its own deletion protection, `INACTIVE` in dev, lifted in step 3 when needed) |
| 2 | dns stack deleted (the weighted records go away) |
| 3 | api stacks deleted in both regions, then the Cognito stacks: the primary stack is **updated through CloudFormation** with `UserPoolDeletionProtection=INACTIVE` (a direct `update-user-pool` call would overwrite the KMS key configuration and fail), replica attachment set `INACTIVE`, the replica-region stack deleted before the primary one (Cognito needs the replica-region key enabled to remove the pool replica, so both keys carry `DeletionPolicy: Retain`), then both Cognito KMS keys scheduled for deletion by the script (7-day minimum window, replica first). A rerun finds the keys again by alias and tags |
| 4 | The **live** writer is read with `describe-global-clusters` (roles may have swapped during drills); every member of the global cluster is detached, non-writers first, the writer last |
| 5 | Database stacks deleted, the former secondary first; each cluster takes a final snapshot, which is deleted once the stack is gone (unless `--keep-final-snapshots`). Then the network stacks of both data regions (VPC, subnets, route tables). Lambda network interfaces can delay the VPC deletion for some minutes: the script pauses (`--eni-wait-seconds`) and you can run it again |
| 6 | The dashboard and banking buckets are emptied including every version and delete marker, then the edge stack deleted |
| 7 | The SAM objects of this project deleted from the baseline artifact buckets of the two data regions: only keys under the `<api stack name>/` prefix, never the buckets |
| 8 | Leftover check: everything tagged `repo-name=<project>` in the three regions (Resource Groups Tagging API) must be gone; KMS keys pending deletion and the global `zone` and `bootstrap` stacks are expected, stale index entries of deleted resources are ignored; anything else is listed and the script exits non-zero. Log groups, the RDS master secret and ACM records are also listed, with the commands to delete them |

The script is safe to repeat (missing stacks are skipped). A stack that fails to delete is reported with its failed
resources and the script stops; it never retries or forces a deletion.

### What to delete by hand afterwards

| Item | Why it remains | How |
|---|---|---|
| NS record `drdemo.nube-segura.com` in the parent zone | Added by the DNS owner of the parent zone; the demo cannot and must not edit that zone | **Before the next row:** the DNS owner removes it (same change as in the README with Action `DELETE`, same values and TTL) |
| Stacks `stk-useast1-drdemo-zone-dev` (public subzone) and `stk-useast1-drdemo-bootstrap-dev` (CloudFormation execution role and policies) | They are applied by hand and the workflow runs under the execution role, so it cannot delete them | Locally, with the owner's credentials: `AWS_PROFILE=<owner profile> bash scripts/destroy-bootstrap.sh` (typed phrase `delete-bootstrap-aws-multi-region-aurora-failover-active-passive`, `--dry-run` first). It refuses while other stacks of the demo exist or while the public DNS still delegates the subzone, deletes every record of the subzone except SOA and NS, deletes both stacks and runs the leftover check expecting nothing |
| SSM SecureString `/drdemo/dev/api-key` (`us-east-1`), **only if it still exists from the baseline deployment** | Created by the removed `scripts/init-api-key.sh` during the first version, not by a stack; nothing uses it any more | `aws ssm delete-parameter --region us-east-1 --name /drdemo/dev/api-key` (owner credentials) |
| Demo users `bank-operator` and `dashboard-viewer` | Live inside the Cognito pool and go with it | Nothing |
| Account baseline (OIDC provider and deploy role, API Gateway log role, SAM artifact buckets) | Account-wide resources that are not part of this project; the destroy never deletes the buckets | Nothing |
| Final cluster snapshots (both regions) | Deleted by step 5 by default. Only with `--keep-final-snapshots` / `keep_final_snapshots`: a few cents per month | Step 8 prints `aws rds delete-db-cluster-snapshot --region <region> --db-cluster-snapshot-identifier <id>` for each kept snapshot |
| KMS keys pending deletion | 30-day deletion window for the database keys; the Cognito keys use the 7-day minimum (`PendingDeletion`, or `PendingReplicaDeletion` for the primary multi-Region key until its replica is deleted). The leftover check reports them as expected | Nothing, or cancel with `aws kms cancel-key-deletion --region <region> --key-id <id>` if you still need a snapshot |
| Master secret `sm-useast2-drdemo-master-dev-<suffix>` | Removed with the database stack; a deleted secret keeps its name reserved during its recovery window (the suffix avoids a clash on redeploy) | Listed by step 8; wait for the window or delete it with `aws secretsmanager delete-secret` if you want it gone sooner |
| CloudWatch log groups | Groups that CloudFormation did not remove keep their retention | Step 8 prints `aws logs delete-log-group --region <region> --log-group-name '<name>'` (check the prefix first, some are shared) |
| ACM DNS validation CNAME records in the subzone | CloudFormation does not remove them | Step 8 lists their names (needs `HOSTED_ZONE_ID`); `scripts/destroy-bootstrap.sh` deletes every record of the subzone together with the zone |
| API Gateway account setting of the two data regions | Owned by the account baseline, not by this project: it keeps pointing to the baseline log role, which still exists. | Nothing |
| **Any Aurora cluster you created by hand** during the unplanned-failover rebuild ([runbook U7](dr-runbook.md#u7-manual-rebuild-of-a-secondary-in-us-east-2-for-failback)) | Not owned by CloudFormation; about USD 6.40 per day each | Check `aws rds describe-db-clusters` in both regions after the destroy and delete what remains |
| Manual snapshots you took during the drill | Not tagged for cleanup | `aws rds describe-db-cluster-snapshots --snapshot-type manual` in both regions |
| GitHub Environment `dev` variables and secrets; budget alerts | Outside AWS | Remove them if the demo is over |

### Verify that nothing is left (read-only)

```bash
aws cloudformation list-stacks --region us-east-2 --query "StackSummaries[?contains(StackName,'drdemo') && StackStatus!='DELETE_COMPLETE'].StackName"
aws cloudformation list-stacks --region us-west-2 --query "StackSummaries[?contains(StackName,'drdemo') && StackStatus!='DELETE_COMPLETE'].StackName"
aws cloudformation list-stacks --region us-east-1 --query "StackSummaries[?contains(StackName,'drdemo') && StackStatus!='DELETE_COMPLETE'].StackName"
aws rds describe-db-clusters --region us-east-2 --query 'DBClusters[].DBClusterIdentifier'
aws rds describe-db-clusters --region us-west-2 --query 'DBClusters[].DBClusterIdentifier'
aws rds describe-global-clusters --region us-east-2 --query 'GlobalClusters[].GlobalClusterIdentifier'
```

The leftover check of step 8 does this for you with the tags; only the global `zone` and `bootstrap` stacks should remain until you run
`scripts/destroy-bootstrap.sh`, whose final check expects nothing but KMS keys pending deletion. Then watch the "after destroy" budget for a
few days: billing data lags by 8 to 24 hours.

The destroy procedure has not been run against the deployed account yet (still open). Treat the list above as a checklist to
confirm, not as a guarantee.
