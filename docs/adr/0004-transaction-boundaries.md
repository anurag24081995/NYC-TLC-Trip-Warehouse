# ADR-0004: Atomic batch, durable failure status, best-effort marts

* **Status:** Accepted
* **Date:** 2026-11-21

## Context

A run touches raw, stg, dw and meta. Consumers must never see a partly loaded
month. Operators must always be able to see that a run failed and why, even
though the failure rolls the data back.

## Decision

`etl.sp_run_batch` is a procedure with transaction control:

1. Land, stage, merge and run the DQ gate inside one PL/pgSQL
   `BEGIN ... EXCEPTION` block (a subtransaction).
2. On error: the block rolls back. The procedure then sets
   `status = 'FAILED'`, `error_sqlstate`, `error_message` and `error_context`,
   **COMMITs**, and re-raises the original SQLSTATE.
3. If the error is a DQ gate failure (SQLSTATE `TLDQ1`), `sp_run_dq` has put
   all rule results into the exception `DETAIL` as JSON. The handler inserts
   them back into `meta.dq_result` before the COMMIT.
4. On success: COMMIT (this publishes the batch), then refresh the marts in a
   separate block where a failure only produces a WARNING.

The procedure has **no `SET` clause**, because PostgreSQL forbids COMMIT inside
procedures that carry one. Every other routine pins
`search_path = pg_catalog, pg_temp` and uses fully qualified names.

## Consequences

* Atomic publish: test 07 checks that a gate-failed run leaves no rows in raw,
  stg or dw.
* The caller still gets a non-zero exit code, with the original SQLSTATE.
* **Trade-off:** `meta.etl_step_log` rows for a failed run are rolled back with
  the data. An autonomous transaction through `dblink` would keep them, but it
  adds an extension, a second connection and a credential. The run-level row
  already records the SQLSTATE, message and full PL/pgSQL context, which has
  been enough to diagnose problems.
* The marts can briefly lag the fact after a refresh failure. That is
  acceptable and recoverable with `CALL etl.sp_refresh_marts()`.
