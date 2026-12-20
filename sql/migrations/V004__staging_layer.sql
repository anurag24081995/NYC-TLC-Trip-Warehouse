/* =============================================================================
   V004 — Staging (silver) layer
   -----------------------------------------------------------------------------
   stg.green_trip         rows that passed every hard rule, strongly typed,
                          with a content hash used as the business key
   stg.green_trip_reject  quarantine: original record (jsonb) + reason codes
   Invariant (enforced by DQ rule RECON_RAW_TO_STG):
       count(raw) = count(stg) + count(reject)   for every source file
   ============================================================================= */

CREATE TABLE stg.green_trip (
    source_file_id         bigint        NOT NULL,
    source_row_num         bigint        NOT NULL,
    run_id                 bigint        NOT NULL,
    trip_hash              uuid          NOT NULL,
    vendor_id              smallint,
    pickup_ts              timestamp     NOT NULL,
    dropoff_ts             timestamp     NOT NULL,
    store_and_fwd_flag     char(1),
    rate_code_id           smallint,
    pu_location_id         smallint,
    do_location_id         smallint,
    passenger_count        smallint,
    trip_distance          numeric(9, 2),
    fare_amount            numeric(10, 2),
    extra                  numeric(10, 2),
    mta_tax                numeric(10, 2),
    tip_amount             numeric(10, 2),
    tolls_amount           numeric(10, 2),
    ehail_fee              numeric(10, 2),
    improvement_surcharge  numeric(10, 2),
    total_amount           numeric(10, 2),
    payment_type           smallint,
    trip_type              smallint,
    congestion_surcharge   numeric(10, 2),
    cbd_congestion_fee     numeric(10, 2),
    dq_warnings            text[]        NOT NULL DEFAULT '{}',
    staged_at              timestamptz   NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_stg_green_trip          PRIMARY KEY (source_file_id, source_row_num),
    CONSTRAINT uq_stg_green_trip_hash     UNIQUE (source_file_id, trip_hash),
    CONSTRAINT fk_stg_green_trip_run      FOREIGN KEY (run_id) REFERENCES meta.etl_run (run_id),
    CONSTRAINT ck_stg_green_trip_duration CHECK (dropoff_ts >= pickup_ts
                                                 AND dropoff_ts - pickup_ts <= interval '24 hours'),
    CONSTRAINT ck_stg_green_trip_flag     CHECK (store_and_fwd_flag IN ('Y', 'N'))
);

CREATE INDEX ix_stg_green_trip_run ON stg.green_trip (run_id);

COMMENT ON TABLE  stg.green_trip IS 'Silver trip rows: typed, validated, de-duplicated within the file. Soft issues are kept and flagged in dq_warnings.';
COMMENT ON COLUMN stg.green_trip.trip_hash   IS 'md5 of the canonical typed record cast to uuid. TLC publishes no trip id; this is the business key.';
COMMENT ON COLUMN stg.green_trip.pickup_ts   IS 'Local America/New_York wall-clock time as published by TLC (timestamp without time zone by design; see ADR-0003).';
COMMENT ON COLUMN stg.green_trip.dq_warnings IS 'Soft data-quality flags (row kept): NEGATIVE_TOTAL, ZERO_DISTANCE, IMPLAUSIBLE_SPEED, TOTAL_COMPONENT_MISMATCH, MISSING_PASSENGER_COUNT, MISSING_PAYMENT_TYPE.';

CREATE TABLE stg.green_trip_reject (
    source_file_id   bigint      NOT NULL,
    source_row_num   bigint      NOT NULL,
    run_id           bigint      NOT NULL,
    reject_reasons   text[]      NOT NULL,
    raw_record       jsonb       NOT NULL,
    rejected_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_stg_green_trip_reject      PRIMARY KEY (source_file_id, source_row_num),
    CONSTRAINT fk_stg_green_trip_reject_run  FOREIGN KEY (run_id) REFERENCES meta.etl_run (run_id),
    CONSTRAINT ck_stg_green_trip_reject_why  CHECK (cardinality(reject_reasons) > 0)
);

CREATE INDEX ix_stg_green_trip_reject_run     ON stg.green_trip_reject (run_id);
CREATE INDEX ix_stg_green_trip_reject_reasons ON stg.green_trip_reject USING gin (reject_reasons);

COMMENT ON TABLE stg.green_trip_reject IS 'Quarantine. Hard-rule failures with the untouched raw record for triage/replay. Reasons: MALFORMED:<column>, MISSING_PICKUP_TS, MISSING_DROPOFF_TS, NEGATIVE_DURATION, DURATION_GT_24H, OUT_OF_SERVICE_PERIOD, DUPLICATE_IN_FILE.';
