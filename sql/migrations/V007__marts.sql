/* =============================================================================
   V007 — Serving marts
   -----------------------------------------------------------------------------
   Materialized views carry a UNIQUE index so they can be refreshed
   CONCURRENTLY (readers are never blocked). Plain views are used where the
   aggregation is cheap enough to compute on read.
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- mart.mv_daily_borough_kpi
-- Grain: pickup_date x pickup_borough, plus an 'ALL' total row per day
-- (GROUPING SETS gives both levels from one scan).
-- -----------------------------------------------------------------------------
CREATE MATERIALIZED VIEW mart.mv_daily_borough_kpi AS
SELECT
    f.pickup_date,
    CASE WHEN grouping(pz.borough) = 1 THEN 'ALL' ELSE pz.borough END              AS pickup_borough,
    grouping(pz.borough) = 1                                                       AS is_total,
    count(*)                                                                       AS trips,
    count(*) FILTER (WHERE f.is_refund)                                            AS refund_trips,
    sum(f.passenger_count)                                                         AS passengers,
    sum(f.total_amount)                                                            AS gross_revenue,
    sum(f.fare_amount)                                                             AS fare_revenue,
    round(avg(f.trip_distance_mi), 2)                                              AS avg_distance_mi,
    round((percentile_cont(0.5) WITHIN GROUP (ORDER BY f.trip_duration_sec) / 60)::numeric, 1) AS p50_duration_min,
    round((percentile_cont(0.9) WITHIN GROUP (ORDER BY f.trip_duration_sec) / 60)::numeric, 1) AS p90_duration_min,
    round(
        sum(f.tip_amount)  FILTER (WHERE pt.is_card AND NOT f.is_refund)
      / nullif(sum(f.fare_amount) FILTER (WHERE pt.is_card AND NOT f.is_refund), 0)
    , 4)                                                                           AS card_tip_rate,
    round(100.0 * count(*) FILTER (WHERE pz.is_airport OR dz.is_airport) / count(*), 2) AS airport_trip_pct
FROM dw.fact_trip         AS f
JOIN dw.dim_zone          AS pz ON pz.zone_sk = f.pu_zone_sk
JOIN dw.dim_zone          AS dz ON dz.zone_sk = f.do_zone_sk
JOIN dw.dim_payment_type  AS pt ON pt.payment_type_sk = f.payment_type_sk
GROUP BY GROUPING SETS ((f.pickup_date, pz.borough), (f.pickup_date))
WITH DATA;

CREATE UNIQUE INDEX uq_mv_daily_borough_kpi ON mart.mv_daily_borough_kpi (pickup_date, pickup_borough);

COMMENT ON MATERIALIZED VIEW mart.mv_daily_borough_kpi IS 'Daily KPIs by pickup borough plus a daily ALL row. card_tip_rate = card tips / card fares (cash tips are not recorded by TLC).';

-- -----------------------------------------------------------------------------
-- mart.mv_zone_hourly_profile
-- Typical demand per pickup zone by ISO weekday x hour, normalised by how many
-- such weekdays are present in the data so months of different length compare.
-- -----------------------------------------------------------------------------
CREATE MATERIALIZED VIEW mart.mv_zone_hourly_profile AS
WITH weekday_coverage AS (
    SELECT d.iso_day_of_week, count(*) AS days_observed
    FROM (SELECT DISTINCT pickup_date_key FROM dw.fact_trip) AS fd
    JOIN dw.dim_date AS d ON d.date_key = fd.pickup_date_key
    GROUP BY d.iso_day_of_week
),
zone_hour AS (
    SELECT
        z.location_id,
        d.iso_day_of_week,
        t.hour_of_day,
        count(*)                     AS trips,
        avg(f.trip_duration_sec)     AS avg_duration_sec,
        avg(f.total_amount)          AS avg_total_amount
    FROM dw.fact_trip AS f
    JOIN dw.dim_zone  AS z ON z.zone_sk  = f.pu_zone_sk
    JOIN dw.dim_date  AS d ON d.date_key = f.pickup_date_key
    JOIN dw.dim_time  AS t ON t.time_key = f.pickup_time_key
    GROUP BY z.location_id, d.iso_day_of_week, t.hour_of_day
)
SELECT
    zh.location_id,
    cz.borough,
    cz.zone_name,
    zh.iso_day_of_week,
    zh.hour_of_day,
    zh.trips                                                        AS total_trips,
    round(zh.trips::numeric / wc.days_observed, 2)                  AS avg_trips_per_hour,
    round(zh.avg_duration_sec / 60, 1)                              AS avg_duration_min,
    round(zh.avg_total_amount, 2)                                   AS avg_total_amount,
    rank() OVER (PARTITION BY zh.location_id ORDER BY zh.trips DESC) AS busiest_slot_rank,
    round(100.0 * zh.trips / sum(zh.trips) OVER (PARTITION BY zh.location_id), 3) AS pct_of_zone_trips
FROM zone_hour        AS zh
JOIN weekday_coverage AS wc USING (iso_day_of_week)
JOIN dw.dim_zone      AS cz ON cz.location_id = zh.location_id AND cz.is_current
WITH DATA;

CREATE UNIQUE INDEX uq_mv_zone_hourly_profile ON mart.mv_zone_hourly_profile (location_id, iso_day_of_week, hour_of_day);

COMMENT ON MATERIALIZED VIEW mart.mv_zone_hourly_profile IS 'Demand heat-map per pickup zone (current zone attributes) by ISO weekday and hour.';

-- -----------------------------------------------------------------------------
-- mart.v_monthly_od_flow — borough-to-borough flows with outbound share
-- -----------------------------------------------------------------------------
CREATE VIEW mart.v_monthly_od_flow AS
SELECT
    d.year_month,
    pz.borough                                                              AS pickup_borough,
    dz.borough                                                              AS dropoff_borough,
    count(*)                                                                AS trips,
    sum(f.total_amount)                                                     AS gross_revenue,
    round(100.0 * count(*) / sum(count(*)) OVER (PARTITION BY d.year_month, pz.borough), 2) AS pct_of_outbound,
    dense_rank() OVER (PARTITION BY d.year_month, pz.borough ORDER BY count(*) DESC)          AS destination_rank
FROM dw.fact_trip AS f
JOIN dw.dim_date  AS d  ON d.date_key = f.pickup_date_key
JOIN dw.dim_zone  AS pz ON pz.zone_sk = f.pu_zone_sk
JOIN dw.dim_zone  AS dz ON dz.zone_sk = f.do_zone_sk
GROUP BY d.year_month, pz.borough, dz.borough;

COMMENT ON VIEW mart.v_monthly_od_flow IS 'Monthly origin-destination matrix at borough level with each destination''s share of the origin''s outbound trips.';

-- -----------------------------------------------------------------------------
-- mart.v_payment_mix — ROLLUP gives month subtotals and a grand total
-- -----------------------------------------------------------------------------
CREATE VIEW mart.v_payment_mix AS
SELECT
    coalesce(d.year_month, 'ALL')            AS year_month,
    coalesce(pt.payment_type_name, 'ALL')    AS payment_type,
    count(*)                                 AS trips,
    sum(f.total_amount)                      AS gross_revenue,
    round(avg(f.total_amount), 2)            AS avg_ticket,
    grouping(d.year_month, pt.payment_type_name) AS grouping_level
FROM dw.fact_trip         AS f
JOIN dw.dim_date          AS d  ON d.date_key = f.pickup_date_key
JOIN dw.dim_payment_type  AS pt ON pt.payment_type_sk = f.payment_type_sk
GROUP BY ROLLUP (d.year_month, pt.payment_type_name);

COMMENT ON VIEW mart.v_payment_mix IS 'Payment mix by month with ROLLUP subtotals. grouping_level: 0 detail, 1 month subtotal, 3 grand total.';
