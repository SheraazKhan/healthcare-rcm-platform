-- =====================================================================
-- 01_raw_tables.sql  --  landing zone
--     psql -U postgres -d healthcare_rcm -f sql/01_raw_tables.sql
--
-- Design rule: EVERY column is TEXT and NULLABLE.
--
-- A load must never fail on a type cast. If Synthea (or any upstream
-- source) emits an empty string where a number is expected, or a date
-- of '9999-12-31', we want that row *in the database* where a query can
-- find it -- not an aborted COPY and a 3 GB file to re-parse. Typing and
-- validation happen in 04_staging_typed.sql, where a bad row is diverted
-- to stg.rejects with a reason attached.
--
-- Column names mirror the CSV headers exactly (lower-cased).
-- Verified against real Synthea output, not the wiki -- the published
-- data dictionary is stale in at least one place (payer_transitions
-- documents Start_Year/End_Year; the exporter actually emits
-- START_DATE/END_DATE).
-- =====================================================================

DROP TABLE IF EXISTS raw.patients, raw.encounters, raw.claims,
    raw.claims_transactions, raw.conditions, raw.procedures,
    raw.organizations, raw.providers, raw.payers, raw.payer_transitions,
    raw.medications, raw.observations CASCADE;

-- --------------------------------------------------------------- patients
CREATE TABLE raw.patients (
    id                  text, birthdate           text, deathdate    text,
    ssn                 text, drivers             text, passport     text,
    prefix              text, first               text, middle       text,
    last                text, suffix              text, maiden       text,
    marital             text, race                text, ethnicity    text,
    gender              text, birthplace          text, address      text,
    city                text, state               text, county       text,
    fips                text, zip                 text, lat          text,
    lon                 text, healthcare_expenses text,
    healthcare_coverage text, income              text
);

-- ------------------------------------------------------------- encounters
CREATE TABLE raw.encounters (
    id                  text, start               text, stop         text,
    patient             text, organization        text, provider     text,
    payer               text, encounterclass      text, code         text,
    description         text, base_encounter_cost text,
    total_claim_cost    text, payer_coverage      text,
    reasoncode          text, reasondescription   text
);

-- ----------------------------------------------------------------- claims
CREATE TABLE raw.claims (
    id                        text, patientid                 text,
    providerid                text, primarypatientinsuranceid text,
    secondarypatientinsuranceid text, departmentid            text,
    patientdepartmentid       text,
    diagnosis1 text, diagnosis2 text, diagnosis3 text, diagnosis4 text,
    diagnosis5 text, diagnosis6 text, diagnosis7 text, diagnosis8 text,
    referringproviderid       text, appointmentid             text,
    currentillnessdate        text, servicedate               text,
    supervisingproviderid     text,
    status1 text, status2 text, statusp text,
    outstanding1 text, outstanding2 text, outstandingp text,
    lastbilleddate1 text, lastbilleddate2 text, lastbilleddatep text,
    healthcareclaimtypeid1 text, healthcareclaimtypeid2 text
);

-- ---------------------------------------------------- claims_transactions
-- The largest table, and the one the CASE WHEN pivot targets.
-- TYPE is the vertical discriminator: CHARGE / PAYMENT / ADJUSTMENT /
-- TRANSFERIN / TRANSFEROUT.
CREATE TABLE raw.claims_transactions (
    id             text, claimid       text, chargeid      text,
    patientid      text, type          text, amount        text,
    method         text, fromdate      text, todate        text,
    placeofservice text, procedurecode text, modifier1     text,
    modifier2      text,
    diagnosisref1  text, diagnosisref2 text, diagnosisref3 text,
    diagnosisref4  text,
    units          text, departmentid  text, notes         text,
    unitamount     text, transferoutid text, transfertype  text,
    payments       text, adjustments   text, transfers     text,
    outstanding    text, appointmentid text, linenote      text,
    patientinsuranceid text, feescheduleid text, providerid text,
    supervisingproviderid text
);

-- ------------------------------------------------------------- conditions
CREATE TABLE raw.conditions (
    start       text, stop text, patient text, encounter text,
    system      text, code text, description text
);

-- ------------------------------------------------------------- procedures
CREATE TABLE raw.procedures (
    start       text, stop text, patient text, encounter text,
    system      text, code text, description text, base_cost text,
    reasoncode  text, reasondescription text
);

-- ---------------------------------------------------------- organizations
CREATE TABLE raw.organizations (
    id    text, name text, address text, city text, state text,
    zip   text, lat  text, lon     text, phone text,
    revenue text, utilization text
);

-- -------------------------------------------------------------- providers
CREATE TABLE raw.providers (
    id      text, organization text, name text, gender text,
    speciality text, address text, city text, state text, zip text,
    lat     text, lon  text, encounters text, procedures text
);

-- ----------------------------------------------------------------- payers
CREATE TABLE raw.payers (
    id text, name text, ownership text, address text, city text,
    state_headquartered text, zip text, phone text,
    amount_covered text, amount_uncovered text, revenue text,
    covered_encounters text, uncovered_encounters text,
    covered_medications text, uncovered_medications text,
    covered_procedures text, uncovered_procedures text,
    covered_immunizations text, uncovered_immunizations text,
    unique_customers text, qols_avg text, member_months text
);

-- ------------------------------------------------------- payer_transitions
CREATE TABLE raw.payer_transitions (
    patient text, memberid text, start_date text, end_date text,
    payer   text, secondary_payer text, plan_ownership text,
    owner_name text
);

-- ------------------------------------------------------------ medications
CREATE TABLE raw.medications (
    start text, stop text, patient text, payer text, encounter text,
    code text, description text, base_cost text, payer_coverage text,
    dispenses text, totalcost text, reasoncode text, reasondescription text
);

COMMENT ON TABLE raw.claims_transactions IS
    'Vertical billing ledger. One row per financial event against a claim '
    'line. Pivoted to a horizontal statement in 20_billing_pivot.sql.';
