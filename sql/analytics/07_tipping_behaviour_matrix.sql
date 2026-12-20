/* =============================================================================
   07 — Tipping behaviour: day part x borough, with distribution buckets
   -----------------------------------------------------------------------------
   Card payments only (TLC does not capture cash tips). Tip % is tip / fare.
   Techniques: width_bucket histogram, CUBE for every subtotal combination,
   GROUPING() to label subtotal rows, percentile_disc, FILTER-based pivot.
   ============================================================================= */
WITH card_trips AS (
    SELECT
        t.day_part,
        pz.borough,
        f.tip_amount,
        f.fare_amount,
        100.0 * f.tip_amount / f.fare_amount                                 AS tip_pct,
        width_bucket(100.0 * f.tip_amount / f.fare_amount, 0, 40, 4)         AS tip_bucket  -- 0-10,10-20,20-30,30-40, 5 = 40+
    FROM dw.fact_trip         AS f
    JOIN dw.dim_payment_type  AS pt ON pt.payment_type_sk = f.payment_type_sk
    JOIN dw.dim_time          AS t  ON t.time_key = f.pickup_time_key
    JOIN dw.dim_zone          AS pz ON pz.zone_sk = f.pu_zone_sk
    WHERE pt.is_card
      AND NOT f.is_refund
      AND f.fare_amount >= 3
      AND pz.borough IN ('Manhattan', 'Brooklyn', 'Queens', 'Bronx')
)
SELECT
    CASE WHEN grouping(day_part) = 1 THEN '(all day parts)' ELSE day_part END AS day_part,
    CASE WHEN grouping(borough)  = 1 THEN '(all boroughs)'  ELSE borough  END AS borough,
    count(*)                                                                  AS card_trips,
    round(100.0 * sum(tip_amount) / sum(fare_amount), 1)                      AS weighted_tip_pct,
    round(percentile_disc(0.5) WITHIN GROUP (ORDER BY tip_pct)::numeric, 1)   AS median_tip_pct,
    round(100.0 * count(*) FILTER (WHERE tip_amount = 0) / count(*), 1)       AS pct_no_tip,
    round(100.0 * count(*) FILTER (WHERE tip_bucket = 1 AND tip_amount > 0) / count(*), 1) AS "pct_0_10",
    round(100.0 * count(*) FILTER (WHERE tip_bucket = 2) / count(*), 1)       AS "pct_10_20",
    round(100.0 * count(*) FILTER (WHERE tip_bucket = 3) / count(*), 1)       AS "pct_20_30",
    round(100.0 * count(*) FILTER (WHERE tip_bucket >= 4) / count(*), 1)      AS "pct_30_plus"
FROM card_trips
GROUP BY CUBE (day_part, borough)
HAVING count(*) >= 50
ORDER BY grouping(day_part), day_part, grouping(borough), borough;
