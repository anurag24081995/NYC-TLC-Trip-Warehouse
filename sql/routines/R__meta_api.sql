/* =============================================================================
   R__meta_api.sql — run lifecycle and step telemetry (repeatable)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- Pipeline mutex. Session-level advisory lock: survives the COMMITs inside
-- etl.sp_run_batch and is released automatically if the client disconnects,
-- so a crashed loader can never leave the pipeline wedged.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_acquire_pipeline_lock()
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
BEGIN
    IF NOT pg_try_advisory_lock(hashtextextended('nyc_tlc_dw.pipeline', 0)) THEN
        RAISE EXCEPTION 'another pipeline session holds the lock'
              USING ERRCODE = 'lock_not_available',
                    HINT    = 'SELECT * FROM pg_locks WHERE locktype = ''advisory'' to find the holder.';
    END IF;
END
$proc$;

COMMENT ON PROCEDURE etl.sp_acquire_pipeline_lock() IS 'Takes the session-level pipeline advisory lock or fails fast.';

-- -----------------------------------------------------------------------------
-- etl.fn_begin_run
-- Registers the file version and opens a run. Returns action:
--   LOAD -> caller must land the file and CALL etl.sp_run_batch(run_id)
--   SKIP -> this exact (file_name, sha256) already SUCCEEDED; run recorded as SKIPPED
-- Must be called while holding the pipeline lock: any run still RUNNING at
-- that point is an orphan from a dead session and is closed as FAILED.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION etl.fn_begin_run(
    p_dataset        text,
    p_file_name      text,
    p_file_sha256    text,
    p_service_month  date,
    p_expected_rows  bigint  DEFAULT NULL,
    p_force          boolean DEFAULT false
)
RETURNS TABLE (run_id bigint, source_file_id bigint, action text)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_file_id  bigint;
    v_run_id   bigint;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_locks AS l
         WHERE l.locktype = 'advisory'
           AND l.pid      = pg_backend_pid()
           AND l.granted
    ) THEN
        RAISE EXCEPTION 'fn_begin_run requires the pipeline lock (CALL etl.sp_acquire_pipeline_lock())'
              USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;

    UPDATE meta.etl_run AS r
       SET status        = 'FAILED',
           finished_at   = clock_timestamp(),
           error_message = 'orphaned run: owning session ended without closing it'
     WHERE r.status = 'RUNNING';

    INSERT INTO meta.source_file AS f (dataset, file_name, file_sha256, service_month, expected_rows)
    VALUES (p_dataset, p_file_name, lower(p_file_sha256), date_trunc('month', p_service_month)::date, p_expected_rows)
    ON CONFLICT ON CONSTRAINT uq_source_file_version
    DO UPDATE SET expected_rows = coalesce(EXCLUDED.expected_rows, f.expected_rows)
    RETURNING f.source_file_id INTO v_file_id;

    IF NOT p_force AND EXISTS (
        SELECT 1 FROM meta.etl_run AS r
         WHERE r.source_file_id = v_file_id
           AND r.status = 'SUCCEEDED'
    ) THEN
        INSERT INTO meta.etl_run AS r (source_file_id, status, finished_at)
        VALUES (v_file_id, 'SKIPPED', clock_timestamp())
        RETURNING r.run_id INTO v_run_id;

        RETURN QUERY SELECT v_run_id, v_file_id, 'SKIP'::text;
        RETURN;
    END IF;

    INSERT INTO meta.etl_run AS r (source_file_id, is_forced)
    VALUES (v_file_id, p_force)
    RETURNING r.run_id INTO v_run_id;

    RETURN QUERY SELECT v_run_id, v_file_id, 'LOAD'::text;
END
$fn$;

COMMENT ON FUNCTION etl.fn_begin_run(text, text, text, date, bigint, boolean) IS 'Registers a file version, recovers orphaned runs, and opens a new run (LOAD) or records a SKIP for an already-loaded checksum.';

-- -----------------------------------------------------------------------------
-- Step telemetry
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION meta.fn_step_begin(p_run_id bigint, p_step_name text)
RETURNS bigint
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
    INSERT INTO meta.etl_step_log (run_id, step_name)
    VALUES (p_run_id, p_step_name)
    RETURNING step_id;
END;

CREATE OR REPLACE FUNCTION meta.fn_step_end(p_step_id bigint, p_rows bigint, p_detail jsonb DEFAULT NULL)
RETURNS void
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
    UPDATE meta.etl_step_log
       SET finished_at   = clock_timestamp(),
           rows_affected = p_rows,
           detail        = p_detail
     WHERE step_id = p_step_id;
END;

COMMENT ON FUNCTION meta.fn_step_begin(bigint, text)       IS 'Opens a step-log row and returns its id.';
COMMENT ON FUNCTION meta.fn_step_end(bigint, bigint, jsonb) IS 'Closes a step-log row with row count and optional structured detail.';
