-- =====================================================================
-- 31_indexes_tuned.sql  --  composite, covering, and partial indexes
--
--     psql -U postgres -d healthcare_rcm -f sql/31_indexes_tuned.sql
--
-- Run AFTER 30_explain_baseline.sql. Every index below exists because a
-- captured baseline plan showed a specific problem -- a sequential scan
-- on a filtered query, a sort feeding a window function, a heap fetch
-- that a covering index could eliminate. None of them were guessed.
--
-- The reasoning is recorded next to each one, because "which index" is
-- the easy half; "why that column order" is the half that gets a
-- candidate hired.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- 1. Readmission window scan
--
-- Baseline: Seq Scan on stg.encounters -> Sort -> WindowAgg. The sort
-- exists purely to satisfy PARTITION BY patient_id ORDER BY start_ts.
--
-- An index in exactly that order lets the planner skip the sort: it can
-- walk the index and feed the WindowAgg pre-ordered.
--
-- Column ORDER is not arbitrary. (patient_id, start_ts) matches the
-- window's partition-then-order structure. (start_ts, patient_id) would
-- be useless for this query -- it would produce global time order, and
-- the executor would still have to re-sort within each patient. This is
-- the leading-column rule, and 32_explain_after.sql demonstrates it
-- empirically with a deliberately-wrong index.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_enc_patient_start
    ON stg.encounters (patient_id, start_ts);


-- ---------------------------------------------------------------------
-- 2. Department load rollup
--
-- Baseline filters on encounter_class and start_ts, then groups. Leading
-- with the equality predicate (encounter_class) and following with the
-- range (start_ts) is the standard rule: a btree can only use ONE range
-- column, and only after all equality columns are pinned.
--
-- Reversing these -- (start_ts, encounter_class) -- would force a scan of
-- the whole date range with a filter applied per row.
--
-- organization_id rides along in INCLUDE rather than as a key column: it
-- is needed for output, never for searching or ordering, so putting it
-- in the key would only make every index entry bigger.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_enc_class_start
    ON stg.encounters (encounter_class, start_ts)
    INCLUDE (organization_id, provider_id, total_claim_cost);


-- ---------------------------------------------------------------------
-- 3. The billing pivot -- covering index for an index-only scan
--
-- This is the big one: 5.5M rows aggregated by claim_id, reading five
-- columns. Baseline is a full sequential scan plus a hash aggregate.
--
-- With claim_id as the key and the measures in INCLUDE, the entire query
-- can be answered from the index without touching the heap at all --
-- an Index Only Scan. That matters because the index is far narrower
-- than the table: claim_transactions has 33 columns and the pivot needs
-- 6 of them.
--
-- CAVEAT worth stating: index-only scans still consult the visibility
-- map, so they are only truly heap-free on a well-vacuumed table.
-- 30_explain_baseline.sql runs VACUUM ANALYZE first for exactly this
-- reason; without it the "index only" scan still does heap fetches and
-- the measured gain would be an artefact of vacuum state rather than of
-- the index.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_txn_claim_type_covering
    ON stg.claim_transactions (claim_id, txn_type)
    INCLUDE (amount, payments, adjustments, transfers);


-- ---------------------------------------------------------------------
-- 4. Patient ledger lookup
--
-- The narrow, high-frequency query: one patient's transactions. Baseline
-- is a 5.5M-row sequential scan to return a few hundred rows -- the
-- textbook case where an index is transformative rather than marginal.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_txn_patient
    ON stg.claim_transactions (patient_id, from_date);


-- ---------------------------------------------------------------------
-- 5. Emergency encounters -- PARTIAL index
--
-- Emergency is a minority of encounters, and every ED query filters on
-- it. A partial index stores ONLY those rows.
--
-- Two advantages over a full index on (encounter_class, start_ts):
-- it is a fraction of the size, so more of it stays cached; and the
-- predicate is proven at plan time, so no per-row recheck is needed.
--
-- The tradeoff, stated honestly: it serves exactly one predicate. A
-- query filtering on 'inpatient' cannot use it at all. Partial indexes
-- trade generality for size, which is a good trade only when the
-- predicate is genuinely hot -- as it is here, and would not be for a
-- rarely-queried class.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_enc_emergency_partial
    ON stg.encounters (organization_id, start_ts)
    INCLUDE (total_claim_cost)
    WHERE encounter_class = 'emergency';


-- ---------------------------------------------------------------------
-- 6. Conditions by code -- Q3
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_cond_code
    ON stg.conditions (code) INCLUDE (patient_id, encounter_id);

CREATE INDEX IF NOT EXISTS ix_cond_encounter
    ON stg.conditions (encounter_id);


-- ---------------------------------------------------------------------
-- 7. Claims by encounter -- the join the billing mart depends on
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_claims_encounter
    ON stg.claims (encounter_id);

CREATE INDEX IF NOT EXISTS ix_claims_patient_service
    ON stg.claims (patient_id, service_date);


-- ---------------------------------------------------------------------
-- 8. Provider caseload -- Q4
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_enc_provider
    ON stg.encounters (provider_id) INCLUDE (start_ts, stop_ts, total_claim_cost);


-- ---------------------------------------------------------------------
-- 9. A DELIBERATELY WRONG INDEX
--
-- Not a mistake -- a control. This has the same two columns as index 1
-- in the opposite order. 32_explain_after.sql shows the planner ignoring
-- it for the readmission query while happily using ix_enc_patient_start.
--
-- Having an index the optimiser refuses to use is more instructive than
-- five that all work: it demonstrates that column order is a property of
-- the QUERY, not a style preference, and that adding indexes is not
-- free -- this one costs write throughput and disk for no read benefit.
-- Drop it after reading the comparison.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_enc_start_patient_WRONGORDER
    ON stg.encounters (start_ts, patient_id);


-- ---------------------------------------------------------------------
-- Refresh statistics so the planner costs these fairly.
-- ---------------------------------------------------------------------
VACUUM ANALYZE stg.encounters;
VACUUM ANALYZE stg.claim_transactions;
VACUUM ANALYZE stg.claims;
VACUUM ANALYZE stg.conditions;


\echo ''
\echo '=== index sizes ==='
SELECT
    i.relname                                        AS index_name,
    t.relname                                        AS table_name,
    pg_size_pretty(pg_relation_size(i.oid))          AS index_size,
    pg_size_pretty(pg_relation_size(t.oid))          AS table_size,
    round(100.0 * pg_relation_size(i.oid)
          / nullif(pg_relation_size(t.oid), 0), 1)   AS pct_of_table
  FROM pg_class i
  JOIN pg_index x  ON x.indexrelid = i.oid
  JOIN pg_class t  ON t.oid = x.indrelid
  JOIN pg_namespace n ON n.oid = i.relnamespace
 WHERE n.nspname = 'stg'
   AND i.relname LIKE 'ix_%'
 ORDER BY pg_relation_size(i.oid) DESC;

\echo ''
\echo 'Indexes created. Now run sql/32_explain_after.sql.'
