-- =====================================================================
-- 33_brin_experiment.sql  --  BRIN vs B-tree on a time column
--
--     psql -U postgres -d healthcare_rcm -f sql/33_brin_experiment.sql
--
-- Kept separate from 30/31/32 on purpose: this creates and drops its own
-- indexes, and mixing it into the main comparison would contaminate the
-- baseline those scripts depend on.
--
-- THE QUESTION
--
-- A B-tree on a timestamp stores one entry per row. A BRIN stores one
-- summary (min/max) per BLOCK RANGE -- 128 pages by default. That makes
-- it hundreds of times smaller, and it works by excluding whole ranges
-- of the table that cannot contain matching rows.
--
-- The catch: BRIN only works if the column is PHYSICALLY CORRELATED with
-- disk order. If rows with similar timestamps sit near each other, each
-- block range has a tight min/max and most ranges can be skipped. If
-- timestamps are scattered, every range spans everything, nothing can be
-- skipped, and BRIN degenerates into a sequential scan with extra steps.
--
-- So the first thing this script does is MEASURE the correlation, before
-- building anything. If that number is low, the rest is predictable and
-- the honest answer is "don't".
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

SET max_parallel_workers_per_gather = 0;
SET jit = off;

-- ---------------------------------------------------------------------
-- Step 1: is the column even a candidate?
--
-- pg_stats.correlation runs from -1 to 1. Above ~0.9 BRIN is promising;
-- near 0 it is hopeless. This is the single number that decides whether
-- BRIN is worth trying, and it is available before writing any index.
-- ---------------------------------------------------------------------
ANALYZE stg.encounters;

\echo ''
\echo '=== physical correlation of candidate columns (1.0 = perfectly ordered on disk) ==='
SELECT attname                             AS column_name,
       round(correlation::numeric, 4)      AS correlation,
       CASE WHEN abs(correlation) >= 0.95 THEN 'excellent BRIN candidate'
            WHEN abs(correlation) >= 0.80 THEN 'workable'
            WHEN abs(correlation) >= 0.40 THEN 'marginal -- expect little benefit'
            ELSE 'poor -- BRIN will not help' END AS brin_verdict
  FROM pg_stats
 WHERE schemaname = 'stg' AND tablename = 'encounters'
   AND attname IN ('start_ts', 'stop_ts', 'patient_id')
 ORDER BY abs(correlation) DESC NULLS LAST;


-- ---------------------------------------------------------------------
-- Step 2: build both index types on the same column.
-- ---------------------------------------------------------------------
DROP INDEX IF EXISTS stg.ix_enc_start_btree;
DROP INDEX IF EXISTS stg.ix_enc_start_brin;

CREATE INDEX ix_enc_start_btree ON stg.encounters USING btree (start_ts);
CREATE INDEX ix_enc_start_brin  ON stg.encounters USING brin  (start_ts)
    WITH (pages_per_range = 128);

ANALYZE stg.encounters;

\echo ''
\echo '=== size comparison ==='
SELECT 'btree' AS index_type,
       pg_size_pretty(pg_relation_size('stg.ix_enc_start_btree'))  AS size,
       pg_relation_size('stg.ix_enc_start_btree')                  AS bytes
UNION ALL
SELECT 'brin',
       pg_size_pretty(pg_relation_size('stg.ix_enc_start_brin')),
       pg_relation_size('stg.ix_enc_start_brin')
UNION ALL
SELECT 'table (for scale)',
       pg_size_pretty(pg_relation_size('stg.encounters')),
       pg_relation_size('stg.encounters');

\echo ''
\echo '=== how many times smaller is BRIN? ==='
SELECT round(pg_relation_size('stg.ix_enc_start_btree')::numeric
             / nullif(pg_relation_size('stg.ix_enc_start_brin'), 0), 1) || 'x smaller'
       AS brin_size_advantage;


-- ---------------------------------------------------------------------
-- Step 3: time the same range query three ways.
--
-- Forcing the planner's hand with enable_* flags. These are diagnostic
-- switches, not something to leave on in production -- but they are the
-- only way to make the planner demonstrate a path it would otherwise
-- reject on cost, which is exactly what a comparison needs.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mart.brin_results (
    variant     text PRIMARY KEY,
    exec_ms     numeric,
    disk_reads  bigint,
    mem_hits    bigint,
    node_types  text
);
TRUNCATE mart.brin_results;

CREATE OR REPLACE FUNCTION ref.capture_brin(p_variant text, p_setup text, p_sql text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE js jsonb;
BEGIN
    EXECUTE p_setup;
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || p_sql INTO js;  -- warm-up
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || p_sql INTO js;

    INSERT INTO mart.brin_results
    SELECT p_variant,
           round((js -> 0 ->> 'Execution Time')::numeric, 1),
           (js -> 0 -> 'Plan' ->> 'Shared Read Blocks')::bigint,
           (js -> 0 -> 'Plan' ->> 'Shared Hit Blocks')::bigint,
           (SELECT string_agg(DISTINCT nt, ', ')
              FROM jsonb_path_query(js, '$.**."Node Type"') AS n(nt_json),
                   LATERAL (SELECT nt_json #>> '{}') AS t(nt))
    ON CONFLICT (variant) DO UPDATE
       SET exec_ms = excluded.exec_ms, disk_reads = excluded.disk_reads,
           mem_hits = excluded.mem_hits, node_types = excluded.node_types;

    RESET enable_seqscan;
    RESET enable_bitmapscan;
    RESET enable_indexscan;
END $$;

-- A one-year slice: the shape BRIN is meant for.
\set rangeq 'SELECT count(*), sum(total_claim_cost) FROM stg.encounters WHERE start_ts >= timestamptz ''2019-01-01'' AND start_ts < timestamptz ''2020-01-01'''

SELECT ref.capture_brin('seq scan (no index)',
    'SET enable_indexscan=off; SET enable_bitmapscan=off; SET enable_seqscan=on;',
    :'rangeq');

SELECT ref.capture_brin('btree',
    'SET enable_seqscan=off; SET enable_bitmapscan=on; SET enable_indexscan=on;',
    :'rangeq');

SELECT ref.capture_brin('brin',
    'SET enable_seqscan=off; SET enable_bitmapscan=on; SET enable_indexscan=off;',
    :'rangeq');

\echo ''
\echo '=== one-year range scan: seq vs btree vs brin ==='
SELECT variant, exec_ms, disk_reads, mem_hits, node_types
  FROM mart.brin_results
 ORDER BY exec_ms;


-- ---------------------------------------------------------------------
-- Step 4: which would the planner pick on its own?
--
-- The enable_* flags above prove what each path COSTS. This shows what
-- the planner actually chooses when left alone, which is the only
-- outcome that matters in production.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== unforced plan (both indexes available) ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*), sum(total_claim_cost)
  FROM stg.encounters
 WHERE start_ts >= timestamptz '2019-01-01'
   AND start_ts <  timestamptz '2020-01-01';


-- ---------------------------------------------------------------------
-- Cleanup. This is an experiment, not part of the schema. Leaving two
-- extra indexes on encounters would slow every future load for no
-- benefit -- exactly the mistake docs/index_tuning.md warns about.
-- ---------------------------------------------------------------------
DROP INDEX IF EXISTS stg.ix_enc_start_btree;
DROP INDEX IF EXISTS stg.ix_enc_start_brin;

\echo ''
\echo 'Experiment indexes dropped. Findings recorded in docs/index_tuning.md.'
