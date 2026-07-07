# Presentation Guide — Global Earthquake Monitor (live 2-hour walkthrough)

A narrated, deep-dive companion for deploying the system **live**. The primary
path is **prod** (a separate account, external cross-account DNS); dev notes are
called out inline. Keep [demo-runbook.md](demo-runbook.md) open as the terse
command cheat-sheet; this file is the "what & why" you speak to.

> **DEV variant:** to rehearse now in the dev account (managed DNS, no
> cross-account steps) use [presentation-guide-dev.md](presentation-guide-dev.md).

**Golden rule:** while a long step runs (RDS ~15 min), narrate the component
deep-dives (§4) instead of watching the terminal.

---

## 0. Pre-flight (do this before the call)

```bash
# One profile per account in ~/.aws/credentials (region us-east-2). Secrets never in git/chat.
aws sts get-caller-identity --profile earthquake-prod    # the account you'll deploy to
aws sts get-caller-identity --profile earthquake-dev     # owns the miz0.com zone

# CRITICAL: confirm the demo account is NOT an SCP-locked sandbox. This probes every
# service the deploy needs and prints PASS/FAIL (an SCP can silently deny whole services).
./scripts/preflight.sh prod
```
The account must allow (us-east-2): cloudformation, ec2, iam, ecr, s3, codebuild,
rds, elasticloadbalancingv2, ecs, lambda, events, sqs, secretsmanager, acm,
cloudwatch/logs, sns, application-autoscaling.

---

## 1. Opening (~10 min) — the story before the terminal

**Problem.** Ingest global earthquake data from the public USGS feed, store it,
and serve three views (significant quakes 24 h, weekly average, top-5 in 30 d) —
reliably, as a production system, with SRE metrics.

**Architecture (one breath).**
```
USGS feed → EventBridge (5 min) → Lambda (VPC) → RDS PostgreSQL (Multi-AZ)
Client → Route53 → ALB (HTTPS) → ECS Fargate (FastAPI ×2) → RDS
```
Reads are fully decoupled from ingestion, so a USGS outage degrades *freshness*,
never *availability*.

**Key decisions to state up front (defend them in §7):**
- **RDS PostgreSQL**, not DynamoDB — the features are aggregations/sorts.
- **ECS Fargate**, not EC2 — no servers to patch/scale → less toil.
- **Lambda + EventBridge** for ingestion — event-driven, zero idle cost.
- **Nested CloudFormation** — modular, portable, no extra toolchain.
- **CodeBuild** builds the image/Lambda — the deploy host needs no Docker.
- **Two environments, identical prod-grade**, differing only in account, domain
  and DNS mode.

**The deploy is one tool:** `./scripts/deploy.sh <env> <phase>`. We run phases
one at a time so you can see and explain each.

---

## 2. Guided deploy — prod, phase by phase

### Phase A — `bootstrap` (~1 min)
```bash
./scripts/deploy.sh prod bootstrap
```
**Creates (stack `earthquake-monitor-prod-build`, template `build.yaml`):**
- **ECR repository** (`earthquake-monitor-prod`) — private image registry; scan-on-push; lifecycle keeps the last 10 images; `EmptyOnDelete` for clean teardown.
- **S3 artifacts bucket** — build source, the Lambda zip, and the packaged CloudFormation; SSE encryption + full public-access block.
- **CodeBuild project** — Ubuntu `standard:7.0`, privileged (Docker-in-Docker), env vars `ECR_URI`/`ARTIFACTS_BUCKET`.
- **CodeBuild IAM role** — least privilege: ECR push, S3 rw on that bucket, CloudWatch Logs only.

**Say:** "This is the only 'CI' footprint. It lets us build container images in
AWS, so the laptop/runner needs no Docker. Nothing here is user-facing."

### Phase B — `build` (~2 min)
```bash
./scripts/deploy.sh prod build
```
Zips `app/`, `ingest/`, `buildspec.yml` → S3, then runs CodeBuild. **buildspec.yml**:
1. logs in to ECR;
2. `docker build` the FastAPI image → pushes `:` `<timestamp>` and `:latest`;
3. `pip install pg8000` into a folder + `zip` the Lambda package → S3.

**Say:** "Same source produces both artifacts, tagged by timestamp for
immutability and rollback. Watch the ECR image and the S3 zip appear."
**Show:** ECR image list; `s3 ls .../lambda/`.

### Phase C — `cert` + cross-account validation (~3 min)  *(prod only)*
```bash
./scripts/deploy.sh prod cert
```
Requests an **ACM certificate for `earthquake.miz0.com` in the prod account** and
prints a ready-to-run `aws route53 ... --profile earthquake-dev` command.
**Manual step #1:** run it — it writes the ACM **validation CNAME into the dev
account's `miz0.com` zone** — then `aws acm wait certificate-validated`.
> Exact commands, expected outputs and verification: **[cross-account-dns.md](cross-account-dns.md)**.

**Say:** "Certificates don't cross accounts, so we issue it in prod. To prove we
own the domain — whose zone lives in our dev account — we add ACM's validation
record there. This is the first half of the cross-account DNS story."
**Dev note:** dev is `managed`; the stack issues + validates the cert
automatically (no manual step), because the zone is in the same account.

### Phase D — `infra` (~15–20 min) — the six nested stacks
```bash
./scripts/deploy.sh prod infra
```
`root.yaml` packages and deploys six nested stacks in dependency order. While RDS
builds, walk §4. In **external** mode the compute stack attaches the pre-issued
cert and creates **no** Route53 record.

Order & what each contributes:
1. **NetworkStack** — VPC + subnets + NAT + flow logs.
2. **SecurityStack** — the security-group chain.
3. **DataStack** — RDS PostgreSQL (the long pole) + secret.
4. **IngestStack** — Lambda + schedule + DLQ.
5. **ComputeStack** — ALB + ECS + cert + autoscaling.
6. **ObservabilityStack** — alarms + dashboard + SNS.

**Show:** CloudFormation console — the nested stacks going CREATE_COMPLETE one by
one; the Events tab for live resource creation.

### Phase E — `dns` cutover (~2 min + propagation)  *(prod only)*
```bash
./scripts/deploy.sh prod dns
```
Prints a ready-to-run command that creates a **CNAME `earthquake.miz0.com` → prod
ALB** in the dev account's zone. **Manual step #2:** run it.

**Say:** "Second half of the cross-account story: we publish the app by pointing
the public name — managed in dev — at the prod load balancer. This is the
go-live cutover."

### Phase F — `backfill` + `verify` (~2 min)
```bash
./scripts/deploy.sh prod backfill    # loads ~30 days (~10k events) via one Lambda invoke
./scripts/deploy.sh prod verify      # curls the page + health + features
```
**Show in a browser:** `https://earthquake.miz0.com` — the page renders the three
features over HTTPS with a trusted cert. Open the CloudWatch dashboard
`earthquake-monitor-prod-ops`.

---

## 3. What the running system does (30-second mental model)
- Every 5 min EventBridge invokes the Lambda; it pulls the USGS feed and **upserts**
  by event id, then publishes an `IngestionLagSeconds` metric.
- The ALB terminates TLS and forwards to two Fargate tasks running FastAPI, which
  query RDS. The API never calls USGS — it only reads the DB.

---

## 4. Component deep-dives (narrate these during the long `infra` wait)

### 4.1 Network (`network.yaml`, 29 resources)
- **VPC `10.20.0.0/16`** across **2 AZs**, DNS enabled.
- **Three subnet tiers** (carved with `Fn::Cidr`): **public** (ALB + NAT),
  **private** (ECS + Lambda), **isolated** (RDS, no internet route).
- **NAT gateway per AZ** so private egress survives one AZ failing; the isolated
  tier has no default route at all → the DB is unreachable from the internet.
- **VPC Flow Logs** → CloudWatch for network auditing.
- **Why 3 tiers:** blast-radius isolation — the data tier is not merely private,
  it has no path to the internet in either direction.

### 4.2 Security (`security.yaml`, 7 resources)
- **Chained security groups:** Internet → **ALB SG** (443/80) → **ECS SG** (app
  port, *source = ALB SG*) → **RDS SG** (5432, *source = ECS SG and Lambda SG*).
  Rules reference SGs, not CIDRs, so nothing is exposed beyond the next hop.
- **IAM least privilege:** each role gets only what it needs (e.g. the Lambda may
  read *one* secret, send to *its* DLQ, put metrics in *one* namespace).
- **Encryption everywhere:** RDS at rest (KMS) + in transit (`rds.force_ssl=1`),
  HTTPS at the ALB, S3 SSE + public-access-block.

### 4.3 Data (`data.yaml`, 5 resources)
- **RDS PostgreSQL, Multi-AZ** — synchronous standby, automatic failover; gp3,
  encrypted; 7-day automated backups; Performance Insights; Postgres logs → CW.
- **Secrets Manager** holds an auto-generated password (no fixed name, so redeploys
  don't collide with the deletion recovery window); `SecretTargetAttachment` wires
  the connection details back into the secret.
- **`DeletionPolicy: Snapshot`** — a final snapshot is kept on teardown.
- **Schema:** one `earthquakes` table keyed by USGS id, indexed on
  `(event_time, magnitude)` — exactly the access pattern of the three features.

### 4.4 Ingestion (`ingest.yaml`, 7 resources)
- **Lambda (Python 3.12)** in the private subnets; reaches USGS via NAT and RDS via
  the SG rule; reads the DB secret at runtime.
- **EventBridge rule** every 5 min (empty event = incremental feed pull;
  `{"backfill_days":30}` = one-off history load).
- **Idempotent upsert** (`ON CONFLICT (id) DO UPDATE`) — safe to re-run; no dupes.
- **SQS dead-letter queue** + `MaximumRetryAttempts=1` — failed async invokes are
  captured for inspection/replay.
- **Graceful degradation:** if USGS is unreachable it still publishes freshness
  (which climbs), then raises so the DLQ/error alarms fire — the API keeps serving
  last-known data.

### 4.5 Compute (`compute.yaml`, 15 resources)
- **ALB** (public subnets): HTTPS listener (TLS 1.3 policy) + an HTTP→HTTPS 301.
- **ECS Fargate service**, 2 tasks across AZs, in private subnets, no public IP.
- **Task definition:** the ECR image; DB user/password **injected from Secrets
  Manager** at start (never in env text); awslogs → CloudWatch; container health check.
- **Target-tracking autoscaling** on CPU (60%) and ALB requests/target (1000).
- **Deployment circuit breaker with rollback** — a bad release auto-reverts.
- **Cert/DNS:** `managed` → stack creates cert + Route53 alias; `external` → uses
  the pre-issued cert, DNS handled cross-account.

### 4.6 Observability (`observability.yaml`, 11 resources)
- **SLI alarms:** availability **fast burn-rate** (5xx rate >1% / 5 min, a
  metric-math alarm), API latency p95, unhealthy hosts, **ingestion freshness**
  (custom `IngestionLagSeconds` > 15 min), Lambda errors, DLQ depth, RDS CPU/storage.
- **SNS topic** (optional email) + a **dashboard** tying requests, latency,
  freshness, RDS and DLQ together.

### 4.7 The app container (`app/`)
- **FastAPI** (uvicorn), runs as a **non-root** user. Endpoints: `/health/live`
  (no deps), `/health/ready` (DB + freshness), the three feature APIs, and `/`
  (a tiny HTML page that surfaces a staleness banner).
- **pg8000** (pure-Python driver) so the same code runs unmodified in the
  container and (vendored) in the Lambda zip.

---

## 5. SRE story (~10 min) — tie to [sre.md](sre.md)
- **SLIs/SLOs (28-day window):** API availability **99.9%**; API latency **95%**
  < 400 ms; **ingestion freshness 99%** of windows ≤ 15 min.
- **Error budget:** 99.9% over 28 d ≈ **40 min** of "bad". We alert on **burn
  rate** (fast: page; slow: ticket), not on single errors.
- **When the budget is spent:** freeze features, redirect effort to reliability,
  mandatory blameless postmortems, revisit the SLO.
- **Blameless response:** severities, roles (IC/Ops/Comms), runbook-per-alarm,
  postmortems that fix systems, not people ([incident-response.md](incident-response.md)).

## 6. Resilience & toil (~5 min) — tie to [resilience-and-toil.md](resilience-and-toil.md)
- **Graceful degradation demo (optional):** disable the EventBridge rule → within
  minutes `/health/ready` freshness climbs and the UI shows the staleness banner,
  but the API stays 200. Re-enable → it recovers.
- **Toil removed:** 100% IaC, automated ingestion, autoscaling, self-healing
  (ECS + Multi-AZ + circuit breaker), alarms/dashboards instead of polling,
  managed secret rotation, centralized logs.

## 7. Anticipated Q&A (rehearse these)
1. **Why RDS, not DynamoDB?** The three features are `AVG`, `ORDER BY magnitude`,
   time-window scans — relational aggregations. One composite index serves them;
   DynamoDB would need scans or pre-computation.
2. **Why Fargate, not EC2/Lambda for the API?** No servers to patch/scale (toil),
   and a long-lived HTTP service fits a container better than Lambda cold starts.
3. **Why build in CodeBuild?** The deploy host needs no Docker/Python; builds are
   reproducible in-account and IAM-scoped. Easy to graduate to a pipeline.
4. **Why nested CloudFormation vs CDK/Terraform?** Modular and portable with just
   the AWS CLI — no bootstrap or state backend to stand up in a fresh account.
5. **What if USGS is down?** Reads come only from RDS, so availability is
   unaffected; freshness degrades, the freshness alarm fires, the UI shows a
   staleness banner, and failed ingests land in the DLQ for replay.
6. **How is the error budget enforced?** Multi-window burn-rate alarms; on
   depletion we change-freeze and prioritize reliability (§5).
7. **Secrets & rotation?** Auto-generated in Secrets Manager, injected into ECS at
   start and read by the Lambda at runtime; Secrets Manager supports scheduled
   rotation (next step: a rotation Lambda).
8. **Why cross-account DNS for prod?** The `miz0.com` zone lives in a different
   account. Certs can't cross accounts, so we issue in prod and validate + publish
   via records in the zone's account — the two manual steps we demoed.
9. **Zero-downtime deploys?** Rolling ECS deployment (min 100%/max 200%) with a
   circuit breaker that auto-rolls-back if new tasks don't stabilize.
10. **AZ failure?** Two AZs for ALB/ECS; RDS fails over to its standby; a NAT per
    AZ keeps egress. Single-AZ loss is survived automatically.
11. **Duplicate events?** Idempotent upsert keyed on the USGS event id.
12. **Why pg8000, not psycopg2?** Pure-Python — no compiled wheels — so the same
    driver works in the container and in a zip-packaged Lambda without layers.
13. **How would you scale?** Autoscaling already covers the API; next levers are a
    read replica, an ElastiCache read-through cache for the hot endpoints, and
    partitioning the table by time.
14. **Single region — DR?** Acceptable for a read-mostly public dataset. DR path:
    cross-region read replica + Route53 failover; backups/snapshots are regional.
15. **Least privilege proof?** Each role's policy names the exact actions and
    resource ARNs (e.g. the Lambda's secret, its DLQ, one metrics namespace).
16. **Cost?** ~$0.20–0.25/hr per env (2 NAT + Multi-AZ RDS + ALB + Fargate).
    Levers: single NAT, Aurora Serverless v2, Fargate Spot, scale-to-zero off-hours.
17. **CI/CD?** CodeBuild already builds; wrap `bootstrap→build→infra` in CodePipeline
    with a manual approval before prod for a full GitOps flow.
18. **How do you know data is fresh?** The Lambda emits `IngestionLagSeconds`
    every run; the freshness SLO alarms if it exceeds 15 min; `/health/ready`
    exposes it and the UI banners it.
19. **Biggest risk / what would you improve?** Cross-account DNS is manual by
    design for the demo; in steady state I'd automate it via subdomain NS
    delegation, add secret rotation, and add WAF on the ALB.
20. **Why two identical environments?** Dev is a faithful, throwaway rehearsal of
    the exact prod-grade stack — same sizing, different account/domain/DNS mode.

## 8. Two-hour timeline
| Time | Activity |
|------|----------|
| 0:00–0:10 | §1 Opening: problem, architecture, decisions |
| 0:10–0:12 | Pre-flight permission check on the demo account |
| 0:12–0:16 | Phase A `bootstrap` + Phase B `build` (narrate CodeBuild) |
| 0:16–0:20 | Phase C `cert` + cross-account validation (manual step #1) |
| 0:20–0:40 | Phase D `infra` — start it, then narrate §4 while RDS builds |
| 0:40–0:44 | Phase E `dns` cutover (manual step #2) |
| 0:44–0:52 | Phase F `backfill` + `verify` + browser + dashboard |
| 0:52–1:10 | §5 SRE: SLIs/SLOs, error budget, incident response |
| 1:10–1:25 | §6 Resilience & toil (optional live degradation demo) |
| 1:25–1:45 | Code/IaC walkthrough: open the templates, show a stack + the app |
| 1:45–2:00 | §7 Q&A, then `./scripts/deploy.sh prod destroy` + remove dev CNAMEs |

## 9. Safety rails during the live demo
- If `infra` rolls back, open the failed nested stack's Events tab and read the
  first `CREATE_FAILED` reason (see runbook §6 troubleshooting).
- Keep dev as a fallback: `./scripts/deploy.sh dev all` stands up an identical
  environment at `earthquake-dev.miz0.com` if the prod account misbehaves.
- Never paste access keys in chat/screen-share; use `aws configure --profile`.
