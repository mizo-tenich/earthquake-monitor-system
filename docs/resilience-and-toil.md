# Resilience & Toil Reduction

## Graceful degradation from the upstream USGS API

The core design decision is **decoupling the serving path from the ingestion
path**. The API only ever reads from RDS; it never calls USGS synchronously.
Therefore a USGS outage never affects API availability — only data *freshness*
degrades, and it does so gradually and observably.

```mermaid
flowchart LR
    USGS[USGS API] -. may fail .-> L[Lambda]
    L --> RDS[(RDS)]
    RDS --> API[FastAPI] --> User([User])
```

Failure handling by mode:

| Failure | Behaviour | Detection |
|---------|-----------|-----------|
| USGS down / timeout | Lambda logs the error, still publishes `IngestionLagSeconds` (which grows), then fails so the invocation is retried. API keeps serving last-known data. | `IngestionFreshnessAlarm`, `IngestErrorsAlarm` |
| Repeated ingestion failure | After the retry the event lands in the **SQS dead-letter queue** for inspection/replay. | `IngestDlqAlarm` |
| Duplicate / re-sent events | Idempotent `ON CONFLICT (id) DO UPDATE` upsert — safe to re-run any time. | n/a (by design) |
| Stale data reaches the user | UI shows a **staleness banner** when freshness > 15 min. | `/health/ready` exposes `data_freshness_seconds` |
| ECS task unhealthy | ALB health check fails → task drained; ECS restarts it; traffic stays on healthy AZ. | `UnhealthyHostsAlarm` |
| AZ failure | Second AZ serves ALB + ECS; RDS fails over to standby. | RDS/ELB metrics |
| Bad deploy | Deployment **circuit breaker** auto-rolls back. | ECS deployment events |

## Toil reduction

Toil = manual, repetitive, automatable work that scales with the system. This
design removes the common sources:

| Toil that we avoid | How |
|--------------------|-----|
| Provisioning/config drift | 100% Infrastructure as Code (nested CloudFormation); one command redeploys identically. |
| Manual data pulls | EventBridge-scheduled Lambda ingests automatically; no human in the loop. |
| Server patching / capacity | Fargate (no OS to patch) + RDS managed patching + target-tracking auto scaling. |
| Credential rotation & handling | Secrets Manager generates and stores the DB password; nothing copied by hand. |
| Failure recovery | Self-healing: ECS restarts tasks, Multi-AZ failover, circuit-breaker rollback. |
| "Is it up? Is data fresh?" checks | Dashboard + SLI alarms + SNS push; the system tells us instead of us polling. |
| Log collection | Centralised in CloudWatch Logs (app, Lambda, RDS, VPC Flow Logs) — no SSH to hosts. |
| Backups | RDS automated backups (7-day retention) + final snapshot on teardown. |

The net effect: routine operation is hands-off, and human attention is spent
only on genuine, alarm-triggered incidents.
