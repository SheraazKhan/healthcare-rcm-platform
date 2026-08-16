-- =====================================================================
-- Q5. What is the readmission rate?
--
--     psql -U postgres -d healthcare_rcm -f sql/14_q5_readmission.sql
--
-- This is the question where the exclusion logic IS the analysis.
--
-- A naive "count patients with two admissions within 30 days, divide by
-- admissions" overstates the rate substantially, because it counts
-- things that are not readmissions:
--
--   TRANSFERS. A patient moved between facilities generates a discharge
--   and an admission hours apart. That is one episode of care, not two.
--   Excluded: any admission starting within 24h of the prior discharge.
--
--   DEATHS. A patient who died in hospital cannot be readmitted. Leaving
--   them in the denominator makes the rate look artificially low.
--
--   THE LAST ADMISSION. The most recent stay in the dataset has no
--   30-day window after it to observe. Counting it as "not readmitted"
--   biases the rate downward -- a censoring problem, not a data problem.
--   Excluded: discharges within 30 days of the dataset's end.
--
-- CMS's actual measure also excludes planned readmissions, which needs a
-- procedure-code classification this dataset does not support. That is a
-- stated limitation, not an oversight -- so this is an ALL-CAUSE rate and
-- is labelled as such throughout.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- Base: inpatient stays, each with the patient's next admission.
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS mart.v_readmissions CASCADE;

CREATE VIEW mart.v_readmissions AS
WITH inpatient AS (
    SELECT e.encounter_id,
           e.patient_id,
           e.organization_id,
           e.provider_id,
           e.start_ts  AS admit_ts,
           e.stop_ts   AS discharge_ts,
           e.total_claim_cost,
           p.death_date,
           -- LEAD is the whole trick: reach forward to this patient's
           -- next admission without a self-join.
           lead(e.start_ts) OVER (PARTITION BY e.patient_id ORDER BY e.start_ts)
                                  AS next_admit_ts,
           lead(e.encounter_id) OVER (PARTITION BY e.patient_id ORDER BY e.start_ts)
                                  AS next_encounter_id
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
      JOIN stg.patients p         ON p.patient_id       = e.patient_id
     WHERE ec.is_inpatient
), bounds AS (
    SELECT max(stop_ts) AS data_end FROM stg.encounters
)
SELECT
    i.*,
    b.data_end,
    i.next_admit_ts - i.discharge_ts                         AS gap_to_next,

    -- --- exclusion flags, each independently inspectable --------------
    (i.death_date IS NOT NULL
     AND i.discharge_ts::date >= i.death_date - 1)           AS excl_died,

    (i.next_admit_ts IS NOT NULL
     AND i.next_admit_ts - i.discharge_ts < interval '24 hours')
                                                             AS excl_transfer,

    (i.discharge_ts > b.data_end - interval '30 days')       AS excl_censored,

    -- --- the outcome --------------------------------------------------
    (i.next_admit_ts IS NOT NULL
     AND i.next_admit_ts - i.discharge_ts >= interval '24 hours'
     AND i.next_admit_ts - i.discharge_ts <= interval '30 days')
                                                             AS is_readmission_30d,

    (i.next_admit_ts IS NOT NULL
     AND i.next_admit_ts - i.discharge_ts >= interval '24 hours'
     AND i.next_admit_ts - i.discharge_ts <= interval '7 days')
                                                             AS is_readmission_7d
  FROM inpatient i
  CROSS JOIN bounds b;


-- ---------------------------------------------------------------------
-- REPORT 1 -- the headline, with the funnel that produced it
--
-- Showing the denominator being built is the point. A bare "readmission
-- rate: 11.4%" is unauditable.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q5a. 30-day all-cause readmission rate, with exclusion funnel ==='
WITH funnel AS (
    SELECT
        count(*)                                                      AS all_inpatient_stays,
        count(*) FILTER (WHERE excl_died)                             AS excluded_died,
        count(*) FILTER (WHERE excl_transfer AND NOT excl_died)       AS excluded_transfer,
        count(*) FILTER (WHERE excl_censored AND NOT excl_died
                               AND NOT excl_transfer)                 AS excluded_censored,
        count(*) FILTER (WHERE NOT excl_died AND NOT excl_transfer
                               AND NOT excl_censored)                 AS eligible_discharges,
        count(*) FILTER (WHERE NOT excl_died AND NOT excl_transfer
                               AND NOT excl_censored
                               AND is_readmission_30d)                AS readmitted_30d,
        count(*) FILTER (WHERE NOT excl_died AND NOT excl_transfer
                               AND NOT excl_censored
                               AND is_readmission_7d)                 AS readmitted_7d
      FROM mart.v_readmissions
)
SELECT all_inpatient_stays,
       excluded_died,
       excluded_transfer,
       excluded_censored,
       eligible_discharges                                            AS denominator,
       readmitted_30d                                                 AS numerator_30d,
       round(100.0 * readmitted_30d / nullif(eligible_discharges, 0), 2)
                                                                      AS readmission_rate_30d_pct,
       round(100.0 * readmitted_7d  / nullif(eligible_discharges, 0), 2)
                                                                      AS readmission_rate_7d_pct,
       -- What the naive calculation would have reported, for contrast.
       round(100.0 * readmitted_30d / nullif(all_inpatient_stays, 0), 2)
                                                                      AS naive_rate_no_exclusions_pct
  FROM funnel;

\echo ''
\echo '(The last two columns are the same numerator over different'
\echo ' denominators. The gap is entirely the exclusion logic.)'


-- ---------------------------------------------------------------------
-- REPORT 2 -- by facility, with a volume floor
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q5b. Readmission rate by facility (min 50 eligible discharges) ==='
SELECT
    o.org_name,
    o.state_code,
    count(*)                                                    AS eligible_discharges,
    count(*) FILTER (WHERE r.is_readmission_30d)                AS readmissions,
    round(100.0 * count(*) FILTER (WHERE r.is_readmission_30d)
          / count(*), 2)                                        AS rate_pct,
    round(avg(extract(epoch FROM (r.discharge_ts - r.admit_ts)) / 86400)::numeric, 2)
                                                                AS avg_los_days,
    round(avg(r.total_claim_cost), 2)                           AS avg_cost
  FROM mart.v_readmissions r
  JOIN stg.organizations o ON o.organization_id = r.organization_id
 WHERE NOT r.excl_died AND NOT r.excl_transfer AND NOT r.excl_censored
 GROUP BY o.org_name, o.state_code
HAVING count(*) >= 50
 ORDER BY rate_pct DESC
 LIMIT 20;


-- ---------------------------------------------------------------------
-- REPORT 3 -- does a short stay predict a bounce-back?
--
-- The classic length-of-stay / readmission tradeoff. If short stays
-- readmit more, discharge pressure is costing more than it saves.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q5c. Readmission rate by length of stay ==='
SELECT
    CASE
      WHEN extract(epoch FROM (discharge_ts - admit_ts)) / 86400 < 1  THEN '< 1 day'
      WHEN extract(epoch FROM (discharge_ts - admit_ts)) / 86400 < 3  THEN '1-3 days'
      WHEN extract(epoch FROM (discharge_ts - admit_ts)) / 86400 < 7  THEN '3-7 days'
      WHEN extract(epoch FROM (discharge_ts - admit_ts)) / 86400 < 14 THEN '7-14 days'
      ELSE '14+ days'
    END                                                         AS los_band,
    count(*)                                                    AS eligible_discharges,
    count(*) FILTER (WHERE is_readmission_30d)                  AS readmissions,
    round(100.0 * count(*) FILTER (WHERE is_readmission_30d) / count(*), 2)
                                                                AS rate_pct
  FROM mart.v_readmissions
 WHERE NOT excl_died AND NOT excl_transfer AND NOT excl_censored
 GROUP BY 1
 ORDER BY min(extract(epoch FROM (discharge_ts - admit_ts)));


-- ---------------------------------------------------------------------
-- REPORT 4 -- how quickly they come back
--
-- The distribution inside the 30-day window. Heavy loading in the first
-- week usually points at discharge process rather than disease course.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q5d. Days to readmission ==='
SELECT
    width_bucket(extract(epoch FROM gap_to_next) / 86400, 0, 30, 6) AS bucket,
    CASE width_bucket(extract(epoch FROM gap_to_next) / 86400, 0, 30, 6)
         WHEN 1 THEN '0-5 days'   WHEN 2 THEN '5-10 days'
         WHEN 3 THEN '10-15 days' WHEN 4 THEN '15-20 days'
         WHEN 5 THEN '20-25 days' ELSE '25-30 days' END            AS window,
    count(*)                                                       AS readmissions,
    round(100.0 * count(*) / sum(count(*)) OVER (), 1)             AS pct_of_readmissions
  FROM mart.v_readmissions
 WHERE is_readmission_30d
   AND NOT excl_died AND NOT excl_transfer AND NOT excl_censored
 GROUP BY 1
 ORDER BY 1;
