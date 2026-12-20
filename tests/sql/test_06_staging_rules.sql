-- Validation rules in staging: safe casts, reject reasons, warnings, lineage.
DO $$
BEGIN
    -- safe-cast helpers never raise
    ASSERT util.try_cast_smallint('12')        = 12,   'try_cast_smallint valid';
    ASSERT util.try_cast_smallint('99999')     IS NULL, 'try_cast_smallint overflow -> NULL';
    ASSERT util.try_cast_smallint('1.0')       IS NULL, 'try_cast_smallint non-integral -> NULL';
    ASSERT util.try_cast_numeric('12.345', 10, 2) = 12.35, 'try_cast_numeric rounds to scale';
    ASSERT util.try_cast_numeric('12.x0', 10, 2)  IS NULL, 'try_cast_numeric garbage -> NULL';
    ASSERT util.try_cast_numeric('123456789.00', 10, 2) IS NULL, 'try_cast_numeric precision overflow -> NULL';
    ASSERT util.try_cast_timestamp('2024-01-32 25:61:00') IS NULL, 'try_cast_timestamp invalid -> NULL';
    ASSERT util.try_cast_timestamp('2024-01-15 10:00:00') = '2024-01-15 10:00:00'::timestamp, 'try_cast_timestamp valid';

    -- every synthetic defect in the January fixture was quarantined with the right reason
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'MALFORMED:fare_amount'     = ANY (reject_reasons)), 'MALFORMED:fare_amount not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'MALFORMED:pickup_datetime' = ANY (reject_reasons)
                                                         AND 'MISSING_PICKUP_TS'         = ANY (reject_reasons)), 'bad pickup timestamp not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'MALFORMED:passenger_count' = ANY (reject_reasons)), 'smallint overflow not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'INVALID_STORE_AND_FWD_FLAG' = ANY (reject_reasons)), 'invalid flag not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'NEGATIVE_DURATION'         = ANY (reject_reasons)), 'negative duration not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'DUPLICATE_IN_FILE'         = ANY (reject_reasons)), 'in-file duplicate not caught';
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE 'OUT_OF_SERVICE_PERIOD'     = ANY (reject_reasons)), 'out-of-period row not caught';

    -- quarantine keeps the untouched source value for triage
    ASSERT EXISTS (SELECT 1 FROM stg.green_trip_reject WHERE raw_record ->> 'fare_amount' = '12.x0'),
           'raw_record must preserve the original malformed value';

    -- every rejected duplicate has an identical, earlier, staged twin
    ASSERT NOT EXISTS (
        SELECT 1
        FROM stg.green_trip_reject AS j
        WHERE 'DUPLICATE_IN_FILE' = ANY (j.reject_reasons)
          AND NOT EXISTS (
                SELECT 1
                FROM raw.green_trip AS r
                JOIN stg.green_trip AS s USING (source_file_id, source_row_num)
                WHERE r.source_file_id = j.source_file_id
                  AND r.source_row_num < j.source_row_num
                  AND to_jsonb(r) - 'source_row_num' - 'landed_at' = j.raw_record - 'source_row_num'
          )
    ), 'duplicate resolution must keep the earliest occurrence';

    -- staged rows satisfy every hard rule
    ASSERT NOT EXISTS (
        SELECT 1 FROM stg.green_trip AS s
        JOIN meta.source_file AS f USING (source_file_id)
        WHERE s.pickup_ts <  f.service_month
           OR s.pickup_ts >= f.service_month + interval '1 month'
    ), 'a staged row lies outside its file service month';

    -- warning flag on the fact mirrors staging
    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip AS f
        JOIN stg.green_trip AS s
          ON s.source_file_id = f.source_file_id AND s.trip_hash = f.trip_hash
        WHERE f.has_dq_warning <> (cardinality(s.dq_warnings) > 0)
    ), 'fact.has_dq_warning out of sync with stg.dq_warnings';

    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip WHERE is_refund <> (total_amount < 0)
    ), 'is_refund inconsistent with total_amount';
END
$$;
