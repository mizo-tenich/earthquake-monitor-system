# Presentation Guide — DEV variant (managed DNS, single account)

Narrated, deep-dive walkthrough for the **dev** environment. Dev is a faithful,
**prod-grade** rehearsal of the exact same stack — same sizing (Multi-AZ RDS, two
NAT gateways, two Fargate tasks) — differing only in account, domain, and DNS
mode. Use this to rehearse now; use [presentation-guide.md](presentation-guide.md)
(the PROD variant, cross-account DNS) for the live demo on Tuesday.

**Key difference vs prod:** dev's `earthquake-dev.miz0.com` zone lives in the
**same account**, so DNS is `managed` — the stack issues the ACM certificate
(DNS-validated) and creates the Route53 alias **automatically**. There are **no
manual cert/DNS steps** and no cross-account commands. Everything else is
identical, so the component deep-dives (§4) apply verbatim to prod.

**Golden rule:** while a long step runs (RDS ~15 min), narrate the component
deep-dives (§4) instead of watching the terminal.

---

## 0. Pre-flight

```bash
# Dev profile (region us-east-2). Secrets only via `aws configure`, never in git/chat.
aws sts get-caller-identity --profile earthquake-dev        # -> account 520999258244
# Confirm the account allows every service the deploy needs (prints PREFLIGHT PASS):
./scripts/preflight.sh dev
# The miz0.com zone is in THIS account, so managed DNS works out of the box:
aws route53 list-hosted-zones --profile earthquake-dev --query "HostedZones[?Name=='miz0.com.'].Id" --output text
```
Tools: AWS CLI v2 + `zip`. No Docker/Python needed (CodeBuild builds the image).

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

**Key decisions (defend them in §7):**
- **RDS PostgreSQL**, not DynamoDB — the features are aggregations/sorts.
- **ECS Fargate**, not EC2 — no servers to patch/scale → less toil.
- **Lambda + EventBridge** for ingestion — event-driven, zero idle cost.
- **Nested CloudFormation** — modular, portable, no extra toolchain.
- **CodeBuild** builds the image/Lambda — the deploy host needs no Docker.
- **Two environments, identical prod-grade** — dev (managed DNS) is a true
  rehearsal of prod (cross-account DNS).

**The deploy is one tool:** `./scripts/deploy.sh dev <phase>`.

---

## 2. Guided deploy — dev, phase by phase

> Shortcut for a smooth run: **`./scripts/deploy.sh dev all`** runs A→D in one go
> (bootstrap → build → infra → backfill → verify). For a narrated demo, run the
> phases individually as below so you can explain each.

### Phase A — `bootstrap` (~1 min)
```bash
./scripts/deploy.sh dev bootstrap
```
**Creates (stack `earthquake-monitor-dev-build`, template `build.yaml`):**
- **ECR repository** (`earthquake-monitor-dev`) — private image registry; scan-on-push; keeps last 10 images; `EmptyOnDelete` for clean teardown.
- **S3 artifacts bucket** — build source, Lambda zip, packaged CloudFormation; SSE + full public-access block.
- **CodeBuild project** — Ubuntu `standard:7.0`, privileged (Docker-in-Docker).
- **CodeBuild IAM role** — least privilege: ECR push, S3 rw on that bucket, CloudWatch Logs only.

**Say:** "The only 'CI' footprint — it lets us build container images in AWS, so
no Docker locally. Nothing user-facing yet."

### Phase B — `build` (~2 min)
```bash
./scripts/deploy.sh dev build
```
Zips `app/`, `ingest/`, `buildspec.yml` → S3, then runs CodeBuild, which:
1. logs in to ECR;
2. `docker build` the FastAPI image → pushes `:` `<timestamp>` and `:latest`;
3. `pip install pg8000` into a folder + `zip` the Lambda package → S3.

**Say:** "Same source produces both artifacts, timestamp-tagged for immutability
and rollback."
**Show:** ECR image list; `s3 ls .../lambda/`.

### Phase C — `infra` (~15–20 min) — the six nested stacks
```bash
./scripts/deploy.sh dev infra
```
`root.yaml` packages and deploys six nested stacks in dependency order. In
**managed** mode the compute stack **creates the ACM cert (DNS-validated via
Route53) and the Route53 alias automatically** — no manual steps.

Order & what each contributes:
1. **NetworkStack** — VPC + subnets + NAT + flow logs.
2. **SecurityStack** — the security-group chain.
3. **DataStack** — RDS PostgreSQL (the long pole) + secret.
4. **IngestStack** — Lambda + schedule + DLQ.
5. **ComputeStack** — ALB + ECS + **cert + Route53 alias** + autoscaling.
6. **ObservabilityStack** — alarms + dashboard + SNS.

**Show:** CloudFormation console — nested stacks going CREATE_COMPLETE one by one;
the Events tab for live resource creation. While RDS builds, walk §4.

**Contrast for the audience:** "In prod this exact step uses a pre-issued cert and
skips the Route53 record, because the zone is in another account — that's the only
difference, and it's handled by two explicit DNS steps in the prod runbook."

### Phase D — `backfill` + `verify` (~2 min)
```bash
./scripts/deploy.sh dev backfill    # loads ~30 days (~10k events) via one Lambda invoke
./scripts/deploy.sh dev verify      # curls the page + health + features
```
**Show in a browser:** `https://earthquake-dev.miz0.com` — the page renders the
three features over HTTPS with a trusted cert. Open the CloudWatch dashboard
`earthquake-monitor-dev-ops`.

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
- **Three subnet tiers** (`Fn::Cidr`): **public** (ALB + NAT), **private** (ECS +
  Lambda), **isolated** (RDS, no internet route).
- **NAT gateway per AZ** so private egress survives one AZ failing; the isolated
  tier has no default route → the DB is unreachable from the internet.
- **VPC Flow Logs** → CloudWatch for auditing.
- **Why 3 tiers:** blast-radius isolation — the data tier has no internet path in
  either direction.

### 4.2 Security (`security.yaml`, 7 resources)
- **Chained security groups:** Internet → **ALB SG** (443/80) → **ECS SG** (app
  port, *source = ALB SG*) → **RDS SG** (5432, *source = ECS SG and Lambda SG*).
  Rules reference SGs, not CIDRs — nothing is exposed beyond the next hop.
- **IAM least privilege:** each role gets only what it needs (the Lambda may read
  *one* secret, send to *its* DLQ, put metrics in *one* namespace).
- **Encryption everywhere:** RDS at rest (KMS) + in transit (`rds.force_ssl=1`),
  HTTPS at the ALB, S3 SSE + public-access-block.

### 4.3 Data (`data.yaml`, 5 resources)
- **RDS PostgreSQL, Multi-AZ** — synchronous standby + automatic failover; gp3,
  encrypted; 7-day backups; Performance Insights; Postgres logs → CW.
- **Secrets Manager** — auto-generated password (no fixed name, so redeploys don't
  collide with the deletion recovery window); `SecretTargetAttachment` wires the
  connection details back in.
- **`DeletionPolicy: Snapshot`** — final snapshot kept on teardown.
- **Schema:** one `earthquakes` table keyed by USGS id, indexed on
  `(event_time, magnitude)` — exactly the three features' access pattern.

### 4.4 Ingestion (`ingest.yaml`, 7 resources)
- **Lambda (Python 3.12)** in private subnets; reaches USGS via NAT, RDS via the SG
  rule; reads the DB secret at runtime.
- **EventBridge rule** every 5 min (empty event = incremental feed;
  `{"backfill_days":30}` = one-off history load).
- **Idempotent upsert** (`ON CONFLICT (id) DO UPDATE`) — safe to re-run; no dupes.
- **SQS dead-letter queue** + `MaximumRetryAttempts=1` — failed async invokes are
  captured for inspection/replay.
- **Graceful degradation:** if USGS is unreachable it still publishes freshness
  (which climbs), then raises so the DLQ/error alarms fire — the API keeps serving
  last-known data.

### 4.5 Compute (`compute.yaml`, 15 resources)
- **ALB** (public subnets): HTTPS listener (TLS 1.3) + HTTP→HTTPS 301.
- **ECS Fargate service**, 2 tasks across AZs, private subnets, no public IP.
- **Task definition:** the ECR image; DB user/password **injected from Secrets
  Manager** at start; awslogs → CloudWatch; container health check.
- **Target-tracking autoscaling** on CPU (60%) and ALB requests/target (1000).
- **Deployment circuit breaker with rollback** — a bad release auto-reverts.
- **Cert/DNS (managed here):** the stack creates the DNS-validated cert **and** the
  Route53 alias in this account.

### 4.6 Observability (`observability.yaml`, 11 resources)
- **SLI alarms:** availability **fast burn-rate** (5xx rate >1% / 5 min, metric
  math), API latency p95, unhealthy hosts, **ingestion freshness**
  (`IngestionLagSeconds` > 15 min), Lambda errors, DLQ depth, RDS CPU/storage.
- **SNS topic** (optional email) + a **dashboard** tying requests, latency,
  freshness, RDS and DLQ together.

### 4.7 The app container (`app/`)
- **FastAPI** (uvicorn) as a **non-root** user. Endpoints: `/health/live` (no
  deps), `/health/ready` (DB + freshness), the three feature APIs, and `/` (HTML
  page with a staleness banner).
- **pg8000** (pure-Python driver) — same code in the container and the Lambda zip.

---

## 5. SRE story (~10 min) — tie to [sre.md](sre.md)
- **SLIs/SLOs (28-day window):** API availability **99.9%**; API latency **95%**
  < 400 ms; **ingestion freshness 99%** of windows ≤ 15 min.
- **Error budget:** 99.9% over 28 d ≈ **40 min** of "bad". Alert on **burn rate**
  (fast: page; slow: ticket), not single errors.
- **When the budget is spent:** freeze features, redirect to reliability, mandatory
  blameless postmortems, revisit the SLO.
- **Blameless response:** severities, roles (IC/Ops/Comms), runbook-per-alarm
  ([incident-response.md](incident-response.md)).

## 6. Resilience & toil (~5 min) — tie to [resilience-and-toil.md](resilience-and-toil.md)
- **Graceful degradation demo (optional):** disable the EventBridge rule → within
  minutes `/health/ready` freshness climbs and the UI shows a staleness banner, but
  the API stays 200. Re-enable → it recovers.
- **Toil removed:** 100% IaC, automated ingestion, autoscaling, self-healing
  (ECS + Multi-AZ + circuit breaker), alarms/dashboards, managed secrets, central logs.

## 7. Anticipated Q&A (rehearse these)
1. **Why RDS, not DynamoDB?** The features are `AVG`, `ORDER BY magnitude`,
   time-window scans — relational aggregations; one composite index serves them.
2. **Why Fargate, not EC2/Lambda for the API?** No servers to patch/scale (toil);
   a long-lived HTTP service fits a container better than Lambda cold starts.
3. **Why CodeBuild?** The deploy host needs no Docker/Python; builds are
   reproducible in-account and IAM-scoped.
4. **Why nested CloudFormation vs CDK/Terraform?** Modular + portable with just the
   AWS CLI — no bootstrap or state backend in a fresh account.
5. **What if USGS is down?** Reads come only from RDS → availability unaffected;
   freshness degrades, the alarm fires, the UI banners it, failed ingests → DLQ.
6. **How is the error budget enforced?** Multi-window burn-rate alarms; on
   depletion we change-freeze and prioritize reliability (§5).
7. **Secrets & rotation?** Auto-generated in Secrets Manager, injected into ECS and
   read by the Lambda; Secrets Manager supports scheduled rotation (next step).
8. **DNS here vs prod?** Dev is **managed** (same-account zone → cert + alias
   automatic). Prod is **external/cross-account** — issue the cert in prod, add the
   validation + app records in the dev-owned zone (two explicit steps).
9. **Zero-downtime deploys?** Rolling ECS (min 100%/max 200%) + circuit breaker
   that auto-rolls-back if new tasks don't stabilize.
10. **AZ failure?** Two AZs for ALB/ECS; RDS fails over to standby; NAT per AZ.
11. **Duplicate events?** Idempotent upsert keyed on the USGS event id.
12. **Why pg8000, not psycopg2?** Pure-Python (no compiled wheels) → same driver in
    the container and a zip-packaged Lambda, no layers.
13. **How would you scale?** Autoscaling covers the API; next: read replica,
    ElastiCache read-through cache, time-partition the table.
14. **Single region — DR?** Fine for read-mostly public data; DR path = cross-region
    read replica + Route53 failover.
15. **Least privilege proof?** Each role's policy names exact actions + resource ARNs.
16. **Cost?** ~$0.20–0.25/hr per env. Levers: single NAT, Aurora Serverless v2,
    Fargate Spot, scale-to-zero off-hours.
17. **CI/CD?** CodeBuild already builds; wrap `bootstrap→build→infra` in CodePipeline
    with a manual approval before prod.
18. **How do you know data is fresh?** `IngestionLagSeconds` every run; freshness
    SLO alarm at 15 min; `/health/ready` exposes it; the UI banners it.
19. **Biggest risk / improvement?** Automate cross-account DNS (NS delegation), add
    secret rotation, add WAF on the ALB.
20. **Why two identical environments?** Dev is a faithful, throwaway rehearsal of
    the exact prod-grade stack — same sizing, different account/domain/DNS mode.

## 8. Timeline (dev is shorter — no cross-account steps)
| Time | Activity |
|------|----------|
| 0:00–0:10 | §1 Opening: problem, architecture, decisions |
| 0:10–0:14 | Phase A `bootstrap` + Phase B `build` (narrate CodeBuild) |
| 0:14–0:34 | Phase C `infra` — start it, then narrate §4 while RDS builds |
| 0:34–0:40 | Phase D `backfill` + `verify` + browser + dashboard |
| 0:40–0:58 | §5 SRE: SLIs/SLOs, error budget, incident response |
| 0:58–1:10 | §6 Resilience & toil (optional live degradation demo) |
| 1:10–1:30 | Code/IaC walkthrough: open the templates, show a stack + the app |
| 1:30–1:45 | §7 Q&A + the dev-vs-prod (cross-account DNS) contrast |
| 1:45–2:00 | Wrap-up; optional `./scripts/deploy.sh dev destroy` |

## 9. Safety rails
- If `infra` rolls back, open the failed nested stack's Events tab and read the
  first `CREATE_FAILED` reason (see [demo-runbook.md](demo-runbook.md) §6).
- `./scripts/deploy.sh dev all` re-runs the whole happy path idempotently.
- Never paste access keys in chat/screen-share; use `aws configure --profile`.
