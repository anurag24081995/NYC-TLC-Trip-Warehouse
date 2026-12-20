/* =============================================================================
   02 — Top-N origin/destination zone pairs per pickup borough
   -----------------------------------------------------------------------------
   Techniques: LATERAL top-N-per-group (lets the planner stop after N rows per
   borough instead of ranking everything), share-of-total with window SUM,
   percentile_cont for robust medians (TLC distance has odometer outliers).
   ============================================================================= */
WITH route AS (
    SELECT
        pz.borough                                         AS pickup_borough,
        pz.zone_name                                       AS pickup_zone,
        dz.zone_name                                       AS dropoff_zone,
        count(*)                                           AS trips,
        round(percentile_cont(0.5) WITHIN GROUP (ORDER BY f.trip_distance_mi)::numeric, 2) AS median_miles,
        round((percentile_cont(0.5) WITHIN GROUP (ORDER BY f.trip_duration_sec) / 60)::numeric, 1) AS median_minutes,
        round(avg(f.total_amount), 2)                      AS avg_ticket
    FROM dw.fact_trip AS f
    JOIN dw.dim_zone  AS pz ON pz.zone_sk = f.pu_zone_sk
    JOIN dw.dim_zone  AS dz ON dz.zone_sk = f.do_zone_sk
    WHERE NOT f.is_refund
      AND pz.zone_sk > 0 AND dz.zone_sk > 0
    GROUP BY pz.borough, pz.zone_name, dz.zone_name
),
borough AS (
    SELECT pickup_borough, sum(trips) AS borough_trips
    FROM route
    GROUP BY pickup_borough
)
SELECT
    b.pickup_borough,
    b.borough_trips,
    t.route_rank,
    t.pickup_zone || '  ->  ' || t.dropoff_zone            AS route,
    t.trips,
    round(100.0 * t.trips / b.borough_trips, 2)             AS pct_of_borough,
    t.median_miles,
    t.median_minutes,
    t.avg_ticket
FROM borough AS b
CROSS JOIN LATERAL (
    SELECT r.*, row_number() OVER (ORDER BY r.trips DESC, r.pickup_zone, r.dropoff_zone) AS route_rank
    FROM route AS r
    WHERE r.pickup_borough = b.pickup_borough
    ORDER BY r.trips DESC, r.pickup_zone, r.dropoff_zone
    LIMIT 5
) AS t
ORDER BY b.borough_trips DESC, t.route_rank;
