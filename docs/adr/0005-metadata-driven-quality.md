# ADR-0005: Metadata-driven ingest contract and data-quality rules

* **Status:** Accepted
* **Date:** 2026-11-21

## Context

Source schemas drift. TLC added `cbd_congestion_fee` in January 2025, and
older files store integer codes as doubles. Quality expectations change more
often than pipeline code. Both should change through data, which a reviewer
can read as a diff, rather than through procedural code.

## Decision

* **`meta.ingest_contract`** lists, for each dataset, every landed column with
  its target type, including typmods such as `numeric(10,2)` and `varchar(1)`.
  * `etl.fn_contract_check_sql()` **generates** the validation expression from
    the contract at run time: one `CASE WHEN NOT pg_input_is_valid(col, type)`
    per column. The staging statement runs it with `EXECUTE`.
  * The first version unpivoted every row with `jsonb_each_text()` and joined
    it to the contract. It was correct but about 14 times slower (1.56 s
    against 0.11 s on 55k rows, with identical findings). Generating
    the SQL keeps the metadata-driven design and runs as plain column
    expressions.
* **`meta.dq_rule`** stores batch rules as SQL text, using the contract
  "`$1` = run_id, returns `(failed_rows, total_rows)`". Severity and threshold
  are data. A rule whose SQL fails also fails the batch (fail-closed).
* Rules are seeded with `MERGE` from `sql/seeds/S02__dq_rules.sql`. A rule
  removed from the seed is **deactivated, never deleted**, so historical
  `meta.dq_result` rows keep their foreign key.

## Consequences

* Adding a contract column takes a migration that inserts one contract row and
  adds one raw column, plus matching edits to the extractor and the `\copy`
  list. `COPY ... HEADER MATCH` fails loudly if any of those is forgotten.
* DQ rules can be reviewed, tuned and versioned like any other code. A
  threshold change is a one-line diff.
* `EXECUTE` of rule SQL means rule authors need review. Rules come only from
  the repository seed, and `tlc_etl` can't create them through any public API.
