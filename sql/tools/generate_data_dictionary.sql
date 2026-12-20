/* =============================================================================
   generate_data_dictionary.sql — docs/DATA_DICTIONARY.md from the catalog
   -----------------------------------------------------------------------------
   The COMMENT ON statements in the migrations are the single source of truth;
   this renders them (plus types, nullability, keys) as Markdown so the docs
   cannot drift from the schema. Regenerate with:
       ./scripts/pipeline.sh docs
   ============================================================================= */
\set QUIET on
\pset format unaligned
\pset tuples_only on
\pset footer off

WITH rel AS (
    SELECT
        c.oid,
        n.nspname                                     AS schema_name,
        c.relname                                     AS rel_name,
        CASE c.relkind
            WHEN 'r' THEN 'table'
            WHEN 'p' THEN 'partitioned table'
            WHEN 'v' THEN 'view'
            WHEN 'm' THEN 'materialized view'
        END                                           AS rel_kind,
        obj_description(c.oid, 'pg_class')            AS rel_comment,
        array_position(ARRAY['raw', 'stg', 'dw', 'mart', 'meta'], n.nspname::text) AS schema_order
    FROM pg_class     AS c
    JOIN pg_namespace AS n ON n.oid = c.relnamespace
    WHERE n.nspname IN ('raw', 'stg', 'dw', 'mart', 'meta')
      AND c.relkind IN ('r', 'p', 'v', 'm')
      AND NOT c.relispartition
),
col AS (
    SELECT
        a.attrelid,
        string_agg(
            format('| `%s` | %s | %s | %s | %s |',
                   a.attname,
                   format_type(a.atttypid, a.atttypmod),
                   CASE WHEN a.attnotnull THEN 'NOT NULL' ELSE '' END,
                   CASE WHEN pk.attnum IS NOT NULL THEN 'PK' ELSE '' END
                   || CASE WHEN fk.attnum IS NOT NULL THEN CASE WHEN pk.attnum IS NOT NULL THEN ', FK' ELSE 'FK' END ELSE '' END,
                   coalesce(replace(coalesce(col_description(a.attrelid, a.attnum), ic.description), '|', '\|'), '')),
            E'\n' ORDER BY a.attnum) AS rows_md
    FROM pg_attribute AS a
    LEFT JOIN LATERAL (
        SELECT k.attnum FROM pg_constraint AS ct, unnest(ct.conkey) AS k(attnum)
        WHERE ct.conrelid = a.attrelid AND ct.contype = 'p' AND k.attnum = a.attnum
        LIMIT 1
    ) AS pk ON true
    LEFT JOIN LATERAL (
        SELECT k.attnum FROM pg_constraint AS ct, unnest(ct.conkey) AS k(attnum)
        WHERE ct.conrelid = a.attrelid AND ct.contype = 'f' AND k.attnum = a.attnum
        LIMIT 1
    ) AS fk ON true
    -- source columns without their own comment inherit the contract description
    LEFT JOIN meta.ingest_contract AS ic
           ON ic.dataset = 'green_trip'
          AND ic.column_name = a.attname
          AND a.attrelid IN ('raw.green_trip'::regclass, 'stg.green_trip'::regclass)
    WHERE a.attnum > 0 AND NOT a.attisdropped
    GROUP BY a.attrelid
)
SELECT concat_ws(E'\n',
    '# Data Dictionary',
    '',
    '> Generated from the PostgreSQL catalog by `sql/tools/generate_data_dictionary.sql`.',
    '> Do not edit by hand: change the `COMMENT ON` in a migration and run `./scripts/pipeline.sh docs`.',
    '',
    string_agg(
        concat_ws(E'\n',
            CASE WHEN r.rn = 1 THEN format(E'\n## Schema `%s`\n\n%s\n', r.schema_name,
                                           coalesce(obj_description((SELECT oid FROM pg_namespace WHERE nspname = r.schema_name), 'pg_namespace'), ''))
            END,
            format('### `%s.%s` (%s)', r.schema_name, r.rel_name, r.rel_kind),
            '',
            coalesce(r.rel_comment, '_No description._'),
            '',
            '| Column | Type | Null | Key | Description |',
            '|---|---|---|---|---|',
            c.rows_md,
            ''
        ),
        E'\n' ORDER BY r.schema_order, r.rel_name
    )
)
FROM (SELECT rel.*, row_number() OVER (PARTITION BY schema_name ORDER BY rel_name) AS rn FROM rel) AS r
JOIN col AS c ON c.attrelid = r.oid;
