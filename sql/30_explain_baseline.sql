-- =====================================================================
-- 30_explain_baseline.sql  --  capture plans BEFORE any tuning index
--
--     psql -U postgres -d healthcare_rcm -f sql/30_explain_baseline.sql
--
-- Run this BEFORE 31_indexes_tuned.sql. It records EXPLAIN (ANALYZE,
-- BUFFERS) output for the project's heaviest queries into a table, so
-- 32_explain_after.sql can diff against it in SQL rather than by
-- eyeballing two walls of text.
--
-- METHODOLOGY -- the parts that make the comparison honest:
--
--   * Parallelism OFF. Parallel plans are harder to read and their
--     timings vary with what else the machine is doing. We are measuring
--     access paths, not scheduler luck.
--
--   * Each query runs TWICE and only the second is recorded. The first
--     pays for cold shared_buffers; recording it would attribute disk
--     warm-up to the absence of an index.
--
--   * ANALYZE first. Without current statistics the baseline measures
--     stale planner estimates, not missing indexes -- and every "gain"
--     afterwards would be partly fictional.
--
--   * BUFFERS is the honest metric. Wall-clock time on a laptop moves
--     with background load; buffer counts are deterministic. PG18 turns
--     BUFFERS on by default under ANALYZE, but it is stated explicitly
--     here so the script means the same thing on older servers.
-- =====================================================================

\set ON_ERROR_STOP on

SET max_parallel_workers_per_gather = 0;
SET jit = off;   -- JIT compile time is noise at this scale and varies run to run

-- ---------------------------------------------------------------------
-- Plan capture infrastructure
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mart.plan_capture (
    capture_id   bigserial PRIMARY KEY,
    query_label  text        NOT NULL,
    phase        text        NOT NULL CHECK (phase IN ('baseline', 'tuned')),
    captured_at  timestamptz NOT NULL DEFAULT now(),
    exec_ms      numeric,
    plan_ms      numeric,
    shared_hit   bigint,
    shared_read  bigint,
    plan_json    jsonb       NOT NULL,
    UNIQUE (query_label, phase)
);

CREATE OR REPLACE FUNCTION ref.capture_plan(p_label text, p_phase text, p_sql text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    js jsonb;
BEGIN
    -- Warm-up run, discarded. Measures nothing; pays the cold-cache cost.
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || p_sql INTO js;

    -- The recorded run.
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, VERBOSE, FORMAT JSON) ' || p_sql INTO js;

    DELETE FROM mart.plan_capture WHERE query_label = p_label AND phase = p_phase;

    INSERT INTO mart.plan_capture
        (query_label, phase, exec_ms, plan_ms, shared_hit, shared_read, plan_json)
    VALUES (
        p_label, p_phase,
        (js -> 0 ->> 'Execution Time')::numeric,
        (js -> 0 ->> 'Planning Time')::numeric,
        (js -> 0 -> 'Plan' ->> 'Shared Hit Blocks')::bigint,
        (js -> 0 -> 'Plan' ->> 'Shared Read Blocks')::bigint,
        js
    );

    RAISE NOTICE '  captured % [%]: % ms', p_label, p_phase,
        round((js -> 0 ->> 'Execution Time')::numeric, 1);
END $$;

COMMENT ON FUNCTION ref.capture_plan IS
    'Runs a query twice under EXPLAIN ANALYZE and records the second run. '
    'The discarded first run absorbs cold-cache cost so the comparison '
    'between phases measures access paths, not buffer warm-up.';


-- ---------------------------------------------------------------------
-- Fresh statistics before measuring anything.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== refreshing statistics ==='
VACUUM ANALYZE stg.encounters;
VACUUM ANALYZE stg.claim_transactions;
VACUUM ANALYZE stg.claims;
VACUUM ANALYZE stg.conditions;
VACUUM ANALYZE stg.providers;
VACUUM ANALYZE stg.ed_event_derived;


-- ---------------------------------------------------------------------
-- Confirm we are actually running without tuning indexes.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== indexes present at baseline (expect PK/unique constraints only) ==='
SELECT schemaname, tablename, indexname
  FROM pg_indexes
 WHERE schemaname IN ('stg', 'mart')
 ORDER BY tablename, indexname;


\echo ''
\echo '=== capturing baseline plans ==='

-- Q5 readmission: window function over every inpatient stay, partitioned
-- by patient. Without an index this must sort the whole encounter table.
SELECT ref.capture_plan('q5_readmission_window', 'baseline', $q$
    SELECT e.patient_id, e.start_ts,
           lead(e.start_ts) OVER (PARTITION BY e.patient_id ORDER BY e.start_ts)
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_inpatient
$q$);

-- Q1 department load: three-table join with a date filter and a grouped
-- rollup. The classic "filter on one column, group by another" shape.
SELECT ref.capture_plan('q1_department_load', 'baseline', $q$
    SELECT pr.department, o.state_code, count(*), sum(e.total_claim_cost)
      FROM stg.encounters e
      JOIN stg.providers pr     ON pr.provider_id    = e.provider_id
      JOIN stg.organizations o  ON o.organization_id = e.organization_id
     WHERE e.encounter_class = 'inpatient'
       AND e.start_ts >= timestamptz '2015-01-01'
     GROUP BY pr.department, o.state_code
$q$);

-- The billing pivot over 5.5M ledger rows. The single heaviest query in
-- the project and the best candidate for a covering index.
SELECT ref.capture_plan('billing_pivot', 'baseline', $q$
    SELECT t.claim_id,
           sum(CASE WHEN t.txn_type = 'CHARGE'  THEN t.amount   ELSE 0 END),
           sum(CASE WHEN t.txn_type = 'PAYMENT' THEN t.payments ELSE 0 END),
           sum(CASE WHEN t.txn_type = 'ADJUSTMENT' THEN t.adjustments ELSE 0 END)
      FROM stg.claim_transactions t
     GROUP BY t.claim_id
$q$);

-- Narrow lookup: one patient's whole billing history. The shape a
-- patient-account screen issues thousands of times a day, where a seq
-- scan over 5.5M rows is catastrophic and an index is transformative.
--
-- THE PATIENT ID IS RESOLVED ONCE, HERE, AND FROZEN.
--
-- The first version of this benchmark embedded the selection inline:
--
--     WHERE t.patient_id = (SELECT patient_id FROM stg.claim_transactions
--                            GROUP BY patient_id ORDER BY count(*) DESC LIMIT 1)
--
-- That subquery is a full aggregate over all 5.5M rows, and it runs in
-- both phases. It dominated the measurement completely: the reported
-- 2.0x was mostly the cost of the subquery, which no index on
-- patient_id can help, and it understated what the index does for the
-- lookup itself.
--
-- Resolving it into a stored literal makes the timed statement contain
-- only the thing being measured. Storing it in a table (rather than
-- re-selecting it in 32) also guarantees both phases hit the SAME
-- patient -- otherwise a tie in the row counts could silently swap the
-- target between runs and make the comparison meaningless.
DROP TABLE IF EXISTS ref.benchmark_params;

CREATE TABLE ref.benchmark_params AS
SELECT patient_id,
       count(*) AS ledger_rows
  FROM stg.claim_transactions
 GROUP BY patient_id
 ORDER BY count(*) DESC
 LIMIT 1;

\echo ''
\echo '=== benchmark target patient (frozen for both phases) ==='
SELECT patient_id, ledger_rows FROM ref.benchmark_params;

SELECT ref.capture_plan('patient_ledger_lookup', 'baseline',
    'SELECT t.claim_id, t.txn_type, t.amount, t.payments
       FROM stg.claim_transactions t
      WHERE t.patient_id = ''' || (SELECT patient_id FROM ref.benchmark_params)
    || '''::uuid');

-- ED flow with the time-zone join and local-hour bucketing.
SELECT ref.capture_plan('ed_local_hour_rollup', 'baseline', $q$
    SELECT o.state_code,
           extract(hour FROM (d.arrival_ts AT TIME ZONE z.iana_tz)) AS local_hour,
           count(*),
           avg(extract(epoch FROM (d.provider_seen_ts - d.arrival_ts)) / 60)
      FROM stg.ed_event_derived d
      JOIN stg.organizations o  ON o.organization_id = d.organization_id
      JOIN ref.state_timezone z ON z.state_code      = o.state_code
     GROUP BY 1, 2
$q$);

-- Emergency-only encounter scan: the partial-index candidate. Emergency
-- is a small slice of the table, so a full index on encounter_class
-- wastes space that a partial index does not.
SELECT ref.capture_plan('emergency_encounters_by_org', 'baseline', $q$
    SELECT e.organization_id, count(*), avg(e.total_claim_cost)
      FROM stg.encounters e
     WHERE e.encounter_class = 'emergency'
       AND e.start_ts >= timestamptz '2010-01-01'
     GROUP BY e.organization_id
$q$);


\echo ''
\echo '=== baseline summary ==='
SELECT query_label,
       round(exec_ms, 1)          AS exec_ms,
       shared_hit + shared_read   AS total_buffers,
       shared_read                AS disk_reads,
       -- The top-level node type: what access path the planner chose.
       plan_json -> 0 -> 'Plan' ->> 'Node Type' AS top_node
  FROM mart.plan_capture
 WHERE phase = 'baseline'
 ORDER BY exec_ms DESC;

\echo ''
\echo 'Baseline captured. Now run sql/31_indexes_tuned.sql, then sql/32_explain_after.sql.'
