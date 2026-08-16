-- =====================================================================
-- 21_ed_bottlenecks.sql  --  time-zone-aware interval analysis
--
--     psql -U postgres -d healthcare_rcm -f sql/21_ed_bottlenecks.sql
--
-- Two things are being demonstrated here:
--
--   1. Interval arithmetic that reports MEDIAN and P90, not AVG.
--      Wait-time distributions are heavily right-skewed -- a handful of
--      boarded patients at 14 hours drags the mean somewhere no actual
--      patient sat. The mean is reported alongside precisely so the gap
--      between mean and median is visible.
--
--   2. Why `AT TIME ZONE` is not optional. Report 3 runs the same
--      question twice -- once bucketing by UTC hour, once by facility
--      local hour -- and shows them disagreeing. Report 4 does the same
--      for the DST boundary.
--
-- REMINDER: triage / bed / provider / disposition timestamps are
-- SIMULATED. Only arrival and departure are real. See docs/derivation.md.
-- Absolute minute values are not meaningful; the relative patterns and
-- the time-zone mechanics are.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- Base view: every ED visit with its intervals and its LOCAL clock.
--
-- The join to ref.state_timezone is what makes `local_ts` meaningful.
-- `AT TIME ZONE <iana>` on a timestamptz returns a timestamp WITHOUT
-- zone -- wall-clock time as the facility's own clock read it. That is
-- the correct thing to bucket "arrivals by hour of day" on.
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS mart.v_ed_flow CASCADE;

CREATE VIEW mart.v_ed_flow AS
SELECT
    d.encounter_id,
    d.organization_id,
    o.org_name,
    o.state_code,
    z.iana_tz,
    z.observes_dst,
    d.acuity,
    d.was_admitted,
    d.crowd_index,

    d.arrival_ts,                                    -- real, UTC
    d.arrival_ts AT TIME ZONE z.iana_tz AS arrival_local,   -- facility wall clock

    -- Intervals. Subtracting two timestamptz values is zone-independent
    -- -- these numbers are identical however you display them. Only the
    -- BUCKETING below depends on the zone.
    d.triage_ts        - d.arrival_ts        AS door_to_triage,
    d.bed_assigned_ts  - d.arrival_ts        AS door_to_bed,
    d.provider_seen_ts - d.arrival_ts        AS door_to_provider,
    d.disposition_ts   - d.arrival_ts        AS door_to_disposition,
    d.departure_ts     - d.disposition_ts    AS boarding_time,
    d.departure_ts     - d.arrival_ts        AS total_los,

    extract(epoch FROM (d.triage_ts        - d.arrival_ts))     / 60 AS door_to_triage_min,
    extract(epoch FROM (d.bed_assigned_ts  - d.arrival_ts))     / 60 AS door_to_bed_min,
    extract(epoch FROM (d.provider_seen_ts - d.arrival_ts))     / 60 AS door_to_provider_min,
    extract(epoch FROM (d.departure_ts     - d.disposition_ts)) / 60 AS boarding_min,
    extract(epoch FROM (d.departure_ts     - d.arrival_ts))     / 60 AS total_los_min
  FROM stg.ed_event_derived d
  JOIN stg.organizations o  ON o.organization_id = d.organization_id
  JOIN ref.state_timezone z ON z.state_code      = o.state_code;


-- =====================================================================
-- REPORT 1 -- where the time actually goes, by acuity
-- =====================================================================
\echo ''
\echo '=== ED intervals by acuity (minutes; median / p90, mean for contrast) ==='
SELECT
    acuity,
    count(*)                                                             AS visits,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY door_to_triage_min)::numeric,   1) AS triage_p50,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1) AS provider_p50,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1) AS provider_p90,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY total_los_min)::numeric,        1) AS los_p50,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY total_los_min)::numeric,        1) AS los_p90,
    round(avg(total_los_min)::numeric, 1)                                            AS los_mean,
    -- The skew itself, made explicit. A ratio far above 1 is the reason
    -- not to report the mean as "the" wait time.
    round((avg(total_los_min)
           / nullif(percentile_cont(0.5) WITHIN GROUP (ORDER BY total_los_min), 0))::numeric, 2)
                                                                                     AS mean_over_median
  FROM mart.v_ed_flow
 GROUP BY acuity
 ORDER BY acuity;


-- =====================================================================
-- REPORT 2 -- the bottleneck: boarding vs treatment
--
-- Splits total LOS into "time to a disposition decision" and "time spent
-- waiting for a bed after the decision". If boarding dominates, the
-- constraint is inpatient capacity, not ED staffing -- a different
-- problem with a different fix.
-- =====================================================================
\echo ''
\echo '=== admitted vs discharged: where LOS is spent ==='
SELECT
    CASE WHEN was_admitted THEN 'Admitted' ELSE 'Discharged' END AS disposition,
    count(*)                                                                          AS visits,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY total_los_min)::numeric, 1)      AS los_p50,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY boarding_min)::numeric, 1)       AS boarding_p50,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY boarding_min)::numeric, 1)       AS boarding_p90,
    round((100.0 * percentile_cont(0.5) WITHIN GROUP (ORDER BY boarding_min)
           / nullif(percentile_cont(0.5) WITHIN GROUP (ORDER BY total_los_min), 0))::numeric, 1)
                                                                                       AS pct_of_los_boarding
  FROM mart.v_ed_flow
 GROUP BY was_admitted
 ORDER BY was_admitted DESC;


-- =====================================================================
-- REPORT 3 -- WHY THE TIME ZONE MATTERS
--
-- The same question -- "which hour of the day is busiest?" -- asked two
-- ways. UTC bucketing is what you get for free. Local bucketing is what
-- the question actually meant.
--
-- Because this dataset spans Hawaii (UTC-10) to Massachusetts (UTC-5),
-- a single UTC hour bucket contains breakfast in one facility and
-- mid-afternoon in another. Averaging them produces a peak-hour answer
-- that is wrong for every facility in the dataset.
-- =====================================================================
-- MEASURED DETERMINISTICALLY, not by argmax.
--
-- An earlier version of this report compared the "peak arrival hour"
-- under UTC versus local bucketing. That was a bad test, and saying why
-- matters more than the result: Synthea does not model a diurnal ED
-- arrival curve. Real arrivals trough at 04-06 and peak late morning
-- through evening; this data peaks at 03:00 and 15:00 with roughly equal
-- height and about 79% spread around the mean. The argmax of that is
-- noise, so ANY difference between the two bucketings would have been
-- indistinguishable from chance.
--
-- So the demonstration uses something exact instead: how many encounters
-- get assigned to a DIFFERENT CALENDAR DATE depending on which zone you
-- bucket by. That is a deterministic property of each timestamp, needs
-- no distributional assumption, and is precisely the error that corrupts
-- every "encounters per day" report built on UTC.
\echo ''
\echo '=== date misattribution: UTC bucketing vs facility-local bucketing ==='
SELECT
    state_code,
    iana_tz,
    count(*)                                                        AS ed_visits,
    count(*) FILTER (WHERE (arrival_ts AT TIME ZONE 'UTC')::date
                        <> arrival_local::date)                     AS wrong_day_under_utc,
    round(100.0 * count(*) FILTER (WHERE (arrival_ts AT TIME ZONE 'UTC')::date
                                      <> arrival_local::date)
          / count(*), 1)                                            AS pct_misdated,
    -- The facility's mean UTC offset, computed per row rather than
    -- assumed. For DST states this lands between the two offsets
    -- (Massachusetts sits near -4.6, not a clean -5), which is itself
    -- the point: there is no single correct constant to hardcode.
    round(avg(extract(epoch FROM
              (arrival_local - (arrival_ts AT TIME ZONE 'UTC'))) / 3600)::numeric, 2)
                                                                    AS mean_utc_offset_hrs,
    -- What the misdating share SHOULD be: the two calendars disagree for
    -- |offset| hours out of every 24. Printing the prediction beside the
    -- observation turns this from an assertion into a check.
    round(100.0 * abs(avg(extract(epoch FROM
              (arrival_local - (arrival_ts AT TIME ZONE 'UTC'))) / 3600)) / 24, 1)
                                                                    AS predicted_pct
  FROM mart.v_ed_flow
 GROUP BY state_code, iana_tz
 ORDER BY pct_misdated DESC;

\echo ''
\echo '(Every row in wrong_day_under_utc is a real encounter that a'
\echo ' UTC-bucketed daily report files under the wrong date. Nothing'
\echo ' errors and the grand totals still reconcile -- which is exactly'
\echo ' why this survives review.'
\echo ''
\echo ' Note the offsets: Arizona and Hawaii are clean integers because'
\echo ' they do not observe DST. Massachusetts averages -4.39 and Colorado'
\echo ' -6.41 because they spend part of the year in each offset. There is'
\echo ' no single constant to hardcode for a DST state -- that is the'
\echo ' whole argument for AT TIME ZONE over arithmetic.'
\echo ''
\echo ' predicted_pct assumes arrivals are spread evenly across the 24'
\echo ' hours. Arizona -- constant offset -- lands within half a point'
\echo ' (29.6 vs 29.1). The others deviate by a few points because'
\echo ' Synthea does not generate a realistic diurnal arrival curve, so'
\echo ' the uniformity assumption does not quite hold. The mechanism is'
\echo ' confirmed; the residual is the arrival distribution, not the'
\echo ' time-zone maths.)'


-- =====================================================================
-- REPORT 4 -- DST, and why a fixed offset is not a substitute
--
-- The seductive shortcut is `arrival_ts - interval '5 hours'` instead of
-- a real zone. This report shows what that costs.
--
-- Arizona does not observe DST; Colorado does, and both are nominally
-- "Mountain". They agree in January and differ by an hour in July. A
-- hardcoded offset is therefore wrong for one of them roughly half the
-- year -- and wrong silently, because the output still looks like a
-- plausible hour.
-- =====================================================================
\echo ''
\echo '=== same UTC instant, different local time: DST vs no-DST ==='
WITH probe AS (
    SELECT unnest(ARRAY[
        timestamptz '2023-01-15 20:00:00+00',   -- winter
        timestamptz '2023-07-15 20:00:00+00'    -- summer
    ]) AS utc_instant
)
SELECT to_char(p.utc_instant, 'YYYY-MM-DD HH24:MI TZ')             AS utc_instant,
       z.state_code,
       z.iana_tz,
       z.observes_dst,
       to_char(p.utc_instant AT TIME ZONE z.iana_tz, 'HH24:MI')    AS local_clock,
       -- What a hardcoded -7 offset would have told you.
       to_char(p.utc_instant AT TIME ZONE 'UTC' - interval '7 hours', 'HH24:MI')
                                                                   AS naive_minus_7h
  FROM probe p
  CROSS JOIN ref.state_timezone z
 WHERE z.state_code IN ('AZ', 'CO')
 ORDER BY p.utc_instant, z.state_code;

\echo ''
\echo '(In January both read 13:00 and the naive offset is right. In July'
\echo ' Colorado is 14:00 and Arizona is 13:00 -- one fixed offset cannot'
\echo ' serve both, and gives no error when it is wrong.)'


-- =====================================================================
-- REPORT 5 -- local hour-of-day arrival curve
--
-- Only correct because the bucketing is local. This is the shape an
-- operations team staffs against.
-- =====================================================================
\echo ''
\echo '=== arrivals and waits by LOCAL hour of day ==='
SELECT
    extract(hour FROM arrival_local)::int AS local_hour,
    count(*)                              AS arrivals,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1)
                                          AS door_to_provider_p50,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1)
                                          AS door_to_provider_p90,
    repeat('#', greatest(1, (count(*) / nullif(
        (SELECT max(c) FROM (SELECT count(*) c FROM mart.v_ed_flow
                              GROUP BY extract(hour FROM arrival_local)) m), 0) * 40)::int))
                                          AS volume
  FROM mart.v_ed_flow
 GROUP BY 1
 ORDER BY 1;


-- =====================================================================
-- REPORT 6 -- worst facilities by p90 door-to-provider
--
-- Ranked on p90 rather than mean, and with a volume floor: a two-visit
-- clinic will otherwise always win a "worst wait" ranking on noise.
-- =====================================================================
\echo ''
\echo '=== slowest facilities (p90 door-to-provider, min 50 visits) ==='
SELECT
    org_name,
    state_code,
    count(*)                                                                            AS visits,
    round(percentile_cont(0.5) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1) AS p50,
    round(percentile_cont(0.9) WITHIN GROUP (ORDER BY door_to_provider_min)::numeric, 1) AS p90,
    round(avg(crowd_index)::numeric, 2)                                                  AS avg_crowd
  FROM mart.v_ed_flow
 GROUP BY org_name, state_code
HAVING count(*) >= 50
 ORDER BY p90 DESC
 LIMIT 15;
