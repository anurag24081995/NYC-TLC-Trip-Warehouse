/* =============================================================================
   08 — Airport trip economics and driver yield
   -----------------------------------------------------------------------------
   Compares airport vs. non-airport trips on yield per mile and per hour, and
   on how the yield changes across the day. Uses the is_airport attribute of
   the SCD2 zone version that was valid at pickup time.
   Techniques: role-playing dimension (pickup/dropoff zone), GROUPING SETS,
   ratio-of-sums (not avg-of-ratios) for correct weighted yields, FILTER pivot.
   ============================================================================= */
WITH trip AS (
    SELECT
        CASE
            WHEN pz.is_airport AND dz.is_airport THEN 'airport <-> airport'
            WHEN pz.is_airport                   THEN 'from airport'
            WHEN dz.is_airport                   THEN 'to airport'
            ELSE 'non-airport'
        END                         AS segment,
        t.day_part,
        f.total_amount,
        f.tip_amount,
        f.trip_distance_mi,
        f.trip_duration_sec
    FROM dw.fact_trip AS f
    JOIN dw.dim_zone  AS pz ON pz.zone_sk = f.pu_zone_sk
    JOIN dw.dim_zone  AS dz ON dz.zone_sk = f.do_zone_sk
    JOIN dw.dim_time  AS t  ON t.time_key = f.pickup_time_key
    WHERE NOT f.is_refund
      AND f.trip_duration_sec >= 60
      AND f.trip_distance_mi > 0
      -- odometer faults (e.g. 30+ mi recorded inside one zone) dominate any
      -- ratio-of-sums; exclude physically implausible average speeds
      AND f.trip_distance_mi / (f.trip_duration_sec / 3600.0) <= 80
)
SELECT
    segment,
    coalesce(day_part, '(all)')                                                 AS day_part,
    count(*)                                                                    AS trips,
    round(avg(total_amount), 2)                                                 AS avg_ticket,
    round(sum(total_amount) / sum(trip_distance_mi), 2)                         AS revenue_per_mile,
    round(sum(total_amount) / (sum(trip_duration_sec) / 3600.0), 2)             AS revenue_per_hour,
    round(sum(trip_distance_mi) / (sum(trip_duration_sec) / 3600.0), 1)         AS avg_speed_mph,
    round(100.0 * count(*) / sum(count(*)) OVER (PARTITION BY grouping(day_part), day_part), 2) AS pct_of_period_trips
FROM trip
GROUP BY GROUPING SETS ((segment), (segment, day_part))
ORDER BY segment, grouping(day_part) DESC, day_part;
