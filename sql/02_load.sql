-- =====================================================================
-- 02_load.sql  --  bulk load the Synthea CSVs into raw.*
--
--     psql -U postgres -d healthcare_rcm -f sql/02_load.sql
--
-- Uses \copy (client-side) rather than COPY (server-side) so the load
-- runs with *your* filesystem permissions. Server-side COPY would need
-- the postgres service account to be able to read D:\ plus membership in
-- pg_read_server_files -- neither is worth granting for a dev load.
--
-- Paths are literal because psql does not interpolate variables inside
-- a \copy argument reliably across versions. If you relocate the repo,
-- edit the eleven paths below.
--
-- Schema-drift guard: NOT `HEADER match`. That option compares
-- case-sensitively, and Synthea writes `Id` / `BIRTHDATE` against
-- lower-case column names, so it rejects every file. Matching it would
-- mean quoted mixed-case identifiers ("Id", "BIRTHDATE") throughout the
-- schema and every query that touches it -- a high price for one check.
--
-- Instead scripts/load.ps1 validates each CSV header against
-- information_schema, case-insensitively and in order, BEFORE calling
-- this script. Same protection, no quoting tax. Run the loader, not this
-- file directly.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

TRUNCATE raw.patients, raw.encounters, raw.claims, raw.claims_transactions,
         raw.conditions, raw.procedures, raw.organizations, raw.providers,
         raw.payers, raw.payer_transitions, raw.medications;

\echo '>> patients'
\copy raw.patients            FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/patients.csv'            WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> organizations'
\copy raw.organizations       FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/organizations.csv'       WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> providers'
\copy raw.providers           FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/providers.csv'           WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> payers'
\copy raw.payers              FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/payers.csv'              WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> payer_transitions'
\copy raw.payer_transitions   FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/payer_transitions.csv'   WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> encounters'
\copy raw.encounters          FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/encounters.csv'          WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> conditions'
\copy raw.conditions          FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/conditions.csv'          WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> procedures'
\copy raw.procedures          FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/procedures.csv'          WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> medications'
\copy raw.medications         FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/medications.csv'         WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> claims'
\copy raw.claims              FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/claims.csv'              WITH (FORMAT csv, HEADER true, NULL '')
\echo '>> claims_transactions  (the big one)'
\copy raw.claims_transactions FROM 'D:/SQL Project/healthcare-rcm/data/raw/load/claims_transactions.csv' WITH (FORMAT csv, HEADER true, NULL '')

ANALYZE raw.patients;
ANALYZE raw.encounters;
ANALYZE raw.claims;
ANALYZE raw.claims_transactions;

-- Load receipt: prove what landed before anything downstream trusts it.
SELECT 'patients'             AS table_name, count(*) AS rows FROM raw.patients
UNION ALL SELECT 'organizations',       count(*) FROM raw.organizations
UNION ALL SELECT 'providers',           count(*) FROM raw.providers
UNION ALL SELECT 'payers',              count(*) FROM raw.payers
UNION ALL SELECT 'payer_transitions',   count(*) FROM raw.payer_transitions
UNION ALL SELECT 'encounters',          count(*) FROM raw.encounters
UNION ALL SELECT 'conditions',          count(*) FROM raw.conditions
UNION ALL SELECT 'procedures',          count(*) FROM raw.procedures
UNION ALL SELECT 'medications',         count(*) FROM raw.medications
UNION ALL SELECT 'claims',              count(*) FROM raw.claims
UNION ALL SELECT 'claims_transactions', count(*) FROM raw.claims_transactions
ORDER BY 2 DESC;

