<#
  generate.ps1 -- reproducible Synthea generation for this project.

  Why a loop over states instead of one big run:

  Synthea defaults to Massachusetts. A single-state population makes the
  time-zone requirement meaningless -- every facility would sit in
  America/New_York and `AT TIME ZONE` would be decoration.

  So we span four zones, and deliberately include the two US
  jurisdictions that do NOT observe daylight saving:

      Massachusetts  America/New_York      DST
      Illinois       America/Chicago       DST
      Colorado       America/Denver        DST
      Arizona        America/Phoenix       no DST   <-- the interesting one
      California     America/Los_Angeles   DST
      Hawaii         Pacific/Honolulu      no DST

  Arizona and Colorado agree in winter and differ by an hour in summer.
  Any query that hardcodes a UTC offset gets a plausible-looking wrong
  answer for half the year, which is exactly the failure the analysis in
  21_ed_bottlenecks.sql demonstrates.

  Fixed seeds (-s / -cs) make the whole dataset reproducible: same
  command, same rows, byte for byte.

  Scale note: Synthea generates a full lifetime of history per patient,
  so ~2,000 patients already yields ~6M claims_transactions rows. Raise
  $PerState only if you want more; you almost certainly do not need to.
#>

$ErrorActionPreference = 'Stop'

$Root    = Split-Path $PSScriptRoot -Parent
$Jar     = Join-Path $Root 'tools\synthea-with-dependencies.jar'
$OutDir  = Join-Path $Root 'data\raw'
$Java    = 'C:\Program Files\Eclipse Adoptium\jdk-17.0.19.10-hotspot\bin\java.exe'

# state            patients   seed
$Populations = @(
    @{ State = 'Massachusetts'; N = 400; Seed = 20260815 },
    @{ State = 'Illinois';      N = 350; Seed = 20260816 },
    @{ State = 'Colorado';      N = 300; Seed = 20260817 },
    @{ State = 'Arizona';       N = 350; Seed = 20260818 },
    @{ State = 'California';    N = 400; Seed = 20260819 },
    @{ State = 'Hawaii';        N = 200; Seed = 20260820 }
)

# Only the files this project actually loads. Excluding observations.csv
# alone saves ~800 MB and a noticeable chunk of wall time.
$Included = 'patients.csv,encounters.csv,conditions.csv,procedures.csv,' +
            'medications.csv,claims.csv,claims_transactions.csv,' +
            'organizations.csv,providers.csv,payers.csv,payer_transitions.csv'

# Start clean. Append mode below would otherwise stack a second dataset
# on top of the first and silently double every count.
if (Test-Path (Join-Path $OutDir 'csv')) {
    Remove-Item (Join-Path $OutDir 'csv') -Recurse -Force
}

# Append mode emits NO header row -- not even into a fresh file. So the
# first state runs with append_mode=false (which writes the headers) and
# every state after it appends. Get this backwards and you end up with
# eleven headerless CSVs, and `HEADER match` in 02_load.sql -- the guard
# that catches Synthea renaming a column out from under us -- silently
# stops protecting anything.
$first = $true

foreach ($p in $Populations) {
    Write-Host "==> $($p.State): $($p.N) patients (seed $($p.Seed))" -ForegroundColor Cyan

    $append = if ($first) { 'false' } else { 'true' }
    $first  = $false

    & $Java -Xmx4g -jar $Jar `
        -p $p.N -s $p.Seed -cs $p.Seed `
        $p.State `
        --exporter.baseDirectory $OutDir `
        --exporter.csv.export true `
        --exporter.csv.append_mode $append `
        --exporter.csv.included_files $Included `
        --exporter.fhir.export false `
        --exporter.hospital.fhir.export false `
        --exporter.practitioner.fhir.export false `
        --exporter.years_of_history 0 |
        Select-Object -Last 3

    if ($LASTEXITCODE -ne 0) { throw "Synthea failed for $($p.State)" }
}

Write-Host "`n==> Generated files:" -ForegroundColor Green
Get-ChildItem (Join-Path $OutDir 'csv') |
    Sort-Object Length -Descending |
    Select-Object Name,
        @{n = 'MB';   e = { [math]::Round($_.Length / 1MB, 2) }},
        @{n = 'Rows'; e = { (Get-Content $_.FullName -ReadCount 0).Count - 1 }} |
    Format-Table -AutoSize
