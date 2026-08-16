-- =====================================================================
-- Q3. Which diagnosis is most common?
--
--     psql -U postgres -d healthcare_rcm -f sql/12_q3_common_diagnosis.sql
--
-- "Most common" has a trap in it. Count every condition row and the
-- answer will be something chronic -- hypertension, say -- because a
-- chronic condition is recorded once and then persists, and because a
-- patient with it appears in the data for decades.
--
-- Three different questions, three different answers:
--   Q3a  most frequently RECORDED     -- raw row count
--   Q3b  most PREVALENT               -- distinct patients affected
--   Q3c  most EXPENSIVE               -- cost-weighted
--
-- A revenue-cycle team cares about the third. A public-health team cares
-- about the second. Only a dashboard cares about the first.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- REPORT 1 -- the three rankings side by side
--
-- Rankings are computed independently and joined, so the DIVERGENCE is
-- visible. A condition ranked 1st by frequency and 40th by cost is the
-- most interesting row in the table.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q3a. Frequency vs prevalence vs cost ==='
WITH by_frequency AS (
    SELECT code, description,
           count(*)                     AS recordings,
           count(DISTINCT patient_id)   AS patients
      FROM stg.conditions
     GROUP BY code, description
), by_cost AS (
    -- Cost attributed via the encounter the diagnosis was recorded on.
    SELECT c.code,
           sum(e.total_claim_cost)      AS attributed_cost
      FROM stg.conditions c
      JOIN stg.encounters e ON e.encounter_id = c.encounter_id
     GROUP BY c.code
), total AS (
    SELECT count(DISTINCT patient_id)::numeric AS all_patients FROM stg.patients
)
SELECT
    f.description,
    f.recordings,
    f.patients,
    round(100.0 * f.patients / t.all_patients, 2)              AS pct_of_population,
    round(coalesce(c.attributed_cost, 0))                      AS attributed_cost,
    round(coalesce(c.attributed_cost, 0) / f.patients)          AS cost_per_patient,
    rank() OVER (ORDER BY f.recordings DESC)                    AS rank_by_frequency,
    rank() OVER (ORDER BY f.patients DESC)                      AS rank_by_prevalence,
    rank() OVER (ORDER BY coalesce(c.attributed_cost, 0) DESC)  AS rank_by_cost
  FROM by_frequency f
  LEFT JOIN by_cost c ON c.code = f.code
  CROSS JOIN total t
 ORDER BY f.recordings DESC
 LIMIT 25;


-- ---------------------------------------------------------------------
-- REPORT 2 -- biggest disagreements between frequency and cost
--
-- The actionable list: conditions that are cheap and everywhere (noise
-- in a cost review) versus rare and ruinous (where the money is).
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q3b. Where frequency and cost rankings disagree most ==='
WITH ranked AS (
    SELECT c.code, c.description,
           count(*)                                        AS recordings,
           sum(e.total_claim_cost)                         AS attributed_cost,
           rank() OVER (ORDER BY count(*) DESC)             AS rk_freq,
           rank() OVER (ORDER BY sum(e.total_claim_cost) DESC) AS rk_cost
      FROM stg.conditions c
      JOIN stg.encounters e ON e.encounter_id = c.encounter_id
     GROUP BY c.code, c.description
    HAVING count(*) >= 50
)
SELECT description,
       recordings,
       round(attributed_cost)      AS attributed_cost,
       rk_freq,
       rk_cost,
       rk_freq - rk_cost           AS rank_gap,
       CASE WHEN rk_freq < rk_cost THEN 'common but cheap'
            ELSE 'rare but expensive' END AS profile
  FROM ranked
 ORDER BY abs(rk_freq - rk_cost) DESC
 LIMIT 20;


-- ---------------------------------------------------------------------
-- REPORT 3 -- top diagnosis WITHIN each service line
--
-- RANK() with PARTITION BY. The overall top-10 is dominated by primary
-- care; this surfaces what each service line actually sees.
--
-- Service line comes from 03b_service_lines.sql, NOT provider specialty:
-- every Synthea provider is 'GENERAL PRACTICE', so specialty cannot
-- partition anything.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q3c. Top 3 diagnoses per service line ==='
WITH dept_dx AS (
    SELECT sl.service_line AS department,
           c.description,
           count(*) AS n
      FROM stg.conditions c
      JOIN stg.encounters e  ON e.encounter_id = c.encounter_id
      JOIN ref.service_line sl ON sl.encounter_description = e.description
     GROUP BY 1, 2
), ranked AS (
    SELECT *,
           rank() OVER (PARTITION BY department ORDER BY n DESC) AS rk,
           round(100.0 * n / sum(n) OVER (PARTITION BY department), 1) AS pct_of_dept
      FROM dept_dx
)
SELECT department AS service_line, rk, description, n AS recordings, pct_of_dept
  FROM ranked
 WHERE rk <= 3
   AND department IN (SELECT sl.service_line
                        FROM stg.encounters e
                        JOIN ref.service_line sl ON sl.encounter_description = e.description
                       GROUP BY 1 ORDER BY count(*) DESC LIMIT 8)
 ORDER BY department, rk;


-- ---------------------------------------------------------------------
-- REPORT 4 -- diagnoses driving emergency presentations
--
-- Restricted to the ED. Ambulatory-care-sensitive conditions showing up
-- here are the ones a care-management programme would target: they
-- represent primary care that did not happen.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q3d. Top diagnoses on emergency encounters ==='
SELECT
    c.description,
    count(*)                                            AS ed_presentations,
    count(DISTINCT c.patient_id)                        AS distinct_patients,
    round(count(*)::numeric / count(DISTINCT c.patient_id), 2)
                                                        AS presentations_per_patient,
    round(avg(e.total_claim_cost), 2)                   AS avg_cost,
    round(sum(e.total_claim_cost))                      AS total_cost
  FROM stg.conditions c
  JOIN stg.encounters e       ON e.encounter_id   = c.encounter_id
  JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
 WHERE ec.is_emergency
 GROUP BY c.description
 ORDER BY ed_presentations DESC
 LIMIT 20;
