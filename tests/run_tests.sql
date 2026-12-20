/* =============================================================================
   run_tests.sql — SQL test suite (assertion style, no extensions required)
   -----------------------------------------------------------------------------
   Each test file is a set of DO blocks using ASSERT; the first failed
   assertion aborts the suite with a non-zero psql exit code (ON_ERROR_STOP).
   Tests that mutate state run inside BEGIN ... ROLLBACK.
   Prerequisite: at least one SUCCEEDED run (./scripts/pipeline.sh ci does this).
   ============================================================================= */
\set ON_ERROR_STOP on
\set QUIET on
SET client_min_messages = warning;

\echo '--- test_01_deployment'
\ir sql/test_01_deployment.sql
\echo '--- test_02_reconciliation'
\ir sql/test_02_reconciliation.sql
\echo '--- test_03_dimensional_integrity'
\ir sql/test_03_dimensional_integrity.sql
\echo '--- test_04_scd2_zone'
\ir sql/test_04_scd2_zone.sql
\echo '--- test_05_idempotency_and_supersede'
\ir sql/test_05_idempotency_and_supersede.sql
\echo '--- test_06_staging_rules'
\ir sql/test_06_staging_rules.sql
\echo '--- test_07_dq_gate'
\ir sql/test_07_dq_gate.sql
\echo '--- test_08_marts'
\ir sql/test_08_marts.sql
\echo 'ALL TESTS PASSED'
