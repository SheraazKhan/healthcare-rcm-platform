-- =====================================================================
-- 03_ref_dimensions.sql  --  reference dimensions authored by this project
--
--     psql -U postgres -d healthcare_rcm -f sql/03_ref_dimensions.sql
--
-- Nothing here comes from Synthea. These are the lookup tables the
-- analysis needs and the source does not provide.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- ref.state_timezone
--
-- Synthea stamps every timestamp in UTC and tells us the facility's
-- STATE. To answer "how busy is the ED at 2am *local* time" we need the
-- IANA zone, not a fixed UTC offset -- a fixed offset silently breaks
-- twice a year.
--
-- The generation script deliberately spans four zones plus two
-- jurisdictions that do NOT observe daylight saving (Arizona, Hawaii).
-- That contrast is the point: America/Phoenix and America/Denver agree
-- in winter and differ by an hour in summer, so any query that hardcodes
-- an offset produces a defensible-looking but wrong answer.
--
-- Caveat, stated rather than hidden: a handful of US states are split
-- across two zones (e.g. Tennessee, Florida, Oregon). State-level
-- mapping assigns each to its majority zone. None of the states
-- generated for this project are split, so the approximation costs
-- nothing here -- but it would need a county- or ZIP-level map to
-- generalise.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ref.state_timezone CASCADE;

-- Both keys are unique and both are needed. Synthea is inconsistent with
-- itself: patients.csv writes STATE as 'Massachusetts' while
-- organizations.csv and providers.csv write 'MA'. Rather than normalise
-- one away at load time and lose the ability to check the other, the
-- dimension carries both and each fact joins on whichever it has.
CREATE TABLE ref.state_timezone (
    state_name   text PRIMARY KEY,
    state_code   char(2) NOT NULL UNIQUE,
    iana_tz      text    NOT NULL,
    observes_dst boolean NOT NULL
);

INSERT INTO ref.state_timezone (state_name, state_code, iana_tz, observes_dst) VALUES
    ('Massachusetts', 'MA', 'America/New_York',    true),
    ('New York',      'NY', 'America/New_York',    true),
    ('Pennsylvania',  'PA', 'America/New_York',    true),
    ('Illinois',      'IL', 'America/Chicago',     true),
    ('Texas',         'TX', 'America/Chicago',     true),
    ('Colorado',      'CO', 'America/Denver',      true),
    ('Arizona',       'AZ', 'America/Phoenix',     false),  -- no DST
    ('California',    'CA', 'America/Los_Angeles', true),
    ('Washington',    'WA', 'America/Los_Angeles', true),
    ('Alaska',        'AK', 'America/Anchorage',   true),
    ('Hawaii',        'HI', 'Pacific/Honolulu',    false);  -- no DST

-- Guard rail: every zone name must actually resolve in the server's tz
-- database. A typo like 'America/New York' would otherwise fail at query
-- time, deep inside a report, months from now.
DO $$
DECLARE bad text;
BEGIN
    SELECT string_agg(t.iana_tz, ', ')
      INTO bad
      FROM ref.state_timezone t
     WHERE NOT EXISTS (SELECT 1 FROM pg_timezone_names n WHERE n.name = t.iana_tz);
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown IANA time zone(s): %', bad;
    END IF;
END $$;


-- ---------------------------------------------------------------------
-- ref.bed_inventory   *** DERIVED -- NOT SOURCE DATA ***
--
-- Synthea has no concept of a physical bed. Bed utilisation is a stated
-- goal of this project, so we synthesise a plausible census per facility
-- and label it as synthesised everywhere it surfaces.
--
-- Sizing rule: bed count scales with the facility's observed inpatient
-- volume, floored so that even a tiny clinic has a couple of beds. The
-- unit mix (ED bay / med-surg / ICU) uses ratios typical of a US
-- community hospital: roughly 10% ICU, 20% ED bays, the rest med-surg.
-- These are assumptions, not measurements. See docs/derivation.md.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ref.bed_inventory CASCADE;

CREATE TABLE ref.bed_inventory (
    bed_id          bigserial PRIMARY KEY,
    -- uuid, but no FK: this table is created before stg.organizations
    -- exists. The referential check lives in 06_dq_checks.sql instead.
    organization_id uuid  NOT NULL,
    unit_type       text  NOT NULL
        CHECK (unit_type IN ('ED_BAY', 'MED_SURG', 'ICU')),
    bed_label       text  NOT NULL,
    is_derived      boolean NOT NULL DEFAULT true,
    UNIQUE (organization_id, bed_label)
);

COMMENT ON TABLE ref.bed_inventory IS
    'SYNTHESISED. Synthea does not model physical beds. Counts are scaled '
    'from each facility''s inpatient volume using the ratios documented in '
    'docs/derivation.md. Do not present as source data.';

-- Populated in 05_ed_derivation.sql, which runs after stg.encounters
-- exists and the per-facility volumes are known.


-- ---------------------------------------------------------------------
-- ref.calendar
--
-- A dense date spine. Without it, "encounters per day" silently drops
-- the zero days -- and a department that saw nobody on Sunday looks
-- identical to a department that does not exist. Zero days matter for
-- utilisation denominators.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ref.calendar CASCADE;

CREATE TABLE ref.calendar (
    cal_date     date PRIMARY KEY,
    year         int  NOT NULL,
    quarter      int  NOT NULL,
    month        int  NOT NULL,
    month_name   text NOT NULL,
    day_of_week  int  NOT NULL,          -- 0 = Sunday
    day_name     text NOT NULL,
    is_weekend   boolean NOT NULL
);

INSERT INTO ref.calendar
SELECT d::date,
       extract(year    FROM d)::int,
       extract(quarter FROM d)::int,
       extract(month   FROM d)::int,
       to_char(d, 'Mon'),
       extract(dow     FROM d)::int,
       to_char(d, 'Dy'),
       extract(dow FROM d) IN (0, 6)
  FROM generate_series(date '1950-01-01', date '2035-12-31', interval '1 day') AS d;


-- ---------------------------------------------------------------------
-- ref.encounter_class  --  which encounter classes count as an inpatient
-- stay, and which are the ED front door. Centralised here so that
-- "inpatient" means the same thing in the readmission query, the bed
-- utilisation query, and the department load query. Three different
-- inline definitions of inpatient is how a report ends up disagreeing
-- with itself.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS ref.encounter_class CASCADE;

CREATE TABLE ref.encounter_class (
    encounter_class text PRIMARY KEY,
    is_inpatient    boolean NOT NULL,
    is_emergency    boolean NOT NULL,
    display_name    text    NOT NULL
);

INSERT INTO ref.encounter_class VALUES
    ('inpatient',  true,  false, 'Inpatient'),
    ('emergency',  false, true,  'Emergency'),
    ('urgentcare', false, true,  'Urgent Care'),
    ('ambulatory', false, false, 'Ambulatory'),
    ('outpatient', false, false, 'Outpatient'),
    ('wellness',   false, false, 'Wellness Visit'),
    ('snf',        true,  false, 'Skilled Nursing'),
    ('hospice',    true,  false, 'Hospice'),
    ('home',       false, false, 'Home Health'),
    ('virtual',    false, false, 'Telehealth');

ANALYZE ref.calendar;
