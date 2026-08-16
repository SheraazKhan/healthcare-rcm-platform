-- =====================================================================
-- 40_views_marts.sql  --  reporting layer
--
--     psql -U postgres -d healthcare_rcm -f sql/40_views_marts.sql
--
-- Materialised aggregates for a BI tool or dashboard to sit on. These
-- exist so a report does not re-scan 5.5M ledger rows every time someone
-- opens it.
--
-- Every one carries a UNIQUE index, which is not decoration: REFRESH
-- MATERIALIZED VIEW CONCURRENTLY requires one, and without CONCURRENTLY
-- a refresh takes an exclusive lock and every dashboard query blocks
-- until it finishes.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

-- ---------------------------------------------------------------------
-- Executive summary: one row, the numbers that go at the top of a page.
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mart.kpi_summary CASCADE;

CREATE MATERIALIZED VIEW mart.kpi_summary AS
SELECT
    1                                                              AS singleton,
    (SELECT count(*) FROM stg.patients)                            AS patients,
    (SELECT count(*) FROM stg.encounters)                          AS encounters,
    (SELECT count(*) FROM stg.organizations)                       AS facilities,
    (SELECT count(*) FROM stg.providers WHERE provider_id IN
        (SELECT provider_id FROM stg.encounters))                  AS active_providers,
    (SELECT count(*) FROM stg.claim_transactions)                  AS ledger_rows,
    (SELECT round(sum(gross_charges))   FROM mart.claim_financials) AS gross_charges,
    (SELECT round(sum(net_revenue))     FROM mart.claim_financials) AS net_revenue,
    (SELECT round(sum(total_collected)) FROM mart.claim_financials) AS collected,
    (SELECT round(100.0 * sum(total_collected) / nullif(sum(net_revenue), 0), 1)
       FROM mart.claim_financials)                                 AS collection_rate_pct,
    (SELECT round(percentile_cont(0.5) WITHIN GROUP
        (ORDER BY extract(epoch FROM (provider_seen_ts - arrival_ts)) / 60)::numeric, 1)
       FROM stg.ed_event_derived)                                  AS ed_door_to_provider_p50_min,
    (SELECT min(start_ts)::date FROM stg.encounters)               AS data_from,
    (SELECT max(stop_ts)::date  FROM stg.encounters)               AS data_to;

CREATE UNIQUE INDEX ux_kpi_summary ON mart.kpi_summary (singleton);


-- ---------------------------------------------------------------------
-- Monthly department performance, in facility-LOCAL months.
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mart.department_monthly CASCADE;

CREATE MATERIALIZED VIEW mart.department_monthly AS
SELECT
    pr.department,
    o.state_code,
    z.iana_tz,
    date_trunc('month', e.start_ts AT TIME ZONE z.iana_tz)::date  AS local_month,
    count(*)                                                      AS encounters,
    count(DISTINCT e.patient_id)                                  AS distinct_patients,
    count(DISTINCT e.provider_id)                                 AS active_providers,
    round(sum(e.total_claim_cost))                                AS billed,
    round(avg(e.total_claim_cost), 2)                             AS avg_billed,
    round(sum(extract(epoch FROM (e.stop_ts - e.start_ts)) / 86400)::numeric, 2)
                                                                  AS bed_days
  FROM stg.encounters e
  JOIN stg.providers pr     ON pr.provider_id    = e.provider_id
  JOIN stg.organizations o  ON o.organization_id = e.organization_id
  JOIN ref.state_timezone z ON z.state_code      = o.state_code
 GROUP BY 1, 2, 3, 4;

CREATE UNIQUE INDEX ux_department_monthly
    ON mart.department_monthly (department, state_code, local_month);


-- ---------------------------------------------------------------------
-- Payer scorecard.
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mart.payer_scorecard CASCADE;

CREATE MATERIALIZED VIEW mart.payer_scorecard AS
SELECT
    coalesce(f.payer_name, '(none)')                             AS payer_name,
    coalesce(f.is_self_pay, false)                               AS is_self_pay,
    count(*)                                                     AS claims,
    round(sum(f.gross_charges))                                  AS gross_charges,
    round(sum(f.contractual_adjustments))                        AS write_offs,
    round(sum(f.net_revenue))                                    AS net_revenue,
    round(sum(f.insurance_paid))                                 AS insurance_paid,
    round(sum(f.patient_paid))                                   AS patient_paid,
    round(sum(f.balance_outstanding))                            AS outstanding,
    round(100.0 * sum(f.total_collected)
          / nullif(sum(f.net_revenue), 0), 1)                    AS collection_rate_pct,
    round(100.0 * sum(f.contractual_adjustments)
          / nullif(sum(f.gross_charges), 0), 1)                  AS write_off_rate_pct,
    round(100.0 * sum(f.balance_outstanding) FILTER (WHERE f.ar_aging_bucket = '180+')
          / nullif(sum(f.balance_outstanding), 0), 1)            AS pct_ar_over_180
  FROM mart.claim_financials f
 GROUP BY 1, 2;

CREATE UNIQUE INDEX ux_payer_scorecard ON mart.payer_scorecard (payer_name);


-- ---------------------------------------------------------------------
-- Facility operations: flow and capacity in one place.
-- ---------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mart.facility_operations CASCADE;

CREATE MATERIALIZED VIEW mart.facility_operations AS
WITH ed AS (
    SELECT organization_id,
           count(*) AS ed_visits,
           count(*) FILTER (WHERE was_admitted) AS ed_admissions,
           percentile_cont(0.5) WITHIN GROUP (
               ORDER BY extract(epoch FROM (provider_seen_ts - arrival_ts)) / 60)
                                                AS door_to_provider_p50,
           percentile_cont(0.9) WITHIN GROUP (
               ORDER BY extract(epoch FROM (provider_seen_ts - arrival_ts)) / 60)
                                                AS door_to_provider_p90,
           percentile_cont(0.5) WITHIN GROUP (
               ORDER BY extract(epoch FROM (departure_ts - disposition_ts)) / 60)
                                                AS boarding_p50
      FROM stg.ed_event_derived
     GROUP BY organization_id
), beds AS (
    SELECT organization_id, count(*) AS beds FROM ref.bed_inventory GROUP BY 1
), enc AS (
    SELECT organization_id,
           count(*) AS total_encounters,
           count(*) FILTER (WHERE encounter_class = 'inpatient') AS inpatient_stays
      FROM stg.encounters
     WHERE organization_id IS NOT NULL
     GROUP BY organization_id
)
SELECT
    o.organization_id,
    o.org_name,
    o.state_code,
    z.iana_tz,
    z.observes_dst,
    coalesce(enc.total_encounters, 0)                    AS total_encounters,
    coalesce(enc.inpatient_stays, 0)                     AS inpatient_stays,
    coalesce(ed.ed_visits, 0)                            AS ed_visits,
    coalesce(ed.ed_admissions, 0)                        AS ed_admissions,
    round(100.0 * ed.ed_admissions / nullif(ed.ed_visits, 0), 1)
                                                         AS ed_admission_rate_pct,
    coalesce(b.beds, 0)                                  AS beds,
    round(ed.door_to_provider_p50::numeric, 1)           AS door_to_provider_p50_min,
    round(ed.door_to_provider_p90::numeric, 1)           AS door_to_provider_p90_min,
    round(ed.boarding_p50::numeric, 1)                   AS boarding_p50_min
  FROM stg.organizations o
  JOIN ref.state_timezone z ON z.state_code = o.state_code
  LEFT JOIN ed   ON ed.organization_id  = o.organization_id
  LEFT JOIN beds b ON b.organization_id = o.organization_id
  LEFT JOIN enc  ON enc.organization_id = o.organization_id;

CREATE UNIQUE INDEX ux_facility_operations ON mart.facility_operations (organization_id);


-- ---------------------------------------------------------------------
-- Refresh helper.
--
-- CONCURRENTLY so dashboards keep serving during a refresh. Order
-- matters: claim_financials feeds kpi_summary and payer_scorecard, so it
-- has to be current before they are rebuilt.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE mart.refresh_all()
LANGUAGE plpgsql AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.claim_financials;
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.bed_occupancy;
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.department_monthly;
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.facility_operations;
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.payer_scorecard;
    REFRESH MATERIALIZED VIEW CONCURRENTLY mart.kpi_summary;
    RAISE NOTICE 'All materialised views refreshed.';
END $$;


ANALYZE mart.kpi_summary;
ANALYZE mart.department_monthly;
ANALYZE mart.payer_scorecard;
ANALYZE mart.facility_operations;


\echo ''
\echo '=== executive summary ==='
\x on
SELECT * FROM mart.kpi_summary;
\x off
