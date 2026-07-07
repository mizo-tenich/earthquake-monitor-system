# Architecture Overview

## Purpose
A resilient, cloud-native system that ingests global earthquake data from the
public USGS feed, stores it durably, and exposes it through a small API/web UI.
Target region: **us-east-2 (Ohio)**.

## Component diagram

```mermaid
flowchart LR
    User([Browser / API client])
    USGS[USGS Earthquake API]
    subgraph AWS["AWS - us-east-2"]
      EB[EventBridge<br/>schedule 5 min]
      SM[Secrets Manager]
      CW[CloudWatch<br/>Alarms - Dashboard - SNS]
      subgraph VPC["VPC 10.20.0.0/16 - 2 AZ"]
        subgraph Pub["Public subnets"]
          ALB[Application<br/>Load Balancer<br/>HTTPS]
          NAT[NAT Gateways x2]
        end
        subgraph Priv["Private subnets"]
          ECS[ECS Fargate<br/>FastAPI x2]
          L[Lambda<br/>ingest]
        end
        subgraph Iso["Isolated subnets"]
          RDS[(RDS PostgreSQL<br/>Multi-AZ)]
        end
      end
    end
    User -->|HTTPS 443| ALB --> ECS --> RDS
    EB --> L
    L -->|upsert idempotent| RDS
    L -->|egress| NAT --> USGS
    ECS -. read creds .-> SM
    L -. read creds .-> SM
    ECS --> CW
    L --> CW
```

## Data flow
1. **Ingestion** – EventBridge triggers the Lambda every 5 minutes. The Lambda
   pulls the USGS `all_day` GeoJSON feed, transforms each event, and performs an
   idempotent `INSERT ... ON CONFLICT (id) DO UPDATE` into RDS. It publishes an
   `IngestionLagSeconds` custom metric.
2. **Serving** – Clients hit the ALB over HTTPS. The ALB forwards to the ECS
   Fargate service running FastAPI, which queries RDS and returns JSON (or the
   minimal HTML page). The API only ever reads from RDS — it never calls USGS
   synchronously.

## Component responsibilities
| Component | Responsibility |
|-----------|----------------|
| VPC (3 tiers, 2 AZ) | Network isolation: public (ALB/NAT), private (compute), isolated (data). |
| ALB | TLS termination, HTTP→HTTPS redirect, health checks, request distribution. |
| ECS Fargate (FastAPI) | Stateless API/UI; 2 tasks across AZs; auto-scaled. |
| Lambda + EventBridge | Serverless, scheduled ingestion; retries + DLQ. |
| RDS PostgreSQL (Multi-AZ) | Durable store; aggregation queries; automated backups. |
| Secrets Manager | DB credentials; injected into ECS tasks and read by Lambda. |
| CloudWatch + SNS | Metrics, SLI alarms, dashboard, alerting. |

## Why these choices
- **RDS PostgreSQL over DynamoDB** – the three features are aggregation/sort
  queries (`AVG`, `ORDER BY magnitude`, time-window scans). A relational engine
  serves them with a single composite index; DynamoDB would need scans or
  pre-computation.
- **ECS Fargate over EC2** – no servers to patch or scale manually, which
  directly reduces operational toil and self-heals across AZs.
- **Lambda for ingestion** – event-driven, pay-per-use, zero idle cost, and
  naturally decoupled from the serving path.

## High availability
- Two Availability Zones for every tier (public, private, isolated subnets).
- ALB spans both public subnets; ECS runs ≥2 tasks spread across AZs.
- RDS **Multi-AZ**: synchronous standby with automatic failover.
- One NAT Gateway per AZ so a single-AZ failure does not cut Lambda egress.
- ECS deployment **circuit breaker with rollback** prevents bad deploys from
  taking down the service.

## Security model
- **Network isolation**: RDS lives in isolated subnets with no route to the
  internet. Only the compute tier can reach it.
- **Security groups** (least privilege, chained):
  `Internet → ALB(443/80) → ECS(app port) → RDS(5432)`; Lambda→RDS(5432) only.
- **Secrets Manager** stores the auto-generated DB password; ECS injects it at
  container start, Lambda reads it at runtime. No plaintext credentials in
  templates or environment.
- **Encryption**: RDS encrypted at rest (KMS); TLS enforced in transit
  (`rds.force_ssl=1`); HTTPS at the ALB; S3 artifacts bucket encrypted with
  public access blocked.
- **DNS & TLS**: the ALB serves a public **ACM certificate** for the app domain
  (e.g. `earthquake.miz0.com`), **DNS-validated via Route53** and fully managed
  by CloudFormation; a Route53 alias record points the domain at the ALB.
- **IAM least privilege**: scoped task/execution/Lambda roles (e.g. Lambda may
  only read its one secret, send to its DLQ, and put metrics in one namespace).
- **Auditing**: VPC Flow Logs to CloudWatch; ECR image scan on push.
