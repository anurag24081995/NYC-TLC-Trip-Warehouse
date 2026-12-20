/* =============================================================================
   V003 — Raw (bronze) layer
   -----------------------------------------------------------------------------
   Everything lands as TEXT so that a malformed value can never fail the load:
   bad data is a data-quality outcome, not an outage. Typing happens in stg.
   Raw is append/replace-by-file only; rows are never updated in place.
   ============================================================================= */

CREATE TABLE raw.green_trip (
    source_file_id         bigint      NOT NULL,
    source_row_num         bigint      NOT NULL,
    vendor_id              text,
    pickup_datetime        text,
    dropoff_datetime       text,
    store_and_fwd_flag     text,
    rate_code_id           text,
    pu_location_id         text,
    do_location_id         text,
    passenger_count        text,
    trip_distance          text,
    fare_amount            text,
    extra                  text,
    mta_tax                text,
    tip_amount             text,
    tolls_amount           text,
    ehail_fee              text,
    improvement_surcharge  text,
    total_amount           text,
    payment_type           text,
    trip_type              text,
    congestion_surcharge   text,
    cbd_congestion_fee     text,
    landed_at              timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT pk_raw_green_trip      PRIMARY KEY (source_file_id, source_row_num),
    CONSTRAINT fk_raw_green_trip_file FOREIGN KEY (source_file_id) REFERENCES meta.source_file (source_file_id)
);

-- Raw is write-once / read-once-per-run: favour cheap inserts over updates.
ALTER TABLE raw.green_trip SET (fillfactor = 100, autovacuum_vacuum_insert_scale_factor = 0.5);

COMMENT ON TABLE  raw.green_trip IS 'Bronze copy of NYC TLC green taxi trip records, one row per CSV line, values untouched. Column names follow meta.ingest_contract.';
COMMENT ON COLUMN raw.green_trip.source_row_num IS '1-based physical line number in the landed file (header excluded); with source_file_id gives full lineage.';

-- Reference snapshot of the TLC zone lookup. Truncate-and-reload on each
-- reference refresh; history is kept by the SCD2 dimension, not here.
CREATE TABLE raw.taxi_zone (
    location_id   text,
    borough       text,
    zone          text,
    service_zone  text,
    landed_at     timestamptz NOT NULL DEFAULT clock_timestamp()
);

COMMENT ON TABLE raw.taxi_zone IS 'Latest snapshot of taxi_zone_lookup.csv. Source for SCD2 dw.dim_zone.';
