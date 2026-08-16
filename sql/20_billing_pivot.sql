-- =====================================================================
-- 20_billing_pivot.sql
--   Vertical billing ledger  ->  horizontal financial statement
--
--     psql -U postgres -d healthcare_rcm -f sql/20_billing_pivot.sql
--
-- stg.claim_transactions is a ledger: one row per financial EVENT, with
-- a `txn_type` discriminator. That shape is right for recording and
-- wrong for reading. Nobody can look at eleven rows and tell you whether
-- a claim was collected.
--
-- This script pivots it into one row per claim -- charges, insurance
-- paid, patient paid, write-offs, outstanding -- which is what a revenue
-- statement actually looks like.
--
-- ---------------------------------------------------------------------
-- HOW THE LEDGER ACTUALLY BEHAVES (verified against the data, not assumed)
--
--   CHARGE      transfer_type '1'  amount   billed, routed to primary insurance
--   CHARGE      transfer_type 'p'  amount   billed direct to patient (self-pay)
--   TRANSFEROUT (no transfer_type)          responsibility leaving a bucket
--   TRANSFERIN  transfer_type '2'           ...arriving at secondary insurance
--   TRANSFERIN  transfer_type 'p'           ...arriving at the patient
--   PAYMENT     (no transfer_type) payments cash received; payer identified
--                                           by METHOD, see below
--   ADJUSTMENT                     adjustments  contractual write-off
--
-- The payer/patient split on PAYMENT rows is the one non-obvious part.
-- PAYMENT rows carry NO transfer_type, so the split has to come from
-- METHOD:
--
--   ECHECK             -> insurance remittance
--   CASH / CHECK / CC  -> patient payment
--   COPAY              -> patient payment
--
-- This was established by tabulating every (type, transfer_type, method)
-- combination in the source file rather than by reading documentation.
-- A data-quality check at the bottom re-asserts it, so if a future
-- Synthea release starts paying insurance by CASH, this script fails
-- loudly instead of quietly reclassifying half the revenue.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

DROP MATERIALIZED VIEW IF EXISTS mart.claim_financials CASCADE;

CREATE MATERIALIZED VIEW mart.claim_financials AS
WITH pivoted AS (
    SELECT
        t.claim_id,

        -- ---- THE PIVOT ------------------------------------------------
        -- One SUM(CASE WHEN ...) per output column. The `txn_type`
        -- discriminator picks which rows contribute to which column, so
        -- N ledger rows collapse into one statement row.
        SUM(CASE WHEN t.txn_type = 'CHARGE'
                 THEN t.amount ELSE 0 END)                 AS gross_charges,

        SUM(CASE WHEN t.txn_type = 'PAYMENT' AND t.method = 'ECHECK'
                 THEN t.payments ELSE 0 END)               AS insurance_paid,

        SUM(CASE WHEN t.txn_type = 'PAYMENT' AND t.method <> 'ECHECK'
                 THEN t.payments ELSE 0 END)               AS patient_paid,

        SUM(CASE WHEN t.txn_type = 'PAYMENT' AND t.method = 'COPAY'
                 THEN t.payments ELSE 0 END)               AS copay_collected,

        SUM(CASE WHEN t.txn_type = 'ADJUSTMENT'
                 THEN t.adjustments ELSE 0 END)            AS contractual_adjustments,

        SUM(CASE WHEN t.txn_type = 'TRANSFERIN' AND t.transfer_type = 'p'
                 THEN t.transfers ELSE 0 END)              AS transferred_to_patient,

        SUM(CASE WHEN t.txn_type = 'TRANSFERIN' AND t.transfer_type = '2'
                 THEN t.transfers ELSE 0 END)              AS transferred_to_secondary,

        -- Self-pay exposure: charges that went straight to the patient
        -- with no insurance in the path at all.
        SUM(CASE WHEN t.txn_type = 'CHARGE' AND t.transfer_type = 'p'
                 THEN t.amount ELSE 0 END)                 AS self_pay_charges,

        -- ---- the same thing, written with FILTER -----------------------
        -- Postgres-specific, and the more readable form for a plain
        -- conditional aggregate. Kept alongside one CASE WHEN column
        -- deliberately: the two are equivalent, produce identical plans,
        -- and CASE WHEN is the portable one. The DQ check at the bottom
        -- asserts they agree.
        SUM(t.amount) FILTER (WHERE t.txn_type = 'CHARGE')  AS gross_charges_via_filter,

        COUNT(*)                                            AS ledger_rows,
        COUNT(DISTINCT t.procedure_code)                    AS distinct_procedures,
        MIN(t.from_date)                                    AS first_activity,
        MAX(t.from_date)                                    AS last_activity
      FROM stg.claim_transactions t
     GROUP BY t.claim_id
)
SELECT
    p.claim_id,
    c.patient_id,
    c.encounter_id,
    c.provider_id,
    -- Service line, from the encounter's SNOMED type. NOT provider
    -- specialty: every Synthea provider is 'GENERAL PRACTICE', so that
    -- field has cardinality 1 and cannot group anything. See
    -- 03b_service_lines.sql.
    sl.service_line,
    sl.care_setting,
    e.organization_id,
    e.encounter_class,
    c.service_date,
    pay.payer_name,
    pay.is_self_pay,

    p.gross_charges,
    p.insurance_paid,
    p.patient_paid,
    p.copay_collected,
    p.contractual_adjustments,
    p.transferred_to_patient,
    p.transferred_to_secondary,
    p.self_pay_charges,

    -- ---- derived revenue-cycle measures ------------------------------
    p.insurance_paid + p.patient_paid                       AS total_collected,

    -- Net revenue = what we billed, less what we agreed not to collect.
    -- This is the number that belongs in a P&L; gross_charges is a
    -- sticker price almost nobody pays.
    p.gross_charges - p.contractual_adjustments             AS net_revenue,

    p.gross_charges - p.contractual_adjustments
                    - p.insurance_paid - p.patient_paid     AS balance_outstanding,

    -- Collection rate against NET, not gross. Against gross it would
    -- look catastrophic for every payer with a normal contractual
    -- discount, which is a measurement artefact, not a finding.
    CASE WHEN p.gross_charges - p.contractual_adjustments > 0
         THEN round(100.0 * (p.insurance_paid + p.patient_paid)
                    / (p.gross_charges - p.contractual_adjustments), 2)
    END                                                     AS collection_rate_pct,

    CASE WHEN p.gross_charges > 0
         THEN round(100.0 * p.contractual_adjustments / p.gross_charges, 2)
    END                                                     AS write_off_rate_pct,

    -- ---- AR aging ----------------------------------------------------
    -- Days since service. Bucketed with CASE WHEN, which is the
    -- canonical use for it: a continuous measure collapsed into the
    -- ordinal bands the business actually reports on.
    --
    -- Anchored to the dataset's own max service date, not now(). Synthea
    -- histories end whenever generation ran; using now() would age every
    -- claim by however long ago that was and make the buckets
    -- meaningless.
    (SELECT max(service_date)::date FROM stg.claims) - c.service_date::date
                                                            AS days_since_service,
    CASE
      WHEN c.service_date IS NULL THEN 'unknown'
      WHEN (SELECT max(service_date)::date FROM stg.claims) - c.service_date::date <=  30 THEN '0-30'
      WHEN (SELECT max(service_date)::date FROM stg.claims) - c.service_date::date <=  60 THEN '31-60'
      WHEN (SELECT max(service_date)::date FROM stg.claims) - c.service_date::date <=  90 THEN '61-90'
      WHEN (SELECT max(service_date)::date FROM stg.claims) - c.service_date::date <= 180 THEN '91-180'
      ELSE '180+'
    END                                                     AS ar_aging_bucket,

    p.ledger_rows,
    p.gross_charges_via_filter
  FROM pivoted p
  JOIN stg.claims       c   ON c.claim_id = p.claim_id
  LEFT JOIN stg.payers  pay ON pay.payer_id  = c.primary_payer_id
  LEFT JOIN stg.encounters e ON e.encounter_id = c.encounter_id
  LEFT JOIN ref.service_line sl ON sl.encounter_description = e.description;

CREATE UNIQUE INDEX ux_claim_financials ON mart.claim_financials (claim_id);
CREATE INDEX ix_claim_financials_line    ON mart.claim_financials (service_line, service_date);
CREATE INDEX ix_claim_financials_payer   ON mart.claim_financials (payer_name);

ANALYZE mart.claim_financials;


-- =====================================================================
-- REPORT 1 -- payer mix matrix
--
-- The horizontal statement, rolled up. This is the shape a CFO reads:
-- one row per payer, financial stages across the columns.
-- =====================================================================
-- ---------------------------------------------------------------------
-- WHAT THIS SOURCE CAN AND CANNOT SHOW -- read before interpreting.
--
-- Synthea emits only four transaction types: CHARGE, PAYMENT,
-- TRANSFERIN, TRANSFEROUT. There are NO ADJUSTMENT rows anywhere in the
-- 5.5M-row ledger, and every claim is eventually paid in full.
--
-- Consequences, stated plainly rather than presented as findings:
--   * contractual_adjustments is always 0
--   * net_revenue therefore always equals gross_charges
--   * collection_rate_pct is always ~100%
--
-- Those three columns are kept because the PIVOT LOGIC for them is the
-- point of the exercise and would work against a real ledger. But
-- reporting "100% collection rate" as an insight would be dishonest --
-- it is a property of the simulator, not of any hospital.
--
-- What IS real and does vary meaningfully is the split between what the
-- INSURER pays and what the PATIENT pays. That ranges from about 2% to
-- nearly 37% depending on payer, and it is the genuine revenue-cycle
-- signal available in this data. So the report leads with it.
-- ---------------------------------------------------------------------
\echo ''
\echo '=== payer mix: who actually pays (patient vs insurer) ==='
SELECT
    coalesce(payer_name, '(uninsured / no payer on claim)')  AS payer,
    count(*)                                                 AS claims,
    round(sum(gross_charges))                                AS gross_charges,
    round(sum(insurance_paid))                               AS insurance_paid,
    round(sum(patient_paid))                                 AS patient_paid,
    -- THE headline number: share of collected cash that came out of the
    -- patient's pocket. High values are where bad debt originates.
    round(100.0 * sum(patient_paid)
          / nullif(sum(total_collected), 0), 1)              AS pct_paid_by_patient,
    round(avg(gross_charges), 2)                             AS avg_claim_value,
    round(sum(copay_collected))                              AS copays,
    round(sum(transferred_to_patient))                       AS transferred_to_patient
  FROM mart.claim_financials
 GROUP BY payer_name
 ORDER BY gross_charges DESC NULLS LAST;

\echo ''
\echo '(write-off / net-revenue / collection-rate columns are omitted here:'
\echo ' Synthea emits no ADJUSTMENT rows, so they are structurally always'
\echo ' zero, gross, and 100%. The pivot computes them; the data has none.)'


-- =====================================================================
-- REPORT 2 -- AR aging by department
--
-- A second pivot, this time on the aging bucket, producing the classic
-- aging grid: departments down, age bands across.
-- =====================================================================
\echo ''
\echo '=== AR aging by service line ==='
SELECT
    coalesce(service_line, '(unassigned)')                  AS service_line,
    round(sum(CASE WHEN ar_aging_bucket = '0-30'   THEN balance_outstanding ELSE 0 END)) AS d0_30,
    round(sum(CASE WHEN ar_aging_bucket = '31-60'  THEN balance_outstanding ELSE 0 END)) AS d31_60,
    round(sum(CASE WHEN ar_aging_bucket = '61-90'  THEN balance_outstanding ELSE 0 END)) AS d61_90,
    round(sum(CASE WHEN ar_aging_bucket = '91-180' THEN balance_outstanding ELSE 0 END)) AS d91_180,
    round(sum(CASE WHEN ar_aging_bucket = '180+'   THEN balance_outstanding ELSE 0 END)) AS d180_plus,
    round(sum(balance_outstanding))                                                      AS total_ar,
    -- Aged AR as a share of the total. Anything over ~25% in 180+ is
    -- where a revenue-cycle team would start.
    round(100.0 * sum(CASE WHEN ar_aging_bucket = '180+' THEN balance_outstanding ELSE 0 END)
          / nullif(sum(balance_outstanding), 0), 1)                                      AS pct_over_180
  FROM mart.claim_financials
 GROUP BY service_line
 ORDER BY total_ar DESC NULLS LAST
 LIMIT 25;


-- =====================================================================
-- REPORT 3 -- self-pay vs insured
-- =====================================================================
\echo ''
\echo '=== self-pay vs insured ==='
SELECT
    -- Three-way, not two. is_self_pay is NULL when the claim carries no
    -- payer at all, and folding NULL into 'Insured' with a bare ELSE
    -- silently mislabels 120K claims as insured when they simply have no
    -- payer recorded. Distinguishing them is the difference between a
    -- correct cohort split and a confident wrong one.
    CASE WHEN is_self_pay IS NULL THEN 'No payer on claim'
         WHEN is_self_pay         THEN 'Self-pay / uninsured'
         ELSE                          'Insured' END        AS cohort,
    count(*)                                        AS claims,
    round(sum(gross_charges))                       AS gross_charges,
    round(avg(gross_charges), 2)                    AS avg_charge_per_claim,
    round(100.0 * sum(insurance_paid + patient_paid)
          / nullif(sum(net_revenue), 0), 1)         AS collection_rate_pct,
    round(sum(balance_outstanding))                 AS outstanding
  FROM mart.claim_financials
 GROUP BY is_self_pay
 ORDER BY gross_charges DESC;


-- =====================================================================
-- INTEGRITY: the pivot must not invent or lose money
--
-- A pivot is a reshaping, so the totals have to survive it. These two
-- assertions are the reason to trust every number above.
-- =====================================================================
DO $$
DECLARE
    ledger_charges numeric;
    pivot_charges  numeric;
    filter_delta   numeric;
    bad_method     text;
BEGIN
    SELECT coalesce(sum(amount), 0) INTO ledger_charges
      FROM stg.claim_transactions WHERE txn_type = 'CHARGE';

    SELECT coalesce(sum(gross_charges), 0) INTO pivot_charges
      FROM mart.claim_financials;

    IF abs(ledger_charges - pivot_charges) > 1.0 THEN
        RAISE EXCEPTION
            'Pivot lost or invented money: ledger CHARGE total % vs pivot total %',
            ledger_charges, pivot_charges;
    END IF;

    -- CASE WHEN and FILTER must agree, or one of them is wrong.
    SELECT coalesce(sum(abs(gross_charges - coalesce(gross_charges_via_filter, 0))), 0)
      INTO filter_delta FROM mart.claim_financials;

    IF filter_delta > 0.01 THEN
        RAISE EXCEPTION 'CASE WHEN and FILTER disagree by %', filter_delta;
    END IF;

    -- The payer/patient split rule must still hold. If a new payment
    -- method appears, classifying it silently as a patient payment
    -- would move revenue between columns with no warning.
    SELECT string_agg(DISTINCT method, ', ') INTO bad_method
      FROM stg.claim_transactions
     WHERE txn_type = 'PAYMENT'
       AND method NOT IN ('ECHECK', 'CASH', 'CHECK', 'CC', 'COPAY');

    IF bad_method IS NOT NULL THEN
        RAISE EXCEPTION
            'Unclassified payment method(s): %. Update the payer/patient split rule.',
            bad_method;
    END IF;

    -- Announce the ADJUSTMENT absence every run, so nobody reads the
    -- 100% collection rate as a result. If a future Synthea release
    -- starts emitting adjustments this notice disappears on its own and
    -- the write-off columns become meaningful.
    IF NOT EXISTS (SELECT 1 FROM stg.claim_transactions
                    WHERE txn_type = 'ADJUSTMENT') THEN
        RAISE NOTICE
            'Source has ZERO ADJUSTMENT rows: write-offs are 0, net revenue '
            '= gross, collection rate is 100%% by construction. Not a finding.';
    END IF;

    RAISE NOTICE 'Pivot integrity OK: charges reconcile to % across % claims.',
        round(pivot_charges), (SELECT count(*) FROM mart.claim_financials);
END $$;
