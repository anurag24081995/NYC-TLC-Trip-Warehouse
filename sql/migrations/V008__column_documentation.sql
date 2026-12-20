/* =============================================================================
   V008 — Column-level documentation for the gold layer and control plane
   -----------------------------------------------------------------------------
   Catalog comments are the source for docs/DATA_DICTIONARY.md. Source-level
   columns (raw/stg) inherit their description from meta.ingest_contract in
   the generator, so only modelled columns are documented here.
   ============================================================================= */

-- dw.fact_trip ---------------------------------------------------------------
COMMENT ON COLUMN dw.fact_trip.trip_sk               IS 'Surrogate key (sequence). Unique together with pickup_date (partition key).';
COMMENT ON COLUMN dw.fact_trip.pickup_date           IS 'Partition key; equals pickup_ts::date (CHECK enforced).';
COMMENT ON COLUMN dw.fact_trip.pickup_date_key       IS 'FK dim_date (role: pickup date).';
COMMENT ON COLUMN dw.fact_trip.pickup_time_key       IS 'FK dim_time (role: pickup minute).';
COMMENT ON COLUMN dw.fact_trip.dropoff_date_key      IS 'FK dim_date (role: dropoff date).';
COMMENT ON COLUMN dw.fact_trip.dropoff_time_key      IS 'FK dim_time (role: dropoff minute).';
COMMENT ON COLUMN dw.fact_trip.pu_zone_sk            IS 'FK dim_zone (role: pickup zone); SCD2 version valid at pickup_ts. -1 = unknown.';
COMMENT ON COLUMN dw.fact_trip.do_zone_sk            IS 'FK dim_zone (role: dropoff zone); SCD2 version valid at pickup_ts. -1 = unknown.';
COMMENT ON COLUMN dw.fact_trip.vendor_sk             IS 'FK dim_vendor. -1 = unknown/missing code.';
COMMENT ON COLUMN dw.fact_trip.payment_type_sk       IS 'FK dim_payment_type. -1 = not reported.';
COMMENT ON COLUMN dw.fact_trip.rate_code_sk          IS 'FK dim_rate_code. -1 = not reported.';
COMMENT ON COLUMN dw.fact_trip.trip_profile_sk       IS 'FK dim_trip_profile (junk dimension: trip type x store-and-forward).';
COMMENT ON COLUMN dw.fact_trip.pickup_ts             IS 'Meter engaged, local NYC wall-clock time.';
COMMENT ON COLUMN dw.fact_trip.dropoff_ts            IS 'Meter disengaged, local NYC wall-clock time.';
COMMENT ON COLUMN dw.fact_trip.passenger_count       IS 'Driver-entered; frequently missing for dispatch trips. Semi-additive in practice.';
COMMENT ON COLUMN dw.fact_trip.trip_distance_mi      IS 'Taximeter miles. Contains odometer faults; prefer medians or filter on plausible speed.';
COMMENT ON COLUMN dw.fact_trip.trip_duration_sec     IS 'dropoff_ts - pickup_ts in seconds (0..86400).';
COMMENT ON COLUMN dw.fact_trip.fare_amount           IS 'Time-and-distance fare (USD).';
COMMENT ON COLUMN dw.fact_trip.extra_amount          IS 'Extras and surcharges (USD). Overlaps other surcharges upstream; see DQ rule TOTAL_COMPONENT_MISMATCH.';
COMMENT ON COLUMN dw.fact_trip.mta_tax_amount        IS 'MTA tax (USD).';
COMMENT ON COLUMN dw.fact_trip.tip_amount            IS 'Card tips only (USD); cash tips are not captured.';
COMMENT ON COLUMN dw.fact_trip.tolls_amount          IS 'Tolls (USD).';
COMMENT ON COLUMN dw.fact_trip.ehail_fee_amount      IS 'E-hail fee (USD), legacy.';
COMMENT ON COLUMN dw.fact_trip.improvement_surcharge IS 'Improvement surcharge (USD).';
COMMENT ON COLUMN dw.fact_trip.congestion_surcharge  IS 'NYS congestion surcharge (USD).';
COMMENT ON COLUMN dw.fact_trip.cbd_congestion_fee    IS 'MTA CBD congestion-pricing fee (USD), from Jan 2025.';
COMMENT ON COLUMN dw.fact_trip.total_amount          IS 'Total charged to passenger excluding cash tips (USD). Negative for refunds/voids.';
COMMENT ON COLUMN dw.fact_trip.run_id                IS 'meta.etl_run that last wrote the row.';
COMMENT ON COLUMN dw.fact_trip.inserted_at           IS 'Row creation time (lineage).';
COMMENT ON COLUMN dw.fact_trip.updated_at            IS 'Last MERGE update time; NULL if never updated.';

-- dimensions -----------------------------------------------------------------
COMMENT ON COLUMN dw.dim_date.date_key               IS 'Smart key YYYYMMDD.';
COMMENT ON COLUMN dw.dim_date.iso_day_of_week        IS '1 = Monday ... 7 = Sunday.';
COMMENT ON COLUMN dw.dim_date.holiday_name           IS 'US federal holiday on its actual date (not the observed weekday).';
COMMENT ON COLUMN dw.dim_date.is_business_day        IS 'Weekday and not a federal holiday.';
COMMENT ON COLUMN dw.dim_time.time_key               IS 'Smart key HHMM (0..2359).';
COMMENT ON COLUMN dw.dim_time.day_part               IS 'Overnight 00-05, AM Peak 06-09, Midday 10-15, PM Peak 16-19, Evening 20-23.';
COMMENT ON COLUMN dw.dim_zone.zone_sk                IS 'Surrogate key of the zone version. -1 = Unknown member.';
COMMENT ON COLUMN dw.dim_zone.location_id            IS 'TLC LocationID (natural key, repeats across versions).';
COMMENT ON COLUMN dw.dim_zone.valid_from             IS 'Version start, inclusive. -infinity for the initial load.';
COMMENT ON COLUMN dw.dim_zone.valid_to               IS 'Version end, exclusive. infinity for the current version.';
COMMENT ON COLUMN dw.dim_zone.is_current             IS 'Generated: valid_to = infinity.';
COMMENT ON COLUMN dw.dim_payment_type.is_card        IS 'True for credit card; only card trips carry tip_amount.';
COMMENT ON COLUMN dw.dim_rate_code.is_flat_rate      IS 'Flat or negotiated fares (JFK, negotiated) excluded from per-mile fare models.';

-- control plane --------------------------------------------------------------
COMMENT ON COLUMN meta.etl_run.status                IS 'RUNNING | SUCCEEDED | FAILED | SKIPPED.';
COMMENT ON COLUMN meta.etl_run.is_forced             IS 'Run requested with force=true (reprocess an already-loaded checksum).';
COMMENT ON COLUMN meta.etl_run.rows_landed           IS 'Rows moved into raw for this file.';
COMMENT ON COLUMN meta.etl_run.rows_staged           IS 'Rows accepted into stg.green_trip.';
COMMENT ON COLUMN meta.etl_run.rows_rejected         IS 'Rows quarantined in stg.green_trip_reject.';
COMMENT ON COLUMN meta.etl_run.rows_inserted         IS 'MERGE inserts into dw.fact_trip.';
COMMENT ON COLUMN meta.etl_run.rows_updated          IS 'MERGE updates (dimension re-resolution or lineage moved to a newer file version).';
COMMENT ON COLUMN meta.etl_run.rows_deleted          IS 'Trips withdrawn by a newer version of the same file.';
COMMENT ON COLUMN meta.etl_run.error_sqlstate        IS 'SQLSTATE of the failure. TLDQ1 = rejected by the data-quality gate.';
COMMENT ON COLUMN meta.dq_result.passed              IS 'failed_rows = 0, or failed_pct <= threshold_pct for non-zero thresholds.';
