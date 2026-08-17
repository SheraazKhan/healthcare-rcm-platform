-- =====================================================================
-- 32_explain_after.sql  --  re-capture plans and diff against baseline
--
--     psql -U postgres -d healthcare_rcm -f sql/32_explain_after.sql
--
-- Runs the identical queries from 30_explain_baseline.sql, now that
-- 31_indexes_tuned.sql has created the indexes, and produces the
-- before/after table that goes into docs/index_tuning.md.
--
-- Same methodology as the baseline -- parallelism off, JIT off, warm-up
-- run discarded -- because a comparison between two differently-measured
-- things is not a comparison.
-- =====================================================================

\set ON_ERROR_STOP on

SET max_parallel_workers_per_gather = 0;
SET jit = off;

\echo ''
\echo '=== re-capturing plans with indexes present ==='

SELECT ref.capture_plan('q5_readmission_window', 'tuned', $q$
    SELECT e.patient_id, e.start_ts,
           lead(e.start_ts) OVER (PARTITION BY e.patient_id ORDER BY e.start_ts)
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_inpatient
$q$);

SELECT ref.capture_plan('q1_department_load', 'tuned', $q$
    SELECT pr.department, o.state_code, count(*), sum(e.total_claim_cost)
      FROM stg.encounters e
      JOIN stg.providers pr     ON pr.provider_id    = e.provider_id
      JOIN stg.organizations o  ON o.organization_id = e.organization_id
     WHERE e.encounter_class = 'inpatient'
       AND e.start_ts >= timestamptz '2015-01-01'
     GROUP BY pr.department, o.state_code
$q$);

SELECT ref.capture_plan('billing_pivot', 'tuned', $q$
    SELECT t.claim_id,
           sum(CASE WHEN t.txn_type = 'CHARGE'  THEN t.amount   ELSE 0 END),
           sum(CASE WHEN t.txn_type = 'PAYMENT' THEN t.payments ELSE 0 END),
           sum(CASE WHEN t.txn_type = 'ADJUSTMENT' THEN t.adjustments ELSE 0 END)
      FROM stg.claim_transactions t
     GROUP BY t.claim_id
$q$);

-- Same frozen patient as the baseline, read from ref.benchmark_params
-- rather than re-selected. See the long note in 30_explain_baseline.sql.
SELECT ref.capture_plan('patient_ledger_lookup', 'tuned',
    'SELECT t.claim_id, t.txn_type, t.amount, t.payments
       FROM stg.claim_transactions t
      WHERE t.patient_id = ''' || (SELECT patient_id FROM ref.benchmark_params)
    || '''::uuid');

SELECT ref.capture_plan('ed_local_hour_rollup', 'tuned', $q$
    SELECT o.state_code,
           extract(hour FROM (d.arrival_ts AT TIME ZONE z.iana_tz)) AS local_hour,
           count(*),
           avg(extract(epoch FROM (d.provider_seen_ts - d.arrival_ts)) / 60)
      FROM stg.ed_event_derived d
      JOIN stg.organizations o  ON o.organization_id = d.organization_id
      JOIN ref.state_timezone z ON z.state_code      = o.state_code
     GROUP BY 1, 2
$q$);

SELECT ref.capture_plan('emergency_encounters_by_org', 'tuned', $q$
    SELECT e.organization_id, count(*), avg(e.total_claim_cost)
      FROM stg.encounters e
     WHERE e.encounter_class = 'emergency'
       AND e.start_ts >= timestamptz '2010-01-01'
     GROUP BY e.organization_id
$q$);


-- =====================================================================
-- THE COMPARISON
-- =====================================================================
\echo ''
\echo '=== before / after ==='
-- SHARED_READ AND SHARED_HIT ARE REPORTED SEPARATELY, deliberately.
--
-- The first version of this report summed them into one "buffers"
-- number, and that made a genuine 3x I/O improvement look like a 264%
-- regression. The two are not comparable units:
--
--   shared_read = a page fetched from disk.    Expensive.
--   shared_hit  = a page already in memory.    Cheap.
--
-- An index-only scan walks a narrow index and revisits its leaf pages
-- many times, so it racks up huge HIT counts while collapsing READ
-- counts. Adding them together hides exactly the effect you are trying
-- to measure. Disk reads are the number that tracks wall-clock here.
SELECT
    b.query_label,
    round(b.exec_ms, 1)                                    AS baseline_ms,
    round(t.exec_ms, 1)                                    AS tuned_ms,
    round(b.exec_ms / nullif(t.exec_ms, 0), 1) || 'x'      AS speedup,
    b.shared_read                                          AS baseline_disk_reads,
    t.shared_read                                          AS tuned_disk_reads,
    round(100.0 * (1 - t.shared_read::numeric
                       / nullif(b.shared_read, 0)), 1)     AS pct_less_disk_io,
    b.shared_hit                                           AS baseline_mem_hits,
    t.shared_hit                                           AS tuned_mem_hits
  FROM mart.plan_capture b
  JOIN mart.plan_capture t
    ON t.query_label = b.query_label AND t.phase = 'tuned'
 WHERE b.phase = 'baseline'
 ORDER BY b.exec_ms - t.exec_ms DESC;


-- ---------------------------------------------------------------------
-- Access path change: WHICH plan node replaced which.
-- The number is the headline; this is the explanation.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== access paths: what the planner switched to ==='
WITH nodes AS (
    SELECT query_label, phase,
           jsonb_path_query(plan_json, '$.**."Node Type"') #>> '{}' AS node_type
      FROM mart.plan_capture
)
SELECT query_label,
       string_agg(DISTINCT node_type, ', ') FILTER (WHERE phase = 'baseline') AS baseline_nodes,
       string_agg(DISTINCT node_type, ', ') FILTER (WHERE phase = 'tuned')    AS tuned_nodes
  FROM nodes
 GROUP BY query_label
 ORDER BY query_label;


-- ---------------------------------------------------------------------
-- Which indexes the planner actually chose.
--
-- IMPORTANT CAVEAT on reading this table: the counts come from
-- pg_stat_user_indexes, which accumulates since the last stats reset.
-- The tuning indexes were created in 31, so in practice these numbers
-- reflect only the six captured benchmark queries. An index at zero here
-- is unused BY THIS BENCHMARK SET -- it may still serve the Q3/Q5
-- analysis scripts, which are not part of the capture.
--
-- Claiming "unused therefore useless" off this table would be exactly
-- the kind of overreach the rest of the project avoids. What it does
-- prove is which indexes the planner preferred for the queries they
-- were designed for.
--
-- ix_enc_start_patient_WRONGORDER is expected at zero. That is the point
-- of it -- see comment 9 in 31_indexes_tuned.sql.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== index usage across the six benchmark queries ==='
SELECT
    indexrelname                                   AS index_name,
    relname                                        AS table_name,
    idx_scan                                       AS scans_in_benchmark,
    pg_size_pretty(pg_relation_size(indexrelid))   AS size,
    CASE WHEN idx_scan > 0 THEN 'chosen by planner'
         ELSE 'not chosen for these 6 queries' END AS verdict
  FROM pg_stat_user_indexes
 WHERE schemaname = 'stg'
   AND indexrelname LIKE 'ix_%'
 ORDER BY idx_scan DESC, pg_relation_size(indexrelid) DESC;


-- ---------------------------------------------------------------------
-- Estimate vs actual: is the planner's model of the data any good?
--
-- A large ratio means the planner is guessing badly, which is a
-- different problem from a missing index and has a different fix
-- (extended statistics, or a raised statistics target). Worth
-- distinguishing -- adding indexes to fix a bad estimate does not work.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== planner estimate accuracy on the tuned plans ==='
SELECT
    query_label,
    -- numeric, not bigint: 'Actual Rows' is averaged across loops and
    -- comes back fractional (e.g. "4657.00") whenever a node executed
    -- more than once. Casting straight to bigint fails on those.
    (plan_json -> 0 -> 'Plan' ->> 'Plan Rows')::numeric    AS estimated_rows,
    (plan_json -> 0 -> 'Plan' ->> 'Actual Rows')::numeric  AS actual_rows,
    round(
        greatest((plan_json -> 0 -> 'Plan' ->> 'Plan Rows')::numeric,
                 (plan_json -> 0 -> 'Plan' ->> 'Actual Rows')::numeric)
      / nullif(least((plan_json -> 0 -> 'Plan' ->> 'Plan Rows')::numeric,
                     (plan_json -> 0 -> 'Plan' ->> 'Actual Rows')::numeric), 0)
    , 1)                                                  AS misestimate_factor
  FROM mart.plan_capture
 WHERE phase = 'tuned'
 ORDER BY misestimate_factor DESC NULLS LAST;


-- ---------------------------------------------------------------------
-- Cleanup: retire the deliberately-wrong control index.
--
-- ix_enc_start_patient_WRONGORDER exists to be measured, not kept. Its
-- zero-scan result is recorded in the report above and written up in
-- docs/index_tuning.md, so its job is done. Leaving it in place would
-- cost write throughput and 14 MB to prove a point that is already
-- proven -- which is precisely the anti-pattern the writeup argues
-- against. Practising what the document preaches.
--
-- 31_indexes_tuned.sql recreates it, so the demonstration still works on
-- a fresh run of the full sequence.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== retiring the control index ==='
SELECT 'ix_enc_start_patient_WRONGORDER' AS dropping,
       idx_scan                          AS scans_recorded,
       pg_size_pretty(pg_relation_size(indexrelid)) AS reclaimed
  FROM pg_stat_user_indexes
 WHERE indexrelname = 'ix_enc_start_patient_wrongorder';

DROP INDEX IF EXISTS stg.ix_enc_start_patient_WRONGORDER;
