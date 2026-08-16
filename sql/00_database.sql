-- =====================================================================
-- 00_database.sql  --  bootstrap
-- Run against the `postgres` maintenance database:
--     psql -U postgres -d postgres -f sql/00_database.sql
-- Every later script runs against `healthcare_rcm`.
-- =====================================================================

-- Idempotent-ish: drop only if you really mean to start over.
-- (Left commented so a stray run cannot destroy a loaded 10M-row database.)
-- DROP DATABASE IF EXISTS healthcare_rcm;

CREATE DATABASE healthcare_rcm
    ENCODING  'UTF8'
    LC_COLLATE 'C'
    LC_CTYPE   'C'
    TEMPLATE   template0;

COMMENT ON DATABASE healthcare_rcm IS
    'Healthcare revenue cycle & patient flow analytics. Source data is Synthea '
    '(MITRE) synthetic patients -- contains no PHI.';

\connect healthcare_rcm

-- ---------------------------------------------------------------------
-- Schema layout
--   raw  : landing zone. Every column TEXT. Mirrors the CSV byte-for-byte
--          so a bad value can never abort a load.
--   ref  : hand-authored reference dimensions (time zones, bed inventory).
--   stg  : typed, constrained, analysis-ready core model.
--   mart : materialised aggregates for the reporting layer.
-- ---------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS ref;
CREATE SCHEMA IF NOT EXISTS stg;
CREATE SCHEMA IF NOT EXISTS mart;

COMMENT ON SCHEMA raw  IS 'Untyped CSV landing zone. All columns TEXT.';
COMMENT ON SCHEMA ref  IS 'Reference dimensions authored by this project, not by Synthea.';
COMMENT ON SCHEMA stg  IS 'Typed and constrained core model. The analysis surface.';
COMMENT ON SCHEMA mart IS 'Materialised reporting aggregates.';

-- Timestamps in this project are stored as timestamptz and are always UTC
-- on the wire. Pin the session default so nobody is fooled by a server
-- that happens to be set to local time -- all localisation is explicit,
-- via `AT TIME ZONE`, against ref.state_timezone.
ALTER DATABASE healthcare_rcm SET timezone TO 'UTC';

-- Used by 05_ed_derivation.sql for reproducible pseudo-random draws.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
