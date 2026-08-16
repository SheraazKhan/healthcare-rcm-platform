-- =====================================================================
-- 03b_service_lines.sql  --  the department dimension, rebuilt
--
--     psql -U postgres -d healthcare_rcm -f sql/03b_service_lines.sql
--
-- WHY THIS FILE EXISTS
--
-- The original design used Synthea's provider SPECIALITY as the
-- department proxy. Against the real data that turned out to be
-- worthless: all 3,848 providers carry the single value
-- 'GENERAL PRACTICE'. A dimension with cardinality 1 makes every
-- "which department" question vacuous -- the answer is always "the only
-- one", and a GROUP BY on it returns one row.
--
-- Rather than ship a question with a fake answer, the department
-- dimension is rebuilt from something Synthea DOES populate
-- meaningfully: the encounter's SNOMED type. There are 59 distinct
-- values across 369,415 encounters, and they map cleanly onto the
-- service lines a hospital actually organises around.
--
-- This is a derived dimension and is labelled as such -- but unlike a
-- fabricated specialty it is a deterministic function of real recorded
-- clinical data, and every source value is accounted for. The
-- completeness check at the bottom fails if any encounter type is left
-- unmapped, so a future Synthea release adding a 60th type cannot
-- silently fall into a bucket nobody chose.
-- =====================================================================

\set ON_ERROR_STOP on

DROP TABLE IF EXISTS ref.service_line CASCADE;

CREATE TABLE ref.service_line (
    encounter_description text PRIMARY KEY,
    service_line          text NOT NULL,
    care_setting          text NOT NULL
        CHECK (care_setting IN ('Acute', 'Ambulatory', 'Virtual', 'Community'))
);

COMMENT ON TABLE ref.service_line IS
    'Maps Synthea encounter SNOMED type to a hospital service line. '
    'Replaces provider SPECIALITY, which is GENERAL PRACTICE for every '
    'provider in the dataset and therefore unusable as a dimension.';

INSERT INTO ref.service_line (encounter_description, service_line, care_setting) VALUES
-- Emergency ------------------------------------------------------------
('Emergency room admission (procedure)',                    'Emergency',            'Acute'),
('Emergency hospital admission (procedure)',                'Emergency',            'Acute'),
('Emergency hospital admission for asthma (procedure)',     'Emergency',            'Acute'),
('Emergency department patient visit (procedure)',          'Emergency',            'Acute'),
('Obstetric emergency hospital admission (procedure)',      'Obstetrics',           'Acute'),
('Urgent care clinic (environment)',                        'Urgent Care',          'Ambulatory'),

-- Primary care ---------------------------------------------------------
('Encounter for check up (procedure)',                      'Primary Care',         'Ambulatory'),
('Encounter for problem (procedure)',                       'Primary Care',         'Ambulatory'),
('Encounter for symptom (procedure)',                       'Primary Care',         'Ambulatory'),
('General examination of patient (procedure)',              'Primary Care',         'Ambulatory'),
('Patient encounter procedure (procedure)',                 'Primary Care',         'Ambulatory'),
('Consultation for treatment (procedure)',                  'Primary Care',         'Ambulatory'),
('Follow-up encounter (procedure)',                         'Primary Care',         'Ambulatory'),
('Follow-up visit (procedure)',                             'Primary Care',         'Ambulatory'),
('Follow-up consultation (procedure)',                      'Primary Care',         'Ambulatory'),
('Patient-initiated encounter (procedure)',                 'Primary Care',         'Ambulatory'),
('Physician visit with evaluation AND/OR management service (procedure)',
                                                            'Primary Care',         'Ambulatory'),
('Periodic reevaluation and management of healthy individual (procedure)',
                                                            'Primary Care',         'Ambulatory'),
('Discussion about treatment (procedure)',                  'Primary Care',         'Ambulatory'),
('Indirect encounter (procedure)',                          'Primary Care',         'Ambulatory'),
('General outpatient clinic admission (procedure)',         'Primary Care',         'Ambulatory'),

-- Paediatrics and preventive -------------------------------------------
('Well child visit (procedure)',                            'Paediatrics',          'Ambulatory'),
('Administration of vaccine to produce active immunity (procedure)',
                                                            'Preventive Health',    'Ambulatory'),
('Screening surveillance (regime/therapy)',                 'Preventive Health',    'Ambulatory'),

-- Women's health -------------------------------------------------------
('Prenatal visit (regime/therapy)',                         'Obstetrics',           'Ambulatory'),
('Prenatal initial visit (regime/therapy)',                 'Obstetrics',           'Ambulatory'),
('Postnatal visit (regime/therapy)',                        'Obstetrics',           'Ambulatory'),
('Cystic fibrosis  prenatal detection (procedure)',         'Obstetrics',           'Ambulatory'),
('Gynecology service (qualifier value)',                    'Gynaecology',          'Ambulatory'),

-- Surgery --------------------------------------------------------------
('Outpatient procedure (procedure)',                        'Surgery',              'Ambulatory'),
('Admission to surgical department (procedure)',            'Surgery',              'Acute'),
('Admission to surgical transplant department (procedure)', 'Transplant Surgery',   'Acute'),
('Admission to thoracic surgery department (procedure)',    'Thoracic Surgery',     'Acute'),
('Non-urgent orthopedic admission (procedure)',             'Orthopaedics',         'Acute'),
('Postoperative follow-up visit (procedure)',               'Surgery',              'Ambulatory'),
('Postoperative visit (finding)',                           'Surgery',              'Ambulatory'),
('Preoperative coordination (regime/therapy)',              'Surgery',              'Ambulatory'),

-- Inpatient and critical care ------------------------------------------
('Hospital admission (procedure)',                          'Inpatient Medicine',   'Acute'),
('Admission to ward (procedure)',                           'Inpatient Medicine',   'Acute'),
('Hospital admission  for observation (procedure)',         'Inpatient Medicine',   'Acute'),
('Hospital admission for isolation (procedure)',            'Infectious Disease',   'Acute'),
('Admission to intensive care unit (procedure)',            'Critical Care',        'Acute'),
('Patient transfer to intensive care unit (procedure)',     'Critical Care',        'Acute'),
('Transfer to stepdown unit (procedure)',                   'Critical Care',        'Acute'),
('Admission to clinical oncology department (procedure)',   'Oncology',             'Acute'),

-- Specialty ambulatory --------------------------------------------------
('Ophthalmic examination and evaluation (procedure)',       'Ophthalmology',        'Ambulatory'),
('Asthma follow-up (regime/therapy)',                       'Pulmonology',          'Ambulatory'),
('Allergic disorder initial assessment (regime/therapy)',   'Allergy & Immunology', 'Ambulatory'),
('Allergic disorder follow-up assessment (regime/therapy)', 'Allergy & Immunology', 'Ambulatory'),

-- Behavioural health ----------------------------------------------------
('Drug rehabilitation and detoxification (regime/therapy)', 'Behavioural Health',   'Acute'),
('Initial psychiatric interview with mental status and evaluation (procedure)',
                                                            'Behavioural Health',   'Ambulatory'),
('Posttraumatic stress disorder (disorder)',                'Behavioural Health',   'Ambulatory'),

-- Virtual ----------------------------------------------------------------
('Telemedicine consultation with patient (procedure)',      'Telehealth',           'Virtual'),
('Videotelephony encounter (procedure)',                    'Telehealth',           'Virtual'),
('Telephone encounter (procedure)',                         'Telehealth',           'Virtual'),

-- Community and end of life ----------------------------------------------
('Home visit (procedure)',                                  'Home Health',          'Community'),
('Domiciliary or rest home patient evaluation and management (procedure)',
                                                            'Home Health',          'Community'),
('Admission to hospice (procedure)',                        'Hospice',              'Community'),
('Death Certification',                                     'Administrative',       'Community');


-- ---------------------------------------------------------------------
-- COMPLETENESS GATE.
--
-- An unmapped encounter type would silently vanish from every service
-- line report -- the worst kind of failure, because the totals still
-- look plausible. This fails the script instead, and names the
-- offending values so the mapping can be extended.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    unmapped text;
    n_unmapped bigint;
BEGIN
    SELECT string_agg(DISTINCT e.description, ' | '), count(*)
      INTO unmapped, n_unmapped
      FROM stg.encounters e
     WHERE NOT EXISTS (SELECT 1 FROM ref.service_line s
                        WHERE s.encounter_description = e.description);

    IF n_unmapped > 0 THEN
        RAISE EXCEPTION
            'ref.service_line does not cover % encounters. Unmapped types: %',
            n_unmapped, unmapped;
    END IF;

    RAISE NOTICE 'Service line mapping covers all % encounters.',
        (SELECT count(*) FROM stg.encounters);
END $$;

ANALYZE ref.service_line;

\echo ''
\echo '=== service lines by volume ==='
SELECT s.service_line,
       s.care_setting,
       count(*)                                           AS encounters,
       round(100.0 * count(*) / sum(count(*)) OVER (), 2) AS pct
  FROM stg.encounters e
  JOIN ref.service_line s ON s.encounter_description = e.description
 GROUP BY s.service_line, s.care_setting
 ORDER BY encounters DESC;
