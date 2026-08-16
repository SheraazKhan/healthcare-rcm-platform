-- =====================================================================
-- Q1. Which department has the highest patient load?
--
--     psql -U postgres -d healthcare_rcm -f sql/10_q1_department_load.sql
--
-- A NOTE ON "DEPARTMENT" -- this is the honest part.
--
-- The obvious source for department is the provider's SPECIALITY field.
-- Against the real data it is useless: all 3,848 Synthea providers carry
-- the single value 'GENERAL PRACTICE'. Grouping by it returns one row.
--
-- So department here means SERVICE LINE, derived from the encounter's
-- SNOMED type in 03b_service_lines.sql -- 59 distinct clinical encounter
-- types mapped onto 21 service lines, with a completeness gate proving
-- every encounter is covered. That is a derived dimension, but a
-- deterministic function of real recorded clinical data rather than an
-- invented attribute.
--
-- Beyond that, the naive answer -- COUNT(*) GROUP BY, ORDER BY DESC --
-- is misleading in two further ways this script corrects:
--
--   Raw volume is not load. A service line with 40 beds seeing 4,000
--   visits is calmer than one with 4 beds seeing 800. Report 2
--   normalises by capacity.
--
--   Volume is not effort. A wellness visit and a multi-day admission
--   both count as 1. Report 3 weights by occupied bed-days.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- REPORT 1 -- raw volume, with share and rank
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q1a. Encounter volume by service line ==='
SELECT
    s.service_line,
    s.care_setting,
    count(*)                                                        AS encounters,
    count(DISTINCT e.patient_id)                                    AS distinct_patients,
    round(100.0 * count(*) / sum(count(*)) OVER (), 2)              AS pct_of_encounters,
    -- Running share: how few service lines account for most of the work.
    round(100.0 * sum(count(*)) OVER (ORDER BY count(*) DESC
                                      ROWS UNBOUNDED PRECEDING)
          / sum(count(*)) OVER (), 1)                               AS cumulative_pct,
    rank() OVER (ORDER BY count(*) DESC)                            AS rk
  FROM stg.encounters e
  JOIN ref.service_line s ON s.encounter_description = e.description
 GROUP BY s.service_line, s.care_setting
 ORDER BY encounters DESC;


-- ---------------------------------------------------------------------
-- REPORT 2 -- load relative to capacity
--
-- Encounters per staffed bed. Answers "which line is under the most
-- pressure" rather than "which is biggest".
-- ---------------------------------------------------------------------
-- RESTRICTED TO ACUTE CARE, deliberately.
--
-- Beds are only a meaningful denominator where care is delivered in a
-- bed. Two things go wrong if this is run across everything:
--
--   1. A bed is the wrong unit for a clinic. Ambulatory capacity is exam
--      rooms and clinic sessions, which this dataset does not have.
--   2. Bed inventory only exists for the 1,118 facilities that have
--      inpatient stays. Dividing an ambulatory line's FULL volume by the
--      bed count of the SUBSET of its facilities that happen to have
--      beds produces a ratio with mismatched numerator and denominator
--      -- a number that looks precise and means nothing.
--
-- So this report answers the capacity question only where the question
-- is well posed. Ambulatory pressure is left unanswered rather than
-- answered wrongly.
\echo ''
\echo '=== Q1b. Load per staffed bed -- ACUTE care settings only ==='
WITH line_volume AS (
    SELECT s.service_line, e.organization_id, count(*) AS encounters
      FROM stg.encounters e
      JOIN ref.service_line s ON s.encounter_description = e.description
     WHERE e.organization_id IS NOT NULL
       AND s.care_setting = 'Acute'
     GROUP BY 1, 2
), org_beds AS (
    SELECT organization_id, count(*) AS beds
      FROM ref.bed_inventory
     GROUP BY 1
)
SELECT
    v.service_line,
    sum(v.encounters)                                          AS encounters,
    sum(b.beds)                                                AS staffed_beds,
    round(sum(v.encounters)::numeric / nullif(sum(b.beds), 0), 1)
                                                               AS encounters_per_bed,
    rank() OVER (ORDER BY sum(v.encounters)::numeric
                          / nullif(sum(b.beds), 0) DESC)       AS pressure_rank,
    rank() OVER (ORDER BY sum(v.encounters) DESC)              AS volume_rank
  FROM line_volume v
  JOIN org_beds b ON b.organization_id = v.organization_id
 GROUP BY v.service_line
HAVING sum(b.beds) > 0
 ORDER BY encounters_per_bed DESC;


-- ---------------------------------------------------------------------
-- REPORT 3 -- load weighted by time consumed
--
-- Bed-days, not visit counts. A 6-day admission is 6 units of load; a
-- 20-minute wellness check is 0.014. The two rank columns at the end are
-- the payoff: a line can be mid-table by visits and top by time.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q1c. Load weighted by occupied bed-days ==='
SELECT
    s.service_line,
    count(*)                                                             AS encounters,
    round(sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)::numeric, 1)
                                                                         AS bed_days,
    round(avg(extract(epoch FROM (e.stop_ts - e.start_ts)) / 3600)::numeric, 2)
                                                                         AS avg_hours_each,
    round(100.0 * sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)
          / sum(sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)) OVER (), 2)
                                                                         AS pct_of_bed_days,
    rank() OVER (ORDER BY count(*) DESC)                                 AS rank_by_volume,
    rank() OVER (ORDER BY sum(extract(epoch FROM (e.stop_ts - e.start_ts))) DESC)
                                                                         AS rank_by_bed_days
  FROM stg.encounters e
  JOIN ref.service_line s ON s.encounter_description = e.description
 GROUP BY s.service_line
 ORDER BY bed_days DESC;


-- ---------------------------------------------------------------------
-- REPORT 4 -- care setting rollup
--
-- The strategic view: how much of the operation is acute versus
-- ambulatory versus virtual, by volume and by time consumed.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q1d. Acute vs ambulatory vs virtual ==='
SELECT
    s.care_setting,
    count(*)                                                       AS encounters,
    round(100.0 * count(*) / sum(count(*)) OVER (), 1)             AS pct_of_volume,
    round(sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)::numeric, 1)
                                                                   AS bed_days,
    round(100.0 * sum(extract(epoch FROM (e.stop_ts - e.start_ts)))
          / sum(sum(extract(epoch FROM (e.stop_ts - e.start_ts)))) OVER (), 1)
                                                                   AS pct_of_time,
    round(sum(e.total_claim_cost))                                 AS billed
  FROM stg.encounters e
  JOIN ref.service_line s ON s.encounter_description = e.description
 GROUP BY s.care_setting
 ORDER BY encounters DESC;


-- ---------------------------------------------------------------------
-- REPORT 5 -- seasonality, in facility-LOCAL months
--
-- Bucketing by local month, not UTC. At a Hawaii facility, UTC bucketing
-- pushes every encounter in the last 10 hours of a month into the next
-- one -- a systematic misallocation nobody would catch by eye.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== Q1e. Top 5 service lines by local month (last 24 months) ==='
WITH bounded AS (
    SELECT s.service_line,
           date_trunc('month', e.start_ts AT TIME ZONE z.iana_tz) AS local_month
      FROM stg.encounters e
      JOIN ref.service_line s    ON s.encounter_description = e.description
      JOIN stg.organizations o   ON o.organization_id  = e.organization_id
      JOIN ref.state_timezone z  ON z.state_code       = o.state_code
     WHERE e.start_ts >= (SELECT max(start_ts) - interval '24 months' FROM stg.encounters)
       AND s.service_line IN (
             SELECT s2.service_line
               FROM stg.encounters e2
               JOIN ref.service_line s2 ON s2.encounter_description = e2.description
              GROUP BY 1 ORDER BY count(*) DESC LIMIT 5)
)
SELECT to_char(local_month, 'YYYY-MM') AS month,
       service_line,
       count(*)                        AS encounters
  FROM bounded
 GROUP BY 1, 2
 ORDER BY 1 DESC, 3 DESC
 LIMIT 30;
