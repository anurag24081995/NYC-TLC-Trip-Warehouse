/* =============================================================================
   R__sp_load_fact.sql — silver -> gold fact load (repeatable)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- etl.sp_load_fact
--
-- Partition-scoped MERGE. Every staged row of a file belongs to the file's
-- service month (OUT_OF_SERVICE_PERIOD rows are quarantined), so the MERGE
-- targets that single child partition directly:
--   * the planner never touches other months,
--   * WHEN NOT MATCHED BY SOURCE only has to consider one month of rows.
--
-- Semantics (re-publication safe, see ADR-0002):
--   matched, attributes unchanged  -> no-op (no dead tuples on reruns)
--   matched, dims/lineage changed  -> UPDATE
--   new                            -> INSERT
--   present in a superseded version of the same file but absent now -> DELETE
--
-- Dimension resolution:
--   dim_zone   : SCD2 as-of pickup_ts, half-open [valid_from, valid_to)
--   code dims  : by natural key (NULL-safe), unresolved -> Unknown member -1
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_load_fact(p_run_id bigint)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_file_id        bigint;
    v_service_month  date;
    v_partition      regclass;
    v_scope_file_ids bigint[];
    v_inserted       bigint;
    v_updated        bigint;
    v_deleted        bigint;
    v_step_id        bigint;
BEGIN
    SELECT r.source_file_id, f.service_month
      INTO STRICT v_file_id, v_service_month
      FROM meta.etl_run     AS r
      JOIN meta.source_file AS f USING (source_file_id)
     WHERE r.run_id = p_run_id;

    -- this file plus every earlier version of it: rows they asserted that the
    -- current version no longer contains must disappear from the fact
    SELECT array_agg(f2.source_file_id)
      INTO v_scope_file_ids
      FROM meta.source_file AS f1
      JOIN meta.source_file AS f2
        ON f2.dataset   = f1.dataset
       AND f2.file_name = f1.file_name
     WHERE f1.source_file_id = v_file_id;

    v_step_id   := meta.fn_step_begin(p_run_id, 'dw.fact_trip');
    v_partition := util.fn_ensure_monthly_partition('dw.fact_trip'::regclass, v_service_month);

    EXECUTE format($merge$
        WITH src AS (
            SELECT
                s.pickup_ts::date                                AS pickup_date,
                s.trip_hash,
                util.date_key(s.pickup_ts)                       AS pickup_date_key,
                util.time_key(s.pickup_ts)                       AS pickup_time_key,
                util.date_key(s.dropoff_ts)                      AS dropoff_date_key,
                util.time_key(s.dropoff_ts)                      AS dropoff_time_key,
                coalesce(pz.zone_sk, -1)                         AS pu_zone_sk,
                coalesce(dz.zone_sk, -1)                         AS do_zone_sk,
                coalesce(v.vendor_sk, -1)                        AS vendor_sk,
                coalesce(pt.payment_type_sk, -1)                 AS payment_type_sk,
                coalesce(rc.rate_code_sk, -1)                    AS rate_code_sk,
                coalesce(tp.trip_profile_sk, -1)                 AS trip_profile_sk,
                s.pickup_ts,
                s.dropoff_ts,
                s.passenger_count,
                s.trip_distance,
                extract(epoch FROM s.dropoff_ts - s.pickup_ts)::integer AS trip_duration_sec,
                s.fare_amount, s.extra, s.mta_tax, s.tip_amount, s.tolls_amount, s.ehail_fee,
                s.improvement_surcharge, s.congestion_surcharge, s.cbd_congestion_fee, s.total_amount,
                coalesce(s.total_amount < 0, false)              AS is_refund,
                cardinality(s.dq_warnings) > 0                   AS has_dq_warning,
                s.source_file_id,
                s.run_id
            FROM stg.green_trip AS s
            LEFT JOIN dw.dim_zone AS pz
                   ON pz.location_id = s.pu_location_id
                  AND s.pickup_ts >= pz.valid_from AND s.pickup_ts < pz.valid_to
            LEFT JOIN dw.dim_zone AS dz
                   ON dz.location_id = s.do_location_id
                  AND s.pickup_ts >= dz.valid_from AND s.pickup_ts < dz.valid_to
            LEFT JOIN dw.dim_vendor       AS v  ON v.vendor_id        = s.vendor_id
            LEFT JOIN dw.dim_payment_type AS pt ON pt.payment_type_id = s.payment_type
            LEFT JOIN dw.dim_rate_code    AS rc ON rc.rate_code_id    = s.rate_code_id
            LEFT JOIN dw.dim_trip_profile AS tp
                   ON tp.trip_type_code     IS NOT DISTINCT FROM s.trip_type
                  AND tp.store_and_fwd_flag IS NOT DISTINCT FROM s.store_and_fwd_flag
            WHERE s.run_id = $1
        ),
        merged AS (
            MERGE INTO %1$s AS t
            USING src AS s
               ON t.pickup_date = s.pickup_date
              AND t.trip_hash   = s.trip_hash
            WHEN MATCHED AND (
                     t.pu_zone_sk, t.do_zone_sk, t.vendor_sk, t.payment_type_sk,
                     t.rate_code_sk, t.trip_profile_sk, t.has_dq_warning, t.source_file_id
                 ) IS DISTINCT FROM (
                     s.pu_zone_sk, s.do_zone_sk, s.vendor_sk, s.payment_type_sk,
                     s.rate_code_sk, s.trip_profile_sk, s.has_dq_warning, s.source_file_id
                 ) THEN
                UPDATE SET
                    pu_zone_sk      = s.pu_zone_sk,
                    do_zone_sk      = s.do_zone_sk,
                    vendor_sk       = s.vendor_sk,
                    payment_type_sk = s.payment_type_sk,
                    rate_code_sk    = s.rate_code_sk,
                    trip_profile_sk = s.trip_profile_sk,
                    has_dq_warning  = s.has_dq_warning,
                    source_file_id  = s.source_file_id,
                    run_id          = s.run_id,
                    updated_at      = clock_timestamp()
            WHEN NOT MATCHED BY TARGET THEN
                INSERT (
                    pickup_date, trip_hash,
                    pickup_date_key, pickup_time_key, dropoff_date_key, dropoff_time_key,
                    pu_zone_sk, do_zone_sk, vendor_sk, payment_type_sk, rate_code_sk, trip_profile_sk,
                    pickup_ts, dropoff_ts, passenger_count, trip_distance_mi, trip_duration_sec,
                    fare_amount, extra_amount, mta_tax_amount, tip_amount, tolls_amount, ehail_fee_amount,
                    improvement_surcharge, congestion_surcharge, cbd_congestion_fee, total_amount,
                    is_refund, has_dq_warning, source_file_id, run_id
                )
                VALUES (
                    s.pickup_date, s.trip_hash,
                    s.pickup_date_key, s.pickup_time_key, s.dropoff_date_key, s.dropoff_time_key,
                    s.pu_zone_sk, s.do_zone_sk, s.vendor_sk, s.payment_type_sk, s.rate_code_sk, s.trip_profile_sk,
                    s.pickup_ts, s.dropoff_ts, s.passenger_count, s.trip_distance, s.trip_duration_sec,
                    s.fare_amount, s.extra, s.mta_tax, s.tip_amount, s.tolls_amount, s.ehail_fee,
                    s.improvement_surcharge, s.congestion_surcharge, s.cbd_congestion_fee, s.total_amount,
                    s.is_refund, s.has_dq_warning, s.source_file_id, s.run_id
                )
            WHEN NOT MATCHED BY SOURCE AND t.source_file_id = ANY ($2) THEN
                DELETE
            RETURNING merge_action() AS action
        )
        SELECT count(*) FILTER (WHERE action = 'INSERT'),
               count(*) FILTER (WHERE action = 'UPDATE'),
               count(*) FILTER (WHERE action = 'DELETE')
        FROM merged
    $merge$, v_partition)
    INTO v_inserted, v_updated, v_deleted
    USING p_run_id, v_scope_file_ids;

    UPDATE meta.etl_run
       SET rows_inserted = v_inserted,
           rows_updated  = v_updated,
           rows_deleted  = v_deleted
     WHERE run_id = p_run_id;

    PERFORM meta.fn_step_end(
        v_step_id,
        v_inserted + v_updated + v_deleted,
        jsonb_build_object('partition', v_partition::text, 'inserted', v_inserted,
                           'updated', v_updated, 'deleted', v_deleted)
    );
END
$proc$;

COMMENT ON PROCEDURE etl.sp_load_fact(bigint) IS 'Partition-scoped, idempotent MERGE of a run''s staged rows into dw.fact_trip. Does not commit.';
