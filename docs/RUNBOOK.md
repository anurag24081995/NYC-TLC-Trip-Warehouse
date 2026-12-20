# Runbook

Operational procedures for the warehouse. Run every command from the
repository root. On Windows, use Git Bash.

## Routine operations

| Task | Command |
|---|---|
| Load new months (end to end) | `./scripts/pipeline.sh run 2024-04 2024-05` |
| Load one landed file | `./scripts/pipeline.sh load data/landing/green_tripdata_2024-04.csv` |
| Reprocess a file that's already loaded | `./scripts/pipeline.sh load <csv> --force` |
| Refresh zones (SCD2) | `EFFECTIVE_TS='2025-01-01 00:00:00' ./scripts/pipeline.sh load-reference` |
| See the last runs | `./scripts/pipeline.sh status` |
| Rebuild the marts by hand | `./scripts/pipeline.sh psql`, then `CALL etl.sp_refresh_marts();` |
| Regenerate the data dictionary | `./scripts/pipeline.sh docs` |

## Monitoring queries

```sql
-- what the warehouse currently reflects, per month
SELECT * FROM meta.v_current_load_state ORDER BY service_month;

-- recent runs with volumes, timings, DQ outcome
SELECT * FROM meta.v_run_summary ORDER BY run_id DESC LIMIT 20;

-- WARN breaches in the last 30 days
SELECT r.run_id, d.rule_code, d.failed_pct, d.threshold_pct
FROM meta.dq_result d JOIN meta.etl_run r USING (run_id)
WHERE NOT d.passed AND d.severity = 'WARN' AND r.started_at > now() - interval '30 days'
ORDER BY r.run_id DESC;

-- slowest steps
SELECT step_name, round(avg(duration_ms)) AS avg_ms, max(duration_ms) AS max_ms
FROM meta.etl_step_log GROUP BY step_name ORDER BY avg_ms DESC;
```

## Incident playbooks

### A run FAILED with SQLSTATE `TLDQ1` (data-quality gate)

Nothing was published, so there's no need to roll anything back.

1. See which rules failed, and by how much:
   `SELECT * FROM meta.dq_result WHERE run_id = :id AND NOT passed;`
   The rejected rows themselves were rolled back with the batch. The landed CSV
   is still on disk, so investigate the file.
2. For `REJECT_RATE`, the most common cause is a mislabelled file: the manifest
   says one month and the content is another. Compare the manifest with the
   actual pickup range:
   ```bash
   grep service_month data/landing/green_tripdata_2024-04.manifest
   cut -d, -f2 data/landing/green_tripdata_2024-04.csv | tail -n +2 | sort | sed -n '1p;$p'
   ```
3. For `RECON_*` or `FACT_MONTH_MATCHES_FILE` failures, suspect a code change.
   Run `./scripts/pipeline.sh ci` locally; the fixtures cover each of these paths.
4. Then do one of these:
   * **The upstream file is wrong.** Wait for TLC to republish it. The new checksum loads automatically.
   * **The rule is too strict for a legitimate change.** Adjust `threshold_pct` in `sql/seeds/S02__dq_rules.sql`, open a PR, redeploy and reload. Never edit `meta.dq_rule` by hand in production; the next deploy reverts it.

### A run FAILED with any other SQLSTATE

`meta.etl_run.error_context` holds the PL/pgSQL stack. Common cases:

| SQLSTATE | Meaning | Action |
|---|---|---|
| `22000` "landed N rows but manifest declares M" | The CSV is truncated or the manifest is stale. | Re-extract with `--refresh`. |
| `55P03` "another pipeline session holds the lock" | Another load is running. | Wait, or find the holder with `SELECT pid, query FROM pg_stat_activity WHERE pid IN (SELECT pid FROM pg_locks WHERE locktype='advisory');` |
| `23P01` exclusion violation on `dim_zone` | An SCD2 load ran twice with the same `EFFECTIVE_TS` but different source data. | Use a new, later `EFFECTIVE_TS`. |
| psql `\copy` "column name mismatch" | The upstream schema changed (HEADER MATCH). | Update `meta.ingest_contract` (new migration), the extractor `GREEN_CONTRACT` and the `\copy` column list together. |

### A run is stuck in RUNNING

That can only happen if the client session died. The next `load` recovers it
automatically and marks it FAILED ("orphaned run"). No manual action is needed.

### Mart refresh warning ("published, but mart refresh failed")

The data is committed and correct, so only the marts are stale. Fix the cause,
then run `CALL etl.sp_refresh_marts();`.

## Adding a new month partition ahead of time

Partitions are created on demand, but you can pre-create one, for example
before a backfill:

```sql
SELECT util.fn_ensure_monthly_partition('dw.fact_trip', '2025-06-01');
```

## Retention

To drop a month, detach its partition first (this doesn't block readers), then drop it:

```sql
ALTER TABLE dw.fact_trip DETACH PARTITION dw.fact_trip_2024_01 CONCURRENTLY;
DROP TABLE dw.fact_trip_2024_01;
CALL etl.sp_refresh_marts();
```

## Recovering from scratch

Every layer can be rebuilt from the landed files:

```bash
./scripts/pipeline.sh nuke          # drops the database volume
./scripts/pipeline.sh run 2024-01 2024-02 2024-03
```
