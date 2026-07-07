# SRE: SLIs, SLOs & Error Budgets

All SLOs are measured over a **rolling 28-day window**. Metrics come from the
ALB (availability, latency), the ingestion Lambda (freshness), and CloudWatch.

## Service Level Indicators & Objectives

| # | SLI | Definition | SLO | Source |
|---|-----|-----------|-----|--------|
| 1 | **API availability** | successful requests / valid requests (success = non-5xx) | **99.9%** | ALB `HTTPCode_Target_5XX_Count`, `RequestCount` |
| 2 | **API latency** | % of requests served faster than 400 ms | **95%** < 400 ms | ALB `TargetResponseTime` (p95) |
| 3 | **Ingestion freshness** | % of 5-min windows where `now − newest_event_time ≤ 15 min` | **99%** | custom `IngestionLagSeconds` |

SLI #1 and #2 measure the user-facing service. SLI #3 is the domain-specific
one: it tells us whether the data we serve is actually current.

## Error budget

The error budget is the amount of "bad" allowed by the SLO:

$$\text{Budget} = (1 - \text{SLO}) \times \text{window}$$

For **availability at 99.9%** over 28 days:

$$0.001 \times 28\,\text{d} = 0.001 \times 40{,}320\ \text{min} \approx 40\ \text{min } 20\ \text{s}$$

Expressed as a fraction consumed:

$$\text{Budget consumed} = \frac{\text{bad events}}{\text{total events}} \Big/ (1 - \text{SLO})$$

At 100% consumed the SLO is exactly met; above 100% it is breached.

### Burn-rate alerting (multi-window)
Rather than paging the instant a single error occurs, we alert on the **rate**
at which the budget is burning, using two windows to balance speed vs. noise:

| Alert | Condition | Burns 28-day budget in | Action |
|-------|-----------|------------------------|--------|
| **Fast burn** | error rate > ~1% over 5 min (≈14.4× budget) | ~2 days | Page on-call |
| **Slow burn** | error rate > ~0.2% over 1 h (≈3× budget) | ~9 days | Create ticket |

The fast-burn alarm is implemented in `templates/observability.yaml`
(`ApiAvailabilityFastBurnAlarm`, a CloudWatch metric-math alarm on 5xx/total).

## Actions when the budget is depleted
1. **Freeze feature releases** — a change freeze on the affected service; only
   reliability fixes and security patches ship.
2. **Reprioritise** — engineering effort shifts to the top budget-burning
   causes until the service is back within SLO.
3. **Mandatory postmortems** for every incident that consumed budget (see
   `incident-response.md`).
4. **Review the SLO** — if the target is chronically unmet, decide whether to
   invest in reliability or (with stakeholders) adjust the objective. If it is
   never threatened, the SLO may be too loose.

## Why these targets
- 99.9% availability (~40 min/28 d) is realistic for a single-region,
  Multi-AZ design without over-investing in multi-region complexity for a
  read-mostly public dataset.
- 15-minute freshness comfortably exceeds the 5-minute ingestion cadence,
  tolerating a couple of missed runs before it becomes user-visible.
