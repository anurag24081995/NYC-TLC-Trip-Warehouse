/* =============================================================================
   03 — Zone-day demand anomalies (seasonality-aware z-score)
   -----------------------------------------------------------------------------
   Baseline is the same zone on the same weekday, computed leave-one-out so an
   outlier day does not inflate its own baseline. Zero-trip days are made
   explicit with a zone x date spine (otherwise "demand collapsed" is invisible).
   Techniques: CROSS JOIN spine, leave-one-out mean/stddev from window sums,
   FILTER, statistical thresholds.
   ============================================================================= */
WITH active_zone AS (
    SELECT f.pu_zone_sk, count(*) AS trips
    FROM dw.fact_trip AS f
    WHERE f.pu_zone_sk > 0
    GROUP BY f.pu_zone_sk
    HAVING count(*) >= 300                       -- ignore sparse zones
),
spine AS (
    SELECT z.pu_zone_sk, d.date_key, d.full_date, d.iso_day_of_week, d.holiday_name
    FROM active_zone AS z
    CROSS JOIN dw.dim_date AS d
    WHERE d.full_date BETWEEN (SELECT min(pickup_date) FROM dw.fact_trip)
                          AND (SELECT max(pickup_date) FROM dw.fact_trip)
),
zone_day AS (
    SELECT s.pu_zone_sk, s.full_date, s.iso_day_of_week, s.holiday_name,
           count(f.trip_sk)::numeric AS trips
    FROM spine AS s
    LEFT JOIN dw.fact_trip AS f
           ON f.pu_zone_sk = s.pu_zone_sk
          AND f.pickup_date_key = s.date_key
    GROUP BY s.pu_zone_sk, s.full_date, s.iso_day_of_week, s.holiday_name
),
stats AS (
    SELECT
        zd.*,
        count(*)            OVER w - 1 AS n_other,
        sum(trips)          OVER w - trips             AS sum_other,
        sum(trips * trips)  OVER w - trips * trips     AS sumsq_other
    FROM zone_day AS zd
    WINDOW w AS (PARTITION BY pu_zone_sk, iso_day_of_week)
),
scored AS (
    SELECT
        s.*,
        s.sum_other / nullif(s.n_other, 0) AS baseline,
        sqrt(greatest(
            (s.sumsq_other - s.sum_other * s.sum_other / nullif(s.n_other, 0)) / nullif(s.n_other - 1, 0)
        , 0)) AS baseline_sd
    FROM stats AS s
)
SELECT
    sc.full_date,
    to_char(sc.full_date, 'Dy')                     AS dow,
    coalesce(sc.holiday_name, '')                   AS holiday,
    z.borough,
    z.zone_name,
    sc.trips::int                                   AS trips,
    round(sc.baseline, 1)                           AS same_weekday_baseline,
    round((sc.trips - sc.baseline) / nullif(sc.baseline_sd, 0), 2) AS z_score,
    CASE WHEN sc.trips > sc.baseline THEN 'SPIKE' ELSE 'DROP' END   AS direction
FROM scored AS sc
JOIN dw.dim_zone AS z ON z.zone_sk = sc.pu_zone_sk
WHERE sc.n_other >= 3
  AND abs((sc.trips - sc.baseline) / nullif(sc.baseline_sd, 0)) >= 3
ORDER BY abs((sc.trips - sc.baseline) / nullif(sc.baseline_sd, 0)) DESC
LIMIT 25;
