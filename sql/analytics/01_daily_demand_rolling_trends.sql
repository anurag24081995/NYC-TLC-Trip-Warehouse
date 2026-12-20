/* =============================================================================
   01 — Daily demand with rolling trend, week-over-week and month-to-date
   -----------------------------------------------------------------------------
   Techniques: window frames (ROWS vs RANGE), LAG with offset, running totals
   partitioned by month, named WINDOW clauses, calendar-dimension join so that
   days with zero trips would still appear (LEFT JOIN from the date spine).
   ============================================================================= */
WITH daily AS (
    SELECT
        d.full_date,
        d.day_name,
        d.is_business_day,
        d.holiday_name,
        count(f.trip_sk)                AS trips,
        coalesce(sum(f.total_amount), 0) AS gross_revenue
    FROM dw.dim_date AS d
    LEFT JOIN dw.fact_trip AS f
           ON f.pickup_date_key = d.date_key
    WHERE d.full_date BETWEEN (SELECT min(pickup_date) FROM dw.fact_trip)
                          AND (SELECT max(pickup_date) FROM dw.fact_trip)
    GROUP BY d.full_date, d.day_name, d.is_business_day, d.holiday_name
)
SELECT
    full_date,
    day_name,
    coalesce(holiday_name, '')                                            AS holiday,
    trips,
    round(avg(trips) OVER w7, 1)                                          AS trips_7d_avg,
    -- RANGE frame is calendar-aware: robust even if a date were missing
    round(avg(trips) OVER (ORDER BY full_date
                           RANGE BETWEEN INTERVAL '27 days' PRECEDING AND CURRENT ROW), 1) AS trips_28d_avg,
    lag(trips, 7) OVER (ORDER BY full_date)                               AS trips_same_day_last_week,
    round(100.0 * (trips - lag(trips, 7) OVER (ORDER BY full_date))
                / nullif(lag(trips, 7) OVER (ORDER BY full_date), 0), 1)  AS wow_pct,
    sum(gross_revenue) OVER (PARTITION BY date_trunc('month', full_date)
                             ORDER BY full_date)                          AS revenue_mtd,
    round(trips / avg(trips) FILTER (WHERE is_business_day) OVER (PARTITION BY date_trunc('month', full_date)), 2)
                                                                          AS index_vs_avg_business_day
FROM daily
WINDOW w7 AS (ORDER BY full_date ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)
ORDER BY full_date;
