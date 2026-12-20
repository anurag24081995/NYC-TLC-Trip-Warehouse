/* =============================================================================
   06 — Fare model: linear regression of fare on distance + residual outliers
   -----------------------------------------------------------------------------
   Fits fare = intercept + slope * miles per rate code with SQL's built-in
   regression aggregates, then flags trips whose residual sits outside
   Tukey fences (Q1 - 3*IQR, Q3 + 3*IQR) for their rate code.
   Techniques: regr_slope/regr_intercept/regr_r2/regr_count, ordered-set
   aggregates (percentile_cont with array input), CROSS JOIN LATERAL scoring.
   ============================================================================= */
WITH base AS (
    SELECT f.trip_sk, f.pickup_ts, rc.rate_code_name, f.rate_code_sk,
           f.trip_distance_mi::float8 AS miles,
           f.fare_amount::float8      AS fare,
           f.trip_duration_sec
    FROM dw.fact_trip      AS f
    JOIN dw.dim_rate_code  AS rc ON rc.rate_code_sk = f.rate_code_sk
    WHERE NOT f.is_refund
      AND NOT rc.is_flat_rate
      AND f.trip_distance_mi BETWEEN 0.1 AND 60
      AND f.fare_amount > 0
),
model AS (
    SELECT
        rate_code_sk,
        rate_code_name,
        regr_count(fare, miles)               AS n,
        regr_intercept(fare, miles)           AS intercept,
        regr_slope(fare, miles)               AS per_mile,
        regr_r2(fare, miles)                  AS r2
    FROM base
    GROUP BY rate_code_sk, rate_code_name
    HAVING regr_count(fare, miles) >= 100
),
residuals AS (
    SELECT b.*, m.intercept, m.per_mile, b.fare - (m.intercept + m.per_mile * b.miles) AS residual
    FROM base AS b
    JOIN model AS m USING (rate_code_sk)
),
fences AS (
    SELECT rate_code_sk,
           q[1] - 3 * (q[2] - q[1]) AS lower_fence,
           q[2] + 3 * (q[2] - q[1]) AS upper_fence
    FROM (
        SELECT rate_code_sk, percentile_cont(ARRAY[0.25, 0.75]) WITHIN GROUP (ORDER BY residual) AS q
        FROM residuals
        GROUP BY rate_code_sk
    ) AS x
)
SELECT
    m.rate_code_name,
    m.n                                        AS trips_fitted,
    round(m.intercept::numeric, 2)             AS base_fare,
    round(m.per_mile::numeric, 2)              AS fare_per_mile,
    round(m.r2::numeric, 3)                    AS r_squared,
    o.outliers,
    round(100.0 * o.outliers / m.n, 2)         AS outlier_pct,
    o.worst_examples
FROM model AS m
CROSS JOIN LATERAL (
    SELECT count(*) AS outliers,
           string_agg(format('%s mi -> $%s', round(r.miles::numeric, 1), round(r.fare::numeric, 2)), '; '
                      ORDER BY abs(r.residual) DESC) FILTER (WHERE r.rn <= 3) AS worst_examples
    FROM (
        SELECT r.*, row_number() OVER (ORDER BY abs(r.residual) DESC) AS rn
        FROM residuals AS r
        JOIN fences    AS fe USING (rate_code_sk)
        WHERE r.rate_code_sk = m.rate_code_sk
          AND (r.residual < fe.lower_fence OR r.residual > fe.upper_fence)
    ) AS r
) AS o
ORDER BY m.n DESC;
