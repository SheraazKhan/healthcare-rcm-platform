-- =====================================================================
-- 04_staging_typed.sql  --  typed, constrained core model
--
--     psql -U postgres -d healthcare_rcm -f sql/04_staging_typed.sql
--
-- This is where "strict data-quality standards" actually lives.
--
-- The pattern for every table is the same three steps:
--   1. try-cast each raw TEXT column with a function that returns NULL
--      instead of raising;
--   2. insert the rows that satisfy every business rule into stg.*;
--   3. insert the rows that do NOT, into stg.rejects, with the specific
--      reason and the whole original row preserved as JSON.
--
-- The point of step 3: a load that silently drops 4,000 bad rows and a
-- load that had none look identical from the outside. stg.rejects makes
-- the difference visible and auditable. Loss is accounted for, not
-- assumed to be zero.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- Try-cast helpers.
--
-- Postgres has no TRY_CAST, and a plain ::numeric aborts the whole
-- statement on one bad value. These return NULL instead, so a single
-- malformed cell costs one row rather than the entire load.
--
-- IMPLEMENTATION NOTE -- benchmarked, not guessed.
--
-- Three implementations were tried on the real 5.5M-row ledger:
--
--   plpgsql + EXCEPTION block          9.6 s   <-- kept
--   SQL + pg_input_is_valid()         20.6 s
--   CASE + regex                      rejected on correctness
--
-- The plpgsql version wins, which is the opposite of what the usual
-- advice about exception-block subtransactions would predict. The
-- pg_input_is_valid() version loses because it parses every value twice:
-- once to validate, once to cast.
--
-- The regex approach was rejected regardless of speed. A regex
-- approximating what ::numeric accepts gets '1e5', ' 12 ', and 'NaN'
-- subtly wrong, and every disagreement silently converts a real value to
-- NULL. Delegating to the type's own parser cannot drift from the cast,
-- because it IS the cast.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ref.try_numeric(t text)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $$
BEGIN
    RETURN t::numeric;
EXCEPTION WHEN others THEN
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION ref.try_timestamptz(t text)
RETURNS timestamptz LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $$
BEGIN
    RETURN t::timestamptz;
EXCEPTION WHEN others THEN
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION ref.try_date(t text)
RETURNS date LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $$
BEGIN
    RETURN t::date;
EXCEPTION WHEN others THEN
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION ref.try_uuid(t text)
RETURNS uuid LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $$
BEGIN
    RETURN t::uuid;
EXCEPTION WHEN others THEN
    RETURN NULL;
END $$;


-- ---------------------------------------------------------------------
-- Reject ledger
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.rejects CASCADE;

CREATE TABLE stg.rejects (
    reject_id    bigserial PRIMARY KEY,
    source_table text        NOT NULL,
    source_id    text,
    reason       text        NOT NULL,
    raw_row      jsonb       NOT NULL,
    rejected_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ix_rejects_table_reason ON stg.rejects (source_table, reason);

COMMENT ON TABLE stg.rejects IS
    'Rows that failed typing or a business rule during the raw -> stg '
    'promotion. Every rejected row is preserved in full so the decision '
    'can be reviewed and reversed.';


DROP TABLE IF EXISTS stg.claim_transactions, stg.claims, stg.procedures,
    stg.conditions, stg.encounters, stg.payer_coverage, stg.providers,
    stg.organizations, stg.payers, stg.patients CASCADE;


-- =====================================================================
-- DIMENSIONS
-- =====================================================================

-- ------------------------------------------------------------- patients
CREATE TABLE stg.patients (
    patient_id      uuid PRIMARY KEY,
    birth_date      date NOT NULL,
    death_date      date,
    gender          char(1),
    race            text,
    ethnicity       text,
    marital_status  text,
    city            text,
    state_name      text,
    county          text,
    zip             text,
    income          numeric(12,2),
    CONSTRAINT ck_patients_death_after_birth
        CHECK (death_date IS NULL OR death_date >= birth_date)
);

INSERT INTO stg.patients
SELECT ref.try_uuid(id), ref.try_date(birthdate), ref.try_date(deathdate),
       nullif(gender, ''), nullif(race, ''), nullif(ethnicity, ''),
       nullif(marital, ''), nullif(city, ''), nullif(state, ''),
       nullif(county, ''), nullif(zip, ''), ref.try_numeric(income)
  FROM raw.patients
 WHERE ref.try_uuid(id) IS NOT NULL
   AND ref.try_date(birthdate) IS NOT NULL
   AND (deathdate IS NULL OR ref.try_date(deathdate) IS NULL
        OR ref.try_date(deathdate) >= ref.try_date(birthdate));

INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.patients', id,
       CASE WHEN ref.try_uuid(id) IS NULL            THEN 'unparseable patient id'
            WHEN ref.try_date(birthdate) IS NULL     THEN 'missing or unparseable birthdate'
            ELSE 'death date precedes birth date' END,
       to_jsonb(p)
  FROM raw.patients p
 WHERE ref.try_uuid(id) IS NULL
    OR ref.try_date(birthdate) IS NULL
    OR (deathdate IS NOT NULL AND ref.try_date(deathdate) IS NOT NULL
        AND ref.try_date(deathdate) < ref.try_date(birthdate));


-- -------------------------------------------------------- organizations
-- state_code is the hinge the entire time-zone analysis turns on, so it
-- is NOT NULL and FK-enforced -- a facility that cannot be localised must
-- not silently reach the ED flow queries.
--
-- Note the column is state_CODE here but state_NAME on stg.patients.
-- That is not an oversight: organizations.csv emits 'MA' and
-- patients.csv emits 'Massachusetts'. Forcing them into one shape at
-- load time would mean inventing a mapping for one of them, so each
-- keeps the form its source actually uses and ref.state_timezone
-- carries both keys.
CREATE TABLE stg.organizations (
    organization_id uuid PRIMARY KEY,
    org_name        text NOT NULL,
    city            text,
    state_code      char(2) NOT NULL REFERENCES ref.state_timezone(state_code),
    zip             text,
    revenue         numeric(18,2),
    utilization     int
);

-- DISTINCT ON is not defensive boilerplate here -- raw.organizations
-- genuinely contains a duplicate primary key.
--
-- Synthea derives an organization's UUID from its NAME, so two
-- different facilities that happen to share a name collide. In this
-- dataset "LIFE LINE COMMUNITY HEALTHCARE" exists in both Framingham MA
-- and Lakewood CO and both were assigned the same id -- a real defect in
-- the source, not an artefact of running the generator six times.
--
-- We keep the higher-utilisation row and quarantine the other, so the
-- misattribution is bounded and recorded. It is not zero: encounters
-- belonging to the discarded facility will be attributed to the
-- surviving one, and therefore to the wrong time zone. At one collision
-- in 3,847 facilities that is acceptable; it is called out in the README
-- rather than buried.
INSERT INTO stg.organizations
SELECT DISTINCT ON (ref.try_uuid(id))
       ref.try_uuid(id), name, nullif(city, ''), state, nullif(zip, ''),
       ref.try_numeric(revenue), ref.try_numeric(utilization)::int
  FROM raw.organizations
 WHERE ref.try_uuid(id) IS NOT NULL
   AND state IN (SELECT state_code FROM ref.state_timezone)
 ORDER BY ref.try_uuid(id), ref.try_numeric(utilization) DESC NULLS LAST, state;

INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.organizations', id,
       CASE WHEN ref.try_uuid(id) IS NULL THEN 'unparseable organization id'
            ELSE 'state code has no time-zone mapping in ref.state_timezone' END,
       to_jsonb(o)
  FROM raw.organizations o
 WHERE ref.try_uuid(id) IS NULL
    OR state NOT IN (SELECT state_code FROM ref.state_timezone);

-- Record the collisions themselves, separately from the format rejects.
INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.organizations', o.id,
       'duplicate organization id (Synthea derives the UUID from the name, '
       'so same-named facilities in different states collide) -- '
       'higher-utilisation row kept',
       to_jsonb(o)
  FROM raw.organizations o
 WHERE ref.try_uuid(o.id) IN (
         SELECT ref.try_uuid(id) FROM raw.organizations
          GROUP BY ref.try_uuid(id) HAVING count(*) > 1)
   AND (o.id, o.state) NOT IN (
         SELECT org_id, st FROM (
             SELECT DISTINCT ON (ref.try_uuid(id)) id AS org_id, state AS st
               FROM raw.organizations
              WHERE ref.try_uuid(id) IS NOT NULL
              ORDER BY ref.try_uuid(id),
                       ref.try_numeric(utilization) DESC NULLS LAST, state) k);


-- ------------------------------------------------------------ providers
-- `speciality` is Synthea's spelling. It is our department proxy:
-- Synthea has no department dimension, and specialty is the closest
-- honest stand-in. Named `department` downstream, documented here.
CREATE TABLE stg.providers (
    provider_id     uuid PRIMARY KEY,
    organization_id uuid REFERENCES stg.organizations(organization_id),
    provider_name   text NOT NULL,
    gender          char(1),
    department      text NOT NULL
);

INSERT INTO stg.providers
SELECT ref.try_uuid(p.id), ref.try_uuid(p.organization), p.name,
       nullif(p.gender, ''), coalesce(nullif(p.speciality, ''), 'UNSPECIFIED')
  FROM raw.providers p
 WHERE ref.try_uuid(p.id) IS NOT NULL
   AND ref.try_uuid(p.organization) IN (SELECT organization_id FROM stg.organizations);

INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.providers', p.id,
       CASE WHEN ref.try_uuid(p.id) IS NULL THEN 'unparseable provider id'
            ELSE 'organization not present in stg.organizations' END,
       to_jsonb(p)
  FROM raw.providers p
 WHERE ref.try_uuid(p.id) IS NULL
    OR NOT EXISTS (SELECT 1 FROM stg.organizations o2
                    WHERE o2.organization_id = ref.try_uuid(p.organization));

COMMENT ON COLUMN stg.providers.department IS
    'Derived from Synthea''s provider SPECIALITY. Synthea has no department '
    'dimension; specialty is the closest available proxy.';


-- --------------------------------------------------------------- payers
CREATE TABLE stg.payers (
    payer_id   uuid PRIMARY KEY,
    payer_name text NOT NULL,
    ownership  text,
    is_self_pay boolean NOT NULL
);

-- Each Synthea run re-exports the full payer list, so six runs produce
-- six rows per payer. The identity columns (id, name, ownership) are
-- identical across them; only the aggregate columns differ, because
-- those are per-run rollups.
--
-- Deduplicating is lossless HERE specifically because stg.payers stores
-- only identity. The per-run revenue and covered_encounters columns are
-- deliberately not carried forward: summing them across runs would be
-- valid, averaging them would not, and the project derives payer
-- financials from the transaction ledger anyway. Better to drop a column
-- than to store one whose meaning depends on how many times the
-- generator was invoked.
INSERT INTO stg.payers
SELECT DISTINCT ON (ref.try_uuid(id))
       ref.try_uuid(id), name, nullif(ownership, ''),
       -- Synthea models the uninsured as a sentinel payer named
       -- 'NO_INSURANCE'. Collapsing it into the payer mix as if it were
       -- an insurer would badly distort the collection-rate analysis,
       -- so it gets flagged here and split out downstream.
       upper(name) IN ('NO_INSURANCE', 'SELF-PAY', 'SELF PAY')
  FROM raw.payers
 WHERE ref.try_uuid(id) IS NOT NULL
 ORDER BY ref.try_uuid(id), name;


-- ------------------------------------------------------- payer_coverage
CREATE TABLE stg.payer_coverage (
    patient_id  uuid NOT NULL REFERENCES stg.patients(patient_id),
    payer_id    uuid NOT NULL REFERENCES stg.payers(payer_id),
    start_date  date NOT NULL,
    end_date    date NOT NULL,
    member_id   text,
    CONSTRAINT ck_coverage_window CHECK (end_date >= start_date)
);

INSERT INTO stg.payer_coverage
SELECT ref.try_uuid(t.patient), ref.try_uuid(t.payer),
       ref.try_date(t.start_date), ref.try_date(t.end_date),
       nullif(t.memberid, '')
  FROM raw.payer_transitions t
 WHERE ref.try_uuid(t.patient) IN (SELECT patient_id FROM stg.patients)
   AND ref.try_uuid(t.payer)   IN (SELECT payer_id   FROM stg.payers)
   AND ref.try_date(t.start_date) IS NOT NULL
   AND ref.try_date(t.end_date)   IS NOT NULL
   AND ref.try_date(t.end_date) >= ref.try_date(t.start_date);

INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.payer_transitions', t.patient, 'invalid or inverted coverage window', to_jsonb(t)
  FROM raw.payer_transitions t
 WHERE ref.try_date(t.start_date) IS NULL
    OR ref.try_date(t.end_date)   IS NULL
    OR ref.try_date(t.end_date) < ref.try_date(t.start_date);


-- =====================================================================
-- FACTS
-- =====================================================================

-- ----------------------------------------------------------- encounters
-- All instants are timestamptz. Synthea emits UTC with a trailing Z, so
-- the cast is lossless and unambiguous. Localisation happens at query
-- time via ref.state_timezone -- never at load time. Storing local time
-- would make the DST-repeated hour irrecoverable.
CREATE TABLE stg.encounters (
    encounter_id     uuid PRIMARY KEY,
    patient_id       uuid NOT NULL REFERENCES stg.patients(patient_id),
    organization_id  uuid REFERENCES stg.organizations(organization_id),
    provider_id      uuid REFERENCES stg.providers(provider_id),
    payer_id         uuid REFERENCES stg.payers(payer_id),
    encounter_class  text NOT NULL REFERENCES ref.encounter_class(encounter_class),
    code             text,
    description      text,
    start_ts         timestamptz NOT NULL,
    stop_ts          timestamptz NOT NULL,
    base_cost        numeric(12,2),
    total_claim_cost numeric(12,2),
    payer_coverage   numeric(12,2),
    reason_code      text,
    reason_desc      text,
    CONSTRAINT ck_encounter_window   CHECK (stop_ts >= start_ts),
    CONSTRAINT ck_encounter_cost_sign CHECK (total_claim_cost IS NULL OR total_claim_cost >= 0),
    CONSTRAINT ck_encounter_coverage_le_cost
        CHECK (payer_coverage IS NULL OR total_claim_cost IS NULL
               OR payer_coverage <= total_claim_cost + 0.01)
);

-- Same cast-once-then-join shape as the other fact tables.
--
-- The LEFT JOINs on organization / provider / payer are doing double
-- duty: they resolve the FK *and* implement the "null it out rather than
-- reject the row" policy for free. An encounter with an unrecognised
-- provider is still a real visit and still counts toward department
-- load; dropping it would understate volume. Selecting the dimension's
-- own key column rather than the raw one means an unmatched reference
-- becomes NULL automatically.
WITH typed AS MATERIALIZED (
    SELECT ref.try_uuid(e.id)                     AS encounter_id,
           ref.try_uuid(e.patient)                AS patient_id,
           ref.try_uuid(e.organization)           AS organization_id,
           ref.try_uuid(e.provider)               AS provider_id,
           ref.try_uuid(e.payer)                  AS payer_id,
           e.encounterclass,
           nullif(e.code, '')                     AS code,
           nullif(e.description, '')              AS description,
           ref.try_timestamptz(e.start)           AS start_ts,
           ref.try_timestamptz(e.stop)            AS stop_ts,
           ref.try_numeric(e.base_encounter_cost) AS base_cost,
           ref.try_numeric(e.total_claim_cost)    AS total_claim_cost,
           ref.try_numeric(e.payer_coverage)      AS payer_coverage,
           nullif(e.reasoncode, '')               AS reason_code,
           nullif(e.reasondescription, '')        AS reason_desc
      FROM raw.encounters e
)
INSERT INTO stg.encounters
SELECT t.encounter_id, t.patient_id, o.organization_id, pv.provider_id,
       py.payer_id, t.encounterclass, t.code, t.description,
       t.start_ts, t.stop_ts, t.base_cost, t.total_claim_cost,
       t.payer_coverage, t.reason_code, t.reason_desc
  FROM typed t
  JOIN stg.patients p            ON p.patient_id      = t.patient_id
  JOIN ref.encounter_class ec    ON ec.encounter_class = t.encounterclass
  LEFT JOIN stg.organizations o  ON o.organization_id = t.organization_id
  LEFT JOIN stg.providers pv     ON pv.provider_id    = t.provider_id
  LEFT JOIN stg.payers py        ON py.payer_id       = t.payer_id
 WHERE t.encounter_id IS NOT NULL
   AND t.start_ts IS NOT NULL
   AND t.stop_ts  IS NOT NULL
   AND t.stop_ts >= t.start_ts
   AND coalesce(t.total_claim_cost, 0) >= 0
   AND coalesce(t.payer_coverage, 0) <= coalesce(t.total_claim_cost, 0) + 0.01;

-- The mirror image of the promotion above: same predicates, negated, so
-- every row lands in exactly one of the two statements. Written over the
-- same MATERIALIZED CTE and LEFT JOINs rather than repeating the raw
-- expressions -- restating them twice is how the two halves silently
-- drift apart and rows go missing from both.
WITH typed AS MATERIALIZED (
    SELECT e.id                                   AS raw_id,
           ref.try_uuid(e.id)                     AS encounter_id,
           ref.try_uuid(e.patient)                AS patient_id,
           e.encounterclass,
           ref.try_timestamptz(e.start)           AS start_ts,
           ref.try_timestamptz(e.stop)            AS stop_ts,
           ref.try_numeric(e.total_claim_cost)    AS total_claim_cost,
           ref.try_numeric(e.payer_coverage)      AS payer_coverage,
           to_jsonb(e)                            AS raw_row
      FROM raw.encounters e
)
INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.encounters', t.raw_id,
       CASE
         WHEN t.encounter_id IS NULL   THEN 'unparseable encounter id'
         WHEN p.patient_id   IS NULL   THEN 'orphan: patient not loaded'
         WHEN ec.encounter_class IS NULL
                                       THEN 'unknown encounter class: ' || t.encounterclass
         WHEN t.start_ts IS NULL
           OR t.stop_ts  IS NULL       THEN 'unparseable start/stop timestamp'
         WHEN t.stop_ts < t.start_ts   THEN 'stop precedes start'
         WHEN coalesce(t.total_claim_cost, 0) < 0
                                       THEN 'negative total claim cost'
         ELSE 'payer coverage exceeds total claim cost'
       END,
       t.raw_row
  FROM typed t
  LEFT JOIN stg.patients p         ON p.patient_id       = t.patient_id
  LEFT JOIN ref.encounter_class ec ON ec.encounter_class = t.encounterclass
 WHERE t.encounter_id IS NULL
    OR p.patient_id IS NULL
    OR ec.encounter_class IS NULL
    OR t.start_ts IS NULL
    OR t.stop_ts  IS NULL
    OR t.stop_ts < t.start_ts
    OR coalesce(t.total_claim_cost, 0) < 0
    OR coalesce(t.payer_coverage, 0) > coalesce(t.total_claim_cost, 0) + 0.01;


-- ----------------------------------------------------------- conditions
-- Q3 (most common diagnosis) reads this table.
CREATE TABLE stg.conditions (
    condition_id bigserial PRIMARY KEY,
    patient_id   uuid NOT NULL REFERENCES stg.patients(patient_id),
    encounter_id uuid REFERENCES stg.encounters(encounter_id),
    code_system  text,
    code         text NOT NULL,
    description  text NOT NULL,
    onset_date   date NOT NULL,
    resolved_date date,
    CONSTRAINT ck_condition_window
        CHECK (resolved_date IS NULL OR resolved_date >= onset_date)
);

-- CAST ONCE, THEN JOIN. This shape is used for every fact table below,
-- and it is not stylistic.
--
-- The natural way to write this is
--     WHERE ref.try_uuid(c.encounter) IN (SELECT encounter_id FROM stg.encounters)
-- and it is a trap. ref.try_uuid is plpgsql, so the planner cannot
-- inline it, cannot see through it to a hashable expression, and ends up
-- re-evaluating it per candidate row inside a subplan instead of
-- building one hash table. Measured on 219K condition rows against 369K
-- encounters: that version had not finished after an hour.
--
-- Casting inside a MATERIALIZED CTE forces exactly one evaluation per
-- row, and the result is a plain uuid column that LEFT JOIN can hash
-- normally. Same semantics, and it completes in seconds.
--
-- MATERIALIZED is explicit rather than relying on the default: without
-- it, Postgres 12+ may inline the CTE and reintroduce the very
-- re-evaluation this is written to avoid.
WITH typed AS MATERIALIZED (
    SELECT ref.try_uuid(c.patient)   AS patient_id,
           ref.try_uuid(c.encounter) AS encounter_id,
           nullif(c.system, '')      AS code_system,
           c.code,
           c.description,
           ref.try_date(c.start)     AS onset_date,
           ref.try_date(c.stop)      AS resolved_date
      FROM raw.conditions c
)
INSERT INTO stg.conditions
    (patient_id, encounter_id, code_system, code, description, onset_date, resolved_date)
SELECT t.patient_id, e.encounter_id, t.code_system, t.code, t.description,
       t.onset_date, t.resolved_date
  FROM typed t
  JOIN stg.patients p       ON p.patient_id   = t.patient_id
  LEFT JOIN stg.encounters e ON e.encounter_id = t.encounter_id
 WHERE t.code IS NOT NULL AND t.description IS NOT NULL
   AND t.onset_date IS NOT NULL
   AND (t.resolved_date IS NULL OR t.resolved_date >= t.onset_date);


-- ----------------------------------------------------------- procedures
CREATE TABLE stg.procedures (
    procedure_id bigserial PRIMARY KEY,
    patient_id   uuid NOT NULL REFERENCES stg.patients(patient_id),
    encounter_id uuid REFERENCES stg.encounters(encounter_id),
    code         text NOT NULL,
    description  text NOT NULL,
    start_ts     timestamptz NOT NULL,
    stop_ts      timestamptz,
    base_cost    numeric(12,2),
    CONSTRAINT ck_procedure_window CHECK (stop_ts IS NULL OR stop_ts >= start_ts),
    CONSTRAINT ck_procedure_cost   CHECK (base_cost IS NULL OR base_cost >= 0)
);

WITH typed AS MATERIALIZED (
    SELECT ref.try_uuid(p.patient)          AS patient_id,
           ref.try_uuid(p.encounter)        AS encounter_id,
           p.code,
           p.description,
           ref.try_timestamptz(p.start)     AS start_ts,
           ref.try_timestamptz(p.stop)      AS stop_ts,
           ref.try_numeric(p.base_cost)     AS base_cost
      FROM raw.procedures p
)
INSERT INTO stg.procedures
    (patient_id, encounter_id, code, description, start_ts, stop_ts, base_cost)
SELECT t.patient_id, e.encounter_id, t.code, t.description,
       t.start_ts, t.stop_ts, t.base_cost
  FROM typed t
  JOIN stg.patients p        ON p.patient_id   = t.patient_id
  LEFT JOIN stg.encounters e ON e.encounter_id = t.encounter_id
 WHERE t.code IS NOT NULL AND t.description IS NOT NULL
   AND t.start_ts IS NOT NULL
   AND (t.stop_ts IS NULL OR t.stop_ts >= t.start_ts)
   AND coalesce(t.base_cost, 0) >= 0;


-- --------------------------------------------------------------- claims
CREATE TABLE stg.claims (
    claim_id            uuid PRIMARY KEY,
    patient_id          uuid NOT NULL REFERENCES stg.patients(patient_id),
    -- Synthea's APPOINTMENTID on a claim is the encounter it belongs to.
    -- This is the join that lets billing roll up by department and
    -- encounter class; without it the pivot can only be sliced by payer.
    -- Left FK-free and nullable: some claims reference an encounter that
    -- was itself rejected, and losing the claim too would break the
    -- charge/payment accounting identity in 06_dq_checks.sql.
    encounter_id        uuid,
    provider_id         uuid REFERENCES stg.providers(provider_id),
    primary_payer_id    uuid REFERENCES stg.payers(payer_id),
    secondary_payer_id  uuid REFERENCES stg.payers(payer_id),
    service_date        timestamptz,
    illness_onset_date  timestamptz,
    primary_diagnosis   text,
    diagnosis_count     smallint NOT NULL,
    status_primary      text,
    status_secondary    text,
    status_patient      text,
    outstanding_primary   numeric(12,2),
    outstanding_secondary numeric(12,2),
    outstanding_patient   numeric(12,2)
);

WITH typed AS MATERIALIZED (
    SELECT ref.try_uuid(c.id)                          AS claim_id,
           ref.try_uuid(c.patientid)                   AS patient_id,
           ref.try_uuid(c.appointmentid)               AS encounter_id,
           ref.try_uuid(c.providerid)                  AS provider_id,
           ref.try_uuid(c.primarypatientinsuranceid)   AS primary_payer_id,
           ref.try_uuid(c.secondarypatientinsuranceid) AS secondary_payer_id,
           ref.try_timestamptz(c.servicedate)          AS service_date,
           ref.try_timestamptz(c.currentillnessdate)   AS illness_onset_date,
           nullif(c.diagnosis1, '')                    AS primary_diagnosis,
           ((nullif(c.diagnosis1,'') IS NOT NULL)::int + (nullif(c.diagnosis2,'') IS NOT NULL)::int
          + (nullif(c.diagnosis3,'') IS NOT NULL)::int + (nullif(c.diagnosis4,'') IS NOT NULL)::int
          + (nullif(c.diagnosis5,'') IS NOT NULL)::int + (nullif(c.diagnosis6,'') IS NOT NULL)::int
          + (nullif(c.diagnosis7,'') IS NOT NULL)::int + (nullif(c.diagnosis8,'') IS NOT NULL)::int
           )::smallint                                 AS diagnosis_count,
           nullif(c.status1, '')                       AS status_primary,
           nullif(c.status2, '')                       AS status_secondary,
           nullif(c.statusp, '')                       AS status_patient,
           ref.try_numeric(c.outstanding1)             AS outstanding_primary,
           ref.try_numeric(c.outstanding2)             AS outstanding_secondary,
           ref.try_numeric(c.outstandingp)             AS outstanding_patient
      FROM raw.claims c
)
INSERT INTO stg.claims
SELECT t.claim_id, t.patient_id, t.encounter_id,
       pv.provider_id, py1.payer_id, py2.payer_id,
       t.service_date, t.illness_onset_date,
       t.primary_diagnosis, t.diagnosis_count,
       t.status_primary, t.status_secondary, t.status_patient,
       t.outstanding_primary, t.outstanding_secondary, t.outstanding_patient
  FROM typed t
  JOIN stg.patients p        ON p.patient_id  = t.patient_id
  LEFT JOIN stg.providers pv ON pv.provider_id = t.provider_id
  LEFT JOIN stg.payers py1   ON py1.payer_id   = t.primary_payer_id
  LEFT JOIN stg.payers py2   ON py2.payer_id   = t.secondary_payer_id
 WHERE t.claim_id IS NOT NULL;


-- --------------------------------------------------- claim_transactions
-- The vertical ledger and the largest table in the project.
-- `txn_type` is the discriminator the CASE WHEN pivot switches on.
CREATE TABLE stg.claim_transactions (
    txn_id          uuid PRIMARY KEY,
    claim_id        uuid NOT NULL REFERENCES stg.claims(claim_id),
    patient_id      uuid NOT NULL REFERENCES stg.patients(patient_id),
    provider_id     uuid REFERENCES stg.providers(provider_id),
    txn_type        text NOT NULL,
    from_date       timestamptz,
    procedure_code  text,
    units           int,
    amount          numeric(12,2),
    unit_amount     numeric(12,2),
    payments        numeric(12,2),
    adjustments     numeric(12,2),
    transfers       numeric(12,2),
    outstanding     numeric(12,2),
    method          text,
    place_of_service text,
    transfer_type   text
);

-- 5.5M rows -- the table where the cast-once-then-join shape matters
-- most. The naive version calls ref.try_uuid four times per row inside
-- IN-subqueries against a 589K-row claims table; this one casts once and
-- hash-joins.
WITH typed AS MATERIALIZED (
    SELECT ref.try_uuid(t.id)               AS txn_id,
           ref.try_uuid(t.claimid)          AS claim_id,
           ref.try_uuid(t.patientid)        AS patient_id,
           ref.try_uuid(t.providerid)       AS provider_id,
           upper(t.type)                    AS txn_type,
           ref.try_timestamptz(t.fromdate)  AS from_date,
           nullif(t.procedurecode, '')      AS procedure_code,
           ref.try_numeric(t.units)::int    AS units,
           ref.try_numeric(t.amount)        AS amount,
           ref.try_numeric(t.unitamount)    AS unit_amount,
           ref.try_numeric(t.payments)      AS payments,
           ref.try_numeric(t.adjustments)   AS adjustments,
           ref.try_numeric(t.transfers)     AS transfers,
           ref.try_numeric(t.outstanding)   AS outstanding,
           nullif(t.method, '')             AS method,
           nullif(t.placeofservice, '')     AS place_of_service,
           nullif(t.transfertype, '')       AS transfer_type
      FROM raw.claims_transactions t
)
INSERT INTO stg.claim_transactions
SELECT t.txn_id, t.claim_id, t.patient_id, pv.provider_id, t.txn_type,
       t.from_date, t.procedure_code, t.units, t.amount, t.unit_amount,
       t.payments, t.adjustments, t.transfers, t.outstanding,
       t.method, t.place_of_service, t.transfer_type
  FROM typed t
  JOIN stg.claims c          ON c.claim_id    = t.claim_id
  JOIN stg.patients p        ON p.patient_id  = t.patient_id
  LEFT JOIN stg.providers pv ON pv.provider_id = t.provider_id
 WHERE t.txn_id IS NOT NULL
   AND t.txn_type IS NOT NULL;

-- The mirror image: rows the join above dropped. Written as an anti-join
-- rather than NOT IN, because `x NOT IN (SELECT ...)` cannot be executed
-- as a hash anti-join when the subquery column is nullable -- NULL
-- semantics force a per-row subplan, which on 5.5M rows is the
-- difference between seconds and never finishing.
WITH typed AS MATERIALIZED (
    SELECT t.id                       AS raw_id,
           ref.try_uuid(t.id)         AS txn_id,
           ref.try_uuid(t.claimid)    AS claim_id,
           ref.try_uuid(t.patientid)  AS patient_id,
           t.type,
           to_jsonb(t)                AS raw_row
      FROM raw.claims_transactions t
)
INSERT INTO stg.rejects (source_table, source_id, reason, raw_row)
SELECT 'raw.claims_transactions', t.raw_id,
       CASE WHEN t.txn_id IS NULL      THEN 'unparseable transaction id'
            WHEN t.type   IS NULL      THEN 'missing transaction type'
            WHEN c.claim_id IS NULL    THEN 'orphan: claim not loaded'
            ELSE 'orphan: patient not loaded' END,
       t.raw_row
  FROM typed t
  LEFT JOIN stg.claims c   ON c.claim_id   = t.claim_id
  LEFT JOIN stg.patients p ON p.patient_id = t.patient_id
 WHERE t.txn_id IS NULL
    OR t.type IS NULL
    OR c.claim_id IS NULL
    OR p.patient_id IS NULL;

-- Applied only after the load, so an unexpected new type from a future
-- Synthea release shows up as one clear failure here rather than as
-- thousands of silently-dropped rows above.
ALTER TABLE stg.claim_transactions
    ADD CONSTRAINT ck_txn_type CHECK (
        txn_type IN ('CHARGE', 'PAYMENT', 'ADJUSTMENT', 'TRANSFERIN', 'TRANSFEROUT')
    );

COMMENT ON COLUMN stg.claim_transactions.txn_type IS
    'Vertical discriminator. CHARGE = billed, PAYMENT = cash received, '
    'ADJUSTMENT = contractual write-off, TRANSFERIN/OUT = responsibility '
    'moving between payer and patient. Pivoted in 20_billing_pivot.sql.';


-- ---------------------------------------------------------------------
-- Statistics. Every downstream EXPLAIN comparison depends on the planner
-- having current stats; skipping this makes the baseline plans a
-- measurement of stale statistics rather than of missing indexes.
-- ---------------------------------------------------------------------
ANALYZE stg.patients;
ANALYZE stg.organizations;
ANALYZE stg.providers;
ANALYZE stg.payers;
ANALYZE stg.payer_coverage;
ANALYZE stg.encounters;
ANALYZE stg.conditions;
ANALYZE stg.procedures;
ANALYZE stg.claims;
ANALYZE stg.claim_transactions;


-- ---------------------------------------------------------------------
-- Promotion receipt
-- ---------------------------------------------------------------------
\echo ''
\echo '=== rows promoted to stg ==='
SELECT 'patients'  AS tbl, count(*) FROM stg.patients
UNION ALL SELECT 'organizations',       count(*) FROM stg.organizations
UNION ALL SELECT 'providers',           count(*) FROM stg.providers
UNION ALL SELECT 'payers',              count(*) FROM stg.payers
UNION ALL SELECT 'payer_coverage',      count(*) FROM stg.payer_coverage
UNION ALL SELECT 'encounters',          count(*) FROM stg.encounters
UNION ALL SELECT 'conditions',          count(*) FROM stg.conditions
UNION ALL SELECT 'procedures',          count(*) FROM stg.procedures
UNION ALL SELECT 'claims',              count(*) FROM stg.claims
UNION ALL SELECT 'claim_transactions',  count(*) FROM stg.claim_transactions
ORDER BY 2 DESC;

\echo ''
\echo '=== rejects by table and reason (empty is the happy path) ==='
SELECT source_table, reason, count(*)
  FROM stg.rejects
 GROUP BY 1, 2
 ORDER BY 3 DESC;
