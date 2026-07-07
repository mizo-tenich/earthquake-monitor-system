# Global Earthquake Monitoring System

A resilient, cloud-native system that ingests global earthquake data from the
public [USGS feed](https://earthquake.usgs.gov/fdsnws/event/1/), stores it in
PostgreSQL, and serves it through a small API + web page. Built for
**AWS us-east-2 (Ohio)** with production-grade practices: network isolation,
least-privilege IAM, Multi-AZ high availability, and SRE observability.

**Live demo:** https://earthquake.miz0.com (HTTPS, ACM cert, DNS-validated via Route53)

> This is an SRE challenge solution. The emphasis is on **how the system is
> built, deployed and monitored** — the application code is deliberately small.

## Architecture at a glance

```mermaid
flowchart LR
    User([Client]) -->|HTTPS| ALB[ALB] --> ECS[ECS Fargate<br/>FastAPI] --> RDS[(RDS PostgreSQL<br/>Multi-AZ)]
    EB[EventBridge] --> L[Lambda ingest] --> RDS
    L -->|NAT| USGS[USGS API]
```

Full details in [docs/architecture.md](docs/architecture.md).

## Repository structure
```
templates/     CloudFormation nested stacks
  root.yaml           orchestrator
  network.yaml        VPC, subnets (public/private/isolated), NAT, flow logs
  security.yaml       least-privilege security groups
  data.yaml           RDS PostgreSQL (Multi-AZ) + Secrets Manager
  ingest.yaml         Lambda + EventBridge schedule + SQS DLQ
  compute.yaml        ALB + ECS Fargate + ACM cert + Route53 + auto scaling
  observability.yaml  SLI alarms + dashboard + SNS
  build.yaml          bootstrap: ECR + artifacts bucket + CodeBuild project
buildspec.yml  CodeBuild build steps (image -> ECR, Lambda zip -> S3)
config/        per-env config: dev.env, prod.env
app/           FastAPI service (Dockerfile, main.py)
ingest/        ingestion Lambda (handler.py)
db/            schema.sql
scripts/       deploy.sh (env-aware subcommands), destroy.sh, preflight.sh
docs/          architecture, SRE, resilience & toil, incident response, demo-runbook
```

## SRE documentation (Step 1 deliverable)
- [Architecture overview](docs/architecture.md) — components, HA, security.
- [SLIs, SLOs & error budgets](docs/sre.md).
- [Resilience & toil reduction](docs/resilience-and-toil.md).
- [Blameless incident response](docs/incident-response.md).

## Deployment guides
- [Presentation guide — PROD](docs/presentation-guide.md) — narrated deep-dive for the live cross-account demo (what each stack/function/container does, step by step) + anticipated Q&A.
- [Presentation guide — DEV](docs/presentation-guide-dev.md) — the same walkthrough for the dev rehearsal (managed DNS, no cross-account steps).
- [Demo runbook](docs/demo-runbook.md) — terse command cheat-sheet (dev + prod).
- [Technical deep-dive](docs/technical-deep-dive.md) — low-level study pack of the whole system (AWS fundamentals + internals, embedded code, error-budget math, 50+ interview Q&A) for presentation prep.
- [Cross-account DNS + ACM (prod)](docs/cross-account-dns.md) — exact step-by-step for the prod cross-account certificate validation and DNS cutover.

## Application features (Step 3)
| Feature | Endpoint |
|---------|----------|
| Latest significant quakes (M > 4.0, last 24 h) | `GET /api/v1/quakes/significant` |
| Weekly averages (avg daily quakes, last 7 d) | `GET /api/v1/quakes/weekly-average` |
| Historical search (top N largest, last N days) | `GET /api/v1/quakes/top?days=30&limit=5` |
| Web page (renders all three) | `GET /` |
| Liveness / readiness | `GET /health/live`, `GET /health/ready` |

## Prerequisites
- AWS CLI v2 + `zip`. **No local Docker or Python** — builds run in AWS CodeBuild.
- Named AWS profiles per environment in `~/.aws/credentials`, region `us-east-2`:
  `earthquake-dev` and `earthquake-prod`.
- A public Route53 hosted zone (`miz0.com`) in the **dev** account. Dev serves
  `earthquake-dev.miz0.com` (automatic DNS); prod serves `earthquake.miz0.com`
  with cross-account DNS managed from dev (see the runbook).
- Before deploying, run `./scripts/preflight.sh <env>` to confirm the account
  allows every required service (catches SCP-restricted sandbox accounts).

## Deploy
The deploy is driven by one environment-aware tool. Full step-by-step (including
the cross-account DNS narration) is in **[docs/demo-runbook.md](docs/demo-runbook.md)**.

```bash
# DEV (managed DNS — fully automated at earthquake-dev.miz0.com)
./scripts/deploy.sh dev bootstrap   # ECR + artifacts bucket + CodeBuild
./scripts/deploy.sh dev build       # image -> ECR, lambda -> S3 (CodeBuild)
./scripts/deploy.sh dev infra       # VPC, RDS, ALB, ECS, cert+DNS, alarms
./scripts/deploy.sh dev backfill    # 30 days of history
./scripts/deploy.sh dev verify      # curl the live endpoints
# shortcut:  ./scripts/deploy.sh dev all

# PROD (external DNS — cross-account, at earthquake.miz0.com)
./scripts/deploy.sh prod bootstrap
./scripts/deploy.sh prod build
./scripts/deploy.sh prod cert       # request cert + print CNAME to add in dev's zone
./scripts/deploy.sh prod infra      # deploy with the pre-issued cert (no Route53 record)
./scripts/deploy.sh prod dns        # print CNAME (earthquake.miz0.com -> prod ALB) for dev's zone
./scripts/deploy.sh prod backfill
./scripts/deploy.sh prod verify
```
Per-env settings (profile, domain, DNS mode, sizing) live in
[config/dev.env](config/dev.env) and [config/prod.env](config/prod.env).

### Verify
```bash
API=https://earthquake-dev.miz0.com          # or https://earthquake.miz0.com for prod
curl $API/health/live
curl $API/api/v1/quakes/significant
curl $API/api/v1/quakes/weekly-average
curl "$API/api/v1/quakes/top?days=30&limit=5"
```

## Cost & environments
Both **dev** and **prod** use the same **prod-grade** sizing (Multi-AZ RDS, two
NAT gateways, two Fargate tasks) so dev is a faithful rehearsal — see
[config/dev.env](config/dev.env) / [config/prod.env](config/prod.env). They
differ only in account, domain and DNS mode.

Roughly $0.20–0.25/hr per running env. Tear down when idle:
`./scripts/deploy.sh <env> destroy` (RDS keeps a final snapshot).

## Teardown
```bash
./scripts/destroy.sh dev     # or: ./scripts/deploy.sh dev destroy
./scripts/destroy.sh prod    # then remove the manual CNAMEs from dev's zone
```
Deletes the app + build stacks (ECR/bucket included). RDS uses
`DeletionPolicy: Snapshot`, so a final DB snapshot is retained.

## Local development (app only)
```bash
cd app && pip install -r requirements.txt
export DB_HOST=... DB_PORT=5432 DB_NAME=earthquake DB_USER=... DB_PASSWORD=...
uvicorn main:app --reload
```

## Key design decisions
- **RDS PostgreSQL** (not DynamoDB): the features are aggregation/sort queries.
- **ECS Fargate** (not EC2): no servers to patch or scale → less toil.
- **Serving decoupled from ingestion**: USGS outages degrade freshness, not
  availability (graceful degradation).
- **Nested CloudFormation**: modular, portable, deployable with the AWS CLI and
  no extra toolchain.
