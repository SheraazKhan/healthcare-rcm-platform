-- =====================================================================
-- 05_ed_derivation.sql
--
--   *** EVERYTHING THIS SCRIPT PRODUCES IS SIMULATED. ***
--
-- Synthea gives an emergency encounter exactly two real timestamps:
-- START and STOP. It has no triage time, no bed-assignment time, no
-- "provider first seen" time, no acuity score, and no physical beds.
--
-- This project's goal is ED bottleneck analysis, which needs all of
-- those. So we generate them -- deterministically, from a documented
-- model -- and label every generated column so nobody downstream
-- mistakes them for observation.
--
-- Two properties the model guarantees by construction:
--
--   1. MONOTONICITY. arrival <= triage <= bed <= provider <= disposition
--      <= departure. Each milestone is a *fraction of the real encounter
--      window*, chained through GREATEST, so no ordering can invert and
--      no milestone can escape the true [START, STOP] interval. The two
--      real timestamps are never overwritten.
--
--   2. REPRODUCIBILITY. Randomness comes from md5(encounter_id || salt),
--      not random(). Re-running this script on the same data produces
--      byte-identical output, which is what makes the EXPLAIN ANALYZE
--      before/after comparison in docs/index_tuning.md meaningful.
--
-- Full modelling assumptions: docs/derivation.md
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- Deterministic uniform draw on [0,1) keyed by an id and a salt.
--
-- Different salts give independent-looking streams from the same id, so
-- acuity and triage delay do not end up perfectly correlated the way
-- they would if we reused one hash for both.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ref.det_unit(key uuid, salt text)
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT ('x' || substr(md5(key::text || '|' || salt), 1, 8))::bit(32)::bigint
           / 4294967296.0;
$$;

COMMENT ON FUNCTION ref.det_unit IS
    'Deterministic pseudo-random uniform [0,1). Used instead of random() '
    'so the derived dataset is reproducible.';


-- ---------------------------------------------------------------------
-- Step 1: crowding index.
--
-- A queue behaves differently at 3pm than at 3am, so the model needs a
-- load signal. We use each facility's own observed ED arrival rate by
-- LOCAL hour-of-day and weekday/weekend, normalised against that
-- facility's own mean.
--
-- Note this is the first place the time-zone machinery does real work:
-- bucketing by UTC hour would smear a California facility's evening rush
-- into the small hours and produce a crowding curve that peaks at the
-- wrong time.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ref.ed_crowding CASCADE;

CREATE TABLE ref.ed_crowding (
    organization_id uuid    NOT NULL,
    local_hour      int     NOT NULL,
    is_weekend      boolean NOT NULL,
    arrivals        bigint  NOT NULL,
    crowd_index     double precision NOT NULL,
    PRIMARY KEY (organization_id, local_hour, is_weekend)
);

WITH ed_local AS (
    SELECT e.organization_id,
           extract(hour FROM (e.start_ts AT TIME ZONE z.iana_tz))::int AS local_hour,
           extract(dow  FROM (e.start_ts AT TIME ZONE z.iana_tz))::int IN (0, 6) AS is_weekend
      FROM stg.encounters e
      JOIN stg.organizations o ON o.organization_id = e.organization_id
      JOIN ref.state_timezone z ON z.state_code = o.state_code
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
     WHERE ec.is_emergency
), counted AS (
    SELECT organization_id, local_hour, is_weekend, count(*) AS arrivals
      FROM ed_local
     GROUP BY 1, 2, 3
)
INSERT INTO ref.ed_crowding
SELECT organization_id, local_hour, is_weekend, arrivals,
       -- Ratio to this facility's own average bucket. 1.0 = typical,
       -- >1 = busier than usual for this site. Clamped to [0.6, 2.2] so
       -- one freak hour at a tiny clinic cannot generate a 40x delay.
       least(2.2, greatest(0.6,
           arrivals::double precision
           / nullif(avg(arrivals) OVER (PARTITION BY organization_id), 0)))
  FROM counted;

ANALYZE ref.ed_crowding;


-- ---------------------------------------------------------------------
-- Step 2: the derived ED event table.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.ed_event_derived CASCADE;

CREATE TABLE stg.ed_event_derived (
    encounter_id      uuid PRIMARY KEY REFERENCES stg.encounters(encounter_id),
    patient_id        uuid NOT NULL,
    organization_id   uuid,
    acuity            smallint NOT NULL CHECK (acuity BETWEEN 1 AND 5),
    was_admitted      boolean  NOT NULL,
    crowd_index       double precision NOT NULL,

    arrival_ts        timestamptz NOT NULL,   -- REAL (encounter START)
    triage_ts         timestamptz NOT NULL,   -- derived
    bed_assigned_ts   timestamptz NOT NULL,   -- derived
    provider_seen_ts  timestamptz NOT NULL,   -- derived
    disposition_ts    timestamptz NOT NULL,   -- derived
    departure_ts      timestamptz NOT NULL,   -- REAL (encounter STOP)

    is_derived        boolean NOT NULL DEFAULT true,

    CONSTRAINT ck_ed_monotonic CHECK (
        arrival_ts   <= triage_ts        AND
        triage_ts    <= bed_assigned_ts  AND
        bed_assigned_ts <= provider_seen_ts AND
        provider_seen_ts <= disposition_ts  AND
        disposition_ts   <= departure_ts
    )
);

COMMENT ON TABLE stg.ed_event_derived IS
    'SIMULATED patient-flow milestones. Only arrival_ts and departure_ts '
    'come from Synthea; the four intermediate timestamps, acuity, and '
    'crowd_index are generated by 05_ed_derivation.sql. See docs/derivation.md.';

COMMENT ON COLUMN stg.ed_event_derived.acuity IS
    'Simulated ESI-style acuity, 1 = most urgent. Biased toward higher '
    'urgency for encounters that resulted in admission.';

INSERT INTO stg.ed_event_derived (
    encounter_id, patient_id, organization_id, acuity, was_admitted,
    crowd_index, arrival_ts, triage_ts, bed_assigned_ts,
    provider_seen_ts, disposition_ts, departure_ts)
-- was_admitted is computed as a SET-BASED SEMI-JOIN, not a correlated
-- EXISTS. This is the single most important performance decision in the
-- file, and it was learned the hard way.
--
-- The natural phrasing is a correlated subquery inside the SELECT:
--
--     EXISTS (SELECT 1 FROM stg.encounters ip
--              WHERE ip.patient_id = e.patient_id AND ...)
--
-- With no index on (patient_id, start_ts) -- and there is none at this
-- point in the pipeline, deliberately, because 30_explain_baseline.sql
-- needs a genuinely un-indexed baseline -- the planner has no way to
-- satisfy that except a sequential scan of all 369K encounters for EVERY
-- emergency encounter. Measured: still running after four hours fifty
-- minutes before being killed.
--
-- Hoisting the inpatient rows into their own MATERIALIZED CTE and
-- joining lets the planner build ONE hash table on patient_id and probe
-- it, applying the 12-hour range as a filter. Same answer, one pass.
--
-- The alternative fix -- create the index here and drop it afterwards --
-- would also work, but it would mean the ETL quietly depends on an index
-- the performance section claims not to have yet. Better to write a
-- query that does not need one.
WITH inpatient_admits AS MATERIALIZED (
    SELECT e.patient_id, e.start_ts
      FROM stg.encounters e
      JOIN ref.encounter_class ic ON ic.encounter_class = e.encounter_class
     WHERE ic.is_inpatient
), ed_base AS MATERIALIZED (
    SELECT e.encounter_id, e.patient_id, e.organization_id,
           e.start_ts, e.stop_ts,
           extract(epoch FROM (e.stop_ts - e.start_ts)) AS los_sec,
           extract(hour FROM (e.start_ts AT TIME ZONE z.iana_tz))::int AS local_hour,
           extract(dow  FROM (e.start_ts AT TIME ZONE z.iana_tz))::int IN (0,6) AS is_weekend
      FROM stg.encounters e
      JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
      LEFT JOIN stg.organizations o ON o.organization_id = e.organization_id
      LEFT JOIN ref.state_timezone z ON z.state_code = o.state_code
     WHERE ec.is_emergency
), admitted AS (
    -- Admitted = an inpatient encounter for the same patient starting
    -- between this ED visit's start and 12 hours after its end. The
    -- standard "ED visit resulting in admission" definition, inferred
    -- from real Synthea data rather than invented.
    SELECT DISTINCT b.encounter_id
      FROM ed_base b
      JOIN inpatient_admits ia
        ON ia.patient_id = b.patient_id
       AND ia.start_ts  >= b.start_ts
       AND ia.start_ts  <= b.stop_ts + interval '12 hours'
), ed AS (
    SELECT b.*, (a.encounter_id IS NOT NULL) AS was_admitted
      FROM ed_base b
      LEFT JOIN admitted a ON a.encounter_id = b.encounter_id
), scored AS (
    SELECT ed.*,
           coalesce(c.crowd_index, 1.0) AS crowd,
           ref.det_unit(ed.encounter_id, 'acuity')   AS u_acuity,
           ref.det_unit(ed.encounter_id, 'triage')   AS u_triage,
           ref.det_unit(ed.encounter_id, 'bed')      AS u_bed,
           ref.det_unit(ed.encounter_id, 'provider') AS u_prov,
           ref.det_unit(ed.encounter_id, 'dispo')    AS u_dispo
      FROM ed
      LEFT JOIN ref.ed_crowding c
             ON c.organization_id = ed.organization_id
            AND c.local_hour      = ed.local_hour
            AND c.is_weekend      = ed.is_weekend
), acuity_assigned AS (
    SELECT s.*,
           -- Admitted patients skew sicker. Roughly ESI 1:5% 2:20%
           -- 3:40% 4:25% 5:10% for walk-ins, shifted up for admissions.
           CASE
             WHEN was_admitted THEN
               CASE WHEN u_acuity < 0.18 THEN 1
                    WHEN u_acuity < 0.55 THEN 2
                    WHEN u_acuity < 0.88 THEN 3
                    ELSE 4 END
             ELSE
               CASE WHEN u_acuity < 0.05 THEN 1
                    WHEN u_acuity < 0.25 THEN 2
                    WHEN u_acuity < 0.65 THEN 3
                    WHEN u_acuity < 0.90 THEN 4
                    ELSE 5 END
           END::smallint AS acuity
      FROM scored s
), fractions AS (
    SELECT a.*,
           -- Every milestone is a FRACTION of the true encounter window.
           -- This is what keeps derived timestamps inside the real one.
           --
           -- urgency_factor: ESI 1 is taken straight back (factor ~0.15),
           -- ESI 5 waits (factor ~1.35).
           (0.15 + 0.30 * (acuity - 1)) AS urgency_factor,
           crowd                        AS crowd_factor
      FROM acuity_assigned a
), milestones AS (
    SELECT f.*,
           -- door-to-triage: short, scales with crowding and urgency
           least(0.30, greatest(0.002,
               0.035 * urgency_factor * crowd_factor * (0.5 + u_triage)))       AS f_triage,
           -- triage-to-bed: the classic ED bottleneck, most crowd-sensitive
           least(0.45, greatest(0.005,
               0.110 * urgency_factor * crowd_factor * crowd_factor * (0.4 + u_bed))) AS f_bed_gap,
           -- bed-to-provider
           least(0.25, greatest(0.003,
               0.060 * urgency_factor * crowd_factor * (0.4 + u_prov)))         AS f_prov_gap,
           -- disposition decision lands late in the stay; admitted
           -- patients then BOARD in the ED waiting for an inpatient bed,
           -- so their disposition happens relatively earlier and the
           -- remaining tail is boarding time.
           CASE WHEN was_admitted
                THEN 0.45 + 0.20 * u_dispo
                ELSE 0.80 + 0.15 * u_dispo END                                  AS f_dispo
      FROM fractions f
)
SELECT encounter_id, patient_id, organization_id, acuity, was_admitted, crowd_factor,
       start_ts AS arrival_ts,
       start_ts +  make_interval(secs => los_sec * t1),
       start_ts +  make_interval(secs => los_sec * t2),
       start_ts +  make_interval(secs => los_sec * t3),
       start_ts +  make_interval(secs => los_sec * t4),
       stop_ts  AS departure_ts
  FROM (
    SELECT m.*,
           -- GREATEST-chained so the ordering constraint cannot be
           -- violated even if the clamps above interact badly, and
           -- LEAST-capped at 1.0 so nothing escapes the window.
           least(1.0, f_triage)                                    AS t1,
           least(1.0, greatest(f_triage, f_triage + f_bed_gap))    AS t2,
           least(1.0, greatest(f_triage + f_bed_gap,
                               f_triage + f_bed_gap + f_prov_gap)) AS t3,
           least(1.0, greatest(f_triage + f_bed_gap + f_prov_gap, f_dispo)) AS t4
      FROM milestones m
  ) x;

CREATE INDEX ix_ed_derived_org_arrival ON stg.ed_event_derived (organization_id, arrival_ts);
ANALYZE stg.ed_event_derived;


-- ---------------------------------------------------------------------
-- Step 3: bed inventory.
--
-- Sized from each facility's OBSERVED peak concurrency rather than a
-- made-up constant, so the utilisation denominator at least has a
-- defensible relationship to the data.
--
-- Method: walk an event stream of +1 at admit / -1 at discharge, take a
-- running sum, and use the 95th percentile of concurrent stays -- not
-- the maximum. Sizing to the absolute peak would mean 100% utilisation
-- was reached exactly once and every other hour looks under-used, which
-- is how real capacity planning is NOT done.
--
-- Deliberately NOT modelled: assignment of a specific patient to a
-- specific bed_id. Doing that properly is interval-graph colouring, and
-- a fabricated assignment would imply a precision this data cannot
-- support. Occupancy and turnover -- which is what the business question
-- actually needs -- are computed from concurrency against these counts.
-- ---------------------------------------------------------------------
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
           sum(delta) OVER (PARTITION BY organization_id
                            ORDER BY ts, delta DESC
                            ROWS UNBOUNDED PRECEDING) AS concurrent
      FROM events
), sized AS (
    SELECT organization_id,
           greatest(4, ceil(percentile_cont(0.95)
                            WITHIN GROUP (ORDER BY concurrent))::int) AS inpatient_beds
      FROM running
     GROUP BY organization_id
), mix AS (
    -- Community-hospital unit mix: ~10% ICU, ~20% ED bays (sized
    -- relative to inpatient capacity), remainder med-surg. Assumption,
    -- not measurement.
    SELECT organization_id,
           greatest(1, round(inpatient_beds * 0.10)::int) AS icu,
           greatest(2, round(inpatient_beds * 0.20)::int) AS ed_bay,
           greatest(2, inpatient_beds
                       - greatest(1, round(inpatient_beds * 0.10)::int)) AS med_surg
      FROM sized
)
INSERT INTO ref.bed_inventory (organization_id, unit_type, bed_label)
SELECT organization_id, u.unit_type,
       u.unit_type || '-' || lpad(g::text, 3, '0')
  FROM mix
  CROSS JOIN LATERAL (
        VALUES ('ICU', icu), ('ED_BAY', ed_bay), ('MED_SURG', med_surg)
  ) AS u(unit_type, n)
  CROSS JOIN LATERAL generate_series(1, u.n) AS g;

ANALYZE ref.bed_inventory;


-- ---------------------------------------------------------------------
-- Receipt
-- ---------------------------------------------------------------------
\echo ''
\echo '=== derived ED events by acuity ==='
SELECT acuity,
       count(*)                                      AS encounters,
       count(*) FILTER (WHERE was_admitted)          AS admitted,
       round(avg(extract(epoch FROM (triage_ts   - arrival_ts))/60)::numeric, 1) AS avg_door_to_triage_min,
       round(avg(extract(epoch FROM (provider_seen_ts - arrival_ts))/60)::numeric, 1) AS avg_door_to_provider_min
  FROM stg.ed_event_derived
 GROUP BY acuity
 ORDER BY acuity;

\echo ''
\echo '=== bed inventory by unit type ==='
SELECT unit_type, count(*) AS beds, count(DISTINCT organization_id) AS facilities
  FROM ref.bed_inventory
 GROUP BY unit_type
 ORDER BY 2 DESC;
