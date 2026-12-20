/* =============================================================================
   R__dim_loaders.sql — dimension maintenance (repeatable)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- etl.sp_populate_dim_date — idempotent calendar generator (Type 1 upsert)
-- Holidays: US federal, by rule, actual (not observed) date.
--   nth weekday of month : ((day - 1) / 7) + 1
--   last weekday of month: day + 7 > days_in_month
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_populate_dim_date(p_from date, p_to date)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
BEGIN
    IF p_from > p_to THEN
        RAISE EXCEPTION 'p_from (%) must be <= p_to (%)', p_from, p_to USING ERRCODE = 'invalid_parameter_value';
    END IF;

    INSERT INTO dw.dim_date (
        date_key, full_date, iso_day_of_week, day_name, day_of_month, day_of_year,
        iso_week, iso_year, month_num, month_name, year_month, quarter_num, year_num,
        month_start_date, month_end_date, is_weekend, is_us_federal_holiday, holiday_name,
        is_business_day
    )
    SELECT
        to_char(c.d, 'YYYYMMDD')::integer,
        c.d,
        c.isodow,
        to_char(c.d, 'FMDay'),
        c.dom,
        extract(doy FROM c.d)::smallint,
        extract(week FROM c.d)::smallint,
        extract(isoyear FROM c.d)::smallint,
        c.mon,
        to_char(c.d, 'FMMonth'),
        to_char(c.d, 'YYYY-MM'),
        extract(quarter FROM c.d)::smallint,
        extract(year FROM c.d)::smallint,
        date_trunc('month', c.d)::date,
        (date_trunc('month', c.d) + interval '1 month - 1 day')::date,
        c.isodow IN (6, 7),
        h.holiday_name IS NOT NULL,
        h.holiday_name,
        c.isodow NOT IN (6, 7) AND h.holiday_name IS NULL
    FROM (
        SELECT
            gs::date                                   AS d,
            extract(isodow FROM gs)::smallint          AS isodow,
            extract(day    FROM gs)::smallint          AS dom,
            extract(month  FROM gs)::smallint          AS mon,
            ((extract(day FROM gs)::int - 1) / 7) + 1  AS nth_in_month,
            extract(day FROM gs)::int + 7
              > extract(day FROM date_trunc('month', gs) + interval '1 month - 1 day')::int AS is_last_in_month
        FROM generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') AS gs
    ) AS c
    CROSS JOIN LATERAL (
        SELECT CASE
            WHEN c.mon = 1  AND c.dom = 1                                  THEN 'New Year''s Day'
            WHEN c.mon = 1  AND c.isodow = 1 AND c.nth_in_month = 3        THEN 'Martin Luther King Jr. Day'
            WHEN c.mon = 2  AND c.isodow = 1 AND c.nth_in_month = 3        THEN 'Washington''s Birthday'
            WHEN c.mon = 5  AND c.isodow = 1 AND c.is_last_in_month        THEN 'Memorial Day'
            WHEN c.mon = 6  AND c.dom = 19 AND extract(year FROM c.d) >= 2021 THEN 'Juneteenth'
            WHEN c.mon = 7  AND c.dom = 4                                  THEN 'Independence Day'
            WHEN c.mon = 9  AND c.isodow = 1 AND c.nth_in_month = 1        THEN 'Labor Day'
            WHEN c.mon = 10 AND c.isodow = 1 AND c.nth_in_month = 2        THEN 'Columbus Day'
            WHEN c.mon = 11 AND c.dom = 11                                 THEN 'Veterans Day'
            WHEN c.mon = 11 AND c.isodow = 4 AND c.nth_in_month = 4        THEN 'Thanksgiving Day'
            WHEN c.mon = 12 AND c.dom = 25                                 THEN 'Christmas Day'
        END AS holiday_name
    ) AS h
    ON CONFLICT (date_key) DO UPDATE
       SET holiday_name          = EXCLUDED.holiday_name,
           is_us_federal_holiday = EXCLUDED.is_us_federal_holiday,
           is_business_day       = EXCLUDED.is_business_day
     WHERE (dw.dim_date.holiday_name, dw.dim_date.is_business_day)
           IS DISTINCT FROM (EXCLUDED.holiday_name, EXCLUDED.is_business_day);
END
$proc$;

COMMENT ON PROCEDURE etl.sp_populate_dim_date(date, date) IS 'Generates/refreshes dw.dim_date for [p_from, p_to]. Safe to re-run.';

-- -----------------------------------------------------------------------------
-- etl.sp_populate_dim_time — 1,440 minute rows (idempotent)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_populate_dim_time()
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
    INSERT INTO dw.dim_time (time_key, time_of_day, hour_of_day, minute_of_hour, hour_label, day_part, is_peak)
    SELECT
        (h * 100 + m)::smallint,
        make_time(h, m, 0),
        h::smallint,
        m::smallint,
        to_char(make_time(h, 0, 0), 'HH12 AM'),
        CASE
            WHEN h BETWEEN 0  AND 5  THEN 'Overnight'
            WHEN h BETWEEN 6  AND 9  THEN 'AM Peak'
            WHEN h BETWEEN 10 AND 15 THEN 'Midday'
            WHEN h BETWEEN 16 AND 19 THEN 'PM Peak'
            ELSE 'Evening'
        END,
        h BETWEEN 6 AND 9 OR h BETWEEN 16 AND 19
    FROM generate_series(0, 23) AS h
    CROSS JOIN generate_series(0, 59) AS m
    ON CONFLICT (time_key) DO NOTHING;
END;

COMMENT ON PROCEDURE etl.sp_populate_dim_time() IS 'Populates dw.dim_time (minute grain). Safe to re-run.';

-- -----------------------------------------------------------------------------
-- etl.sp_load_dim_zone — SCD Type 2 from raw.taxi_zone snapshot
--
--   new location            -> insert version  [eff, infinity)
--   tracked attrs changed   -> close current at eff, insert new version
--   location missing in src -> close current at eff (retired)
--   first ever load         -> versions valid from -infinity so historic
--                              trips resolve without special-casing
--
-- MERGE (PG17: WHEN NOT MATCHED BY SOURCE) handles expire/insert/retire in one
-- statement; the follow-up INSERT opens the successor version for changed rows
-- (a MERGE action cannot both update a row and insert its replacement).
-- Does not COMMIT: callers (and tests) control the transaction.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE etl.sp_load_dim_zone(
    p_effective_ts timestamp DEFAULT NULL,
    INOUT p_inserted bigint DEFAULT NULL,
    INOUT p_expired  bigint DEFAULT NULL
)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $proc$
DECLARE
    v_eff        timestamp;
    v_src_rows   bigint;
    v_new_vers   bigint;
BEGIN
    SELECT count(*) INTO v_src_rows FROM raw.taxi_zone;
    IF v_src_rows = 0 THEN
        RAISE EXCEPTION 'raw.taxi_zone is empty; refusing to retire every zone'
              USING ERRCODE = 'no_data_found';
    END IF;

    v_eff := CASE
                 WHEN NOT EXISTS (SELECT 1 FROM dw.dim_zone WHERE zone_sk > 0) THEN '-infinity'::timestamp
                 ELSE coalesce(p_effective_ts, localtimestamp(0))
             END;

    CREATE TEMP TABLE IF NOT EXISTS tmp_zone_src (
        location_id  smallint PRIMARY KEY,
        borough      text NOT NULL,
        zone_name    text NOT NULL,
        service_zone text NOT NULL,
        is_airport   boolean NOT NULL,
        attr_hash    uuid NOT NULL
    ) ON COMMIT DROP;
    TRUNCATE tmp_zone_src;

    INSERT INTO tmp_zone_src
    SELECT
        s.location_id,
        s.borough,
        s.zone_name,
        s.service_zone,
        s.service_zone IN ('Airports', 'EWR'),
        md5(ROW(s.borough, s.zone_name, s.service_zone)::text)::uuid
    FROM (
        SELECT
            util.try_cast_smallint(trim(z.location_id))          AS location_id,
            coalesce(nullif(trim(z.borough), ''), 'Unknown')       AS borough,
            coalesce(nullif(trim(z.zone), ''), 'Unknown')          AS zone_name,
            coalesce(nullif(trim(z.service_zone), ''), 'N/A')      AS service_zone
        FROM raw.taxi_zone AS z
    ) AS s
    WHERE s.location_id IS NOT NULL;

    MERGE INTO dw.dim_zone AS d
    USING tmp_zone_src AS s
       ON d.location_id = s.location_id
      AND d.is_current
    WHEN MATCHED AND d.attr_hash <> s.attr_hash THEN
        UPDATE SET valid_to = v_eff
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (location_id, borough, zone_name, service_zone, is_airport, attr_hash, valid_from)
        VALUES (s.location_id, s.borough, s.zone_name, s.service_zone, s.is_airport, s.attr_hash, v_eff)
    WHEN NOT MATCHED BY SOURCE AND d.is_current AND d.zone_sk > 0 THEN
        UPDATE SET valid_to = v_eff;

    INSERT INTO dw.dim_zone (location_id, borough, zone_name, service_zone, is_airport, attr_hash, valid_from)
    SELECT s.location_id, s.borough, s.zone_name, s.service_zone, s.is_airport, s.attr_hash, v_eff
    FROM tmp_zone_src AS s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_zone AS d WHERE d.location_id = s.location_id AND d.is_current)
      AND EXISTS     (SELECT 1 FROM dw.dim_zone AS d WHERE d.location_id = s.location_id AND d.valid_to = v_eff);

    GET DIAGNOSTICS v_new_vers = ROW_COUNT;

    SELECT count(*) FILTER (WHERE d.valid_from = v_eff),
           count(*) FILTER (WHERE d.valid_to   = v_eff)
      INTO p_inserted, p_expired
      FROM dw.dim_zone AS d
     WHERE d.zone_sk > 0
       AND v_eff IN (d.valid_from, d.valid_to);

    RAISE NOTICE 'dim_zone SCD2 @ %: % version(s) opened, % closed (% successor versions)',
                 v_eff, p_inserted, p_expired, v_new_vers;
END
$proc$;

COMMENT ON PROCEDURE etl.sp_load_dim_zone(timestamp, bigint, bigint) IS 'SCD2 load of dw.dim_zone from raw.taxi_zone. Returns versions opened/closed. Does not commit.';
