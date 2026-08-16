-- =====================================================================
-- Q4. Which doctors handle the highest number of cases?
--
--     psql -U postgres -d healthcare_rcm -f sql/13_q4_doctor_caseload.sql
--
-- Ranking clinicians on raw encounter count is unfair in three specific
-- ways, and each is corrected below:
--
--   1. TENURE. Someone active for 20 years beats someone active for 2,
--      regardless of how hard either works. Fixed by normalising to
--      cases per active day.
--
--   2. CASE MIX. Someone seeing 30 wellness visits a day and someone
--      seeing 3 ICU admissions are not comparable. Normally you would
--      fix this by ranking within department -- but every Synthea
--      provider is 'GENERAL PRACTICE', so that dimension does not exist.
--      Fixed instead by ranking within FACILITY and reporting each
--      provider's acute-care share, which is real.
--
--   3. INTENSITY. Encounter count ignores how long each took. Reported
--      alongside as hours delivered.
--
-- The raw ranking is shown first anyway, because it is what was asked
-- for -- but it should not be the number anyone acts on.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- Reusable base: one row per provider with all the measures.
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS mart.v_provider_caseload CASCADE;

CREATE VIEW mart.v_provider_caseload AS
SELECT
    p.provider_id,
    p.provider_name,
    o.organization_id,
    o.org_name,
    o.state_code,
    -- Case-mix signal that actually exists in this data: what fraction
    -- of this provider's work is acute rather than ambulatory.
    round(100.0 * count(*) FILTER (WHERE sl.care_setting = 'Acute')
          / nullif(count(e.encounter_id), 0), 1)               AS pct_acute,
    count(DISTINCT sl.service_line)                            AS service_lines_covered,
    count(e.encounter_id)                                      AS encounters,
    count(DISTINCT e.patient_id)                               AS distinct_patients,
    count(DISTINCT e.start_ts::date)                           AS active_days,
    min(e.start_ts)                                            AS first_encounter,
    max(e.start_ts)                                            AS last_encounter,
    round(sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 3600)::numeric, 1)
                                                               AS hours_delivered,
    round(avg(extract(epoch FROM (e.stop_ts - e.start_ts)) / 60)::numeric, 1)
                                                               AS avg_minutes_per_encounter,
    -- Tenure-normalised: the fair comparison.
    round(count(e.encounter_id)::numeric
          / nullif(count(DISTINCT e.start_ts::date), 0), 2)     AS cases_per_active_day,
    round(sum(e.total_claim_cost))                             AS total_billed,
    round(avg(e.total_claim_cost), 2)                          AS avg_billed_per_case
  FROM stg.providers p
  LEFT JOIN stg.encounters e    ON e.provider_id     = p.provider_id
  LEFT JOIN stg.organizations o ON o.organization_id = p.organization_id
  LEFT JOIN ref.service_line sl ON sl.encounter_description = e.description
 GROUP BY p.provider_id, p.provider_name, o.organization_id, o.org_name, o.state_code;


-- ---------------------------------------------------------------------
-- REPORT 1 -- the question as asked
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q4a. Highest case volume (raw) ==='
SELECT
    dense_rank() OVER (ORDER BY encounters DESC) AS rk,
    provider_name,
    org_name,
    state_code,
    encounters,
    distinct_patients,
    active_days,
    cases_per_active_day,
    pct_acute,
    hours_delivered
  FROM mart.v_provider_caseload
 WHERE encounters > 0
 ORDER BY encounters DESC
 LIMIT 20;


-- ---------------------------------------------------------------------
-- REPORT 2 -- tenure-adjusted
--
-- Volume floor of 100 encounters: without it, a provider with 3 cases on
-- 1 day scores 3.0 cases/day and tops the list on pure noise.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q4b. Busiest per active day (min 100 encounters) ==='
SELECT
    dense_rank() OVER (ORDER BY cases_per_active_day DESC) AS rk,
    provider_name,
    org_name,
    encounters,
    active_days,
    cases_per_active_day,
    avg_minutes_per_encounter,
    -- The comparison that makes the point: rank moves, sometimes a lot.
    dense_rank() OVER (ORDER BY encounters DESC)           AS rank_by_raw_volume
  FROM mart.v_provider_caseload
 WHERE encounters >= 100
 ORDER BY cases_per_active_day DESC
 LIMIT 20;


-- ---------------------------------------------------------------------
-- REPORT 3 -- top performer WITHIN each facility
--
-- Peer comparison has to be against a comparable peer group. Department
-- would be the natural one and does not exist here (every provider is
-- 'GENERAL PRACTICE'), so the peer group is the FACILITY: colleagues who
-- share a catchment, a case mix, and a staffing model.
--
-- percent_rank shows where each provider sits inside their own
-- facility's distribution -- 0.99 means busier than 99% of colleagues.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q4c. Busiest provider at each of the 15 largest facilities ==='
WITH ranked AS (
    SELECT *,
           row_number() OVER (PARTITION BY organization_id ORDER BY encounters DESC) AS rk,
           round(percent_rank() OVER (PARTITION BY organization_id
                                      ORDER BY encounters)::numeric, 3) AS pctile_in_facility,
           round(avg(encounters) OVER (PARTITION BY organization_id), 1) AS facility_avg,
           count(*) OVER (PARTITION BY organization_id)                  AS peers_at_facility
      FROM mart.v_provider_caseload
     WHERE encounters > 0
)
SELECT org_name,
       state_code,
       provider_name,
       encounters,
       peers_at_facility,
       facility_avg,
       round(encounters / nullif(facility_avg, 0), 2) AS vs_facility_average,
       pctile_in_facility,
       cases_per_active_day
  FROM ranked
 WHERE rk = 1
   AND organization_id IN (SELECT organization_id
                             FROM mart.v_provider_caseload
                            WHERE encounters > 0
                            GROUP BY organization_id
                            ORDER BY sum(encounters) DESC
                            LIMIT 15)
 ORDER BY encounters DESC;


-- ---------------------------------------------------------------------
-- REPORT 4 -- workload concentration
--
-- What share of all encounters the top 10% of providers handle. High
-- concentration is a staffing risk, not an achievement.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q4d. Workload concentration by provider decile ==='
WITH deciled AS (
    SELECT ntile(10) OVER (ORDER BY encounters DESC) AS decile, encounters
      FROM mart.v_provider_caseload
     WHERE encounters > 0
)
SELECT decile,
       count(*)                                                        AS providers,
       sum(encounters)                                                 AS encounters,
       round(100.0 * sum(encounters) / sum(sum(encounters)) OVER (), 1) AS pct_of_all,
       round(100.0 * sum(sum(encounters)) OVER (ORDER BY decile
                                                ROWS UNBOUNDED PRECEDING)
             / sum(sum(encounters)) OVER (), 1)                        AS cumulative_pct
  FROM deciled
 GROUP BY decile
 ORDER BY decile;


-- ---------------------------------------------------------------------
-- REPORT 5 -- providers with no recorded encounters
--
-- Synthea creates a provider record per facility slot, and many never
-- see a patient. They must be excluded from every average above --
-- leaving them in would drag the department mean toward zero and make
-- every real clinician look like an outlier.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q4e. Providers with zero encounters (excluded from the above) ==='
SELECT count(*) FILTER (WHERE encounters = 0)                     AS providers_with_no_cases,
       count(*)                                                   AS providers_total,
       round(100.0 * count(*) FILTER (WHERE encounters = 0) / count(*), 1)
                                                                  AS pct_inactive
  FROM mart.v_provider_caseload;
