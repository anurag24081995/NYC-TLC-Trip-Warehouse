/* =============================================================================
   R__views_meta.sql — operational views (repeatable)
   ============================================================================= */

CREATE OR REPLACE VIEW meta.v_run_summary AS
SELECT
    r.run_id,
    f.file_name,
    to_char(f.service_month, 'YYYY-MM')                               AS service_month,
    r.status,
    r.is_forced,
    r.started_at::timestamp(0)                                        AS started_at,
    round(extract(epoch FROM r.finished_at - r.started_at)::numeric, 1) AS duration_s,
    r.rows_landed,
    r.rows_staged,
    r.rows_rejected,
    round(100.0 * r.rows_rejected / nullif(r.rows_landed, 0), 2)      AS reject_pct,
    r.rows_inserted,
    r.rows_updated,
    r.rows_deleted,
    dq.rules_run,
    dq.rules_failed,
    dq.failed_rules,
    left(r.error_message, 200)                                        AS error_message
FROM meta.etl_run     AS r
JOIN meta.source_file AS f USING (source_file_id)
LEFT JOIN LATERAL (
    SELECT count(*)                                              AS rules_run,
           count(*) FILTER (WHERE NOT d.passed)                  AS rules_failed,
           string_agg(d.rule_code, ', ' ORDER BY d.rule_code) FILTER (WHERE NOT d.passed) AS failed_rules
    FROM meta.dq_result AS d
    WHERE d.run_id = r.run_id
) AS dq ON true;

COMMENT ON VIEW meta.v_run_summary IS 'One line per run: volumes through each layer, timing, DQ outcome, error.';

-- Latest SUCCEEDED run per service month: what the warehouse currently reflects.
CREATE OR REPLACE VIEW meta.v_current_load_state AS
SELECT DISTINCT ON (f.dataset, f.service_month)
    f.dataset,
    to_char(f.service_month, 'YYYY-MM') AS service_month,
    f.file_name,
    f.file_sha256,
    r.run_id,
    r.finished_at::timestamp(0)         AS loaded_at,
    r.rows_staged                       AS rows_in_warehouse
FROM meta.etl_run     AS r
JOIN meta.source_file AS f USING (source_file_id)
WHERE r.status = 'SUCCEEDED'
ORDER BY f.dataset, f.service_month, r.finished_at DESC;

COMMENT ON VIEW meta.v_current_load_state IS 'For each dataset/month, the file version and run currently published in dw.';

-- Reject reasons exploded, for triage dashboards.
CREATE OR REPLACE VIEW meta.v_reject_reasons AS
SELECT
    j.run_id,
    to_char(f.service_month, 'YYYY-MM') AS service_month,
    split_part(reason, ':', 1)          AS reason_code,
    nullif(split_part(reason, ':', 2), '') AS column_name,
    count(*)                            AS rows_affected
FROM stg.green_trip_reject AS j
JOIN meta.source_file      AS f USING (source_file_id)
CROSS JOIN LATERAL unnest(j.reject_reasons) AS reason
GROUP BY j.run_id, f.service_month, reason;

COMMENT ON VIEW meta.v_reject_reasons IS 'Quarantined rows by reason code (and column, for MALFORMED) per run.';
