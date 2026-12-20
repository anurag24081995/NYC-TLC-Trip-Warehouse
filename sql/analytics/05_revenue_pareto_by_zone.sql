/* =============================================================================
   05 — Revenue concentration (Pareto / ABC classification) by pickup zone
   -----------------------------------------------------------------------------
   How many zones produce 80% of revenue? Classic ABC split:
   A = first 80% of cumulative revenue, B = next 15%, C = tail.
   Techniques: running SUM with explicit ROWS frame (deterministic with ties),
   cumulative share, CASE classification, ROLLUP summary in the same query.
   ============================================================================= */
WITH zone_rev AS (
    SELECT
        z.location_id,
        z.borough,
        z.zone_name,
        count(*)            AS trips,
        sum(f.total_amount) AS revenue
    FROM dw.fact_trip AS f
    JOIN dw.dim_zone  AS z ON z.zone_sk = f.pu_zone_sk
    WHERE z.zone_sk > 0
    GROUP BY z.location_id, z.borough, z.zone_name
),
ranked AS (
    SELECT
        zr.*,
        row_number() OVER (ORDER BY zr.revenue DESC, zr.location_id) AS revenue_rank,
        sum(zr.revenue) OVER (ORDER BY zr.revenue DESC, zr.location_id
                              ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
          / sum(zr.revenue) OVER ()                                    AS cum_share,
        count(*) OVER ()                                                AS zone_count
    FROM zone_rev AS zr
),
classified AS (
    SELECT
        r.*,
        CASE
            -- a zone is "A" if the cumulative share *before* it is under 80%
            WHEN r.cum_share - r.revenue / sum(r.revenue) OVER () < 0.80 THEN 'A'
            WHEN r.cum_share - r.revenue / sum(r.revenue) OVER () < 0.95 THEN 'B'
            ELSE 'C'
        END AS abc_class
    FROM ranked AS r
)
SELECT
    coalesce(abc_class, 'TOTAL')                         AS abc_class,
    count(*)                                             AS zones,
    round(100.0 * count(*) / max(zone_count), 1)         AS pct_of_zones,
    sum(trips)                                           AS trips,
    round(sum(revenue), 0)                               AS revenue,
    round(100.0 * sum(revenue) / (SELECT sum(revenue) FROM zone_rev), 1) AS pct_of_revenue,
    string_agg(zone_name, ', ' ORDER BY revenue_rank) FILTER (WHERE revenue_rank <= 5) AS top_zones
FROM classified
GROUP BY ROLLUP (abc_class)
ORDER BY abc_class NULLS LAST;
