/* =============================================================================
   S03 — calendar dimensions (idempotent)
   Range covers TLC history (2009+) through 2035; extend here when needed.
   ============================================================================= */
CALL etl.sp_populate_dim_date('2009-01-01', '2035-12-31');
CALL etl.sp_populate_dim_time();
