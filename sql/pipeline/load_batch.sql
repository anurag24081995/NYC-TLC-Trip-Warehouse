/* =============================================================================
   load_batch.sql — load ONE landed green-taxi CSV through every layer
   -----------------------------------------------------------------------------
   psql -X -f sql/pipeline/load_batch.sql \
        -v csv_path=/workspace/data/landing/green_tripdata_2024-01.csv \
        -v file_name=green_tripdata_2024-01.parquet \
        -v file_sha256=<64 hex> \
        -v service_month=2024-01-01 \
        -v expected_rows=56551 \
        [-v force=true]

   Flow
     1. take the session-level pipeline lock (fail fast if busy)
     2. register file version + open run   -> LOAD | SKIP
     3. \copy CSV into a session temp table (HEADER MATCH validates the contract)
     4. CALL etl.sp_run_batch(run_id)       -> atomic raw/stg/dw/DQ, then marts
   Must run in autocommit mode (no surrounding BEGIN): sp_run_batch commits.
   ============================================================================= */
\set ON_ERROR_STOP on
\set QUIET on
\pset footer off
SET client_min_messages = notice;

-- ---------------------------------------------------------------- arguments
\if :{?csv_path}
\else
    \set _missing 1
\endif
\if :{?file_name}
\else
    \set _missing 1
\endif
\if :{?file_sha256}
\else
    \set _missing 1
\endif
\if :{?service_month}
\else
    \set _missing 1
\endif
\if :{?expected_rows}
\else
    \set expected_rows ''
\endif
\if :{?force}
\else
    \set force false
\endif
\if :{?_missing}
    DO $$ BEGIN RAISE EXCEPTION 'required: -v csv_path, file_name, file_sha256, service_month'; END $$;
\endif

-- ---------------------------------------------------------------- open run
CALL etl.sp_acquire_pipeline_lock();

SELECT b.run_id, b.action
FROM etl.fn_begin_run(
         'green_trip',
         :'file_name',
         :'file_sha256',
         :'service_month'::date,
         nullif(:'expected_rows', '')::bigint,
         :'force'::boolean
     ) AS b
\gset

SELECT :'action' = 'SKIP' AS skip_run \gset

\if :skip_run
    \echo '>> run' :run_id ': ' :file_name 'already loaded with this checksum -> SKIPPED (use -v force=true to reprocess)'
\else
    \echo '>> run' :run_id ': loading' :file_name

    CREATE TEMP TABLE landing_green_trip (
        source_row_num         bigint GENERATED ALWAYS AS IDENTITY,
        vendor_id              text,
        pickup_datetime        text,
        dropoff_datetime       text,
        store_and_fwd_flag     text,
        rate_code_id           text,
        pu_location_id         text,
        do_location_id         text,
        passenger_count        text,
        trip_distance          text,
        fare_amount            text,
        extra                  text,
        mta_tax                text,
        tip_amount             text,
        tolls_amount           text,
        ehail_fee              text,
        improvement_surcharge  text,
        total_amount           text,
        payment_type           text,
        trip_type              text,
        congestion_surcharge   text,
        cbd_congestion_fee     text
    );

    -- HEADER MATCH: COPY fails unless the file header equals this column list,
    -- so a reordered / renamed upstream column can never shift data silently.
    -- \copy does not interpolate psql variables, so the command is assembled
    -- in a variable and then executed.
    \set copy_cmd '\\copy landing_green_trip (vendor_id, pickup_datetime, dropoff_datetime, store_and_fwd_flag, rate_code_id, pu_location_id, do_location_id, passenger_count, trip_distance, fare_amount, extra, mta_tax, tip_amount, tolls_amount, ehail_fee, improvement_surcharge, total_amount, payment_type, trip_type, congestion_surcharge, cbd_congestion_fee) FROM ' :'csv_path' ' WITH (FORMAT csv, HEADER match)'
    :copy_cmd

    CALL etl.sp_run_batch(:run_id);

    \pset footer off
    SELECT run_id, service_month, status, duration_s, rows_landed, rows_staged, rows_rejected,
           rows_inserted, rows_updated, rows_deleted, rules_run, rules_failed, failed_rules
    FROM meta.v_run_summary
    WHERE run_id = :run_id;
\endif
