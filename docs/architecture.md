# Architecture

Active-passive disaster-recovery demo on AWS, in the form of a one-account online bank. A serverless API stores deposits and
withdrawals in an Aurora Global Database; clients always use one custom domain and Route 53 weighted records decide which
region answers. Two static sites use the API: an online banking app and a read-only DR monitoring dashboard, each on its own
CloudFront address. This is a non-production, educational project meant to be created for a few hours and destroyed.

Status: baseline deployed on 2026-10-14; the Cognito change (Cognito Multi-Region Replication replacing the
API key, with the 2026-11-10 region realignment) deployed and working on 2026-11-10 in a previous AWS account (former `prod` environment). The demo is now configured for the
dev account and the `dev` environment ([ADR 0019](adr/0019-dev-account-environment-and-subzone.md)); the results of the 2026-11-11 drill (last instrumented measurement) were measured in the previous account. In the dev account the demo was
deployed on 2026-12-20/21, drilled on 2026-12-21 (planned switchover: failover 3 min 37 s, failback 3 min 15 s, about 1 minute of `503`
in the failback; RPO 0 reported with no writes in flight; ledger seen consistent after the failback) and destroyed on 2026-12-22.
Diagrams: AWS components [architecture.drawio](architecture.drawio) / [png](architecture.png) and layers
[architecture-layers.drawio](architecture-layers.drawio) / [png](architecture-layers.png). What changes in which resource during
the three demo workflows: [dr-outage-flow.drawio](dr-outage-flow.drawio) / [png](dr-outage-flow.png) (`demo-1-outage`),
[dr-failover-flow.drawio](dr-failover-flow.drawio) / [png](dr-failover-flow.png) (`demo-2-failover`, to-secondary) and
[dr-failback-flow.drawio](dr-failback-flow.drawio) / [png](dr-failback-flow.png) (`demo-3-failback`, to-primary). Animated walkthrough of the drill (normal flow, simulated outage, failover), open in a
browser: [dr-flow-animation.html](dr-flow-animation.html). Spanish copy of the runbook:
[../docs-es/dr-runbook.md](../docs-es/dr-runbook.md) (English is the source).
Related: [functional.md](functional.md), [technical.md](technical.md), [dr-runbook.md](dr-runbook.md),
[cost-and-cleanup.md](cost-and-cleanup.md), [adr/](adr/README.md).

## Regions

| Region | Role | What runs there |
|---|---|---|
| us-east-1 | Global: subzone, execution role and `dns` | `zone` stack (`stk-useast1-drdemo-zone-dev`: public hosted zone `drdemo.nube-segura.com`); `bootstrap` stack (`stk-useast1-drdemo-bootstrap-dev`: CloudFormation execution role); Route 53 weighted records stack (`dns`, `stk-useast1-drdemo-dns-dev`) |
| us-east-2 | Primary at creation | VPC (`10.40.0.0/24`), Aurora primary cluster, global cluster resource, API Gateway, six Lambda functions, Cognito primary User Pool (`cgnp-useast2-drdemo-dev`), primary KMS Multi-Region Key, Cognito App Clients, `UserPoolReplica` declaration, edge static buckets and CloudFront distributions (`edge`) |
| us-west-2 | Secondary at creation | VPC (`10.41.0.0/24`), Aurora secondary cluster, API Gateway, six Lambda functions (identical code), Cognito replica KMS key (`AWS::KMS::ReplicaKey`) and regional configuration attachment (`Status: INACTIVE` at rest) |

`us-east-1` (`AWS_REGION_GLOBAL`) holds the global `zone` and `bootstrap` stacks because IAM roles are global and moving the stack is
cosmetic and high-risk while existing regional stacks reference `iamr-useast1-drdemo-cfnexec-dev` (deferred to
the project backlog). Co-locating Cognito primary and `edge` in `us-east-2` aligns active workloads in one region.
The `dns` stack stays in `us-east-1` (`stk-useast1-drdemo-dns-dev`, owner decision): the weight switch of
`30-switch-traffic.sh` and `failover.yml` is a CloudFormation update that must keep working while `us-east-2` is down, which
preserves [ADR 0003](adr/0003-manual-weighted-routing.md) DR isolation. It costs nothing extra next to `bootstrap`.

Database roles swap at runtime (RDS does it, not CloudFormation), so no physical resource name contains "primary" or "writer".

## Stacks

Stack names follow `stk-<region without dashes>-drdemo-<stack>-dev`. Account-wide resources are **not** part of this project
([ADR 0016](adr/0016-organization-github-role-and-account-baseline.md), partly superseded by
[ADR 0019](adr/0019-dev-account-environment-and-subzone.md)): the account baseline provides the GitHub OIDC provider and the deploy
role, the API Gateway CloudWatch Logs role and account setting of each data region, and the SAM artifact bucket of each data region.

| Stack (template) | Region | Contents |
|---|---|---|
| `zone` | us-east-1, **by hand once**; never touched by the deploy or destroy workflows; deleted with the local `scripts/destroy-bootstrap.sh` | Public hosted zone `drdemo.nube-segura.com`, delegated from the parent zone by one NS record |
| `bootstrap` | us-east-1, **by hand once, with a change set**, after `zone`; same lifecycle as `zone` | CloudFormation execution role (`iamr-useast1-drdemo-cfnexec-dev`) and its four managed policies |
| `cognito` | us-east-2 (primary) and us-west-2 (replica) | Customer managed KMS Multi-Region Key (primary in us-east-2, replica in us-west-2), Cognito User Pool (primary declaring replica MRR, replica declaring regional attachment), App Clients (shared across regions, no secret, 15m tokens) |
| `network` | us-east-2 and us-west-2 | VPC, two private subnets (one per AZ), two route tables; no internet gateway, NAT, endpoints or peering |
| `database` | us-east-2 (`Role=primary`) and us-west-2 (`Role=secondary`) | KMS key, security groups, subnet group, cluster parameter group, global cluster and master secret (primary only), Aurora cluster with one instance, log group, SNS topic, alarms |
| `api` | both data regions | REST API, Cognito Authorizer (replaces API key & usage plan), six Lambda functions with one role each, log groups, regional custom domain with ACM certificate, base path mapping, alarms; no WAF |
| `edge` | us-east-2 | Two private S3 buckets, two CloudFront distributions (`*.cloudfront.net` default certificates) with one origin access control and one security-headers policy; no WAF (accepted risk) |
| `dns` | us-east-1 (`AWS_REGION_GLOBAL`) | Two Route 53 weighted alias records (weights 255/0) |

Stacks exchange values only through parameters (no CloudFormation exports), so each can be deleted on its own.
Deployment topology note: Cognito primary is co-located in `us-east-2` alongside primary compute and data. Per AWS
verification, the replica shares the exact same User Pool ID and App Client IDs as the primary (no separate `cgnc-uswest2-*`
clients exist); only the User Pool ARN differs per region (`us-east-2` vs `us-west-2`, retaining regional `iss` without
`IssuerConfiguration` override). Therefore, `templates/api.yaml` in each data region consumes local regional SSM parameters
(`/drdemo/dev/cognito/UserPoolArn`, `BankClientId`, `DashboardClientId`) from its own region (`us-east-2` and `us-west-2`).

Deploy order (`scripts/deploy.sh`; the workflow runs it in three groups with a fresh OIDC login before each):

| Group | Steps |
|---|---|
| 1 | `edge` (`us-east-2`) & `network` (both regions), `cognito` two-pass MRR (`us-east-2` `EnableReplica=false` -> `us-west-2` `ReplicaKmsKey` -> `us-east-2` `EnableReplica=true` `UserPoolReplica` -> `us-west-2` `UserPoolRegionalConfigurationAttachment` -> `us-east-2` `UserPoolDeletionProtection` from `parameters/dev.json`), `db-primary` |
| 2 | `db-secondary` |
| 3 | `schema` (Data API on, SQL, Data API off), `api` (both regions), `dns`, `dashboard` (publishes both sites) |

The global `zone` and `bootstrap` stacks in `us-east-1` must exist before group 1, and the NS delegation of the subzone must be visible in the public DNS (the script stops with a message if one is missing). The baseline artifact buckets of both data regions must be reachable. The
database stacks are not redeployed during a DR drill ([ADR 0005](adr/0005-database-stacks-not-redeployed-during-drills.md));
the network stacks are independent of the database roles and can be updated at any time.

## Resource inventory

`<rc>` is the region code without dashes (`useast2`, `uswest2`, `useast1`). Environment: only `dev` exists. Every taggable
resource carries `team-owner`, `project-name`, `app-name`, `repo-name` and `env-type`; data stores also carry the `sec-*` tags.

### Network (per data region)

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| VPC | `AWS::EC2::VPC` | `vpc-<rc>-drdemo-dev` | `10.40.0.0/24` in us-east-2, `10.41.0.0/24` in us-west-2 |
| Subnets | `AWS::EC2::Subnet` x2 | `snet-<rc>-drdemo-az1-dev`, `snet-<rc>-drdemo-az2-dev` | Private, one per AZ (/25 each), no public IP |
| Route tables | `AWS::EC2::RouteTable` x2 and associations | `rtb-<rc>-drdemo-az1-dev`, `rtb-<rc>-drdemo-az2-dev` | Local route only |

### Database (per data region)

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| KMS key and alias | `AWS::KMS::Key`, `AWS::KMS::Alias` | `alias/kms-<rc>-drdemo-data-dev` | Customer managed key (rotation on): Aurora storage, secret, logs, SNS |
| Security groups | `AWS::EC2::SecurityGroup` x2 | `sgp-<rc>-drdemo-lambda-dev`, `sgp-<rc>-drdemo-db-dev` | Lambda reaches only the database on 5432; the database accepts only the Lambda group |
| Subnet group | `AWS::RDS::DBSubnetGroup` | `dbsg-<rc>-drdemo-dev` | The two private subnets |
| Cluster parameter group | `AWS::RDS::DBClusterParameterGroup` | `dbpg-<rc>-drdemo-cluster-dev` | `rds.force_ssl=1` |
| Global cluster (us-east-2 stack only) | `AWS::RDS::GlobalCluster` | `rdsg-useast2-drdemo-dev` | Aurora PostgreSQL 16.15, encrypted; `DeletionProtection` from the parameter |
| Aurora cluster | `AWS::RDS::DBCluster` | `rdsc-<rc>-drdemo-dev` | Encrypted, IAM authentication on, 1-day backups, `DeletionPolicy: Snapshot`, deletion protection from the parameter, `postgresql` log export |
| Aurora instance | `AWS::RDS::DBInstance` | `rds-<rc>-drdemo-dev` | One `db.r6g.large` per cluster, not public, no Multi-AZ |
| Master secret (us-east-2 stack only) | `AWS::SecretsManager::Secret` | `sm-useast2-drdemo-master-dev-<suffix>` | Generated master password, read only by the schema bootstrap |
| Log group | `AWS::Logs::LogGroup` | `/aws/rds/cluster/rdsc-<rc>-drdemo-dev/postgresql` | 7 days, KMS |
| SNS topic and policy | `AWS::SNS::Topic`, `AWS::SNS::TopicPolicy` | `sns-<rc>-drdemo-alerts-dev` | Alarm notifications (e-mail subscription only if `ALERT_EMAIL` is set) |
| Alarms | `AWS::CloudWatch::Alarm` x3 | `alrm-<rc>-drdemo-replication-lag-dev`, `alrm-<rc>-drdemo-db-cpu-dev`, `alrm-<rc>-drdemo-db-connections-dev` | Replication lag, CPU, connections |
| Database objects | SQL in `scripts/sql/schema.sql` | tables `account` (one row) and `transactions` (ledger), users `app_writer`, `app_reader` | Applied once through the Data API |

### Cognito Identity (Multi-Region Replication)

Modular template `templates/cognito.yaml` deployed in two passes across `us-east-2` (primary) and `us-west-2` (replica),
establishing an active-standby multi-region user directory with customer-managed AWS KMS Multi-Region encryption (ADR 0017).
Per AWS verification, the replica shares the same User Pool ID (`cgnp-useast2-drdemo-dev`) and the same App Client IDs
(`cgnc-useast2-drdemo-bank-dev`, `cgnc-useast2-drdemo-dash-dev`); no separate replica clients (`cgnc-uswest2-*`) exist. Only
the User Pool ARN differs by region (`us-east-2` vs `us-west-2`). Pass 1 creates `PrimaryKmsKey` + `UserPool` + `AppClients`
(`us-east-2`) and `ReplicaKmsKey` (`us-west-2`, before replication); Pass 2 enables `UserPoolReplica` (`us-east-2`) and
`UserPoolRegionalConfigurationAttachment` (`us-west-2`, initial `Status: INACTIVE`), followed by setting
`UserPoolDeletionProtection` from `parameters/dev.json` (`INACTIVE` in dev; `ACTIVE` is the steady state of a long-lived environment).

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| Primary User Pool (us-east-2) | `AWS::Cognito::UserPool` | `cgnp-useast2-drdemo-dev` | Primary user directory (`ESSENTIALS` tier, `DeletionProtection` parameterized: `INACTIVE` in dev, `ACTIVE` for a long-lived environment, `USER_PASSWORD_AUTH` enabled, `AllowAdminCreateUserOnly: true`, min 12-char complex password policy) |
| KMS Multi-Region Key (primary, us-east-2) | `AWS::KMS::Key`, `AWS::KMS::Alias` | `alias/kms-useast2-drdemo-cognito-dev` | Customer managed multi-region primary key encrypting user credential hashes for MRR replication |
| App Clients (us-east-2, shared across regions) | `AWS::Cognito::UserPoolClient` x2 | `cgnc-useast2-drdemo-bank-dev`, `cgnc-useast2-drdemo-dash-dev` | Public SPA clients (no client secret), `ALLOW_USER_PASSWORD_AUTH` and `ALLOW_REFRESH_TOKEN_AUTH`, token validity: ID 15m, Access 15m, Refresh 24h; shared by primary and replica |
| User Pool Replica declaration (us-east-2) | `AWS::Cognito::UserPoolReplica` | Declared in primary stack (Pass 2, `EnableReplica=true`) | Replicates primary pool asynchronously to us-west-2 via AWS MRR after `ReplicaKmsKey` exists |
| KMS Multi-Region Key (replica, us-west-2) | `AWS::KMS::ReplicaKey`, `AWS::KMS::Alias` | `alias/kms-uswest2-drdemo-cognito-dev` | Customer managed multi-region replica key in us-west-2 created in Pass 1 before `UserPoolReplica` |
| Regional Configuration Attachment (us-west-2) | `AWS::Cognito::UserPoolRegionalConfigurationAttachment` | Attached to replica pool (Pass 2) | Manages replica settings in us-west-2 with initial `Status: INACTIVE` (activated during failover drill) |
| Cognito SSM parameters (us-east-2 and us-west-2) | `AWS::SSM::Parameter` String x4 per region | `/drdemo/dev/cognito/UserPoolId`, `UserPoolArn`, `BankClientId`, `DashboardClientId` | Regional Cognito outputs consumed by `templates/api.yaml` and publish scripts |

### API (per data region)

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| Lambda functions x6 | `AWS::Serverless::Function` | `fnc-<rc>-drdemo-create-transaction-dev`, `...-list-transactions-dev`, `...-get-stats-dev`, `...-get-health-dev`, `...-get-account-dev`, `...-get-consistency-dev` | python3.14, arm64, 256 MB, 20 s, in the private subnets; `create-transaction` is the only writer; reads claims from `requestContext.authorizer.claims` and validates `aud` (client ID) and `token_use == 'id'` (defense-in-depth) |
| Execution roles x6 | `AWS::IAM::Role` | `iamr-<rc>-drdemo-<function>-dev` | One per function; `rds-db:connect` on its own database user only |
| Log groups x6 | `AWS::Logs::LogGroup` | `/aws/lambda/fnc-<rc>-drdemo-<function>-dev` | JSON logs, 7 days, KMS |
| REST API and stage | `AWS::Serverless::Api` | `apig-<rc>-drdemo-dev`, stage `dev` | Regional, default endpoint disabled, throttling 20/40, error-level execution logs, access log group (logs `sub`, `username`, `authorizerLatency`), no WAF |
| Cognito Authorizer | `AWS::ApiGateway::Authorizer` | `apiga-<rc>-drdemo-cognito-dev` | Native Cognito Authorizer (type `COGNITO_USER_POOLS`, `apiga-useast2-drdemo-cognito-dev` and `apiga-uswest2-drdemo-cognito-dev`) validating Bearer ID Tokens on protected routes and injecting claims into `requestContext.authorizer.claims` |
| Certificate, domain, mapping | `AWS::CertificateManager::Certificate`, `AWS::ApiGateway::DomainName`, `AWS::ApiGateway::BasePathMapping` | custom API domain (TLS 1.2, regional) | DNS-validated certificate; mapping without prefix |
| Alarms x5 | `AWS::CloudWatch::Alarm` | `alrm-<rc>-drdemo-api-4xx-dev`, `alrm-<rc>-drdemo-api-5xx-dev`, `...-lambda-errors-dev`, `...-lambda-throttles-dev`, `...-cert-expiry-dev` | Authorizer/4XX spikes (>25 in 5m), 5XX, Lambda errors and throttles (6 functions), cert expiry |
| Routes | events of the REST API | `POST /transactions`, `GET /transactions`, `GET /stats`, `GET /health`, `GET /account`, `GET /consistency` | Protected routes require `Authorization: Bearer <id_token>`; `GET /health` and `OPTIONS` (CORS preflight) need no token |

### Edge (us-east-2) and DNS (us-east-1)

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| Dashboard bucket and policy | `AWS::S3::Bucket`, `AWS::S3::BucketPolicy` | `bckt-useast2-drdemo-dashboard-<account-id>-dev` | Monitoring site in `us-east-2`; private, versioned, SSE-S3, TLS only, read only for its distribution through OAC |
| Banking app bucket and policy | `AWS::S3::Bucket`, `AWS::S3::BucketPolicy` | `bckt-useast2-drdemo-bank-<account-id>-dev` | Online banking site in `us-east-2`; same settings |
| Origin access control | `AWS::CloudFront::OriginAccessControl` | `oac-useast2-drdemo-dashboard-dev` | Shared by both distributions |
| Security headers policy | `AWS::CloudFront::ResponseHeadersPolicy` | `rhp-useast2-drdemo-dashboard-dev` | CSP (`connect-src 'self'`, API domain, and Cognito endpoints in `us-east-2` and `us-west-2`), HSTS, frame and referrer headers; shared |
| Distributions | `AWS::CloudFront::Distribution` x2 | `cfd-useast2-drdemo-dashboard-dev`, `cfd-useast2-drdemo-bank-dev` | Default `*.cloudfront.net` domains, no WAF (accepted risk); the two addresses are the CORS allow-list of the API |
| Weighted records (`dns`) | `AWS::Route53::RecordSet` x2 | set identifiers `use2` and `usw2` (stack `stk-useast1-drdemo-dns-dev` in `us-east-1`) | Alias to the regional API domains, weights 255/0, TTL 60 s |

### Zone and bootstrap (us-east-1, by hand once)

| Resource | IaC type | Name (dev) | Purpose |
|---|---|---|---|
| Public hosted zone | `AWS::Route53::HostedZone` (stack `zone`) | `drdemo.nube-segura.com` | Subzone of the demo: ACM validation records and the weighted API records; delegated from the parent zone by one NS record |
| Execution role and policies | `AWS::IAM::Role`, `AWS::IAM::ManagedPolicy` x4 (stack `bootstrap`) | `iamr-useast1-drdemo-cfnexec-dev`, `iamp-useast1-drdemo-cfnexec-data-dev`, `...-security-dev`, `...-app-dev`, `...-edge-dev` | The role CloudFormation uses across regions; it may change records only in the hosted zone above and read only the `<stack name>/` prefix of the baseline artifact buckets |

Not created here and not in the inventory: the baseline SAM artifact buckets (one per data region, only the objects under the stack-name prefix belong to the demo), the GitHub OIDC provider and deploy role, and the API Gateway log role.

### Workflows and scripts (no AWS resource)

| Item | Path | Purpose |
|---|---|---|
| Workflows | `.github/workflows/ci.yml`, `deploy.yml`, `destroy.yml`, `simulate-outage.yml`, `failover.yml` | CI on every push; the other four are manual from `main` and share the concurrency group `drdemo-dev-infrastructure` |
| Local workflow runners & provisioning | `.github/workflows-local/{deploy,destroy,simulate-outage,failover}.sh`, `.github/workflows-local/provision-users/provision_users.py` (with `tests/` and `.env.example`) | Local runners using `AWS_PROFILE`; automated local script provisioning `bank-operator` and `dashboard-viewer` in confirmed status with `us-east-2` -> `us-west-2` replication verification |
| Scripts | `scripts/deploy.sh`, `destroy.sh`, `init-schema.sh`, `publish-dashboard.sh`, `publish-bank.sh`, `fetch-rds-ca.sh`, `scripts/dr/*.sh`, `scripts/lib/*.sh` | Delivery and the drill |

## Architecture view

```mermaid
flowchart LR
    viewer([Viewer browser])
    client([API client])
    owner([Owner workstation])
    gh([GitHub Actions])

    subgraph useast1["us-east-1 - global: zone, bootstrap IAM and dns"]
        exec{{"CloudFormation<br/>execution role"}}
        r53{{"Route 53 weighted alias<br/>255 / 0"}}
        dnsStk["dns stack"]
    end

    subgraph useast2["us-east-2 - primary at creation"]
        cfdb{{"CloudFront (no WAF)<br/>online banking app"}}
        cfdm{{"CloudFront (no WAF)<br/>DR monitoring dashboard"}}
        bcktb[("S3 banking bucket<br/>private, OAC")]
        bcktm[("S3 monitor bucket<br/>private, OAC")]
        cogE{{"Cognito User Pool<br/>primary (MRR)"}}
        kmsE[("KMS MRK Primary<br/>auth CMK")]
        apiE{{"API Gateway REST<br/>Cognito authorizer"}}
        subgraph vpcE["network stack: VPC 10.40.0.0/24, private subnets, no NAT"]
            fncE["6 Lambda arm64<br/>IAM DB auth"]
            dbE[("Aurora cluster<br/>writer at creation")]
        end
    end

    subgraph uswest2["us-west-2 - secondary at creation"]
        cogW{{"Cognito User Pool<br/>replica (attachment, INACTIVE)"}}
        kmsW[("KMS MRK Replica<br/>auth CMK")]
        apiW{{"API Gateway REST<br/>Cognito authorizer"}}
        subgraph vpcW["network stack: VPC 10.41.0.0/24, private subnets, no NAT"]
            fncW["6 Lambda arm64<br/>IAM DB auth"]
            dbW[("Aurora cluster<br/>reader at creation")]
        end
    end

    base["Account baseline:<br/>GitHub OIDC provider and deploy role,<br/>API Gateway log role, artifact buckets"]

    viewer -->|HTTPS site request| cfdb -->|OAC| bcktb
    viewer -->|HTTPS site request| cfdm -->|OAC| bcktm
    viewer -->|USER_PASSWORD_AUTH| cogE
    viewer -.->|failover re-auth| cogW
    cogE -.->|async MRR replication| cogW
    viewer -->|Authorization: Bearer ID token| r53
    client -->|Authorization: Bearer ID token| r53
    dnsStk -.->|weights| r53
    r53 ==>|weight 255| apiE --> fncE -->|SQL TLS 5432| dbE
    r53 -.->|weight 0| apiW --> fncW -->|SQL TLS 5432| dbW
    dbE -.->|async replication| dbW
    gh -->|OIDC, baseline deploy role| exec
    gh -.->|fence, switchover, weights| r53
    owner -.->|local provisioning script| cogE
    base -.-> gh

    classDef compute fill:#e8f1fb,stroke:#3b82f6,color:#1e3a8a
    classDef data fill:#eaf7ee,stroke:#16a34a,color:#14532d
    classDef edge fill:#f3e8ff,stroke:#9333ea,color:#581c87
    classDef auth fill:#fce7f3,stroke:#db2777,color:#831843
    class fncE,fncW,dnsStk compute
    class dbE,dbW,bcktb,bcktm,kmsE,kmsW data
    class apiE,apiW,cfdb,cfdm,r53,exec edge
    class cogE,cogW auth
```

## Data flow of one movement

```mermaid
sequenceDiagram
    participant B as Banking app
    participant C as Cognito (primary/replica)
    participant R as Route 53
    participant A as API Gateway (serving region)
    participant L as Lambda in VPC
    participant D as Aurora cluster endpoint
    B->>C: InitiateAuth (USER_PASSWORD_AUTH)
    C-->>B: Bearer ID Token + Refresh Token (15m validity)
    B->>R: resolve api domain (weighted, alias)
    R-->>B: regional API address (weight 255 region)
    B->>A: POST /transactions with Bearer ID Token and Idempotency-Key
    A->>A: validate token signature & claims via Cognito Authorizer
    A->>L: invoke with claims in requestContext.authorizer.claims
    L->>L: validate input, extract user claims, create IAM DB token locally
    L->>D: BEGIN, lock account row, insert movement, update balance, COMMIT (TLS, app_writer)
    D-->>L: stored movement and balance, or read-only error
    L-->>A: 201 / 200 replay, 422, 503 database_read_only or database_busy
    A-->>B: response with X-Served-By-Region and server time
    B->>B: on network error, 429 or 5xx retry with the same key for up to 60 s; background refresh token before 15m expire
```

## Normal state and after failover

```mermaid
flowchart TB
    subgraph normal["Normal state"]
        n53{{"Route 53<br/>us-east-2 = 255, us-west-2 = 0"}}
        nE["us-east-2 API and Lambda"]
        nDE[("Aurora us-east-2<br/>writer")]
        nDW[("Aurora us-west-2<br/>reader")]
        n53 ==> nE --> nDE
        nDE -.->|replication| nDW
    end
    subgraph after["After the failover workflow (to-secondary)"]
        a53{{"Route 53<br/>us-east-2 = 0, us-west-2 = 255"}}
        aW["us-west-2 API and Lambda"]
        aDW[("Aurora us-west-2<br/>writer")]
        aDE[("Aurora us-east-2<br/>reader, functions fenced")]
        a53 ==> aW --> aDW
        aDW -.->|replication reversed| aDE
    end
    normal -->|1 fence us-east-2, 2 planned switchover, 3 change weights, 4 validate and check the ledger| after
```

Order matters: automatic DNS failover would send writes to a region whose database is still read-only, so
the traffic switch follows the database promotion and is manual (a workflow). The workflows run only a **planned switchover**: no
data is lost ([ADR 0015](adr/0015-planned-switchover-only.md)). `failover-global-cluster --allow-data-loss` (real outage) can
lose about one second of writes and detaches the old primary, which may still accept writes (split brain) unless its functions are
fenced (reserved concurrency 0); it stays a manual runbook step.

## Security design summary

- Aurora is private (no IGW, NAT or endpoints), encrypted with a customer managed key per region, TLS forced and
  verified; the functions authenticate with IAM database authentication and two least-privilege database users.
  The master password is a generated Secrets Manager secret in the primary region (RDS cannot manage it for a global
  database), used only by the schema bootstrap; the Data API is on only for that step.
- API Gateway protected routes require a Cognito Bearer ID Token validated by regional Cognito Authorizers (`us-east-2` primary
  User Pool, `us-west-2` replica User Pool under customer-managed KMS Multi-Region Keys; public `GET /health` and `OPTIONS`
  preflight excluded). Backend Lambdas enforce defense-in-depth checks on `aud` and `token_use == 'id'` from
  `requestContext.authorizer.claims`. `UserPoolDeletionProtection` starts `INACTIVE` during initial stack/replica creation
  and takes the value of `parameters/dev.json` post-create (`INACTIVE` in dev; `ACTIVE` for a long-lived environment). Stage throttling caps burst/rate (20/40 rps), the
  default execute-api endpoint is disabled, and access logs record `sub` and `username` without tokens or bodies. CORS echoes
  only the two CloudFront origins; static preflight and gateway error responses answer `*`.
- Both sites: private bucket in `us-east-2`, CloudFront OAC, CSP without inline code and with `connect-src 'self'`, the API
  domain, and the regional Cognito endpoints (`us-east-2`, `us-west-2`), plus HSTS. The monitoring dashboard never writes.
  **No AWS WAF (accepted risk, 2026-11-10):** neither the CloudFront distributions nor the API Gateway stages attach a WAF WebACL
  ("No crear WAF por ahora"; future options recorded in the project backlog: regional WAFv2 on API Gateway in
  `us-east-2`/`us-west-2` and/or `CLOUDFRONT` scope WAFv2 in `us-east-1`).
- Deployment: GitHub OIDC with the account baseline deploy role (secret `AWS_ROLE_ARN`), manual workflows
  only from `main`, typed confirmations for destroy, fence and failover, and the CloudFormation execution role
  `iamr-useast1-drdemo-cfnexec-dev` (in `us-east-1`, with a region-scoped `kms` wildcard exception) separate from the role
  GitHub assumes. Account-wide resources come from the account baseline.
- Accepted deviations from the team standard, all for cost or demo simplicity: IAM database authentication, local Cognito users
  without federated IdP (`AllowAdminCreateUserOnly: true`), **no AWS WAF on CloudFront or API Gateway (accepted 2026-11-10)**,
  **global `zone` and `bootstrap` stacks kept in `us-east-1` ([ADR 0018](adr/0018-region-realignment.md))**, a wildcard `Resource` for (`kms:ListAliases`/`CreateKey`/`ReplicateKey`
  `Resource: "*"` scoped by region), no NAT or VPC endpoints, one instance per cluster (no reader replica, no Multi-AZ), 1-day
  backups, default CloudFront certificate (TLS floor of the default certificate; HTTP is redirected, not refused), no VPC flow
  logs, 7-day log retention, no X-Ray, no Lambda DLQ (synchronous functions only), no reserved concurrency in the template (the
  drill sets it; [ADR 0012](adr/0012-no-lambda-reserved-concurrency-in-template.md)), CloudFormation termination protection off.
  They are explained in the ADRs and in the comments of the templates.

## Decisions

Recorded in [docs/adr/](adr/README.md):

| ADR | Decision |
|---|---|
| [0001](adr/0001-aws-sam.md) | AWS SAM with one template per stack; parameters instead of exports |
| [0002](adr/0002-aurora-postgresql-and-instance-class.md) | Aurora PostgreSQL 16.15, provisioned, `db.r6g.large` (burstable classes are unsupported by Global Database) |
| [0003](adr/0003-manual-weighted-routing.md) | Manual weighted DNS (255/0) instead of health-check failover (the `dns` stack stays in `us-east-1`) |
| [0004](adr/0004-api-key-only-accepted-risk.md) | API key (SSM SecureString) and usage plan only, no authorizer (**superseded by ADR 0017**: Cognito Bearer ID tokens) |
| [0005](adr/0005-database-stacks-not-redeployed-during-drills.md) | Database roles swap outside CloudFormation; database stacks are not redeployed during or after a drill (drift) |
| [0006](adr/0006-manual-deploy-only.md) | Deploy, destroy, simulate-outage and failover are manual workflows only |
| [0007](adr/0007-schema-bootstrap-via-data-api.md) | Schema bootstrap through the RDS Data API, then disabled |
| [0008](adr/0008-outage-simulation-method.md) | Outage simulation with reserved concurrency 0 (also the fence against split brain) |
| [0009](adr/0009-iam-database-authentication.md) | IAM database authentication despite the team default; no password in the functions |
| [0010](adr/0010-two-database-users.md) | Two least-privilege database users, writer and reader |
| [0011](adr/0011-single-environment-trunk-on-main.md) | One environment, trunk-based on `main` (now `dev`, see ADR 0019) |
| [0012](adr/0012-no-lambda-reserved-concurrency-in-template.md) | No Lambda reserved concurrency in the template; mitigations instead |
| [0013](adr/0013-connection-discard-and-single-retry.md) | Discard a failed connection, retry once, fresh connection for the database role |
| [0014](adr/0014-ledger-row-lock.md) | Ledger movements serialized with a row lock on the single account row |
| [0015](adr/0015-planned-switchover-only.md) | Workflows run a planned switchover only; unplanned failover stays manual |
| [0016](adr/0016-organization-github-role-and-account-baseline.md) | Organization GitHub role reused; account-wide resources in the account baseline (deploy role and artifact buckets part superseded by ADR 0019) |
| [0019](adr/0019-dev-account-environment-and-subzone.md) | Dev account and `dev` environment, delegated subzone `drdemo.nube-segura.com`, reduced bootstrap, baseline artifact buckets |

Also part of the design, without a separate ADR: no NAT and no VPC endpoints (functions never call AWS APIs from the VPC), a network
stack apart from the database stack, global `zone` and `bootstrap` in `us-east-1` with primary workloads (`cognito`, `edge`, `network`,
`database`, `api`) aligned in `us-east-2` (`dns` stays in `us-east-1`), default CloudFront domains for the two sites without
WAF, and deletion protection plus a confirmed destroy step with final snapshots (see [technical.md](technical.md)).

## Cost summary

**Unverified estimates** from FinOps reviews written before deployment (public list prices recalled/queried, usage assumed);
no bill has been compared with them yet. The Cognito and KMS delta was re-checked in a FinOps pre-deploy review on 2026-11-10 (about 395.2 per month in total); still no bill compared.
Detail, drivers and budget alerts: [cost-and-cleanup.md](cost-and-cleanup.md).

| Item | Estimate (USD per month, 730 h) |
|---|---|
| Aurora: 2 x provisioned `db.r6g.large` instances | about 379.60 |
| KMS keys (4: 2 database CMKs + 2 Cognito MRK CMKs) and the master secret | about 4.40 |
| CloudWatch alarm metrics (36 total across `api` and `database` in both regions) | about 3.60 |
| Aurora storage, I/O and cross-region replicated I/O | about 5.00 |
| API Gateway, Lambda, logs (both regions) | about 2.70 |
| Cognito Essentials + MRR (2 demo MAUs), CloudFront, S3, Route 53 records, zone, bootstrap, dns (no WAF) | about 0.07 |
| **Total** | **about 395.4 (hour about 0.54, day about 13.0)** |

The requirement keeps about USD 15 per day (about USD 450 per month) as the safe upper bound. The demo is meant to be
destroyed after use; the Aurora instances are about 96 percent of the cost.
