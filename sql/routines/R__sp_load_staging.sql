/* =============================================================================
   R__sp_load_staging.sql — bronze landing + silver validation (repeatable)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- etl.sp_land_raw
-- Moves the session's pg_temp.landing_green_trip (filled by psql \copy) into
-- raw.green_trip under the run's source_file_id, and verifies the row count
-- against the manifest. Replace-by-file keeps forced reloads idempotent.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_land_raw(p_run_id bigint)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_file_id   bigint;
    v_expected  bigint;
    v_landed    bigint;
    v_step_id   bigint;
BEGIN
    SELECT r.source_file_id, f.expected_rows
      INTO STRICT v_file_id, v_expected
      FROM meta.etl_run     AS r
      JOIN meta.source_file AS f USING (source_file_id)
     WHERE r.run_id = p_run_id;

    IF to_regclass('pg_temp.landing_green_trip') IS NULL THEN
        RAISE EXCEPTION 'pg_temp.landing_green_trip not found in this session'
              USING ERRCODE = 'undefined_table',
                    HINT    = 'Run sql/pipeline/load_batch.sql, which creates and \copy-fills it.';
    END IF;

    v_step_id := meta.fn_step_begin(p_run_id, 'raw.green_trip');

    DELETE FROM raw.green_trip WHERE source_file_id = v_file_id;

    INSERT INTO raw.green_trip (
        source_file_id, source_row_num,
        vendor_id, pickup_datetime, dropoff_datetime, store_and_fwd_flag, rate_code_id,
        pu_location_id, do_location_id, passenger_count, trip_distance, fare_amount,
        extra, mta_tax, tip_amount, tolls_amount, ehail_fee, improvement_surcharge,
        total_amount, payment_type, trip_type, congestion_surcharge, cbd_congestion_fee
    )
    SELECT
        v_file_id, l.source_row_num,
        l.vendor_id, l.pickup_datetime, l.dropoff_datetime, l.store_and_fwd_flag, l.rate_code_id,
        l.pu_location_id, l.do_location_id, l.passenger_count, l.trip_distance, l.fare_amount,
        l.extra, l.mta_tax, l.tip_amount, l.tolls_amount, l.ehail_fee, l.improvement_surcharge,
        l.total_amount, l.payment_type, l.trip_type, l.congestion_surcharge, l.cbd_congestion_fee
    FROM pg_temp.landing_green_trip AS l;

    GET DIAGNOSTICS v_landed = ROW_COUNT;

    IF v_expected IS NOT NULL AND v_landed <> v_expected THEN
        RAISE EXCEPTION 'landed % rows but manifest declares %', v_landed, v_expected
              USING ERRCODE = 'data_exception';
    END IF;

    UPDATE meta.etl_run SET rows_landed = v_landed WHERE run_id = p_run_id;
    PERFORM meta.fn_step_end(v_step_id, v_landed);
END
$proc$;

COMMENT ON PROCEDURE etl.sp_land_raw(bigint) IS 'Lands pg_temp.landing_green_trip into raw.green_trip for the run''s file and reconciles against the manifest row count.';

-- -----------------------------------------------------------------------------
-- etl.fn_contract_check_sql
-- Generates, from meta.ingest_contract, a SQL expression yielding text[] of
-- 'MALFORMED:<column>' for every non-null value that does not parse as its
-- contract type. Metadata-driven (a new contract column is a row, not code)
-- but compiled to plain column expressions: ~14x cheaper (1.56 s -> 0.11 s on
-- 55k rows) than unpivoting each row through jsonb_each_text() at run time.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION etl.fn_contract_check_sql(p_dataset text, p_alias text)
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
    SELECT format(
               'array_remove(ARRAY[%s]::text[], NULL)',
               string_agg(
                   format('CASE WHEN %1$I.%2$I IS NOT NULL AND NOT pg_input_is_valid(%1$I.%2$I, %3$L) THEN %4$L END',
                          p_alias, c.column_name, c.target_type, 'MALFORMED:' || c.column_name),
                   ', ' ORDER BY c.ordinal_position)
           )
    FROM meta.ingest_contract AS c
    WHERE c.dataset = p_dataset;
END;

COMMENT ON FUNCTION etl.fn_contract_check_sql(text, text) IS 'Builds the contract-validation expression for a dataset from meta.ingest_contract.';

-- -----------------------------------------------------------------------------
-- etl.sp_load_staging
-- One set-based pass over the file's raw rows:
--   1. contract check : every non-null value must parse as its contract type
--                       (generated from meta.ingest_contract)
--   2. typing         : safe casts
--   3. hard rules     : -> stg.green_trip_reject with reason codes
--   4. business key   : md5 of canonical typed record
--   5. de-duplication : first occurrence wins, later copies rejected
--   6. soft rules     : kept, flagged in dq_warnings
-- Both targets are written by one statement (data-modifying CTEs) so the
-- split is atomic and the source is scanned once.
-- Measured on a 57k-row month: 8.6s (naive jsonb unpivot, inlined CTE) -> 2.6s.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_load_staging(p_run_id bigint)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_file_id         bigint;
    v_period_from     timestamp;
    v_period_to       timestamp;
    v_staged          bigint;
    v_rejected        bigint;
    v_landed          bigint;
    v_step_id         bigint;
    v_reasons         jsonb;
    v_contract_check  text;
BEGIN
    SELECT r.source_file_id, f.service_month, f.service_month + interval '1 month', r.rows_landed
      INTO STRICT v_file_id, v_period_from, v_period_to, v_landed
      FROM meta.etl_run     AS r
      JOIN meta.source_file AS f USING (source_file_id)
     WHERE r.run_id = p_run_id;

    v_contract_check := etl.fn_contract_check_sql('green_trip', 's');
    IF v_contract_check IS NULL THEN
        RAISE EXCEPTION 'no ingest contract defined for dataset green_trip' USING ERRCODE = 'no_data_found';
    END IF;

    v_step_id := meta.fn_step_begin(p_run_id, 'stg.green_trip');

    DELETE FROM stg.green_trip        WHERE source_file_id = v_file_id;
    DELETE FROM stg.green_trip_reject WHERE source_file_id = v_file_id;

    -- $1 file_id, $2 period_from, $3 period_to, $4 run_id
    EXECUTE format($stg$
        WITH typed AS MATERIALIZED (
            -- MATERIALIZED: evaluate each cast once. Inlined, every later
            -- reference (rules, hash, window) would re-parse the text value.
            SELECT
                s.source_file_id,
                s.source_row_num,
                %s                                                     AS malformed,
                util.try_cast_smallint(s.vendor_id)                    AS vendor_id,
                util.try_cast_timestamp(s.pickup_datetime)             AS pickup_ts,
                util.try_cast_timestamp(s.dropoff_datetime)            AS dropoff_ts,
                upper(nullif(trim(s.store_and_fwd_flag), ''))          AS store_and_fwd_flag,
                util.try_cast_smallint(s.rate_code_id)                 AS rate_code_id,
                util.try_cast_smallint(s.pu_location_id)               AS pu_location_id,
                util.try_cast_smallint(s.do_location_id)               AS do_location_id,
                util.try_cast_smallint(s.passenger_count)              AS passenger_count,
                util.try_cast_numeric(s.trip_distance, 9, 2)           AS trip_distance,
                util.try_cast_numeric(s.fare_amount, 10, 2)            AS fare_amount,
                util.try_cast_numeric(s.extra, 10, 2)                  AS extra,
                util.try_cast_numeric(s.mta_tax, 10, 2)                AS mta_tax,
                util.try_cast_numeric(s.tip_amount, 10, 2)             AS tip_amount,
                util.try_cast_numeric(s.tolls_amount, 10, 2)           AS tolls_amount,
                util.try_cast_numeric(s.ehail_fee, 10, 2)              AS ehail_fee,
                util.try_cast_numeric(s.improvement_surcharge, 10, 2)  AS improvement_surcharge,
                util.try_cast_numeric(s.total_amount, 10, 2)           AS total_amount,
                util.try_cast_smallint(s.payment_type)                 AS payment_type,
                util.try_cast_smallint(s.trip_type)                    AS trip_type,
                util.try_cast_numeric(s.congestion_surcharge, 10, 2)   AS congestion_surcharge,
                util.try_cast_numeric(s.cbd_congestion_fee, 10, 2)     AS cbd_congestion_fee
            FROM raw.green_trip AS s
            WHERE s.source_file_id = $1
        ),
        classified AS (
            SELECT
                t.*,
                t.malformed || array_remove(ARRAY[
                    CASE WHEN t.pickup_ts  IS NULL                                THEN 'MISSING_PICKUP_TS' END,
                    CASE WHEN t.dropoff_ts IS NULL                                THEN 'MISSING_DROPOFF_TS' END,
                    CASE WHEN t.dropoff_ts < t.pickup_ts                          THEN 'NEGATIVE_DURATION' END,
                    CASE WHEN t.dropoff_ts - t.pickup_ts > interval '24 hours'    THEN 'DURATION_GT_24H' END,
                    CASE WHEN t.pickup_ts < $2 OR t.pickup_ts >= $3               THEN 'OUT_OF_SERVICE_PERIOD' END,
                    CASE WHEN t.store_and_fwd_flag NOT IN ('Y', 'N')              THEN 'INVALID_STORE_AND_FWD_FLAG' END
                ], NULL) AS hard_reasons,
                md5(ROW(
                    t.vendor_id, t.pickup_ts, t.dropoff_ts, t.store_and_fwd_flag, t.rate_code_id,
                    t.pu_location_id, t.do_location_id, t.passenger_count, t.trip_distance,
                    t.fare_amount, t.extra, t.mta_tax, t.tip_amount, t.tolls_amount, t.ehail_fee,
                    t.improvement_surcharge, t.total_amount, t.payment_type, t.trip_type,
                    t.congestion_surcharge, t.cbd_congestion_fee
                )::text)::uuid AS trip_hash
            FROM typed AS t
        ),
        deduplicated AS (
            SELECT
                c.*,
                c.hard_reasons
                  || CASE
                         WHEN cardinality(c.hard_reasons) = 0
                          AND row_number() OVER (
                                  PARTITION BY c.trip_hash
                                  ORDER BY cardinality(c.hard_reasons), c.source_row_num
                              ) > 1
                         THEN ARRAY['DUPLICATE_IN_FILE']
                         ELSE '{}'::text[]
                     END AS reject_reasons
            FROM classified AS c
        ),
        ins_stg AS (
            INSERT INTO stg.green_trip (
                source_file_id, source_row_num, run_id, trip_hash,
                vendor_id, pickup_ts, dropoff_ts, store_and_fwd_flag, rate_code_id,
                pu_location_id, do_location_id, passenger_count, trip_distance,
                fare_amount, extra, mta_tax, tip_amount, tolls_amount, ehail_fee,
                improvement_surcharge, total_amount, payment_type, trip_type,
                congestion_surcharge, cbd_congestion_fee, dq_warnings
            )
            SELECT
                d.source_file_id, d.source_row_num, $4, d.trip_hash,
                d.vendor_id, d.pickup_ts, d.dropoff_ts, d.store_and_fwd_flag, d.rate_code_id,
                d.pu_location_id, d.do_location_id, d.passenger_count, d.trip_distance,
                d.fare_amount, d.extra, d.mta_tax, d.tip_amount, d.tolls_amount, d.ehail_fee,
                d.improvement_surcharge, d.total_amount, d.payment_type, d.trip_type,
                d.congestion_surcharge, d.cbd_congestion_fee,
                array_remove(ARRAY[
                    CASE WHEN d.total_amount < 0 THEN 'NEGATIVE_TOTAL' END,
                    CASE WHEN d.trip_distance = 0 THEN 'ZERO_DISTANCE' END,
                    CASE WHEN d.trip_distance
                              / nullif(extract(epoch FROM d.dropoff_ts - d.pickup_ts) / 3600.0, 0) > 80
                         THEN 'IMPLAUSIBLE_SPEED' END,
                    CASE WHEN abs(coalesce(d.total_amount, 0) - (
                                  coalesce(d.fare_amount, 0) + coalesce(d.extra, 0) + coalesce(d.mta_tax, 0)
                                + coalesce(d.tip_amount, 0) + coalesce(d.tolls_amount, 0) + coalesce(d.ehail_fee, 0)
                                + coalesce(d.improvement_surcharge, 0) + coalesce(d.congestion_surcharge, 0)
                                + coalesce(d.cbd_congestion_fee, 0))) > 0.05
                         THEN 'TOTAL_COMPONENT_MISMATCH' END,
                    CASE WHEN coalesce(d.passenger_count, 0) = 0 THEN 'MISSING_PASSENGER_COUNT' END,
                    CASE WHEN d.payment_type IS NULL THEN 'MISSING_PAYMENT_TYPE' END
                ], NULL)
            FROM deduplicated AS d
            WHERE cardinality(d.reject_reasons) = 0
            RETURNING 1
        ),
        ins_reject AS (
            -- raw_record is built only for the (few) rejected rows
            INSERT INTO stg.green_trip_reject (source_file_id, source_row_num, run_id, reject_reasons, raw_record)
            SELECT d.source_file_id, d.source_row_num, $4, d.reject_reasons, to_jsonb(r) - 'landed_at'
            FROM deduplicated AS d
            JOIN raw.green_trip AS r
              ON r.source_file_id = d.source_file_id
             AND r.source_row_num = d.source_row_num
            WHERE cardinality(d.reject_reasons) > 0
            RETURNING reject_reasons
        )
        SELECT (SELECT count(*) FROM ins_stg),
               (SELECT count(*) FROM ins_reject),
               (SELECT coalesce(jsonb_object_agg(reason, n), '{}'::jsonb)
                  FROM (SELECT reason, count(*) AS n
                          FROM ins_reject, unnest(reject_reasons) AS reason
                         GROUP BY reason) AS x)
    $stg$, v_contract_check)
    INTO v_staged, v_rejected, v_reasons
    USING v_file_id, v_period_from, v_period_to, p_run_id;

    IF v_staged + v_rejected <> v_landed THEN
        RAISE EXCEPTION 'staging lost rows: landed %, staged %, rejected %', v_landed, v_staged, v_rejected
              USING ERRCODE = 'data_exception';
    END IF;

    UPDATE meta.etl_run
       SET rows_staged = v_staged, rows_rejected = v_rejected
     WHERE run_id = p_run_id;

    PERFORM meta.fn_step_end(v_step_id, v_staged,
                             jsonb_build_object('rejected', v_rejected, 'reject_reasons', v_reasons));
END
$proc$;

COMMENT ON PROCEDURE etl.sp_load_staging(bigint) IS 'Validates, types, hashes and de-duplicates a run''s raw rows into stg.green_trip / stg.green_trip_reject in one atomic statement.';
