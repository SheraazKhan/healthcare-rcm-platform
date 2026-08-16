<#
  load.ps1 -- validate the CSV headers, then run the pipeline.

  The header validation exists because a silent column reorder is the
  worst kind of data bug: nothing errors, every count still looks
  plausible, and you find out months later that `city` has been loading
  into `state`.

  Postgres has a built-in guard for this (`COPY ... HEADER match`) but it
  compares case-sensitively, and Synthea emits `Id` / `BIRTHDATE` against
  lower-case column names. Using it would force quoted mixed-case
  identifiers through the entire schema. So the check lives here instead:
  compare each CSV's header to information_schema, in order, ignoring
  case only.

  Usage:
      .\scripts\load.ps1              # validate + full pipeline
      .\scripts\load.ps1 -CheckOnly   # validate headers and stop
#>

param(
    [switch] $CheckOnly,
    [string] $Database = 'healthcare_rcm',
    [string] $DbUser   = 'postgres',
    [string] $DbHost   = 'localhost'
)

$ErrorActionPreference = 'Stop'

$Root   = Split-Path $PSScriptRoot -Parent
# Read from data\raw\load, not data\raw\csv. sanitize.py builds it:
# hardlinks for the clean files, filtered copies for any file that had
# structurally malformed rows. The originals under csv\ are never
# modified.
$CsvDir = Join-Path $Root 'data\raw\load'
$Psql   = 'C:\Program Files\PostgreSQL\18\bin\psql.exe'

# csv file  ->  raw table
$Mapping = [ordered]@{
    'patients.csv'            = 'patients'
    'organizations.csv'       = 'organizations'
    'providers.csv'           = 'providers'
    'payers.csv'              = 'payers'
    'payer_transitions.csv'   = 'payer_transitions'
    'encounters.csv'          = 'encounters'
    'conditions.csv'          = 'conditions'
    'procedures.csv'          = 'procedures'
    'medications.csv'         = 'medications'
    'claims.csv'              = 'claims'
    'claims_transactions.csv' = 'claims_transactions'
}

function Invoke-Psql {
    param([string] $Sql, [string] $File)

    # Windows PowerShell 5.1 wraps a native command's stderr output in an
    # ErrorRecord, and with $ErrorActionPreference='Stop' that terminates
    # the script. psql writes NOTICEs to stderr -- including the entirely
    # routine "table does not exist, skipping" from DROP TABLE IF EXISTS
    # -- so without this the pipeline dies on a successful statement.
    #
    # Exit code is the only trustworthy success signal here.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($File) {
            & $Psql -U $DbUser -h $DbHost -d $Database -v ON_ERROR_STOP=1 -f $File
        } else {
            & $Psql -U $DbUser -h $DbHost -d $Database -v ON_ERROR_STOP=1 -At -c $Sql
        }
    } finally {
        $ErrorActionPreference = $prev
    }

    if ($LASTEXITCODE -ne 0) { throw "psql failed (exit $LASTEXITCODE)" }
}

# ---------------------------------------------------------------------
# Step 0: sanitise.
#
# Synthea's CSV exporter is not thread-safe and very occasionally fuses
# two records onto one line. One such line will abort a 5.5M-row COPY, so
# this runs first and quarantines them. It reads the originals and writes
# data\raw\load; it never modifies data\raw\csv.
# ---------------------------------------------------------------------
Write-Host "== sanitising source CSVs ==" -ForegroundColor Cyan
& python (Join-Path $PSScriptRoot 'sanitize.py') (Join-Path $Root 'data\raw')
if ($LASTEXITCODE -ne 0) { throw "sanitize.py failed (exit $LASTEXITCODE)" }
Write-Host ""

Write-Host "== validating CSV headers against raw.* ==" -ForegroundColor Cyan

$problems = @()

foreach ($csv in $Mapping.Keys) {
    $table = $Mapping[$csv]
    $path  = Join-Path $CsvDir $csv

    if (-not (Test-Path $path)) {
        $problems += "$csv : file missing. Run scripts\generate.ps1 first."
        continue
    }

    $expected = (Invoke-Psql -Sql @"
SELECT string_agg(column_name, ',' ORDER BY ordinal_position)
  FROM information_schema.columns
 WHERE table_schema = 'raw' AND table_name = '$table';
"@) -join ''

    if (-not $expected) {
        $problems += "$csv : raw.$table does not exist. Run sql\01_raw_tables.sql first."
        continue
    }

    $actual = ((Get-Content $path -TotalCount 1) -replace '^\xEF\xBB\xBF', '').Trim().ToLower()

    if ($actual -ne $expected) {
        # Report the specific difference, not just "they differ" -- the
        # whole point is to make the drift diagnosable at a glance.
        $a = $actual   -split ','
        $e = $expected -split ','
        if ($a.Count -ne $e.Count) {
            $problems += "$csv : $($a.Count) columns in file, $($e.Count) in raw.$table"
        }
        for ($i = 0; $i -lt [Math]::Min($a.Count, $e.Count); $i++) {
            if ($a[$i] -ne $e[$i]) {
                $problems += "$csv : column $($i+1) is '$($a[$i])' in file, '$($e[$i])' in raw.$table"
            }
        }
    } else {
        Write-Host ("  ok  {0,-26} {1} columns" -f $csv, (($expected -split ',').Count)) -ForegroundColor DarkGray
    }
}

if ($problems.Count -gt 0) {
    Write-Host "`nHEADER VALIDATION FAILED" -ForegroundColor Red
    $problems | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    throw "Refusing to load: CSV headers do not match raw.* definitions."
}

Write-Host "all headers match`n" -ForegroundColor Green

if ($CheckOnly) { return }

# ---------------------------------------------------------------------
# Pipeline. Ordered, and each step aborts the run on failure -- loading
# stg from a half-loaded raw would produce quietly wrong answers.
# ---------------------------------------------------------------------
$Steps = @(
    'sql\02_load.sql',
    'sql\03_ref_dimensions.sql',
    'sql\04_staging_typed.sql',
    # 03b runs AFTER 04, not with 03: its completeness gate validates the
    # service-line mapping against stg.encounters, which does not exist
    # until the staging promotion has run.
    'sql\03b_service_lines.sql',
    'sql\05_ed_derivation.sql',
    'sql\06_dq_checks.sql'
)

foreach ($step in $Steps) {
    Write-Host "== $step ==" -ForegroundColor Cyan
    Invoke-Psql -File (Join-Path $Root $step)
    Write-Host ""
}

Write-Host "pipeline complete" -ForegroundColor Green

