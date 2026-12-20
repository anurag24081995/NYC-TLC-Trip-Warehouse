/* =============================================================================
   04 — Longest demand-growth streaks per borough (gaps and islands)
   -----------------------------------------------------------------------------
   A "streak" is a run of consecutive days on which a borough's trips grew vs.
   the same weekday one week earlier (removes the weekly cycle).
   Island id = row_number over all days - row_number over growth days; it is
   constant across each unbroken run of growth days.
   ============================================================================= */
WITH daily AS (
    SELECT pz.borough, f.pickup_date, count(*) AS trips
    FROM dw.fact_trip AS f
    JOIN dw.dim_zone  AS pz ON pz.zone_sk = f.pu_zone_sk
    WHERE pz.borough NOT IN ('Unknown', 'N/A', 'EWR')
    GROUP BY pz.borough, f.pickup_date
),
wow AS (
    SELECT
        cur.borough,
        cur.pickup_date,
        cur.trips,
        prev.trips AS trips_week_before,
        cur.trips > prev.trips AS is_growth
    FROM daily AS cur
    JOIN daily AS prev
      ON prev.borough     = cur.borough
     AND prev.pickup_date = cur.pickup_date - 7
),
islands AS (
    SELECT
        w.*,
        row_number() OVER (PARTITION BY w.borough ORDER BY w.pickup_date)
      - row_number() OVER (PARTITION BY w.borough, w.is_growth ORDER BY w.pickup_date) AS island_id
    FROM wow AS w
),
streaks AS (
    SELECT
        borough,
        min(pickup_date)                         AS streak_start,
        max(pickup_date)                         AS streak_end,
        count(*)                                 AS streak_days,
        sum(trips)                               AS trips_in_streak,
        round(100.0 * (sum(trips) - sum(trips_week_before)) / sum(trips_week_before), 1) AS uplift_pct
    FROM islands
    WHERE is_growth
    GROUP BY borough, island_id
)
SELECT *
FROM (
    SELECT s.*, rank() OVER (PARTITION BY s.borough ORDER BY s.streak_days DESC, s.uplift_pct DESC) AS rnk
    FROM streaks AS s
) AS ranked
WHERE rnk <= 3
ORDER BY borough, rnk;
