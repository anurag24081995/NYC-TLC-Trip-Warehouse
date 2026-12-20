# Contributing

## Workflow

1. Branch from `main`: `feat/<topic>`, `fix/<topic>` or `docs/<topic>`.
2. Make the change. Run `./scripts/pipeline.sh ci` until it passes.
3. If you changed any `COMMENT ON`, run `./scripts/pipeline.sh docs` and commit
   the regenerated `docs/DATA_DICTIONARY.md`. CI fails if it is stale.
4. Write commits in [Conventional Commits](https://www.conventionalcommits.org/) style:
   `feat(stg): quarantine trips with zero passengers`.
5. Open a PR. CI must be green. Add an ADR for any decision that someone would
   later ask "why?" about.

## Database change rules

| Change | Where | Rule |
|---|---|---|
| Table, column, constraint, index | New `sql/migrations/V###__<snake_description>.sql`, registered in `sql/deploy.sql` | **Never edit an applied `V###` file.** Migrations run in one transaction, so avoid `CREATE INDEX CONCURRENTLY` in them. |
| Function, procedure, view | Its `sql/routines/R__*.sql` file (`CREATE OR REPLACE`) | Must be safe to re-apply on every deploy. |
| Reference data or DQ rules | `sql/seeds/S##__*.sql` | Idempotent `MERGE`. Removing a DQ rule deactivates it. |
| New source column | Migration (contract row + raw column), `ingestion/extract_tlc.py` `GREEN_CONTRACT`, the `\copy` list in `sql/pipeline/load_batch.sql` | `HEADER MATCH` fails loudly if these disagree. |

## SQL style guide

* **Keywords** in UPPER CASE. **Identifiers** in lower `snake_case`. Never use quoted identifiers.
* Give every table in a join an **explicit alias** with `AS`. Qualify every column in a multi-table query.
* **Name every constraint:** `pk_`, `fk_`, `uq_`, `ck_`, `ex_` + table (+ purpose). Name indexes `ix_` / `uq_`.
* **Routines:**
  * Prefix procedures with `sp_` and functions with `fn_`. Name parameters `p_`, variables `v_`.
  * Pin `SET search_path = pg_catalog, pg_temp` and schema-qualify everything. The one exception is a procedure that COMMITs (see ADR-0004).
  * Label volatility honestly: a function that calls a STABLE function is not IMMUTABLE.
  * Raise errors with an explicit `ERRCODE`, and a `HINT` where it helps the operator.
* **Set-based first.** No row-by-row loops over data. Loops are only acceptable over metadata (rules, partitions).
* Comment **why**, not what. Every table and every non-obvious column gets a `COMMENT ON`, because those comments are the data dictionary.
* Use `.sqlfluff` for editor linting. psql meta-command files are excluded in `.sqlfluffignore`.

## Tests

* Tests are plain SQL `DO` blocks using `ASSERT`. Add them under `tests/sql/` and register them in `tests/run_tests.sql`.
* A test that changes state must wrap itself in `BEGIN ... ROLLBACK`.
* When a test needs a data scenario the fixtures don't cover, extend
  `tests/fixtures/build_fixtures.py` instead of editing CSVs by hand. Fixture
  checksums are pinned in the manifests.
