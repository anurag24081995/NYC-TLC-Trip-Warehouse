/* =============================================================================
   R__sp_orchestration.sql — batch orchestration (repeatable)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- etl.sp_refresh_marts — concurrent refresh, readers never blocked
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_refresh_marts(p_run_id bigint DEFAULT NULL)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_mv       regclass;
    v_step_id  bigint;
BEGIN
    IF p_run_id IS NOT NULL THEN
        v_step_id := meta.fn_step_begin(p_run_id, 'mart.refresh');
    END IF;

    FOR v_mv IN
        SELECT format('%I.%I', schemaname, matviewname)::regclass
        FROM pg_matviews
        WHERE schemaname = 'mart'
        ORDER BY matviewname
    LOOP
        EXECUTE format('REFRESH MATERIALIZED VIEW CONCURRENTLY %s', v_mv);
        EXECUTE format('ANALYZE %s', v_mv);
    END LOOP;

    IF p_run_id IS NOT NULL THEN
        PERFORM meta.fn_step_end(v_step_id, NULL);
    END IF;
END
$proc$;

COMMENT ON PROCEDURE etl.sp_refresh_marts(bigint) IS 'REFRESH MATERIALIZED VIEW CONCURRENTLY for every MV in schema mart.';

-- -----------------------------------------------------------------------------
-- etl.sp_run_batch — the unit of work for one file
--
--   [ land raw -> stage -> merge fact -> DQ gate -> mark SUCCEEDED ]  atomic
--   COMMIT
--   [ refresh marts ]                                                 best effort
--
-- The bracketed block runs in a subtransaction (BEGIN ... EXCEPTION). On any
-- error it is rolled back as a whole: nothing partial is ever published. The
-- run is then marked FAILED and that status COMMITTED *before* re-raising, so
-- the failure is durable even though the caller sees an error. For a DQ gate
-- failure the rule results (rolled back with the block) are re-inserted from
-- the exception DETAIL, preserving the evidence.
--
-- NB: no SET clause on this procedure. Postgres forbids transaction control
-- (COMMIT) inside procedures that carry SET options.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_run_batch(p_run_id bigint)
LANGUAGE plpgsql
AS $proc$
DECLARE
    v_status    text;
    v_sqlstate  text;
    v_message   text;
    v_detail    text;
    v_context   text;
BEGIN
    SELECT r.status INTO v_status FROM meta.etl_run AS r WHERE r.run_id = p_run_id;
    IF v_status IS DISTINCT FROM 'RUNNING' THEN
        RAISE EXCEPTION 'run % is %, expected RUNNING', p_run_id, coalesce(v_status, 'missing')
              USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;

    BEGIN
        CALL etl.sp_land_raw(p_run_id);
        CALL etl.sp_load_staging(p_run_id);
        CALL etl.sp_load_fact(p_run_id);
        CALL etl.sp_run_dq(p_run_id);

        UPDATE meta.etl_run
           SET status = 'SUCCEEDED', finished_at = clock_timestamp()
         WHERE run_id = p_run_id;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS
            v_sqlstate = RETURNED_SQLSTATE,
            v_message  = MESSAGE_TEXT,
            v_detail   = PG_EXCEPTION_DETAIL,
            v_context  = PG_EXCEPTION_CONTEXT;
    END;

    IF v_sqlstate IS NOT NULL THEN
        UPDATE meta.etl_run
           SET status         = 'FAILED',
               finished_at    = clock_timestamp(),
               error_sqlstate = v_sqlstate,
               error_message  = v_message,
               error_context  = v_context
         WHERE run_id = p_run_id;

        IF v_sqlstate = 'TLDQ1' THEN
            INSERT INTO meta.dq_result (run_id, rule_code, severity, failed_rows, total_rows,
                                        failed_pct, threshold_pct, passed)
            SELECT run_id, rule_code, severity, failed_rows, total_rows, failed_pct, threshold_pct, passed
            FROM jsonb_populate_recordset(NULL::meta.dq_result, v_detail::jsonb);
        END IF;

        COMMIT;

        RAISE EXCEPTION 'run % failed [%]: %', p_run_id, v_sqlstate, v_message
              USING ERRCODE = v_sqlstate,
                    DETAIL  = coalesce(v_context, '');
    END IF;

    COMMIT;

    BEGIN
        CALL etl.sp_refresh_marts(p_run_id);
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
        RAISE WARNING 'run % published, but mart refresh failed: %. Re-run CALL etl.sp_refresh_marts();',
                      p_run_id, v_message;
    END;

    COMMIT;
END
$proc$;

COMMENT ON PROCEDURE etl.sp_run_batch(bigint) IS 'Atomic land->stage->fact->DQ for one run, durable FAILED status on error, then best-effort mart refresh. Must be CALLed outside an explicit transaction.';
