# ADR-0002: Idempotent loads with a content-hash business key and partition-scoped MERGE

* **Status:** Accepted
* **Date:** 2026-11-21

## Context

* TLC trip records have **no trip identifier**.
* TLC **republishes** historical monthly files with corrections. The file name
  stays the same but the content changes: rows are added, removed or corrected.
* Loads must be safe to retry: an orchestrator may run the same file twice.

## Decision

1. **Business key.** `trip_hash = md5(ROW(<all 21 typed source columns>)::text)::uuid`.
   It is computed after typing, so formatting differences such as `12.8` and
   `12.80` hash the same. The record's text form keeps NULL and empty string
   apart and quotes delimiters, so the hash input is unambiguous.
2. **File versions.** `(dataset, file_name, sha256)` is unique in
   `meta.source_file`. A file with the same checksum that already loaded
   successfully gets a `SKIPPED` run. `force=true` reprocesses it.
3. **Partition-scoped MERGE.** All accepted rows of a file belong to its service
   month, because out-of-period rows are quarantined. The MERGE therefore runs
   with dynamic SQL against **that one child partition**:
   * `WHEN MATCHED AND (dims, lineage) IS DISTINCT FROM ...` → UPDATE. Rows that haven't changed are left alone, so reruns create no dead tuples.
   * `WHEN NOT MATCHED BY TARGET` → INSERT
   * `WHEN NOT MATCHED BY SOURCE AND source_file_id = ANY(<all versions of this file>)` → DELETE. Trips withdrawn by the new version disappear.
   * `RETURNING merge_action()` gives exact insert/update/delete counts.

## Consequences

* Reloading the same content is a true no-op (CI asserts 0/0/0).
* A republished file converges the month to exactly the new content. DQ rule
  `FACT_MONTH_MATCHES_FILE` checks this on every run.
* Any change to a measure changes the hash. A "corrected" trip is therefore
  modelled as a delete plus an insert, not an update, and keeps no history.
  This is acceptable because TLC doesn't version individual trips.
* Two genuinely different trips with identical values in all 21 columns (same
  vendor, same second, same zones, same amounts) would collapse into one. In
  practice no such case exists; the profiled 2024 files contain zero exact
  duplicate rows.

## Alternatives considered

* **Delete and reinsert the whole month.** Simpler, but every rerun rewrites
  every row, creating write amplification, bloat and needless WAL. It also
  loses the insert/update/delete counts.
* **Use (file, row number) as the key.** This breaks as soon as TLC reorders
  rows in a republished file.
