# Data Dictionary

> Generated from the PostgreSQL catalog by `sql/tools/generate_data_dictionary.sql`.
> Do not edit by hand: change the `COMMENT ON` in a migration and run `./scripts/pipeline.sh docs`.


## Schema `raw`

Bronze. Source rows exactly as delivered (all TEXT) plus lineage columns. Never updated.

### `raw.green_trip` (table)

Bronze copy of NYC TLC green taxi trip records, one row per CSV line, values untouched. Column names follow meta.ingest_contract.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `source_file_id` | bigint | NOT NULL | PK, FK |  |
| `source_row_num` | bigint | NOT NULL | PK | 1-based physical line number in the landed file (header excluded); with source_file_id gives full lineage. |
| `vendor_id` | text |  |  | TPEP/LPEP provider code |
| `pickup_datetime` | text |  |  | Meter engaged (local NYC wall-clock time) |
| `dropoff_datetime` | text |  |  | Meter disengaged (local NYC wall-clock time) |
| `store_and_fwd_flag` | text |  |  | Y = trip record held in vehicle memory before send |
| `rate_code_id` | text |  |  | Final rate code in effect at end of trip |
| `pu_location_id` | text |  |  | TLC taxi zone where the meter was engaged |
| `do_location_id` | text |  |  | TLC taxi zone where the meter was disengaged |
| `passenger_count` | text |  |  | Driver-entered passenger count |
| `trip_distance` | text |  |  | Elapsed trip distance in miles (taximeter) |
| `fare_amount` | text |  |  | Time-and-distance fare |
| `extra` | text |  |  | Miscellaneous extras and surcharges |
| `mta_tax` | text |  |  | MTA tax triggered by metered rate |
| `tip_amount` | text |  |  | Tip; populated for card payments only |
| `tolls_amount` | text |  |  | Tolls paid in trip |
| `ehail_fee` | text |  |  | E-hail fee (legacy, mostly null) |
| `improvement_surcharge` | text |  |  | Improvement surcharge |
| `total_amount` | text |  |  | Total charged to passengers, excluding cash tips |
| `payment_type` | text |  |  | How the passenger paid |
| `trip_type` | text |  |  | 1 = street-hail, 2 = dispatch |
| `congestion_surcharge` | text |  |  | NYS congestion surcharge |
| `cbd_congestion_fee` | text |  |  | MTA CBD congestion-pricing fee (from Jan 2025; null before) |
| `landed_at` | timestamp with time zone | NOT NULL |  |  |

### `raw.taxi_zone` (table)

Latest snapshot of taxi_zone_lookup.csv. Source for SCD2 dw.dim_zone.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `location_id` | text |  |  |  |
| `borough` | text |  |  |  |
| `zone` | text |  |  |  |
| `service_zone` | text |  |  |  |
| `landed_at` | timestamp with time zone | NOT NULL |  |  |


## Schema `stg`

Silver. Typed, validated, hashed and de-duplicated rows; rejected rows quarantined with reasons.

### `stg.green_trip` (table)

Silver trip rows: typed, validated, de-duplicated within the file. Soft issues are kept and flagged in dq_warnings.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `source_file_id` | bigint | NOT NULL | PK |  |
| `source_row_num` | bigint | NOT NULL | PK |  |
| `run_id` | bigint | NOT NULL | FK |  |
| `trip_hash` | uuid | NOT NULL |  | md5 of the canonical typed record cast to uuid. TLC publishes no trip id; this is the business key. |
| `vendor_id` | smallint |  |  | TPEP/LPEP provider code |
| `pickup_ts` | timestamp without time zone | NOT NULL |  | Local America/New_York wall-clock time as published by TLC (timestamp without time zone by design; see ADR-0003). |
| `dropoff_ts` | timestamp without time zone | NOT NULL |  |  |
| `store_and_fwd_flag` | character(1) |  |  | Y = trip record held in vehicle memory before send |
| `rate_code_id` | smallint |  |  | Final rate code in effect at end of trip |
| `pu_location_id` | smallint |  |  | TLC taxi zone where the meter was engaged |
| `do_location_id` | smallint |  |  | TLC taxi zone where the meter was disengaged |
| `passenger_count` | smallint |  |  | Driver-entered passenger count |
| `trip_distance` | numeric(9,2) |  |  | Elapsed trip distance in miles (taximeter) |
| `fare_amount` | numeric(10,2) |  |  | Time-and-distance fare |
| `extra` | numeric(10,2) |  |  | Miscellaneous extras and surcharges |
| `mta_tax` | numeric(10,2) |  |  | MTA tax triggered by metered rate |
| `tip_amount` | numeric(10,2) |  |  | Tip; populated for card payments only |
| `tolls_amount` | numeric(10,2) |  |  | Tolls paid in trip |
| `ehail_fee` | numeric(10,2) |  |  | E-hail fee (legacy, mostly null) |
| `improvement_surcharge` | numeric(10,2) |  |  | Improvement surcharge |
| `total_amount` | numeric(10,2) |  |  | Total charged to passengers, excluding cash tips |
| `payment_type` | smallint |  |  | How the passenger paid |
| `trip_type` | smallint |  |  | 1 = street-hail, 2 = dispatch |
| `congestion_surcharge` | numeric(10,2) |  |  | NYS congestion surcharge |
| `cbd_congestion_fee` | numeric(10,2) |  |  | MTA CBD congestion-pricing fee (from Jan 2025; null before) |
| `dq_warnings` | text[] | NOT NULL |  | Soft data-quality flags (row kept): NEGATIVE_TOTAL, ZERO_DISTANCE, IMPLAUSIBLE_SPEED, TOTAL_COMPONENT_MISMATCH, MISSING_PASSENGER_COUNT, MISSING_PAYMENT_TYPE. |
| `staged_at` | timestamp with time zone | NOT NULL |  |  |

### `stg.green_trip_reject` (table)

Quarantine. Hard-rule failures with the untouched raw record for triage/replay. Reasons: MALFORMED:<column>, MISSING_PICKUP_TS, MISSING_DROPOFF_TS, NEGATIVE_DURATION, DURATION_GT_24H, OUT_OF_SERVICE_PERIOD, DUPLICATE_IN_FILE.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `source_file_id` | bigint | NOT NULL | PK |  |
| `source_row_num` | bigint | NOT NULL | PK |  |
| `run_id` | bigint | NOT NULL | FK |  |
| `reject_reasons` | text[] | NOT NULL |  |  |
| `raw_record` | jsonb | NOT NULL |  |  |
| `rejected_at` | timestamp with time zone | NOT NULL |  |  |


## Schema `dw`

Gold. Kimball star schema: conformed dimensions and the range-partitioned trip fact.

### `dw.dim_date` (table)

Calendar dimension, one row per day. Smart key YYYYMMDD. US federal holidays computed by rule (actual date, not observed).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `date_key` | integer | NOT NULL | PK | Smart key YYYYMMDD. |
| `full_date` | date | NOT NULL |  |  |
| `iso_day_of_week` | smallint | NOT NULL |  | 1 = Monday ... 7 = Sunday. |
| `day_name` | text | NOT NULL |  |  |
| `day_of_month` | smallint | NOT NULL |  |  |
| `day_of_year` | smallint | NOT NULL |  |  |
| `iso_week` | smallint | NOT NULL |  |  |
| `iso_year` | smallint | NOT NULL |  |  |
| `month_num` | smallint | NOT NULL |  |  |
| `month_name` | text | NOT NULL |  |  |
| `year_month` | character(7) | NOT NULL |  |  |
| `quarter_num` | smallint | NOT NULL |  |  |
| `year_num` | smallint | NOT NULL |  |  |
| `month_start_date` | date | NOT NULL |  |  |
| `month_end_date` | date | NOT NULL |  |  |
| `is_weekend` | boolean | NOT NULL |  |  |
| `is_us_federal_holiday` | boolean | NOT NULL |  |  |
| `holiday_name` | text |  |  | US federal holiday on its actual date (not the observed weekday). |
| `is_business_day` | boolean | NOT NULL |  | Weekday and not a federal holiday. |

### `dw.dim_payment_type` (table)

Payment method. is_card matters: tips are only captured for card payments.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `payment_type_sk` | smallint | NOT NULL | PK |  |
| `payment_type_id` | smallint |  |  |  |
| `payment_type_name` | text | NOT NULL |  |  |
| `is_card` | boolean | NOT NULL |  | True for credit card; only card trips carry tip_amount. |

### `dw.dim_rate_code` (table)

Final rate code. is_flat_rate marks negotiated/airport flat fares, excluded from fare-per-mile models.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `rate_code_sk` | smallint | NOT NULL | PK |  |
| `rate_code_id` | smallint |  |  |  |
| `rate_code_name` | text | NOT NULL |  |  |
| `is_flat_rate` | boolean | NOT NULL |  | Flat or negotiated fares (JFK, negotiated) excluded from per-mile fare models. |

### `dw.dim_time` (table)

Time-of-day dimension at minute grain (1,440 rows). Smart key HHMM.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `time_key` | smallint | NOT NULL | PK | Smart key HHMM (0..2359). |
| `time_of_day` | time(0) without time zone | NOT NULL |  |  |
| `hour_of_day` | smallint | NOT NULL |  |  |
| `minute_of_hour` | smallint | NOT NULL |  |  |
| `hour_label` | text | NOT NULL |  |  |
| `day_part` | text | NOT NULL |  | Overnight 00-05, AM Peak 06-09, Midday 10-15, PM Peak 16-19, Evening 20-23. |
| `is_peak` | boolean | NOT NULL |  |  |

### `dw.dim_trip_profile` (table)

Junk dimension: trip_type x store_and_fwd_flag, every combination (incl. NULLs) pre-generated.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `trip_profile_sk` | smallint | NOT NULL | PK |  |
| `trip_type_code` | smallint |  |  |  |
| `trip_type_name` | text | NOT NULL |  |  |
| `store_and_fwd_flag` | character(1) |  |  |  |
| `store_and_fwd_desc` | text | NOT NULL |  |  |

### `dw.dim_vendor` (table)

Technology provider that supplied the record. Type 1.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `vendor_sk` | smallint | NOT NULL | PK |  |
| `vendor_id` | smallint |  |  |  |
| `vendor_name` | text | NOT NULL |  |  |

### `dw.dim_zone` (table)

TLC taxi zones, SCD Type 2. Facts resolve the version valid at pickup time ([valid_from, valid_to)).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `zone_sk` | integer | NOT NULL | PK | Surrogate key of the zone version. -1 = Unknown member. |
| `location_id` | smallint | NOT NULL |  | TLC LocationID (natural key, repeats across versions). |
| `borough` | text | NOT NULL |  |  |
| `zone_name` | text | NOT NULL |  |  |
| `service_zone` | text | NOT NULL |  |  |
| `is_airport` | boolean | NOT NULL |  | Derived: service_zone in (Airports, EWR). Drives airport-trip analytics. |
| `attr_hash` | uuid | NOT NULL |  | Hash of the tracked attributes; a change opens a new version. |
| `valid_from` | timestamp without time zone | NOT NULL |  | Version start, inclusive. -infinity for the initial load. |
| `valid_to` | timestamp without time zone | NOT NULL |  | Version end, exclusive. infinity for the current version. |
| `is_current` | boolean | NOT NULL |  | Generated: valid_to = infinity. |

### `dw.fact_trip` (partitioned table)

Green taxi trips. Grain: one completed trip. Range-partitioned monthly on pickup_date.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `trip_sk` | bigint | NOT NULL | PK | Surrogate key (sequence). Unique together with pickup_date (partition key). |
| `pickup_date` | date | NOT NULL | PK | Partition key; equals pickup_ts::date (CHECK enforced). |
| `trip_hash` | uuid | NOT NULL |  | Business key carried from stg (content hash). Used by MERGE for idempotent reloads. |
| `pickup_date_key` | integer | NOT NULL | FK | FK dim_date (role: pickup date). |
| `pickup_time_key` | smallint | NOT NULL | FK | FK dim_time (role: pickup minute). |
| `dropoff_date_key` | integer | NOT NULL | FK | FK dim_date (role: dropoff date). |
| `dropoff_time_key` | smallint | NOT NULL | FK | FK dim_time (role: dropoff minute). |
| `pu_zone_sk` | integer | NOT NULL | FK | FK dim_zone (role: pickup zone); SCD2 version valid at pickup_ts. -1 = unknown. |
| `do_zone_sk` | integer | NOT NULL | FK | FK dim_zone (role: dropoff zone); SCD2 version valid at pickup_ts. -1 = unknown. |
| `vendor_sk` | smallint | NOT NULL | FK | FK dim_vendor. -1 = unknown/missing code. |
| `payment_type_sk` | smallint | NOT NULL | FK | FK dim_payment_type. -1 = not reported. |
| `rate_code_sk` | smallint | NOT NULL | FK | FK dim_rate_code. -1 = not reported. |
| `trip_profile_sk` | smallint | NOT NULL | FK | FK dim_trip_profile (junk dimension: trip type x store-and-forward). |
| `pickup_ts` | timestamp without time zone | NOT NULL |  | Meter engaged, local NYC wall-clock time. |
| `dropoff_ts` | timestamp without time zone | NOT NULL |  | Meter disengaged, local NYC wall-clock time. |
| `passenger_count` | smallint |  |  | Driver-entered; frequently missing for dispatch trips. Semi-additive in practice. |
| `trip_distance_mi` | numeric(9,2) |  |  | Taximeter miles. Contains odometer faults; prefer medians or filter on plausible speed. |
| `trip_duration_sec` | integer | NOT NULL |  | dropoff_ts - pickup_ts in seconds (0..86400). |
| `fare_amount` | numeric(10,2) |  |  | Time-and-distance fare (USD). |
| `extra_amount` | numeric(10,2) |  |  | Extras and surcharges (USD). Overlaps other surcharges upstream; see DQ rule TOTAL_COMPONENT_MISMATCH. |
| `mta_tax_amount` | numeric(10,2) |  |  | MTA tax (USD). |
| `tip_amount` | numeric(10,2) |  |  | Card tips only (USD); cash tips are not captured. |
| `tolls_amount` | numeric(10,2) |  |  | Tolls (USD). |
| `ehail_fee_amount` | numeric(10,2) |  |  | E-hail fee (USD), legacy. |
| `improvement_surcharge` | numeric(10,2) |  |  | Improvement surcharge (USD). |
| `congestion_surcharge` | numeric(10,2) |  |  | NYS congestion surcharge (USD). |
| `cbd_congestion_fee` | numeric(10,2) |  |  | MTA CBD congestion-pricing fee (USD), from Jan 2025. |
| `total_amount` | numeric(10,2) |  |  | Total charged to passenger excluding cash tips (USD). Negative for refunds/voids. |
| `is_refund` | boolean | NOT NULL |  | total_amount < 0. TLC publishes voids/disputes as negative rows; kept so revenue nets correctly. |
| `has_dq_warning` | boolean | NOT NULL |  | True when the staging row carried at least one soft DQ warning. |
| `source_file_id` | bigint | NOT NULL | FK | Latest file version that asserted this trip. Superseded-file rows that vanish are deleted on reload. |
| `run_id` | bigint | NOT NULL |  | meta.etl_run that last wrote the row. |
| `inserted_at` | timestamp with time zone | NOT NULL |  | Row creation time (lineage). |
| `updated_at` | timestamp with time zone |  |  | Last MERGE update time; NULL if never updated. |


## Schema `mart`

Serving layer. Materialized aggregates and views designed for BI tools and analysts.

### `mart.mv_daily_borough_kpi` (materialized view)

Daily KPIs by pickup borough plus a daily ALL row. card_tip_rate = card tips / card fares (cash tips are not recorded by TLC).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `pickup_date` | date |  |  |  |
| `pickup_borough` | text |  |  |  |
| `is_total` | boolean |  |  |  |
| `trips` | bigint |  |  |  |
| `refund_trips` | bigint |  |  |  |
| `passengers` | bigint |  |  |  |
| `gross_revenue` | numeric |  |  |  |
| `fare_revenue` | numeric |  |  |  |
| `avg_distance_mi` | numeric |  |  |  |
| `p50_duration_min` | numeric |  |  |  |
| `p90_duration_min` | numeric |  |  |  |
| `card_tip_rate` | numeric |  |  |  |
| `airport_trip_pct` | numeric |  |  |  |

### `mart.mv_zone_hourly_profile` (materialized view)

Demand heat-map per pickup zone (current zone attributes) by ISO weekday and hour.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `location_id` | smallint |  |  |  |
| `borough` | text |  |  |  |
| `zone_name` | text |  |  |  |
| `iso_day_of_week` | smallint |  |  |  |
| `hour_of_day` | smallint |  |  |  |
| `total_trips` | bigint |  |  |  |
| `avg_trips_per_hour` | numeric |  |  |  |
| `avg_duration_min` | numeric |  |  |  |
| `avg_total_amount` | numeric |  |  |  |
| `busiest_slot_rank` | bigint |  |  |  |
| `pct_of_zone_trips` | numeric |  |  |  |

### `mart.v_monthly_od_flow` (view)

Monthly origin-destination matrix at borough level with each destination's share of the origin's outbound trips.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `year_month` | character(7) |  |  |  |
| `pickup_borough` | text |  |  |  |
| `dropoff_borough` | text |  |  |  |
| `trips` | bigint |  |  |  |
| `gross_revenue` | numeric |  |  |  |
| `pct_of_outbound` | numeric |  |  |  |
| `destination_rank` | bigint |  |  |  |

### `mart.v_payment_mix` (view)

Payment mix by month with ROLLUP subtotals. grouping_level: 0 detail, 1 month subtotal, 3 grand total.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `year_month` | bpchar |  |  |  |
| `payment_type` | text |  |  |  |
| `trips` | bigint |  |  |  |
| `gross_revenue` | numeric |  |  |  |
| `avg_ticket` | numeric |  |  |  |
| `grouping_level` | integer |  |  |  |


## Schema `meta`

Control plane: source files, ETL runs/steps, ingest contracts, data-quality rules and results, migration ledger.

### `meta.dq_result` (table)

Outcome of every active rule for every run, including runs whose ERROR rules rolled the batch back.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `run_id` | bigint | NOT NULL | PK, FK |  |
| `rule_code` | text | NOT NULL | PK, FK |  |
| `severity` | text | NOT NULL |  |  |
| `failed_rows` | bigint | NOT NULL |  |  |
| `total_rows` | bigint | NOT NULL |  |  |
| `failed_pct` | numeric(9,4) | NOT NULL |  |  |
| `threshold_pct` | numeric(7,4) | NOT NULL |  |  |
| `passed` | boolean | NOT NULL |  | failed_rows = 0, or failed_pct <= threshold_pct for non-zero thresholds. |
| `checked_at` | timestamp with time zone | NOT NULL |  |  |

### `meta.dq_rule` (table)

Declarative DQ rules. check_sql receives run_id as $1 and must return exactly one row: (failed_rows bigint, total_rows bigint).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `rule_code` | text | NOT NULL | PK |  |
| `description` | text | NOT NULL |  |  |
| `layer` | text | NOT NULL |  |  |
| `severity` | text | NOT NULL |  | ERROR breaches fail the batch (nothing is published). WARN breaches are recorded and raised as warnings. |
| `threshold_pct` | numeric(7,4) | NOT NULL |  | Maximum tolerated failed/total percentage. 0 means zero tolerance. |
| `check_sql` | text | NOT NULL |  |  |
| `is_active` | boolean | NOT NULL |  |  |
| `updated_at` | timestamp with time zone | NOT NULL |  |  |

### `meta.etl_run` (table)

One row per attempt to load a source file. Terminal states: SUCCEEDED, FAILED, SKIPPED (same checksum already loaded).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `run_id` | bigint | NOT NULL | PK |  |
| `source_file_id` | bigint | NOT NULL | FK |  |
| `status` | text | NOT NULL |  | RUNNING \| SUCCEEDED \| FAILED \| SKIPPED. |
| `is_forced` | boolean | NOT NULL |  | Run requested with force=true (reprocess an already-loaded checksum). |
| `started_at` | timestamp with time zone | NOT NULL |  |  |
| `finished_at` | timestamp with time zone |  |  |  |
| `rows_landed` | bigint |  |  | Rows moved into raw for this file. |
| `rows_staged` | bigint |  |  | Rows accepted into stg.green_trip. |
| `rows_rejected` | bigint |  |  | Rows quarantined in stg.green_trip_reject. |
| `rows_inserted` | bigint |  |  | MERGE inserts into dw.fact_trip. |
| `rows_updated` | bigint |  |  | MERGE updates (dimension re-resolution or lineage moved to a newer file version). |
| `rows_deleted` | bigint |  |  | Trips withdrawn by a newer version of the same file. |
| `error_sqlstate` | text |  |  | SQLSTATE of the failure. TLDQ1 = rejected by the data-quality gate. |
| `error_message` | text |  |  |  |
| `error_context` | text |  |  |  |

### `meta.etl_step_log` (table)

Step-level telemetry. Written inside the batch transaction: a failed run keeps only its run-level error (see ADR-0004).

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `step_id` | bigint | NOT NULL | PK |  |
| `run_id` | bigint | NOT NULL | FK |  |
| `step_name` | text | NOT NULL |  |  |
| `started_at` | timestamp with time zone | NOT NULL |  |  |
| `finished_at` | timestamp with time zone |  |  |  |
| `rows_affected` | bigint |  |  |  |
| `detail` | jsonb |  |  |  |
| `duration_ms` | numeric(12,1) |  |  |  |

### `meta.ingest_contract` (table)

Column contract for each landed dataset. Staging validates every raw value against target_type with pg_input_is_valid(), so adding a column is a data change, not a code change.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `dataset` | text | NOT NULL | PK |  |
| `ordinal_position` | smallint | NOT NULL |  |  |
| `column_name` | text | NOT NULL | PK |  |
| `source_column` | text | NOT NULL |  |  |
| `target_type` | text | NOT NULL |  | Any type literal accepted by pg_input_is_valid(), including typmods, e.g. numeric(10,2), varchar(1). |
| `is_required` | boolean | NOT NULL |  |  |
| `description` | text | NOT NULL |  |  |

### `meta.schema_migration` (table)

_No description._

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `version` | text | NOT NULL | PK |  |
| `description` | text | NOT NULL |  |  |
| `applied_at` | timestamp with time zone | NOT NULL |  |  |
| `applied_by` | text | NOT NULL |  |  |

### `meta.source_file` (table)

Every distinct physical file version presented to the pipeline. A re-published TLC file (same name, new checksum) is a new row and supersedes earlier versions.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `source_file_id` | bigint | NOT NULL | PK |  |
| `dataset` | text | NOT NULL |  |  |
| `file_name` | text | NOT NULL |  |  |
| `file_sha256` | character(64) | NOT NULL |  | SHA-256 of the upstream artefact; the idempotency key together with file_name. |
| `service_month` | date | NOT NULL |  | First day of the month the file is published for. Rows outside it are quarantined. |
| `expected_rows` | bigint |  |  |  |
| `registered_at` | timestamp with time zone | NOT NULL |  |  |

### `meta.v_current_load_state` (view)

For each dataset/month, the file version and run currently published in dw.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `dataset` | text |  |  |  |
| `service_month` | text |  |  |  |
| `file_name` | text |  |  |  |
| `file_sha256` | character(64) |  |  |  |
| `run_id` | bigint |  |  |  |
| `loaded_at` | timestamp(0) without time zone |  |  |  |
| `rows_in_warehouse` | bigint |  |  |  |

### `meta.v_reject_reasons` (view)

Quarantined rows by reason code (and column, for MALFORMED) per run.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `run_id` | bigint |  |  |  |
| `service_month` | text |  |  |  |
| `reason_code` | text |  |  |  |
| `column_name` | text |  |  |  |
| `rows_affected` | bigint |  |  |  |

### `meta.v_run_summary` (view)

One line per run: volumes through each layer, timing, DQ outcome, error.

| Column | Type | Null | Key | Description |
|---|---|---|---|---|
| `run_id` | bigint |  |  |  |
| `file_name` | text |  |  |  |
| `service_month` | text |  |  |  |
| `status` | text |  |  |  |
| `is_forced` | boolean |  |  |  |
| `started_at` | timestamp(0) without time zone |  |  |  |
| `duration_s` | numeric |  |  |  |
| `rows_landed` | bigint |  |  |  |
| `rows_staged` | bigint |  |  |  |
| `rows_rejected` | bigint |  |  |  |
| `reject_pct` | numeric |  |  |  |
| `rows_inserted` | bigint |  |  |  |
| `rows_updated` | bigint |  |  |  |
| `rows_deleted` | bigint |  |  |  |
| `rules_run` | bigint |  |  |  |
| `rules_failed` | bigint |  |  |  |
| `failed_rules` | text |  |  |  |
| `error_message` | text |  |  |  |

