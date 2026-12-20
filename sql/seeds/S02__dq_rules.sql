/* =============================================================================
   S02 — data-quality rule catalogue (idempotent)
   -----------------------------------------------------------------------------
   Contract for check_sql:
     * $1 is the run_id
     * returns exactly one row: (failed_rows bigint, total_rows bigint)
   Severity:
     ERROR -> breach fails the batch, nothing is published
     WARN  -> breach is recorded and raised as a WARNING
   Thresholds are calibrated against 2023-2024 green-taxi files; tune here,
   not in code. Rules removed from this list are deactivated, never deleted,
   so historical dq_result rows keep their FK.
   ============================================================================= */

BEGIN;

CREATE TEMP TABLE tmp_dq_rule (LIKE meta.dq_rule INCLUDING DEFAULTS) ON COMMIT DROP;

INSERT INTO tmp_dq_rule (rule_code, description, layer, severity, threshold_pct, check_sql)
VALUES
-- ---------------------------------------------------------------- reconciliation
('RECON_RAW_TO_STG',
 'Every landed row is either staged or quarantined (no silent loss).',
 'stg', 'ERROR', 0,
 $q$SELECT abs(r.rows_landed
              - (SELECT count(*) FROM stg.green_trip        WHERE run_id = $1)
              - (SELECT count(*) FROM stg.green_trip_reject WHERE run_id = $1)),
           r.rows_landed
      FROM meta.etl_run AS r WHERE r.run_id = $1$q$),

('RECON_STG_TO_FACT',
 'Every staged row of the run is present in dw.fact_trip.',
 'dw', 'ERROR', 0,
 $q$SELECT count(*) FILTER (WHERE f.trip_hash IS NULL), count(*)
      FROM stg.green_trip AS s
      LEFT JOIN dw.fact_trip AS f
             ON f.pickup_date = s.pickup_ts::date
            AND f.trip_hash   = s.trip_hash
     WHERE s.run_id = $1$q$),

('FACT_MONTH_MATCHES_FILE',
 'The fact partition for the month holds exactly the rows of the current file version.',
 'dw', 'ERROR', 0,
 $q$SELECT abs(count(*) - (SELECT count(*) FROM stg.green_trip WHERE run_id = $1)),
           (SELECT count(*) FROM stg.green_trip WHERE run_id = $1)
      FROM dw.fact_trip AS f
      JOIN meta.etl_run     AS r  ON r.run_id = $1
      JOIN meta.source_file AS sf ON sf.source_file_id = r.source_file_id
     WHERE f.pickup_date >= sf.service_month
       AND f.pickup_date <  sf.service_month + interval '1 month'$q$),

-- ---------------------------------------------------------------- structural
('DEFAULT_PARTITION_EMPTY',
 'No fact rows fell into the DEFAULT partition (would block future partition creation).',
 'dw', 'ERROR', 0,
 $q$SELECT count(*), greatest(count(*), 1) FROM dw.fact_trip_default WHERE $1 IS NOT NULL$q$),

('REJECT_RATE',
 'Share of landed rows quarantined by hard rules.',
 'stg', 'ERROR', 5,
 $q$SELECT rows_rejected, rows_landed FROM meta.etl_run WHERE run_id = $1$q$),

-- ---------------------------------------------------------------- conformance
('UNKNOWN_ZONE',
 'Trips whose pickup or dropoff zone did not resolve to dim_zone (mapped to -1).',
 'dw', 'WARN', 0.5,
 $q$SELECT count(*) FILTER (WHERE pu_zone_sk = -1 OR do_zone_sk = -1), count(*)
      FROM dw.fact_trip WHERE run_id = $1$q$),

('UNKNOWN_VENDOR',
 'Trips with a vendor code missing from dim_vendor.',
 'dw', 'WARN', 0.1,
 $q$SELECT count(*) FILTER (WHERE vendor_sk = -1), count(*) FROM dw.fact_trip WHERE run_id = $1$q$),

-- ---------------------------------------------------------------- plausibility
('NEGATIVE_TOTAL',
 'Refund / void rows (negative total_amount).',
 'stg', 'WARN', 1,
 $q$SELECT count(*) FILTER (WHERE 'NEGATIVE_TOTAL' = ANY (dq_warnings)), count(*)
      FROM stg.green_trip WHERE run_id = $1$q$),

('TOTAL_COMPONENT_MISMATCH',
 'total_amount differs from the sum of its components by >5 cents. Baseline ~14% upstream (extra double-counts surcharges); alert on drift above it.',
 'stg', 'WARN', 20,
 $q$SELECT count(*) FILTER (WHERE 'TOTAL_COMPONENT_MISMATCH' = ANY (dq_warnings)), count(*)
      FROM stg.green_trip WHERE run_id = $1$q$),

('IMPLAUSIBLE_SPEED',
 'Average speed above 80 mph (meter or GPS fault).',
 'stg', 'WARN', 1,
 $q$SELECT count(*) FILTER (WHERE 'IMPLAUSIBLE_SPEED' = ANY (dq_warnings)), count(*)
      FROM stg.green_trip WHERE run_id = $1$q$),

('MISSING_PAYMENT_TYPE',
 'payment_type not reported (typically app-dispatched trips).',
 'stg', 'WARN', 10,
 $q$SELECT count(*) FILTER (WHERE payment_type IS NULL), count(*)
      FROM stg.green_trip WHERE run_id = $1$q$),

-- ---------------------------------------------------------------- volume
('VOLUME_DEVIATION',
 'Staged volume deviates more than 40% from the trailing 3-month average.',
 'meta', 'WARN', 0,
 $q$WITH cur AS (
        SELECT f.dataset, f.service_month, r.rows_staged
          FROM meta.etl_run AS r JOIN meta.source_file AS f USING (source_file_id)
         WHERE r.run_id = $1
    ), hist AS (
        SELECT avg(v.rows_in_warehouse) AS avg_rows
          FROM cur
          JOIN meta.v_current_load_state AS v
            ON v.dataset = cur.dataset
           AND to_date(v.service_month, 'YYYY-MM') BETWEEN cur.service_month - interval '3 months'
                                                       AND cur.service_month - interval '1 month'
    )
    SELECT CASE WHEN h.avg_rows > 0 AND abs(c.rows_staged - h.avg_rows) > 0.4 * h.avg_rows
                THEN 1 ELSE 0 END,
           1
      FROM cur AS c CROSS JOIN hist AS h$q$);

MERGE INTO meta.dq_rule AS t
USING tmp_dq_rule AS s
   ON t.rule_code = s.rule_code
WHEN MATCHED AND (t.description, t.layer, t.severity, t.threshold_pct, t.check_sql, t.is_active)
     IS DISTINCT FROM (s.description, s.layer, s.severity, s.threshold_pct, s.check_sql, true) THEN
    UPDATE SET description   = s.description,
               layer         = s.layer,
               severity      = s.severity,
               threshold_pct = s.threshold_pct,
               check_sql     = s.check_sql,
               is_active     = true,
               updated_at    = clock_timestamp()
WHEN NOT MATCHED BY TARGET THEN
    INSERT (rule_code, description, layer, severity, threshold_pct, check_sql)
    VALUES (s.rule_code, s.description, s.layer, s.severity, s.threshold_pct, s.check_sql)
WHEN NOT MATCHED BY SOURCE AND t.is_active THEN
    UPDATE SET is_active = false, updated_at = clock_timestamp();

COMMIT;
