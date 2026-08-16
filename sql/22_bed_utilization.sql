-- =====================================================================
-- 22_bed_utilization.sql  --  occupancy, turnover, and capacity strain
--
--     psql -U postgres -d healthcare_rcm -f sql/22_bed_utilization.sql
--
-- Occupancy is computed from CONCURRENCY, not from bed assignments.
--
-- The technique: turn each stay into two events (+1 at admit, -1 at
-- discharge), order them, and take a running sum. At any point the
-- running sum is the number of patients simultaneously in house. This is
-- the standard interval-overlap trick and it is O(n log n) -- a
-- self-join of "stays overlapping this stay" is O(n^2) and will not
-- finish on a table this size.
--
-- Bed COUNTS are synthesised (see docs/derivation.md); the concurrency
-- they are divided by is real, derived from actual Synthea encounter
-- windows. So relative patterns are trustworthy and absolute occupancy
-- percentages inherit the assumptions in the bed sizing.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- Occupancy time series per facility.
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mart.bed_occupancy CASCADE;

CREATE MATERIALIZED VIEW mart.bed_occupancy AS
WITH events AS (
    SELECT e.organization_id, e.start_ts AS ts,  1 AS delta
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_inpatient AND e.organization_id IS NOT NULL
    UNION ALL
    SELECT e.organization_id, e.stop_ts, -1
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_inpatient AND e.organization_id IS NOT NULL
), running AS (
    SELECT organization_id,
           ts,
           -- delta DESC on ties so a same-instant discharge and admit
           -- count the admit first. Otherwise a bed looks momentarily
           -- free when it never was, and peak occupancy is understated.
           sum(delta) OVER (PARTITION BY organization_id
                            ORDER BY ts, delta DESC
                            ROWS UNBOUNDED PRECEDING) AS occupied
      FROM events
), with_capacity AS (
    SELECT r.organization_id,
           r.ts,
           r.occupied,
           b.beds,
           z.iana_tz,
           r.ts AT TIME ZONE z.iana_tz AS local_ts,
           round(100.0 * r.occupied / nullif(b.beds, 0), 1) AS occupancy_pct
      FROM running r
      JOIN (SELECT organization_id, count(*) AS beds
              FROM ref.bed_inventory GROUP BY 1) b
        ON b.organization_id = r.organization_id
      JOIN stg.organizations o  ON o.organization_id = r.organization_id
      JOIN ref.state_timezone z ON z.state_code      = o.state_code
)
SELECT * FROM with_capacity;

CREATE INDEX ix_bed_occupancy_org_ts ON mart.bed_occupancy (organization_id, ts);
ANALYZE mart.bed_occupancy;


-- =====================================================================
-- REPORT 1 -- occupancy distribution per facility
--
-- Median AND p95. A facility averaging 60% but hitting 100% one week in
-- twenty has a capacity problem the mean completely hides.
-- =====================================================================
\echo ''
\echo '=== bed occupancy by facility (min 200 events) ==='
SELECT
    o.org_name,
    o.state_code,
    max(b.beds)                                                             AS beds,
    round(percentile_cont(0.5)  WITHIN GROUP (ORDER BY b.occupancy_pct)::numeric, 1) AS occ_p50,
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY b.occupancy_pct)::numeric, 1) AS occ_p95,
    round(max(b.occupancy_pct), 1)                                          AS occ_max,
    -- Share of observed time at or above 85%, the point at which most
    -- capacity models say flow starts to break down.
    round(100.0 * count(*) FILTER (WHERE b.occupancy_pct >= 85) / count(*), 1)
                                                                            AS pct_time_over_85,
    count(*)                                                                AS observations
  FROM mart.bed_occupancy b
  JOIN stg.organizations o ON o.organization_id = b.organization_id
 GROUP BY o.org_name, o.state_code
HAVING count(*) >= 200
 ORDER BY occ_p95 DESC
 LIMIT 20;


-- =====================================================================
-- REPORT 2 -- occupancy by LOCAL day of week
--
-- Local, not UTC -- otherwise a Pacific facility's Sunday evening lands
-- in Monday's bucket and the weekend dip disappears.
-- =====================================================================
\echo ''
\echo '=== occupancy by local day of week ==='
SELECT
    to_char(local_ts, 'Dy')                                       AS day,
    round(avg(occupancy_pct), 1)                                  AS mean_occupancy_pct,
    round(percentile_cont(0.95) WITHIN GROUP (ORDER BY occupancy_pct)::numeric, 1)
                                                                  AS p95_occupancy_pct,
    count(*)                                                      AS observations
  FROM mart.bed_occupancy
 GROUP BY to_char(local_ts, 'Dy'), extract(dow FROM local_ts)
 ORDER BY extract(dow FROM local_ts);


-- =====================================================================
-- REPORT 3 -- turnover and length of stay
--
-- Turnover = discharges per bed per year. High turnover with low
-- occupancy means short stays; low turnover with high occupancy means
-- the beds are blocked by long stays. Different problems.
-- =====================================================================
\echo ''
\echo '=== turnover and LOS by facility ==='
WITH stays AS (
    SELECT e.organization_id,
           count(*)                                                        AS discharges,
           avg(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)       AS avg_los_days,
           percentile_cont(0.5) WITHIN GROUP (
               ORDER BY extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)
                                                                           AS median_los_days,
           (max(e.stop_ts)::date - min(e.start_ts)::date) / 365.25         AS years_observed
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_inpatient AND e.organization_id IS NOT NULL
     GROUP BY e.organization_id
)
SELECT
    o.org_name,
    o.state_code,
    b.beds,
    s.discharges,
    round(s.avg_los_days::numeric, 2)                             AS avg_los_days,
    round(s.median_los_days::numeric, 2)                          AS median_los_days,
    round((s.discharges / nullif(b.beds * s.years_observed, 0))::numeric, 1)
                                                                  AS turnover_per_bed_per_year
  FROM stays s
  JOIN stg.organizations o ON o.organization_id = s.organization_id
  JOIN (SELECT organization_id, count(*) AS beds
          FROM ref.bed_inventory GROUP BY 1) b
    ON b.organization_id = s.organization_id
 WHERE s.discharges >= 100
 ORDER BY turnover_per_bed_per_year DESC
 LIMIT 20;


-- =====================================================================
-- REPORT 4 -- does inpatient occupancy back up into the ED?
--
-- The one report that ties the two halves of this project together.
-- When the wards are full there is nowhere to admit to, so admitted
-- patients board in the ED. If boarding time rises with inpatient
-- occupancy, the ED's problem is not the ED.
--
-- (Boarding is a SIMULATED measure -- see docs/derivation.md. The
-- relationship shown here is partly a property of the model, so treat
-- it as a demonstration of the technique rather than a finding.)
-- =====================================================================
\echo ''
\echo '=== ED boarding time vs inpatient occupancy at time of arrival ==='
WITH ed AS (
    SELECT d.organization_id,
           d.arrival_ts,
           extract(epoch FROM (d.departure_ts - d.disposition_ts)) / 60 AS boarding_min
      FROM stg.ed_event_derived d
     WHERE d.was_admitted
       AND d.organization_id IS NOT NULL
), matched AS (
    -- For each admitted ED patient, the facility's occupancy at the
    -- moment they arrived. LATERAL + ORDER BY/LIMIT 1 is an as-of join;
    -- it uses ix_bed_occupancy_org_ts rather than scanning.
    SELECT ed.boarding_min, occ.occupancy_pct
      FROM ed
      JOIN LATERAL (
            SELECT b.occupancy_pct
              FROM mart.bed_occupancy b
             WHERE b.organization_id = ed.organization_id
               AND b.ts <= ed.arrival_ts
             ORDER BY b.ts DESC
             LIMIT 1
      ) occ ON true
)
SELECT
    CASE WHEN occupancy_pct <  50 THEN '< 50%'
         WHEN occupancy_pct <  70 THEN '50-70%'
         WHEN occupancy_pct <  85 THEN '70-85%'
         WHEN occupancy_pct < 100 THEN '85-100%'
         ELSE 'over capacity' END                                     AS occupancy_band,
    count(*)                                                          AS admitted_ed_patients,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY boarding_min)::numeric, 1)
                                                                      AS boarding_p50_min,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY boarding_min)::numeric, 1)
                                                                      AS boarding_p90_min
  FROM matched
 GROUP BY 1
 ORDER BY min(occupancy_pct);
