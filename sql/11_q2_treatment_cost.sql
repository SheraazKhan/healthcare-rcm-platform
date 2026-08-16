-- =====================================================================
-- Q2. What is the average treatment cost?
--
--     psql -U postgres -d healthcare_rcm -f sql/11_q2_treatment_cost.sql
--
-- "Average treatment cost" is normally three different numbers, and
-- conflating them is the most common mistake in healthcare finance
-- reporting:
--
--   BILLED     -- the chargemaster price. Almost nobody pays it.
--   ALLOWED    -- billed less contractual write-offs. The negotiated price.
--   COLLECTED  -- cash that actually arrived.
--
-- WHAT THIS SOURCE SUPPORTS -- stated up front rather than discovered in
-- the output.
--
-- Synthea emits no ADJUSTMENT transactions at all. Every claim is
-- eventually paid in full. So in this dataset BILLED = ALLOWED =
-- COLLECTED, and any "collection rate" or "write-off rate" is 100% / 0%
-- by construction. Presenting that as a finding would be presenting a
-- property of the simulator as a property of healthcare.
--
-- The distinction that IS real here, and does vary substantially, is WHO
-- pays: insurer versus patient. That runs from about 2% patient
-- responsibility on public plans to nearly 37% on commercial ones. This
-- script therefore reports cost levels and the payer/patient split, and
-- says plainly where the billed-vs-collected question cannot be answered.
--
-- Throughout: MEDIAN, not just mean. Healthcare cost distributions have
-- long right tails and the mean lands somewhere no actual patient sat.
-- Both are reported so the skew is visible.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- REPORT 1 -- headline: the three numbers side by side
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q2a. Cost per encounter by service line ==='
SELECT
    f.service_line,
    count(*)                                                                   AS claims,
    round(avg(f.gross_charges), 2)                                             AS mean_billed,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY f.gross_charges)::numeric, 2)
                                                                               AS median_billed,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY f.gross_charges)::numeric, 2)
                                                                               AS p90_billed,
    -- Skew check. Far from 1.0 means the mean is being dragged by
    -- outliers and the median is the honest headline.
    round((avg(f.gross_charges)
           / nullif(percentile_cont(0.5) WITHIN GROUP (ORDER BY f.gross_charges), 0))::numeric, 2)
                                                                               AS mean_over_median,
    round(100.0 * sum(f.patient_paid)
          / nullif(sum(f.total_collected), 0), 1)                              AS pct_paid_by_patient,
    round(sum(f.gross_charges))                                                AS total_billed
  FROM mart.claim_financials f
 WHERE f.service_line IS NOT NULL
 GROUP BY f.service_line
 ORDER BY mean_billed DESC;


-- ---------------------------------------------------------------------
-- REPORT 2 -- by payer
--
-- Same service, different price, depending on who is paying. This is
-- the contractual-discount structure made visible.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q2b. Cost and patient burden by payer ==='
SELECT
    coalesce(payer_name, '(no payer on claim)')                       AS payer,
    count(*)                                                          AS claims,
    round(avg(gross_charges), 2)                                      AS mean_billed,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY gross_charges)::numeric, 2)
                                                                      AS median_billed,
    round(sum(insurance_paid))                                        AS insurance_paid,
    round(sum(patient_paid))                                          AS patient_paid,
    -- The real signal in this dataset: public plans leave almost nothing
    -- on the patient, commercial plans leave 20-37%. That gap is where
    -- bad debt and collections effort actually originate.
    round(100.0 * sum(patient_paid)
          / nullif(sum(total_collected), 0), 1)                       AS pct_paid_by_patient,
    round(avg(patient_paid), 2)                                       AS avg_patient_owes
  FROM mart.claim_financials
 GROUP BY payer_name
HAVING count(*) >= 100
 ORDER BY pct_paid_by_patient DESC NULLS LAST;


-- ---------------------------------------------------------------------
-- REPORT 3 -- by department, with the tail quantified
--
-- p90 and p99 alongside the mean. In a capitated or budgeting context
-- the tail is the risk, and the mean tells you nothing about it.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q2c. Cost distribution by care setting ==='
SELECT
    coalesce(care_setting, '(unassigned)')                                        AS care_setting,
    count(*)                                                                      AS claims,
    round(percentile_cont(0.5)  WITHIN GROUP (ORDER BY gross_charges)::numeric, 2) AS p50,
    round(percentile_cont(0.9)  WITHIN GROUP (ORDER BY gross_charges)::numeric, 2) AS p90,
    round(percentile_cont(0.99) WITHIN GROUP (ORDER BY gross_charges)::numeric, 2) AS p99,
    round(avg(gross_charges), 2)                                                  AS mean,
    round(max(gross_charges), 2)                                                  AS max,
    round(sum(gross_charges))                                                     AS total_billed
  FROM mart.claim_financials
 GROUP BY care_setting
HAVING count(*) >= 100
 ORDER BY mean DESC;


-- ---------------------------------------------------------------------
-- REPORT 4 -- cost concentration across patients
--
-- The "5% of patients drive 50% of spend" check. Uses NTILE to bucket
-- patients by their own total billed.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q2d. Spend concentration by patient decile ==='
WITH per_patient AS (
    SELECT patient_id,
           sum(gross_charges)   AS total_billed,
           sum(total_collected) AS total_collected
      FROM mart.claim_financials
     GROUP BY patient_id
), deciled AS (
    SELECT *, ntile(10) OVER (ORDER BY total_billed DESC) AS decile
      FROM per_patient
)
SELECT decile,
       count(*)                                                          AS patients,
       round(sum(total_billed))                                          AS billed,
       round(100.0 * sum(total_billed) / sum(sum(total_billed)) OVER (), 1)
                                                                         AS pct_of_all_billed,
       round(100.0 * sum(sum(total_billed)) OVER (ORDER BY decile
                                                  ROWS UNBOUNDED PRECEDING)
             / sum(sum(total_billed)) OVER (), 1)                        AS cumulative_pct,
       round(avg(total_billed), 2)                                       AS mean_per_patient
  FROM deciled
 GROUP BY decile
 ORDER BY decile;
