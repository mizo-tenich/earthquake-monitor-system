# Demo Runbook — Earthquake Monitor (dev / prod)

Step-by-step guide to deploy and narrate live. Region: **us-east-2**. Builds run
in **AWS CodeBuild** (no local Docker needed). One tool drives everything:

```
./scripts/deploy.sh <env> <command>
```

| Env | Account | Profile | Domain | DNS mode | Sizing |
|-----|---------|---------|--------|----------|--------|
| **dev** | this lab account | `earthquake-dev` | `earthquake-dev.miz0.com` | `managed` (zone in-account) | 2 NAT, Multi-AZ RDS, 2 tasks |
| **prod** | account given at the demo | `earthquake-prod` | `earthquake.miz0.com` | `external` (zone in dev) | 2 NAT, Multi-AZ RDS, 2 tasks |

The `miz0.com` hosted zone lives **only in dev**. So prod uses a pre-issued cert
(validated via a CNAME in dev) and its public DNS record is created **manually
in dev's zone** — that is the "adjust DNS from prod to our dev" step.

---

## 0. Prerequisites (once, before the call)

Configure the two profiles on **this** host (`~/.aws/credentials`):
```bash
aws configure --profile earthquake-dev     # keys for the dev/lab account, region us-east-2
aws configure --profile earthquake-prod    # keys for the PROD account (given at the demo)
```
Check tooling: `aws --version` (v2) and `zip`. Verify identities:
```bash
aws sts get-caller-identity --profile earthquake-dev
aws sts get-caller-identity --profile earthquake-prod
```
If prod's account owns a different zone id, update `DEV_HOSTED_ZONE_ID` in
[config/prod.env](../config/prod.env).

---

## 1. DEV rehearsal (managed DNS — fully automated)

Run these in order and narrate each. Total ~20–25 min (RDS is the long pole).

```bash
./scripts/deploy.sh dev bootstrap   # ~1 min  ECR + S3 bucket + CodeBuild
./scripts/deploy.sh dev build       # ~2 min  image→ECR, lambda→S3 (CodeBuild)
./scripts/deploy.sh dev infra       # ~15-20 min  VPC, RDS, ALB, ECS, cert+DNS, alarms
./scripts/deploy.sh dev backfill    # ~1-2 min  30 days of history
./scripts/deploy.sh dev verify      # curls the live endpoints
```
Or all at once: `./scripts/deploy.sh dev all`

**What to say per step**
- **bootstrap**: "Foundational build account resources — a private ECR registry, an
  encrypted artifacts bucket, and a CodeBuild project with a least-privilege role."
- **build**: "CodeBuild builds the container image and vendors the Lambda, so we
  need no Docker locally. Artifacts land in ECR and S3, tagged by timestamp."
- **infra**: "The root stack fans out into six nested stacks: network (VPC, 3 subnet
  tiers, NAT, flow logs), security (tiered SGs), data (RDS PostgreSQL), ingest
  (Lambda + EventBridge + DLQ), compute (ALB + ECS Fargate + **ACM cert validated
  via Route53** + alias), and observability (SLI alarms + dashboard). In dev the
  cert and DNS are automatic because the zone is in this account."
- **backfill**: "One-off invoke that pulls 30 days from USGS so the 30-day feature
  has history immediately; the 5-min schedule keeps it fresh from here on."
- **verify**: "HTTPS 200 on the page and all three features returning live data."

Live URL: **https://earthquake-dev.miz0.com**

---

## 2. PROD demo (external DNS — cross-account, manual DNS narrated)

The interesting part. `bootstrap`/`build`/`infra` are identical; the **cert** and
**dns** steps involve the dev zone.

```bash
# 2.1 build account resources + artifacts (in the PROD account)
./scripts/deploy.sh prod bootstrap
./scripts/deploy.sh prod build

# 2.2 request the ACM cert and get the validation record
./scripts/deploy.sh prod cert
#   -> prints MANUAL STEP #1: a ready-to-run `aws route53 ... --profile earthquake-dev`
#      command that adds the validation CNAME in the DEV zone, plus the `acm wait`.
#   Run the printed route53 command, then the acm wait until the cert is ISSUED (~1-3 min).

# 2.3 deploy the infrastructure (uses the now-issued cert; creates NO Route53 record)
./scripts/deploy.sh prod infra      # ~15-20 min

# 2.4 point the public domain at the prod ALB (record created in the DEV zone)
./scripts/deploy.sh prod dns
#   -> prints MANUAL STEP #2: a ready-to-run route53 command (CNAME earthquake.miz0.com
#      -> prod ALB) using --profile earthquake-dev. Run it.

# 2.5 data + verification
./scripts/deploy.sh prod backfill
./scripts/deploy.sh prod verify
```

**What to say per step**
- **cert**: "Certs don't cross accounts, so we issue it in prod. To prove we own
  `miz0.com` — whose zone lives in our dev account — we add ACM's validation CNAME
  there. This command uses the dev profile to write into dev's zone."
- **infra**: "Same six nested stacks as dev, but prod-grade: Multi-AZ RDS, two NAT
  gateways, two Fargate tasks. In external mode the stack attaches the pre-issued
  cert and does **not** touch Route53."
- **dns**: "Finally we publish the app: a CNAME in dev's `miz0.com` zone pointing
  `earthquake.miz0.com` to the prod ALB. This is the cross-account DNS cutover."
- **verify**: "HTTPS with a trusted cert on the real domain, serving prod data."

Live URL: **https://earthquake.miz0.com**

---

## 3. Verify checklist
```bash
curl https://<domain>/health/live                       # 200 {"status":"alive"}
curl https://<domain>/health/ready                       # 200 + data_freshness_seconds
curl https://<domain>/api/v1/quakes/significant          # M>4.0, last 24h
curl https://<domain>/api/v1/quakes/weekly-average       # avg daily quakes, 7d
curl "https://<domain>/api/v1/quakes/top?days=30&limit=5"# top 5 in 30d
```
Also open the CloudWatch dashboard `earthquake-monitor-<env>-ops`.

---

## 4. Teardown
```bash
./scripts/deploy.sh dev  destroy     # or:  ./scripts/destroy.sh dev
./scripts/deploy.sh prod destroy     # then remove the manual CNAMEs in the dev zone
```
RDS keeps a final snapshot. Cost while running ≈ $0.20–0.25/hr per prod env.

---

## 5. Timeline for a ~2h call
| Time | Activity |
|------|----------|
| 0:00–0:10 | Architecture + SRE overview (docs/) |
| 0:10–0:20 | prod `bootstrap` + `build` (narrate CodeBuild) |
| 0:20–0:25 | prod `cert` + MANUAL STEP #1 + `acm wait` |
| 0:25–0:45 | prod `infra` (narrate nested stacks while RDS builds) |
| 0:45–0:50 | prod `dns` (MANUAL STEP #2 cross-account cutover) |
| 0:50–1:00 | `backfill` + `verify` + dashboard |
| 1:00–1:40 | Deep-dive: SLO/error budget, resilience, security, IaC walkthrough |
| 1:40–2:00 | Q&A, then `destroy` |

## 6. Troubleshooting (seen during dev bring-up)
- **`infra` rolls back at ComputeStack/Service, container exits 1** → image can't read
  `main.py` as non-root. Fixed via `chmod` in the Dockerfile; if it recurs, rebuild.
- **`infra` rolls back at ObservabilityStack alarm** → a metric-math alarm must not set
  a top-level `Namespace`. Already fixed.
- **Rollback is slow** → Multi-AZ RDS teardown ~15 min. Normal.
- **prod `infra` says "No ISSUED cert"** → finish MANUAL STEP #1 and the `acm wait` first.
- **`verify` fails on prod right after `dns`** → DNS propagation; retry in 1–2 min.
- **Backfill invoke shows a network error but data appears** → a concurrent/cold-start
  invoke collided; the run is idempotent and the scheduled job keeps data fresh.
