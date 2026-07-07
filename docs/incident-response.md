# Blameless Incident Response

## Principle
Incidents are treated as **failures of the system and process, never of
individuals**. People act rationally given the information and tools they had
at the time. The goal of every incident review is to make the *system* more
resilient, not to assign blame — because blame drives silence, and silence
hides the next outage.

## Severity levels
| Sev | Meaning | Example | Response |
|-----|---------|---------|----------|
| **SEV1** | Full user-facing outage | API returns 5xx for all users | Page immediately; all-hands |
| **SEV2** | Major degradation / SLO at risk | p95 latency 3× SLO; fast-burn alarm | Page on-call |
| **SEV3** | Minor / no user impact | Ingestion stalled, data still fresh; DLQ has messages | Ticket, next business day |

## Roles (for SEV1/SEV2)
- **Incident Commander (IC)** – coordinates, decides, owns the timeline. Not
  necessarily the most technical person.
- **Operations Lead** – hands on the system: diagnoses and mitigates.
- **Communications Lead** – updates stakeholders/status page; shields
  responders from interruptions.

## Lifecycle
1. **Detect** – a CloudWatch alarm fires to the SNS topic (email/chat).
2. **Triage** – assign severity, page if needed, open an incident channel.
3. **Mitigate** – stop the bleeding first (roll back, scale out, disable the
   failing path). Restoration beats root-causing during the incident.
4. **Resolve** – confirm the SLI has recovered; downgrade/close.
5. **Learn** – within 48 h, write a blameless postmortem for SEV1/SEV2 and any
   incident that consumed error budget.

## Runbook pointers (alarm → first action)
| Alarm | Likely cause | First action |
|-------|-------------|--------------|
| `api-availability-fast-burn` | Bad deploy / DB unreachable | Check ECS deployment + `/health/ready`; roll back |
| `api-latency-p95` | Load or slow queries | Check auto scaling + RDS CPU/connections |
| `ingestion-freshness` | USGS outage or Lambda failure | Check Lambda logs + USGS status; data still served |
| `ingest-dlq` | Persistent ingest error | Inspect DLQ message; fix; redrive |
| `rds-cpu` / `rds-free-storage` | Query load / growth | Investigate slow queries; scale instance/storage |

## Postmortem template
```
# Postmortem: <title>  (SEV<n>, <date>)
Author(s):
Status: draft | reviewed

## Summary
One paragraph: what happened and the user impact.

## Impact
Duration, users/requests affected, error budget consumed.

## Timeline (UTC)
- HH:MM  event / action / who
- ...

## Root cause(s)
Contributing factors (technical + process). Use "5 whys".

## What went well / what went poorly / where we got lucky

## Action items
| Action | Owner | Due | Tracking |
|--------|-------|-----|----------|
Each item is preventive and tracked to completion.
```

## Practices that keep it blameless
- Facts and timelines, not "who". Quote logs/metrics, not people.
- Action items fix systems (guardrails, tests, automation), not "be more
  careful".
- Postmortems are shared openly so the whole team learns.
