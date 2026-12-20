-- Serving marts reconcile to the fact table.
DO $$
DECLARE
    v_fact_trips bigint;
BEGIN
    SELECT count(*) INTO v_fact_trips FROM dw.fact_trip;

    ASSERT (SELECT sum(trips) FROM mart.mv_daily_borough_kpi WHERE is_total) = v_fact_trips,
           'mv_daily_borough_kpi ALL rows do not sum to fact';

    -- GROUPING SETS: per-day borough detail sums to that day's ALL row
    ASSERT NOT EXISTS (
        SELECT 1
        FROM mart.mv_daily_borough_kpi AS t
        JOIN (SELECT pickup_date, sum(trips) AS trips, sum(gross_revenue) AS rev
                FROM mart.mv_daily_borough_kpi WHERE NOT is_total GROUP BY pickup_date) AS d
          USING (pickup_date)
        WHERE t.is_total AND (t.trips <> d.trips OR t.gross_revenue <> d.rev)
    ), 'borough detail does not roll up to daily ALL';

    ASSERT (SELECT sum(total_trips) FROM mart.mv_zone_hourly_profile)
         = (SELECT count(*) FROM dw.fact_trip AS f JOIN dw.dim_zone AS z ON z.zone_sk = f.pu_zone_sk
             WHERE EXISTS (SELECT 1 FROM dw.dim_zone c WHERE c.location_id = z.location_id AND c.is_current)),
           'mv_zone_hourly_profile does not reconcile to fact';

    ASSERT NOT EXISTS (
        SELECT location_id FROM mart.mv_zone_hourly_profile
        GROUP BY location_id HAVING abs(sum(pct_of_zone_trips) - 100) > 0.1
    ), 'zone hourly shares do not sum to 100%';

    ASSERT NOT EXISTS (
        SELECT 1 FROM mart.v_monthly_od_flow
        GROUP BY year_month, pickup_borough HAVING abs(sum(pct_of_outbound) - 100) > 0.1
    ), 'OD outbound shares do not sum to 100%';

    ASSERT (SELECT trips FROM mart.v_payment_mix WHERE grouping_level = 3) = v_fact_trips,
           'payment mix grand total does not match fact';
END
$$;
