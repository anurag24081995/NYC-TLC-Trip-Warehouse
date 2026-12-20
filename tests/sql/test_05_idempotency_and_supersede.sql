-- Re-running a load is a no-op; a re-published file version fully supersedes
-- the previous one; a duplicate checksum is skipped.
BEGIN;

DO $$
DECLARE
    v_run_id      bigint;
    v_count_pre   bigint;
    v_sum_pre     numeric;
    v_ins bigint; v_upd bigint; v_del bigint;
BEGIN
    SELECT run_id INTO STRICT v_run_id
    FROM meta.v_current_load_state
    WHERE service_month = '2024-01';

    SELECT count(*), sum(total_amount) INTO v_count_pre, v_sum_pre FROM dw.fact_trip;

    CALL etl.sp_load_fact(v_run_id);

    SELECT rows_inserted, rows_updated, rows_deleted INTO v_ins, v_upd, v_del
    FROM meta.etl_run WHERE run_id = v_run_id;

    ASSERT (v_ins, v_upd, v_del) = (0::bigint, 0::bigint, 0::bigint),
           format('re-merge was not a no-op: +%s ~%s -%s', v_ins, v_upd, v_del);
    ASSERT (SELECT count(*) FROM dw.fact_trip) = v_count_pre, 'row count changed on re-merge';
    ASSERT (SELECT sum(total_amount) FROM dw.fact_trip) = v_sum_pre, 'revenue changed on re-merge';
END
$$;

ROLLBACK;

DO $$
DECLARE
    v_current_file  bigint;
BEGIN
    SELECT e.source_file_id INTO STRICT v_current_file
    FROM meta.v_current_load_state AS c JOIN meta.etl_run AS e USING (run_id)
    WHERE c.service_month = '2024-01';

    -- the fixture sequence published two versions of the January file
    ASSERT (SELECT count(*) FROM meta.source_file WHERE file_name = 'green_tripdata_2024-01.parquet') >= 2,
           'expected at least two versions of the January file';

    -- no fact row is attributed to a superseded version
    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip AS f
        JOIN meta.source_file AS s ON s.source_file_id = f.source_file_id
        WHERE s.file_name = 'green_tripdata_2024-01.parquet'
          AND f.source_file_id <> v_current_file
    ), 'fact still holds rows from a superseded January file version';

    -- identical checksum was skipped, not reloaded
    ASSERT EXISTS (
        SELECT 1 FROM meta.etl_run
        WHERE status = 'SKIPPED' AND rows_landed IS NULL AND finished_at IS NOT NULL
    ), 'expected a SKIPPED run for the duplicate checksum';

    -- a forced reload of an unchanged file changed nothing in the fact
    ASSERT EXISTS (
        SELECT 1 FROM meta.etl_run
        WHERE is_forced AND status = 'SUCCEEDED'
          AND rows_inserted = 0 AND rows_updated = 0 AND rows_deleted = 0
    ), 'forced reload of an unchanged file should be a no-op MERGE';
END
$$;
