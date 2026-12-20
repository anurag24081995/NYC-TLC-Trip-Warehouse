-- Data-quality gate: rule coverage, fail-closed behaviour, durable evidence.
DO $$
BEGIN
    -- every SUCCEEDED run evaluated every rule that was active, and no ERROR rule failed
    ASSERT NOT EXISTS (
        SELECT 1 FROM meta.etl_run AS r
        WHERE r.status = 'SUCCEEDED'
          AND (SELECT count(*) FROM meta.dq_result AS d WHERE d.run_id = r.run_id)
            < (SELECT count(*) FROM meta.dq_rule WHERE is_active)
    ), 'a SUCCEEDED run is missing DQ results';

    ASSERT NOT EXISTS (
        SELECT 1 FROM meta.dq_result AS d
        JOIN meta.etl_run AS r USING (run_id)
        WHERE r.status = 'SUCCEEDED' AND d.severity = 'ERROR' AND NOT d.passed
    ), 'a SUCCEEDED run has a failed ERROR rule';

    -- the CI fixture sequence includes a load that must have been rejected by the gate
    ASSERT EXISTS (SELECT 1 FROM meta.etl_run WHERE status = 'FAILED' AND error_sqlstate = 'TLDQ1'),
           'expected a run failed by the DQ gate (SQLSTATE TLDQ1)';

    -- ... whose evidence survived the rollback ...
    ASSERT EXISTS (
        SELECT 1 FROM meta.dq_result AS d
        JOIN meta.etl_run AS r USING (run_id)
        WHERE r.error_sqlstate = 'TLDQ1' AND d.rule_code = 'REJECT_RATE' AND NOT d.passed
    ), 'DQ results of the failed run were not persisted';

    -- ... and which published nothing: no raw, stg or fact rows for that file
    ASSERT NOT EXISTS (
        SELECT 1 FROM meta.etl_run AS r
        WHERE r.error_sqlstate = 'TLDQ1'
          AND (   EXISTS (SELECT 1 FROM raw.green_trip        AS x WHERE x.source_file_id = r.source_file_id)
               OR EXISTS (SELECT 1 FROM stg.green_trip        AS x WHERE x.source_file_id = r.source_file_id)
               OR EXISTS (SELECT 1 FROM dw.fact_trip          AS x WHERE x.source_file_id = r.source_file_id))
    ), 'a DQ-failed run left partial data behind';
END
$$;

-- fail-closed: an ERROR rule breach raises TLDQ1 with machine-readable DETAIL
BEGIN;

INSERT INTO meta.dq_rule (rule_code, description, layer, severity, threshold_pct, check_sql)
VALUES ('TEST_ALWAYS_FAILS', 'test', 'meta', 'ERROR', 0, 'SELECT 1::bigint, 1::bigint WHERE $1 IS NOT NULL');

DO $$
DECLARE
    v_run_id  bigint;
    v_state   text;
    v_detail  text;
BEGIN
    SELECT max(run_id) INTO v_run_id FROM meta.etl_run WHERE status = 'SUCCEEDED';
    BEGIN
        CALL etl.sp_run_dq(v_run_id);
        RAISE EXCEPTION 'sp_run_dq did not raise for a breached ERROR rule';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_detail = PG_EXCEPTION_DETAIL;
    END;
    ASSERT v_state = 'TLDQ1', format('expected SQLSTATE TLDQ1, got %s', v_state);
    ASSERT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_detail::jsonb) AS e
        WHERE e ->> 'rule_code' = 'TEST_ALWAYS_FAILS' AND (e ->> 'passed')::boolean = false
    ), 'DETAIL must carry the rule results as JSON';
END
$$;

ROLLBACK;
