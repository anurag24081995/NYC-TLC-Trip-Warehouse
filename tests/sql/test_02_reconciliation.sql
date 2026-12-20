-- Row counts reconcile across every layer for what is currently published.
DO $$
DECLARE
    r record;
    v_raw bigint; v_stg bigint; v_rej bigint; v_fact bigint;
BEGIN
    ASSERT EXISTS (SELECT 1 FROM meta.etl_run WHERE status = 'SUCCEEDED'),
           'no SUCCEEDED run to test against; run ./scripts/pipeline.sh ci first';

    FOR r IN
        SELECT c.run_id, to_date(c.service_month, 'YYYY-MM') AS month_start, e.source_file_id
        FROM meta.v_current_load_state AS c
        JOIN meta.etl_run AS e USING (run_id)
    LOOP
        SELECT count(*) INTO v_raw  FROM raw.green_trip        WHERE source_file_id = r.source_file_id;
        SELECT count(*) INTO v_stg  FROM stg.green_trip        WHERE source_file_id = r.source_file_id;
        SELECT count(*) INTO v_rej  FROM stg.green_trip_reject WHERE source_file_id = r.source_file_id;
        SELECT count(*) INTO v_fact FROM dw.fact_trip
         WHERE pickup_date >= r.month_start AND pickup_date < r.month_start + interval '1 month';

        ASSERT v_raw = v_stg + v_rej,
               format('run %s: raw %s <> stg %s + reject %s', r.run_id, v_raw, v_stg, v_rej);
        ASSERT v_stg = v_fact,
               format('run %s: stg %s <> fact %s for month %s', r.run_id, v_stg, v_fact, r.month_start);
    END LOOP;

    -- every run record is internally consistent
    ASSERT NOT EXISTS (
        SELECT 1 FROM meta.etl_run
        WHERE status = 'SUCCEEDED' AND rows_landed <> rows_staged + rows_rejected
    ), 'a SUCCEEDED run has landed <> staged + rejected';

    -- fact revenue equals staged revenue for the published files (no measure drift)
    ASSERT (SELECT sum(total_amount) FROM dw.fact_trip)
         = (SELECT sum(s.total_amount)
              FROM stg.green_trip AS s
              JOIN meta.etl_run AS e ON e.source_file_id = s.source_file_id
              JOIN meta.v_current_load_state AS c ON c.run_id = e.run_id),
           'fact total_amount does not reconcile to staging';
END
$$;
