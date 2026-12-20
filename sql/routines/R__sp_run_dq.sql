/* =============================================================================
   R__sp_run_dq.sql — declarative data-quality gate (repeatable)
   ============================================================================= */

-- Custom SQLSTATE for a DQ gate failure, so callers can tell "data rejected"
-- apart from "pipeline broken". Class TL (TLC), code DQ1.
--   TLDQ1 : one or more ERROR-severity rules breached their threshold

-- -----------------------------------------------------------------------------
-- etl.sp_run_dq
-- Executes every active rule in meta.dq_rule for the run and records results.
-- A rule whose SQL itself errors fails the batch (fail-closed): a check that
-- cannot run is treated as a check that did not pass.
-- On ERROR breaches raises TLDQ1 with the full result set as JSON in DETAIL,
-- so the orchestrator can persist the evidence after rolling back the batch.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_run_dq(p_run_id bigint)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_rule       meta.dq_rule%ROWTYPE;
    v_failed     bigint;
    v_total      bigint;
    v_pct        numeric;
    v_passed     boolean;
    v_breaches   text[] := '{}';
    v_results    jsonb  := '[]';
    v_step_id    bigint;
BEGIN
    v_step_id := meta.fn_step_begin(p_run_id, 'dq.gate');

    FOR v_rule IN
        SELECT * FROM meta.dq_rule WHERE is_active ORDER BY severity, rule_code
    LOOP
        EXECUTE v_rule.check_sql INTO v_failed, v_total USING p_run_id;

        v_failed := coalesce(v_failed, 0);
        v_total  := coalesce(v_total, 0);
        v_pct    := CASE WHEN v_total > 0 THEN 100.0 * v_failed / v_total ELSE 0 END;
        -- compare unrounded: 1 bad row in 10M must still fail a zero-tolerance rule
        v_passed := v_failed = 0
                    OR (v_rule.threshold_pct > 0 AND v_pct <= v_rule.threshold_pct);

        INSERT INTO meta.dq_result AS d (run_id, rule_code, severity, failed_rows, total_rows,
                                         failed_pct, threshold_pct, passed)
        VALUES (p_run_id, v_rule.rule_code, v_rule.severity, v_failed, v_total,
                round(v_pct, 4), v_rule.threshold_pct, v_passed)
        ON CONFLICT (run_id, rule_code) DO UPDATE
           SET failed_rows   = EXCLUDED.failed_rows,
               total_rows    = EXCLUDED.total_rows,
               failed_pct    = EXCLUDED.failed_pct,
               threshold_pct = EXCLUDED.threshold_pct,
               passed        = EXCLUDED.passed,
               checked_at    = clock_timestamp();

        v_results := v_results || jsonb_build_object(
            'run_id', p_run_id, 'rule_code', v_rule.rule_code, 'severity', v_rule.severity,
            'failed_rows', v_failed, 'total_rows', v_total, 'failed_pct', round(v_pct, 4),
            'threshold_pct', v_rule.threshold_pct, 'passed', v_passed);

        IF NOT v_passed THEN
            IF v_rule.severity = 'ERROR' THEN
                v_breaches := v_breaches || v_rule.rule_code;
            ELSE
                RAISE WARNING 'DQ WARN % : % of % rows (% pct) exceed threshold of % pct',
                              v_rule.rule_code, v_failed, v_total, round(v_pct, 2), v_rule.threshold_pct;
            END IF;
        END IF;
    END LOOP;

    PERFORM meta.fn_step_end(v_step_id, jsonb_array_length(v_results),
                             jsonb_build_object('error_breaches', to_jsonb(v_breaches)));

    IF cardinality(v_breaches) > 0 THEN
        RAISE EXCEPTION 'data-quality gate failed: %', array_to_string(v_breaches, ', ')
              USING ERRCODE = 'TLDQ1',
                    DETAIL  = v_results::text,
                    HINT    = 'SELECT * FROM meta.dq_result WHERE run_id = ' || p_run_id || ' AND NOT passed;';
    END IF;
END
$proc$;

COMMENT ON PROCEDURE etl.sp_run_dq(bigint) IS 'Runs all active DQ rules for a run; records results; raises SQLSTATE TLDQ1 if any ERROR rule is breached.';
