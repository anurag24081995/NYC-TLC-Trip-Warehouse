/* =============================================================================
   S01 — reference dimensions (idempotent, Type 1)
   Source: NYC TLC "Data Dictionary – LPEP Trip Records" (green taxi).
   ============================================================================= */

-- Unknown members first: every FK in dw.fact_trip can fall back to -1.
INSERT INTO dw.dim_zone (zone_sk, location_id, borough, zone_name, service_zone, is_airport, attr_hash, valid_from, valid_to)
OVERRIDING SYSTEM VALUE
VALUES (-1, -1, 'Unknown', 'Unknown', 'N/A', false, md5('unknown')::uuid, '-infinity', 'infinity')
ON CONFLICT (zone_sk) DO NOTHING;

MERGE INTO dw.dim_vendor AS t
USING (VALUES
    (-1::smallint, NULL::smallint, 'Unknown'),
    ( 1, 1, 'Creative Mobile Technologies, LLC'),
    ( 2, 2, 'Curb Mobility, LLC'),
    ( 6, 6, 'Myle Technologies Inc'),
    ( 7, 7, 'Helix')
) AS s (vendor_sk, vendor_id, vendor_name)
ON t.vendor_sk = s.vendor_sk
WHEN MATCHED AND t.vendor_name IS DISTINCT FROM s.vendor_name THEN
    UPDATE SET vendor_name = s.vendor_name
WHEN NOT MATCHED THEN
    INSERT (vendor_sk, vendor_id, vendor_name) VALUES (s.vendor_sk, s.vendor_id, s.vendor_name);

MERGE INTO dw.dim_payment_type AS t
USING (VALUES
    (-1::smallint, NULL::smallint, 'Unknown',         false),
    ( 0, 0, 'Flex Fare trip',  false),
    ( 1, 1, 'Credit card',     true),
    ( 2, 2, 'Cash',            false),
    ( 3, 3, 'No charge',       false),
    ( 4, 4, 'Dispute',         false),
    ( 5, 5, 'Unknown (coded)', false),
    ( 6, 6, 'Voided trip',     false)
) AS s (payment_type_sk, payment_type_id, payment_type_name, is_card)
ON t.payment_type_sk = s.payment_type_sk
WHEN MATCHED AND (t.payment_type_name, t.is_card) IS DISTINCT FROM (s.payment_type_name, s.is_card) THEN
    UPDATE SET payment_type_name = s.payment_type_name, is_card = s.is_card
WHEN NOT MATCHED THEN
    INSERT (payment_type_sk, payment_type_id, payment_type_name, is_card)
    VALUES (s.payment_type_sk, s.payment_type_id, s.payment_type_name, s.is_card);

MERGE INTO dw.dim_rate_code AS t
USING (VALUES
    (-1::smallint, NULL::smallint, 'Unknown',               false),
    ( 1,  1, 'Standard rate',         false),
    ( 2,  2, 'JFK',                   true),
    ( 3,  3, 'Newark',                false),
    ( 4,  4, 'Nassau or Westchester', false),
    ( 5,  5, 'Negotiated fare',       true),
    ( 6,  6, 'Group ride',            false),
    (99, 99, 'Null/unknown (coded)',  false)
) AS s (rate_code_sk, rate_code_id, rate_code_name, is_flat_rate)
ON t.rate_code_sk = s.rate_code_sk
WHEN MATCHED AND (t.rate_code_name, t.is_flat_rate) IS DISTINCT FROM (s.rate_code_name, s.is_flat_rate) THEN
    UPDATE SET rate_code_name = s.rate_code_name, is_flat_rate = s.is_flat_rate
WHEN NOT MATCHED THEN
    INSERT (rate_code_sk, rate_code_id, rate_code_name, is_flat_rate)
    VALUES (s.rate_code_sk, s.rate_code_id, s.rate_code_name, s.is_flat_rate);

-- Junk dimension: full cartesian product of the flag domains (incl. NULL),
-- keyed deterministically so keys are stable across environments.
MERGE INTO dw.dim_trip_profile AS t
USING (
    SELECT
        (row_number() OVER (ORDER BY tt.ord, sf.ord))::smallint AS trip_profile_sk,
        tt.code  AS trip_type_code,
        tt.name  AS trip_type_name,
        sf.flag  AS store_and_fwd_flag,
        sf.descr AS store_and_fwd_desc
    FROM (VALUES (1, 1::smallint, 'Street-hail'), (2, 2, 'Dispatch'), (3, NULL, 'Not recorded')) AS tt (ord, code, name)
    CROSS JOIN (VALUES (1, 'N'::char(1), 'Sent live'), (2, 'Y', 'Store and forward'), (3, NULL, 'Not recorded')) AS sf (ord, flag, descr)
    UNION ALL
    SELECT -1, -1, 'Unknown', NULL, 'Unknown'
) AS s
ON t.trip_profile_sk = s.trip_profile_sk
WHEN MATCHED AND (t.trip_type_name, t.store_and_fwd_desc) IS DISTINCT FROM (s.trip_type_name, s.store_and_fwd_desc) THEN
    UPDATE SET trip_type_name = s.trip_type_name, store_and_fwd_desc = s.store_and_fwd_desc
WHEN NOT MATCHED THEN
    INSERT (trip_profile_sk, trip_type_code, trip_type_name, store_and_fwd_flag, store_and_fwd_desc)
    VALUES (s.trip_profile_sk, s.trip_type_code, s.trip_type_name, s.store_and_fwd_flag, s.store_and_fwd_desc);
