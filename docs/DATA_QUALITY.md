# Data Quality

Quality is enforced in three places, each with a different job:

| Where | Mechanism | Outcome on failure |
|---|---|---|
| **Landing** | `COPY ... HEADER MATCH` and a manifest row-count check | The load is refused, so a contract break never reaches raw. |
| **Row level** (stg) | Hard rules and soft rules, applied per row | Hard: the row is quarantined with reason codes. Soft: the row is kept and flagged. |
| **Batch level** (gate) | Declarative rules in `meta.dq_rule` | ERROR: the batch rolls back with SQLSTATE `TLDQ1`. WARN: recorded and raised as a warning. |

## 1. Row-level rules (`etl.sp_load_staging`)

### Hard rules → `stg.green_trip_reject`

| Reason code | Condition |
|---|---|
| `MALFORMED:<column>` | A non-null value doesn't parse as its contract type in `meta.ingest_contract` (for example `numeric(10,2)` or `smallint`). One code per bad column. |
| `MISSING_PICKUP_TS` / `MISSING_DROPOFF_TS` | The timestamp is null or unparseable. |
| `NEGATIVE_DURATION` | `dropoff_ts < pickup_ts` |
| `DURATION_GT_24H` | The trip is longer than 24 hours. |
| `OUT_OF_SERVICE_PERIOD` | The pickup falls outside the file's service month. TLC files regularly contain stray dates. |
| `INVALID_STORE_AND_FWD_FLAG` | The flag is something other than `Y`/`N`. |
| `DUPLICATE_IN_FILE` | The same `trip_hash` appears earlier in the file. The first occurrence is kept. |

Every rejected row keeps its **original raw record as `jsonb`** for triage and
replay. `meta.v_reject_reasons` summarises the reasons per run and column.

### Soft rules → `stg.green_trip.dq_warnings` (row kept)

`NEGATIVE_TOTAL`, `ZERO_DISTANCE`, `IMPLAUSIBLE_SPEED` (> 80 mph),
`TOTAL_COMPONENT_MISMATCH`, `MISSING_PASSENGER_COUNT`, `MISSING_PAYMENT_TYPE`.
The fact carries `has_dq_warning` so analyses can exclude these rows.

## 2. Batch-level gate (`meta.dq_rule`)

Each rule is a SQL query that receives `run_id` as `$1` and returns
`(failed_rows, total_rows)`. To add a rule, add it to
`sql/seeds/S02__dq_rules.sql` and redeploy. No procedure changes.

| Rule | Severity | Threshold | What it protects |
|---|---|---|---|
| `RECON_RAW_TO_STG` | ERROR | 0 | No row is silently lost between raw and stg. |
| `RECON_STG_TO_FACT` | ERROR | 0 | Every staged trip is in the fact. |
| `FACT_MONTH_MATCHES_FILE` | ERROR | 0 | The month partition holds exactly the current file version (proves superseding works). |
| `DEFAULT_PARTITION_EMPTY` | ERROR | 0 | Nothing escaped into the DEFAULT partition. |
| `REJECT_RATE` | ERROR | 5 % | Stops a broken or mislabelled file from being published. |
| `UNKNOWN_ZONE` | WARN | 0.5 % | Dimension conformance. |
| `UNKNOWN_VENDOR` | WARN | 0.1 % | A new vendor code has appeared upstream. |
| `NEGATIVE_TOTAL` | WARN | 1 % | The share of refunds and voids. |
| `TOTAL_COMPONENT_MISMATCH` | WARN | 20 % | Upstream arithmetic drifting (see the finding below). |
| `IMPLAUSIBLE_SPEED` | WARN | 1 % | Meter or odometer faults. |
| `MISSING_PAYMENT_TYPE` | WARN | 10 % | Source completeness. |
| `VOLUME_DEVIATION` | WARN | 0 | Staged volume is more than 40 % away from the average of the previous three months. |

Thresholds are compared on the **unrounded** percentage, so one bad row in ten
million still fails a zero-tolerance rule.

### How a gate failure looks

```text
ERROR:  run 6 failed [TLDQ1]: data-quality gate failed: REJECT_RATE
```

```sql
SELECT rule_code, failed_rows, total_rows, failed_pct, threshold_pct
FROM meta.dq_result WHERE run_id = 6 AND NOT passed;
```

The run is `FAILED` and none of its data is published. The rule results were
written again after the rollback, so you can still investigate them.

## 3. Findings in the real data (2024 green-taxi files)

These came from profiling while the rules were being built. They are the
reason some thresholds are not zero.

| Finding | Size (Jan 2024) | How it is handled |
|---|---|---|
| **Totals don't add up.** `total_amount` is $1.00 or $3.75 *less* than the sum of its components, because `extra` overlaps the surcharges. | 8,034 / 56,551 (14.2 %) | Soft warning. The WARN threshold is set at 20 % so the rule detects *drift* instead of repeating a known baseline every month. |
| **Missing payment info.** These rows have null `payment_type`, `RatecodeID`, `trip_type`, `passenger_count` and `store_and_fwd_flag` (dispatch-style records). | 3,415 (6.0 %) | Kept. The codes map to the `-1` unknown members. Rule `MISSING_PAYMENT_TYPE` uses a 10 % threshold. |
| **Negative amounts.** Refunds, voids and disputes. | 182 (0.3 %) | Kept as `is_refund`, so revenue nets correctly. |
| **Zero distance** | 2,870 (5.1 %) | Soft warning `ZERO_DISTANCE`. |
| **Out-of-period pickups**, for example 2023-12-31 rows in the January file. | 2 (Jan), 6 (Feb), 10 (Mar) | Quarantined as `OUT_OF_SERVICE_PERIOD`. |
| **Odometer faults**, for example 30+ miles recorded for trips inside one zone. | A small tail, but it dominates any mean or ratio. | Analytics use medians or filter on plausible speed (`sql/analytics/02`, `08`). |
| **No exact duplicate rows** | 0 | `DUPLICATE_IN_FILE` is still enforced. The CI fixture exercises it with a synthetic duplicate. |
