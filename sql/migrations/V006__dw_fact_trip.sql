/* =============================================================================
   V006 — fact_trip
   -----------------------------------------------------------------------------
   Grain        : one row per completed green-taxi trip.
   Partitioning : RANGE on pickup_date, one partition per month, created on
                  demand by util.fn_ensure_monthly_partition(). A DEFAULT
                  partition exists only as a safety net; DQ rule
                  DEFAULT_PARTITION_EMPTY fails the batch if anything lands there.
   Business key : (pickup_date, trip_hash). pickup_date is part of every unique
                  key because Postgres requires the partition key in them.
   Surrogate    : trip_sk from an explicit sequence (not IDENTITY) so that
                  direct inserts into a child partition also get a key.
   ============================================================================= */

CREATE SEQUENCE dw.fact_trip_sk_seq AS bigint CACHE 1000;

CREATE TABLE dw.fact_trip (
    trip_sk               bigint        NOT NULL DEFAULT nextval('dw.fact_trip_sk_seq'),
    pickup_date           date          NOT NULL,
    trip_hash             uuid          NOT NULL,

    -- dimension keys
    pickup_date_key       integer       NOT NULL,
    pickup_time_key       smallint      NOT NULL,
    dropoff_date_key      integer       NOT NULL,
    dropoff_time_key      smallint      NOT NULL,
    pu_zone_sk            integer       NOT NULL,
    do_zone_sk            integer       NOT NULL,
    vendor_sk             smallint      NOT NULL,
    payment_type_sk       smallint      NOT NULL,
    rate_code_sk          smallint      NOT NULL,
    trip_profile_sk       smallint      NOT NULL,

    -- degenerate / timestamps
    pickup_ts             timestamp     NOT NULL,
    dropoff_ts            timestamp     NOT NULL,

    -- measures (additive unless noted)
    passenger_count       smallint,
    trip_distance_mi      numeric(9, 2),
    trip_duration_sec     integer       NOT NULL,
    fare_amount           numeric(10, 2),
    extra_amount          numeric(10, 2),
    mta_tax_amount        numeric(10, 2),
    tip_amount            numeric(10, 2),
    tolls_amount          numeric(10, 2),
    ehail_fee_amount      numeric(10, 2),
    improvement_surcharge numeric(10, 2),
    congestion_surcharge  numeric(10, 2),
    cbd_congestion_fee    numeric(10, 2),
    total_amount          numeric(10, 2),

    -- flags (non-additive)
    is_refund             boolean       NOT NULL,
    has_dq_warning        boolean       NOT NULL,

    -- lineage
    source_file_id        bigint        NOT NULL,
    run_id                bigint        NOT NULL,
    inserted_at           timestamptz   NOT NULL DEFAULT clock_timestamp(),
    updated_at            timestamptz,

    CONSTRAINT pk_fact_trip               PRIMARY KEY (pickup_date, trip_sk),
    CONSTRAINT uq_fact_trip_business_key  UNIQUE (pickup_date, trip_hash),
    CONSTRAINT fk_fact_trip_pickup_date   FOREIGN KEY (pickup_date_key)  REFERENCES dw.dim_date (date_key),
    CONSTRAINT fk_fact_trip_dropoff_date  FOREIGN KEY (dropoff_date_key) REFERENCES dw.dim_date (date_key),
    CONSTRAINT fk_fact_trip_pickup_time   FOREIGN KEY (pickup_time_key)  REFERENCES dw.dim_time (time_key),
    CONSTRAINT fk_fact_trip_dropoff_time  FOREIGN KEY (dropoff_time_key) REFERENCES dw.dim_time (time_key),
    CONSTRAINT fk_fact_trip_pu_zone       FOREIGN KEY (pu_zone_sk)       REFERENCES dw.dim_zone (zone_sk),
    CONSTRAINT fk_fact_trip_do_zone       FOREIGN KEY (do_zone_sk)       REFERENCES dw.dim_zone (zone_sk),
    CONSTRAINT fk_fact_trip_vendor        FOREIGN KEY (vendor_sk)        REFERENCES dw.dim_vendor (vendor_sk),
    CONSTRAINT fk_fact_trip_payment_type  FOREIGN KEY (payment_type_sk)  REFERENCES dw.dim_payment_type (payment_type_sk),
    CONSTRAINT fk_fact_trip_rate_code     FOREIGN KEY (rate_code_sk)     REFERENCES dw.dim_rate_code (rate_code_sk),
    CONSTRAINT fk_fact_trip_trip_profile  FOREIGN KEY (trip_profile_sk)  REFERENCES dw.dim_trip_profile (trip_profile_sk),
    CONSTRAINT fk_fact_trip_source_file   FOREIGN KEY (source_file_id)   REFERENCES meta.source_file (source_file_id),
    CONSTRAINT ck_fact_trip_pickup_date   CHECK (pickup_date = pickup_ts::date),
    CONSTRAINT ck_fact_trip_duration      CHECK (trip_duration_sec BETWEEN 0 AND 86400)
) PARTITION BY RANGE (pickup_date);

ALTER SEQUENCE dw.fact_trip_sk_seq OWNED BY dw.fact_trip.trip_sk;

CREATE TABLE dw.fact_trip_default PARTITION OF dw.fact_trip DEFAULT;

-- Partitioned indexes: declared once on the parent, cascaded to every child.
-- BRIN on pickup_ts: rows arrive in time order within a month, so a tiny BRIN
-- index gives range pruning inside a partition at a fraction of B-tree size.
CREATE INDEX ix_fact_trip_pickup_ts_brin ON dw.fact_trip USING brin (pickup_ts) WITH (pages_per_range = 32);
CREATE INDEX ix_fact_trip_pu_zone        ON dw.fact_trip (pu_zone_sk, pickup_date);
CREATE INDEX ix_fact_trip_do_zone        ON dw.fact_trip (do_zone_sk, pickup_date);
CREATE INDEX ix_fact_trip_source_file    ON dw.fact_trip (source_file_id);

COMMENT ON TABLE  dw.fact_trip IS 'Green taxi trips. Grain: one completed trip. Range-partitioned monthly on pickup_date.';
COMMENT ON COLUMN dw.fact_trip.trip_hash        IS 'Business key carried from stg (content hash). Used by MERGE for idempotent reloads.';
COMMENT ON COLUMN dw.fact_trip.is_refund        IS 'total_amount < 0. TLC publishes voids/disputes as negative rows; kept so revenue nets correctly.';
COMMENT ON COLUMN dw.fact_trip.has_dq_warning   IS 'True when the staging row carried at least one soft DQ warning.';
COMMENT ON COLUMN dw.fact_trip.source_file_id   IS 'Latest file version that asserted this trip. Superseded-file rows that vanish are deleted on reload.';
