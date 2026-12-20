/* =============================================================================
   V002 — Control plane
   -----------------------------------------------------------------------------
   source_file      one row per distinct (file_name, sha256) ever presented
   etl_run          one row per load attempt of a source file
   etl_step_log     per-step timings / row counts inside a run
   ingest_contract  the column contract between the extractor and raw layer;
                    drives generic, metadata-based type validation in staging
   dq_rule          declarative data-quality rules (SQL returning failed/total)
   dq_result        rule outcomes per run (the DQ audit trail)
   ============================================================================= */

-- -----------------------------------------------------------------------------
-- source_file
-- -----------------------------------------------------------------------------
CREATE TABLE meta.source_file (
    source_file_id  bigint      GENERATED ALWAYS AS IDENTITY,
    dataset         text        NOT NULL,
    file_name       text        NOT NULL,
    file_sha256     char(64)    NOT NULL,
    service_month   date        NOT NULL,
    expected_rows   bigint,
    registered_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_source_file          PRIMARY KEY (source_file_id),
    CONSTRAINT uq_source_file_version  UNIQUE (dataset, file_name, file_sha256),
    CONSTRAINT ck_source_file_month    CHECK (service_month = date_trunc('month', service_month)::date),
    CONSTRAINT ck_source_file_sha      CHECK (file_sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT ck_source_file_rows     CHECK (expected_rows IS NULL OR expected_rows >= 0)
);

COMMENT ON TABLE  meta.source_file IS 'Every distinct physical file version presented to the pipeline. A re-published TLC file (same name, new checksum) is a new row and supersedes earlier versions.';
COMMENT ON COLUMN meta.source_file.file_sha256   IS 'SHA-256 of the upstream artefact; the idempotency key together with file_name.';
COMMENT ON COLUMN meta.source_file.service_month IS 'First day of the month the file is published for. Rows outside it are quarantined.';

-- -----------------------------------------------------------------------------
-- etl_run
-- -----------------------------------------------------------------------------
CREATE TABLE meta.etl_run (
    run_id          bigint      GENERATED ALWAYS AS IDENTITY,
    source_file_id  bigint      NOT NULL,
    status          text        NOT NULL DEFAULT 'RUNNING',
    is_forced       boolean     NOT NULL DEFAULT false,
    started_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    finished_at     timestamptz,
    rows_landed     bigint,
    rows_staged     bigint,
    rows_rejected   bigint,
    rows_inserted   bigint,
    rows_updated    bigint,
    rows_deleted    bigint,
    error_sqlstate  text,
    error_message   text,
    error_context   text,
    CONSTRAINT pk_etl_run          PRIMARY KEY (run_id),
    CONSTRAINT fk_etl_run_file     FOREIGN KEY (source_file_id) REFERENCES meta.source_file (source_file_id),
    CONSTRAINT ck_etl_run_status   CHECK (status IN ('RUNNING', 'SUCCEEDED', 'FAILED', 'SKIPPED')),
    CONSTRAINT ck_etl_run_finished CHECK ((status = 'RUNNING') = (finished_at IS NULL)),
    CONSTRAINT ck_etl_run_error    CHECK (status <> 'FAILED' OR error_message IS NOT NULL)
);

CREATE INDEX ix_etl_run_file_status ON meta.etl_run (source_file_id, status);

-- At most one run may be in flight. Backed up by an advisory lock at runtime;
-- this index makes the invariant hold even if someone bypasses the lock.
CREATE UNIQUE INDEX uq_etl_run_single_running ON meta.etl_run ((true)) WHERE status = 'RUNNING';

COMMENT ON TABLE meta.etl_run IS 'One row per attempt to load a source file. Terminal states: SUCCEEDED, FAILED, SKIPPED (same checksum already loaded).';

-- -----------------------------------------------------------------------------
-- etl_step_log
-- -----------------------------------------------------------------------------
CREATE TABLE meta.etl_step_log (
    step_id        bigint      GENERATED ALWAYS AS IDENTITY,
    run_id         bigint      NOT NULL,
    step_name      text        NOT NULL,
    started_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
    finished_at    timestamptz,
    rows_affected  bigint,
    detail         jsonb,
    duration_ms    numeric(12, 1) GENERATED ALWAYS AS
                   (round(extract(epoch FROM (finished_at - started_at)) * 1000, 1)) STORED,
    CONSTRAINT pk_etl_step_log     PRIMARY KEY (step_id),
    CONSTRAINT fk_etl_step_log_run FOREIGN KEY (run_id) REFERENCES meta.etl_run (run_id) ON DELETE CASCADE
);

CREATE INDEX ix_etl_step_log_run ON meta.etl_step_log (run_id);

COMMENT ON TABLE meta.etl_step_log IS 'Step-level telemetry. Written inside the batch transaction: a failed run keeps only its run-level error (see ADR-0004).';

-- -----------------------------------------------------------------------------
-- ingest_contract
-- -----------------------------------------------------------------------------
CREATE TABLE meta.ingest_contract (
    dataset           text     NOT NULL,
    ordinal_position  smallint NOT NULL,
    column_name       text     NOT NULL,
    source_column     text     NOT NULL,
    target_type       text     NOT NULL,
    is_required       boolean  NOT NULL DEFAULT false,
    description       text     NOT NULL,
    CONSTRAINT pk_ingest_contract        PRIMARY KEY (dataset, column_name),
    CONSTRAINT uq_ingest_contract_ordinal UNIQUE (dataset, ordinal_position),
    CONSTRAINT ck_ingest_contract_name   CHECK (column_name ~ '^[a-z][a-z0-9_]*$')
);

COMMENT ON TABLE  meta.ingest_contract IS 'Column contract for each landed dataset. Staging validates every raw value against target_type with pg_input_is_valid(), so adding a column is a data change, not a code change.';
COMMENT ON COLUMN meta.ingest_contract.target_type IS 'Any type literal accepted by pg_input_is_valid(), including typmods, e.g. numeric(10,2), varchar(1).';

INSERT INTO meta.ingest_contract (dataset, ordinal_position, column_name, source_column, target_type, is_required, description)
VALUES
    ('green_trip',  1, 'vendor_id',             'VendorID',              'smallint',      false, 'TPEP/LPEP provider code'),
    ('green_trip',  2, 'pickup_datetime',       'lpep_pickup_datetime',  'timestamp',     true,  'Meter engaged (local NYC wall-clock time)'),
    ('green_trip',  3, 'dropoff_datetime',      'lpep_dropoff_datetime', 'timestamp',     true,  'Meter disengaged (local NYC wall-clock time)'),
    ('green_trip',  4, 'store_and_fwd_flag',    'store_and_fwd_flag',    'varchar(1)',    false, 'Y = trip record held in vehicle memory before send'),
    ('green_trip',  5, 'rate_code_id',          'RatecodeID',            'smallint',      false, 'Final rate code in effect at end of trip'),
    ('green_trip',  6, 'pu_location_id',        'PULocationID',          'smallint',      false, 'TLC taxi zone where the meter was engaged'),
    ('green_trip',  7, 'do_location_id',        'DOLocationID',          'smallint',      false, 'TLC taxi zone where the meter was disengaged'),
    ('green_trip',  8, 'passenger_count',       'passenger_count',       'smallint',      false, 'Driver-entered passenger count'),
    ('green_trip',  9, 'trip_distance',         'trip_distance',         'numeric(9,2)',  false, 'Elapsed trip distance in miles (taximeter)'),
    ('green_trip', 10, 'fare_amount',           'fare_amount',           'numeric(10,2)', false, 'Time-and-distance fare'),
    ('green_trip', 11, 'extra',                 'extra',                 'numeric(10,2)', false, 'Miscellaneous extras and surcharges'),
    ('green_trip', 12, 'mta_tax',               'mta_tax',               'numeric(10,2)', false, 'MTA tax triggered by metered rate'),
    ('green_trip', 13, 'tip_amount',            'tip_amount',            'numeric(10,2)', false, 'Tip; populated for card payments only'),
    ('green_trip', 14, 'tolls_amount',          'tolls_amount',          'numeric(10,2)', false, 'Tolls paid in trip'),
    ('green_trip', 15, 'ehail_fee',             'ehail_fee',             'numeric(10,2)', false, 'E-hail fee (legacy, mostly null)'),
    ('green_trip', 16, 'improvement_surcharge', 'improvement_surcharge', 'numeric(10,2)', false, 'Improvement surcharge'),
    ('green_trip', 17, 'total_amount',          'total_amount',          'numeric(10,2)', false, 'Total charged to passengers, excluding cash tips'),
    ('green_trip', 18, 'payment_type',          'payment_type',          'smallint',      false, 'How the passenger paid'),
    ('green_trip', 19, 'trip_type',             'trip_type',             'smallint',      false, '1 = street-hail, 2 = dispatch'),
    ('green_trip', 20, 'congestion_surcharge',  'congestion_surcharge',  'numeric(10,2)', false, 'NYS congestion surcharge'),
    ('green_trip', 21, 'cbd_congestion_fee',    'cbd_congestion_fee',    'numeric(10,2)', false, 'MTA CBD congestion-pricing fee (from Jan 2025; null before)');

-- -----------------------------------------------------------------------------
-- dq_rule / dq_result
-- -----------------------------------------------------------------------------
CREATE TABLE meta.dq_rule (
    rule_code      text          NOT NULL,
    description    text          NOT NULL,
    layer          text          NOT NULL,
    severity       text          NOT NULL,
    threshold_pct  numeric(7, 4) NOT NULL DEFAULT 0,
    check_sql      text          NOT NULL,
    is_active      boolean       NOT NULL DEFAULT true,
    updated_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_dq_rule           PRIMARY KEY (rule_code),
    CONSTRAINT ck_dq_rule_code      CHECK (rule_code ~ '^[A-Z][A-Z0-9_]*$'),
    CONSTRAINT ck_dq_rule_layer     CHECK (layer IN ('raw', 'stg', 'dw', 'mart', 'meta')),
    CONSTRAINT ck_dq_rule_severity  CHECK (severity IN ('ERROR', 'WARN')),
    CONSTRAINT ck_dq_rule_threshold CHECK (threshold_pct BETWEEN 0 AND 100),
    CONSTRAINT ck_dq_rule_sql_param CHECK (check_sql LIKE '%$1%')
);

COMMENT ON TABLE  meta.dq_rule IS 'Declarative DQ rules. check_sql receives run_id as $1 and must return exactly one row: (failed_rows bigint, total_rows bigint).';
COMMENT ON COLUMN meta.dq_rule.severity      IS 'ERROR breaches fail the batch (nothing is published). WARN breaches are recorded and raised as warnings.';
COMMENT ON COLUMN meta.dq_rule.threshold_pct IS 'Maximum tolerated failed/total percentage. 0 means zero tolerance.';

CREATE TABLE meta.dq_result (
    run_id         bigint        NOT NULL,
    rule_code      text          NOT NULL,
    severity       text          NOT NULL,
    failed_rows    bigint        NOT NULL,
    total_rows     bigint        NOT NULL,
    failed_pct     numeric(9, 4) NOT NULL,
    threshold_pct  numeric(7, 4) NOT NULL,
    passed         boolean       NOT NULL,
    checked_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_dq_result      PRIMARY KEY (run_id, rule_code),
    CONSTRAINT fk_dq_result_run  FOREIGN KEY (run_id)    REFERENCES meta.etl_run (run_id) ON DELETE CASCADE,
    CONSTRAINT fk_dq_result_rule FOREIGN KEY (rule_code) REFERENCES meta.dq_rule (rule_code)
);

COMMENT ON TABLE meta.dq_result IS 'Outcome of every active rule for every run, including runs whose ERROR rules rolled the batch back.';
