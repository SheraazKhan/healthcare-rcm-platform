-- =====================================================================
-- 06_dq_checks.sql  --  data-quality assertions
--
--     psql -U postgres -d healthcare_rcm -f sql/06_dq_checks.sql
--
-- Every check counts rows that VIOLATE an invariant, so a healthy
-- database returns 0 across the board. The final statement raises an
-- exception if anything is non-zero, which makes this script usable as
-- a pipeline gate and not merely a report you have to squint at.
--
-- Note what is NOT here: checks that merely restate a constraint the
-- database already enforces. `stop_ts >= start_ts` is a CHECK on
-- stg.encounters -- re-asserting it would only ever confirm that
-- Postgres works. The checks below are the ones the schema *cannot*
-- express: cross-table agreement, distributional sanity, and the
-- accounting identities that a pivot has to preserve.
-- =====================================================================

\set ON_ERROR_STOP on

DROP VIEW IF EXISTS stg.v_dq_results CASCADE;

-- SEVERITY -- why this column exists.
--
-- Not every non-zero count means the pipeline is broken. Two of these
-- checks fire on artefacts of the SOURCE data that have been
-- investigated, characterised, and bounded. Failing the build on those
-- would train everyone to ignore the gate, which is worse than not
-- having one.
--
--   ERROR -- the pipeline did something wrong. Aborts the run.
--   WARN  -- a known, quantified source-data artefact. Reported every
--            time, never silenced, but does not abort.
--
-- A WARN must always carry an explanation of WHY it is tolerated. An
-- unexplained WARN is just a FAIL someone got tired of.
CREATE VIEW stg.v_dq_results AS

-- --- referential integrity the schema could not declare -------------
SELECT 'bed_inventory_orphan_org' AS check_name,
       'ERROR'                    AS severity,
       'Bed inventory references a facility that is not in stg.organizations '
       '(ref.bed_inventory is created before stg.organizations, so it carries no FK)'
                                  AS what_it_catches,
       count(*)                   AS violations
  FROM ref.bed_inventory b
 WHERE NOT EXISTS (SELECT 1 FROM stg.organizations o
                    WHERE o.organization_id = b.organization_id)

-- --- accounting identities -------------------------------------------
UNION ALL
SELECT 'txn_charge_amount_negative', 'ERROR',
       'A CHARGE row with a negative amount. Refunds belong in ADJUSTMENT; '
       'a negative charge would understate gross revenue.',
       count(*)
  FROM stg.claim_transactions
 WHERE txn_type = 'CHARGE' AND amount < 0

UNION ALL
SELECT 'txn_payment_exceeds_charges', 'WARN',
       'A claim where cash collected exceeds everything ever billed on it. '
       'EXPECTED COUNT: 2, and their cause is known exactly. Synthea''s '
       'CSV writer fused two records onto one line; scripts/sanitize.py '
       'quarantined it, which removed one 609.25 CHARGE from each of two '
       'claims and left their payments looking excessive. Restoring the '
       'missing charge reconciles both to the penny. Anything ABOVE 2 is a '
       'real problem -- most likely duplicated payment rows.',
       count(*)
  FROM (
    SELECT claim_id
      FROM stg.claim_transactions
     GROUP BY claim_id
    HAVING coalesce(sum(payments)   FILTER (WHERE txn_type = 'PAYMENT'), 0)
         > coalesce(sum(amount)     FILTER (WHERE txn_type = 'CHARGE'),  0) + 0.01
  ) x

UNION ALL
SELECT 'encounter_coverage_exceeds_cost', 'ERROR',
       'Payer coverage larger than the total claim cost on the same encounter.',
       count(*)
  FROM stg.encounters
 WHERE payer_coverage IS NOT NULL
   AND total_claim_cost IS NOT NULL
   AND payer_coverage > total_claim_cost + 0.01

-- --- temporal sanity across tables -----------------------------------
UNION ALL
SELECT 'condition_onset_before_birth', 'ERROR',
       'A diagnosis recorded before the patient was born.',
       count(*)
  FROM stg.conditions c
  JOIN stg.patients p USING (patient_id)
 WHERE c.onset_date < p.birth_date

UNION ALL
SELECT 'encounter_after_death', 'WARN',
       'An encounter starting more than a day after the recorded death date. '
       'A same-day encounter is legitimate (the visit during which the '
       'patient died), so the check allows one day of slack. INVESTIGATED: '
       'every occurrence is a `wellness` encounter, 2-15 days post-death, '
       'exactly one per patient -- Synthea schedules an annual wellness '
       'visit in advance and still emits it if the patient dies first. '
       'Affects no analysis here (wellness visits are neither emergency nor '
       'inpatient). If any NON-wellness class appears, that is a real bug.',
       count(*)
  FROM stg.encounters e
  JOIN stg.patients p USING (patient_id)
 WHERE p.death_date IS NOT NULL
   AND e.start_ts::date > p.death_date + 1

-- The two checks above are tolerated only within the exact shape that
-- was investigated. These two are the ERROR-level tripwires that fire
-- the moment either goes beyond it -- so the tolerance can never quietly
-- absorb a new, different problem.
UNION ALL
SELECT 'encounter_after_death_non_wellness', 'ERROR',
       'A post-death encounter of any class OTHER than wellness. The '
       'wellness case is a characterised Synthea scheduling artefact; '
       'anything else means dates are genuinely wrong.',
       count(*)
  FROM stg.encounters e
  JOIN stg.patients p USING (patient_id)
 WHERE p.death_date IS NOT NULL
   AND e.start_ts::date > p.death_date + 1
   AND e.encounter_class <> 'wellness'

UNION ALL
SELECT 'txn_payment_exceeds_charges_above_known', 'ERROR',
       'More over-paid claims than the 2 explained by the quarantined '
       'CSV line. Indicates a new and unexplained accounting break.',
       greatest(0, (
         SELECT count(*) FROM (
           SELECT claim_id FROM stg.claim_transactions GROUP BY claim_id
           HAVING coalesce(sum(payments) FILTER (WHERE txn_type = 'PAYMENT'), 0)
                > coalesce(sum(amount)   FILTER (WHERE txn_type = 'CHARGE'),  0) + 0.01
         ) z) - 2)

UNION ALL
SELECT 'coverage_windows_overlap', 'ERROR',
       'A patient with two overlapping primary-coverage windows. Overlaps '
       'would double-count member months and corrupt the payer mix.',
       count(*)
  FROM (
    SELECT patient_id
      FROM (
        SELECT patient_id, start_date, end_date,
               lag(end_date) OVER (PARTITION BY patient_id ORDER BY start_date) AS prev_end
          FROM stg.payer_coverage
      ) w
     WHERE prev_end IS NOT NULL AND start_date < prev_end
  ) y

-- --- the time-zone dimension must be total ---------------------------
UNION ALL
SELECT 'org_without_timezone', 'ERROR',
       'A facility whose state has no IANA zone mapping. Any such facility '
       'would silently vanish from every local-time analysis.',
       count(*)
  FROM stg.organizations o
 WHERE NOT EXISTS (SELECT 1 FROM ref.state_timezone z
                    WHERE z.state_code = o.state_code)

-- --- derived ED layer -------------------------------------------------
UNION ALL
SELECT 'ed_derived_outside_encounter', 'ERROR',
       'A simulated milestone falling outside the real encounter window. '
       'The derivation is supposed to make this impossible by construction; '
       'this check proves it did.',
       count(*)
  FROM stg.ed_event_derived d
  JOIN stg.encounters e USING (encounter_id)
 WHERE d.triage_ts        < e.start_ts OR d.triage_ts        > e.stop_ts
    OR d.bed_assigned_ts  < e.start_ts OR d.bed_assigned_ts  > e.stop_ts
    OR d.provider_seen_ts < e.start_ts OR d.provider_seen_ts > e.stop_ts
    OR d.disposition_ts   < e.start_ts OR d.disposition_ts   > e.stop_ts

UNION ALL
SELECT 'ed_derived_coverage_gap', 'ERROR',
       'An emergency encounter with no derived flow record. Would make the '
       'bottleneck analysis quietly non-representative.',
       count(*)
  FROM stg.encounters e
  JOIN ref.encounter_class ec ON ec.encounter_class = e.encounter_class
 WHERE ec.is_emergency
   AND NOT EXISTS (SELECT 1 FROM stg.ed_event_derived d
                    WHERE d.encounter_id = e.encounter_id)

-- --- distributional smoke tests --------------------------------------
-- These do not test correctness so much as plausibility. A pipeline can
-- be perfectly consistent and still be loading the wrong file.
UNION ALL
SELECT 'no_emergency_encounters', 'ERROR',
       'Zero emergency encounters loaded. Everything downstream about ED '
       'flow would return empty and look like a clean pass.',
       CASE WHEN (SELECT count(*) FROM stg.ed_event_derived) = 0 THEN 1 ELSE 0 END

UNION ALL
SELECT 'single_timezone_dataset', 'ERROR',
       'All facilities sit in one IANA zone, which makes the AT TIME ZONE '
       'analysis vacuous. Regenerate with scripts/generate.ps1, which spans '
       'four zones plus two non-DST jurisdictions.',
       CASE WHEN (SELECT count(DISTINCT z.iana_tz)
                    FROM stg.organizations o
                    JOIN ref.state_timezone z ON z.state_code = o.state_code) < 2
            THEN 1 ELSE 0 END

UNION ALL
SELECT 'unexpected_reject_volume', 'ERROR',
       'More than 1% of claim transactions were diverted to stg.rejects. '
       'Small numbers are normal; a spike means an upstream format change.',
       CASE WHEN (SELECT count(*) FROM stg.rejects
                   WHERE source_table = 'raw.claims_transactions')
                 > 0.01 * greatest(1, (SELECT count(*) FROM raw.claims_transactions))
            THEN 1 ELSE 0 END;


-- ---------------------------------------------------------------------
-- Report
-- ---------------------------------------------------------------------
\echo ''
\echo '=== data quality ==='
SELECT check_name,
       severity,
       violations,
       CASE WHEN violations = 0        THEN 'PASS'
            WHEN severity = 'WARN'     THEN 'WARN (known, documented)'
            ELSE 'FAIL' END            AS status
  FROM stg.v_dq_results
 ORDER BY CASE WHEN violations > 0 AND severity = 'ERROR' THEN 0
               WHEN violations > 0                        THEN 1
               ELSE 2 END,
          check_name;

\echo ''
\echo '=== why the non-zero checks are tolerated ==='
SELECT check_name, violations, what_it_catches
  FROM stg.v_dq_results
 WHERE violations > 0
 ORDER BY check_name;

\echo ''
\echo '=== rejects ledger ==='
SELECT source_table, reason, count(*) AS rows
  FROM stg.rejects
 GROUP BY 1, 2
 ORDER BY 3 DESC;


-- ---------------------------------------------------------------------
-- Gate: fail the script if any check failed, so this can be chained in
-- a pipeline without anyone having to read the table above.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    failed  text;
    warned  text;
BEGIN
    SELECT string_agg(check_name || ' (' || violations || ')', ', ' ORDER BY check_name)
      INTO failed
      FROM stg.v_dq_results
     WHERE violations > 0 AND severity = 'ERROR';

    SELECT string_agg(check_name || ' (' || violations || ')', ', ' ORDER BY check_name)
      INTO warned
      FROM stg.v_dq_results
     WHERE violations > 0 AND severity = 'WARN';

    IF warned IS NOT NULL THEN
        RAISE WARNING 'Known source-data artefacts present: %', warned;
        RAISE WARNING 'These are documented in the check descriptions above and in README.md.';
    END IF;

    IF failed IS NOT NULL THEN
        RAISE EXCEPTION 'Data quality gate FAILED: %', failed;
    END IF;

    RAISE NOTICE 'Data quality gate PASSED (no ERROR-severity violations).';
END $$;
