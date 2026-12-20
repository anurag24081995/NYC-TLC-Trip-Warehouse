-- Star-schema integrity: unknown members, calendar continuity, key conformance.
DO $$
DECLARE
    v_islands bigint;
BEGIN
    -- unknown members present
    ASSERT EXISTS (SELECT 1 FROM dw.dim_zone         WHERE zone_sk = -1),         'dim_zone unknown member missing';
    ASSERT EXISTS (SELECT 1 FROM dw.dim_vendor       WHERE vendor_sk = -1),       'dim_vendor unknown member missing';
    ASSERT EXISTS (SELECT 1 FROM dw.dim_payment_type WHERE payment_type_sk = -1), 'dim_payment_type unknown member missing';
    ASSERT EXISTS (SELECT 1 FROM dw.dim_rate_code    WHERE rate_code_sk = -1),    'dim_rate_code unknown member missing';
    ASSERT EXISTS (SELECT 1 FROM dw.dim_trip_profile WHERE trip_profile_sk = -1), 'dim_trip_profile unknown member missing';

    -- calendar is gapless: gaps-and-islands, (date - row_number) is constant
    -- across a run of consecutive dates, so exactly one island means no gaps
    SELECT count(DISTINCT grp) INTO v_islands
    FROM (SELECT full_date - (row_number() OVER (ORDER BY full_date))::int AS grp
          FROM dw.dim_date) AS x;
    ASSERT v_islands = 1, format('dim_date has %s islands; expected 1 (no gaps)', v_islands);

    ASSERT (SELECT count(*) FROM dw.dim_time) = 1440, 'dim_time must have 1440 minutes';

    -- holiday rules spot checks
    ASSERT (SELECT holiday_name FROM dw.dim_date WHERE full_date = '2024-11-28') = 'Thanksgiving Day',
           'Thanksgiving 2024 must be 2024-11-28';
    ASSERT (SELECT holiday_name FROM dw.dim_date WHERE full_date = '2024-05-27') = 'Memorial Day',
           'Memorial Day 2024 must be 2024-05-27';
    ASSERT (SELECT holiday_name FROM dw.dim_date WHERE full_date = '2024-01-15') = 'Martin Luther King Jr. Day',
           'MLK Day 2024 must be 2024-01-15';
    ASSERT (SELECT count(*) FROM dw.dim_date WHERE year_num = 2024 AND is_us_federal_holiday) = 11,
           '2024 must have 11 federal holidays';

    -- fact dimension keys reflect the timestamps they were derived from
    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip
        WHERE pickup_date_key  <> to_char(pickup_ts,  'YYYYMMDD')::int
           OR dropoff_date_key <> to_char(dropoff_ts, 'YYYYMMDD')::int
           OR pickup_time_key  <> (extract(hour FROM pickup_ts) * 100 + extract(minute FROM pickup_ts))::int
    ), 'fact date/time keys inconsistent with timestamps';

    -- SCD2 zone resolution: the referenced version was valid at pickup time
    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip AS f
        JOIN dw.dim_zone AS z ON z.zone_sk = f.pu_zone_sk
        WHERE z.zone_sk > 0
          AND NOT (f.pickup_ts >= z.valid_from AND f.pickup_ts < z.valid_to)
    ), 'fact references a zone version not valid at pickup time';

    ASSERT NOT EXISTS (SELECT 1 FROM dw.fact_trip_default), 'rows in fact_trip DEFAULT partition';

    -- business key unique across the whole fact, not just within a partition
    ASSERT NOT EXISTS (
        SELECT trip_hash FROM dw.fact_trip GROUP BY trip_hash HAVING count(*) > 1
    ), 'duplicate trip_hash across partitions';
END
$$;
