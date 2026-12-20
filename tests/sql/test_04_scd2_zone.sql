-- SCD2 behaviour of dw.dim_zone. Mutates the dimension inside a transaction
-- and rolls back, so it is safe to run against a loaded database.
BEGIN;

DO $$
DECLARE
    v_before_current  bigint;
    v_opened          bigint;
    v_closed          bigint;
    v_eff             timestamp := '2030-01-01 00:00:00';
BEGIN
    SELECT count(*) INTO v_before_current FROM dw.dim_zone WHERE is_current AND zone_sk > 0;

    -- 1. no-op reload opens/closes nothing
    CALL etl.sp_load_dim_zone(v_eff, v_opened, v_closed);
    ASSERT v_opened = 0 AND v_closed = 0,
           format('idempotent reload changed the dimension (opened %s, closed %s)', v_opened, v_closed);

    -- 2. attribute change on one zone + one retired zone + one brand-new zone
    UPDATE raw.taxi_zone SET zone = 'Alphabet City (renamed)' WHERE location_id = '4';
    DELETE FROM raw.taxi_zone WHERE location_id = '5';
    INSERT INTO raw.taxi_zone (location_id, borough, zone, service_zone)
    VALUES ('300', 'Manhattan', 'Test Zone', 'Yellow Zone');

    CALL etl.sp_load_dim_zone(v_eff, v_opened, v_closed);
    ASSERT v_opened = 2, format('expected 2 versions opened (changed + new), got %s', v_opened);
    ASSERT v_closed = 2, format('expected 2 versions closed (changed + retired), got %s', v_closed);

    -- changed zone: two versions meeting exactly at v_eff, one current
    ASSERT (SELECT count(*) FROM dw.dim_zone WHERE location_id = 4) = 2, 'zone 4 must have 2 versions';
    ASSERT (SELECT zone_name FROM dw.dim_zone WHERE location_id = 4 AND is_current) = 'Alphabet City (renamed)',
           'zone 4 current version has wrong name';
    ASSERT (SELECT valid_to FROM dw.dim_zone WHERE location_id = 4 AND NOT is_current) = v_eff,
           'zone 4 old version must close at the effective timestamp';

    -- retired zone: no current version
    ASSERT NOT EXISTS (SELECT 1 FROM dw.dim_zone WHERE location_id = 5 AND is_current), 'zone 5 should be retired';

    -- facts keep pointing at the version valid at their pickup time
    ASSERT NOT EXISTS (
        SELECT 1 FROM dw.fact_trip AS f JOIN dw.dim_zone AS z ON z.zone_sk = f.pu_zone_sk
        WHERE z.location_id = 4 AND z.is_current
    ), 'historic facts must not be re-pointed to the new zone version';

    ASSERT (SELECT count(*) FROM dw.dim_zone WHERE is_current AND zone_sk > 0) = v_before_current,
           'current zone count should be unchanged (+1 new, -1 retired)';
END
$$;

-- 3. the exclusion constraint makes overlapping versions impossible
DO $$
BEGIN
    INSERT INTO dw.dim_zone (location_id, borough, zone_name, service_zone, is_airport, attr_hash, valid_from, valid_to)
    VALUES (4, 'Manhattan', 'overlap', 'Yellow Zone', false, md5('x')::uuid, '2029-06-01', '2031-01-01');
    RAISE EXCEPTION 'overlapping SCD2 version was accepted';
EXCEPTION WHEN exclusion_violation THEN
    NULL;  -- expected
END
$$;

ROLLBACK;
