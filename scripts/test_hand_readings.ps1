# Offline test of the hand readings of the air and vacuum gauges (production-cycle plan step 5, 2026-10-25): the operator types the value a
# gauge shows, with its unit, and the server stores it in gauges.json (Invoke-GaugeRecord). The server reads no pressure input, so a typed
# reading is not a sensed one: the checklist's air_pressure and vacuum stages stay not_sensed whatever is recorded, and their detail shows
# the last reading. docs/CYCLE-DATA.md (gauges.json), docs/SETUP-STATUS.md (air_pressure, vacuum).
#
# It loads the REAL functions with scripts/lib/load_server.ps1 and the REAL assignments the test reads. gauges.json is a REAL file in a temp
# folder of this test's own, read and written by the server's own readers and writers. Write-Journal is a recorder. The read-back and the
# write are seams that wrap the real functions and can be told to refuse. Nothing here sends a frame, moves a motor or reads a sensor.
#
#   (1)  the verdict: the kind is air or vacuum (exact words); the value is a number from -1000 to 1000 (a vacuum may read negative); the unit
#        is one of the kind's list (case-sensitive); each refusal is named (reading_kind, reading_value, reading_unit);
#   (2)  the record writes the value and unit AS TYPED (no conversion, no judgement: any value in range is stored), with the time, keeps the
#        other kind as it was, and journals once as a hand reading;
#   (3)  a refused record writes nothing: the file is byte for byte as it was, and no journal line is written;
#   (4)  an unreadable gauges.json is refused and not replaced; a missing one with a .bak beside it is not replaced either;
#   (5)  the read-back and the write each refuse by name (readback_refused, gauges_write) and leave the file as it was;
#   (6)  the file's shape: version 1, the two kinds only, each null or a reading with a value, a unit of its kind and a time; anything else is
#        refused by name, and the record the server writes reads back;
#   (7)  the detail sentence for a stage: none recorded, the last reading with its unit and time, or the file not read; it always says the
#        reading is typed, not sensed, and that it changes no state;
#   (8)  the route: POST only, it passes kind, value and unit to the record, answers with the two readings, and it is NOT on the busy gate's
#        read-only list (a record is a write, refused while a run runs).
#
# WARNING None of this is a safety function, and it adds none. A typed reading is the operator's word for what a gauge shows; it is never
# judged here (no limit, no pass or fail), and it does not make a sensor's stage done. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
# travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the air pressure and the vacuum sensor are not
# sensed by this server. Not verified here: Windows PowerShell 5.1, a real gauge, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_hand_readings.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_hand_readings.ps1)
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers this step reads and writes must not depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('gaugeUnits', 'gaugeValueMin', 'gaugeValueMax', 'feederWindowLimitMm'))))

$fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { Write-Output ("PASS " + $name) }
    else { Write-Output ("FAIL " + $name + $(if ($detail) { " (" + $detail + ")" } else { '' })); $script:fails++ }
}

# The temp folder of this test, and the gauges file the server's functions read (they read $gaugesFile from this scope).
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("handreadings-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$gaugesFile = Join-Path $tmp 'gauges.json'

# The recorder of the journal. It is defined after the server's own, so it replaces it.
$script:journal = @()
function Write-Journal { param($kind, $msg, $data = $null, $cat = $null) $script:journal += ,@{ kind = $kind; msg = $msg; data = $data } }

# The two seams. Each wraps the real function; the flags make it refuse, as a failing disk or a file the reader would refuse would.
$script:forceReadBack = $false
$script:forceSave = $false
$origReadBack = ${function:Get-ReadBackProblem}
function Get-ReadBackProblem([string]$leaf, $obj) { if ($script:forceReadBack) { return 'forced by the test' }; return (& $origReadBack $leaf $obj) }
$origSave = ${function:Save-CycleFile}
function Save-CycleFile([string]$path, $obj) { if ($script:forceSave) { return 'could not write (forced by the test)' }; return (& $origSave $path $obj) }

function Write-GaugesText([string]$text) { [System.IO.File]::WriteAllText($gaugesFile, $text, (New-Object System.Text.UTF8Encoding($false))) }
function Read-GaugesText { if (Test-Path -LiteralPath $gaugesFile) { return [System.IO.File]::ReadAllText($gaugesFile, [System.Text.Encoding]::UTF8) } return '<absent>' }

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (1) the verdict"
$v = Get-GaugeVerdict 'air' '6' 'bar'
Check ($v.valid -and $v.kind -eq 'air' -and $v.value -eq 6 -and $v.unit -eq 'bar') 'air 6 bar is a valid reading' ($v.problem)
$v = Get-GaugeVerdict 'air' '0.6' 'MPa'
Check ($v.valid -and $v.value -eq 0.6 -and $v.unit -eq 'MPa') 'air 0.6 MPa is valid: the unit is kept as typed'
$v = Get-GaugeVerdict 'vacuum' '-60' 'kPa'
Check ($v.valid -and $v.value -eq -60) 'a vacuum may read negative: -60 kPa is valid' ($v.problem)
$v = Get-GaugeVerdict 'vacuum' '-500' 'mmHg'
Check ($v.valid -and $v.unit -eq 'mmHg') 'vacuum in mmHg is a unit of the vacuum list'
$v = Get-GaugeVerdict 'vacuum' '-20' 'inHg'
Check ($v.valid -and $v.unit -eq 'inHg') 'vacuum in inHg is a unit of the vacuum list'
$v = Get-GaugeVerdict 'air' '5' 'kgf/cm2'
Check ($v.valid -and $v.unit -eq 'kgf/cm2') 'air in kgf/cm2 is a unit of the air list'
$v = Get-GaugeVerdict 'air' '-1000' 'psi'
Check ($v.valid -and $v.value -eq -1000) 'the lower bound -1000 is accepted'
$v = Get-GaugeVerdict 'vacuum' '1000' 'psi'
Check ($v.valid -and $v.value -eq 1000) 'the upper bound 1000 is accepted'
$v = Get-GaugeVerdict 'air' '0' 'kPa'
Check ($v.valid -and $v.value -eq 0) 'zero is a reading, not a refusal'
$refusals = @(
    @('kind Air (capital)', 'Air', '6', 'bar', 'reading_kind'),
    @('kind pressure', 'pressure', '6', 'bar', 'reading_kind'),
    @('kind empty', '', '6', 'bar', 'reading_kind'),
    @('value above 1000', 'air', '1000.5', 'bar', 'reading_value'),
    @('value below -1000', 'vacuum', '-1000.5', 'kPa', 'reading_value'),
    @('value NaN', 'air', 'NaN', 'bar', 'reading_value'),
    @('value Infinity', 'air', 'Infinity', 'bar', 'reading_value'),
    @('value empty', 'air', '', 'bar', 'reading_value'),
    @('value with a comma', 'air', '0,6', 'MPa', 'reading_value'),
    @('value a word', 'vacuum', 'minus sixty', 'kPa', 'reading_value'),
    @('unit BAR (capital)', 'air', '6', 'BAR', 'reading_unit'),
    @('unit empty', 'air', '6', '', 'reading_unit'),
    @('unit mmHg for air', 'air', '6', 'mmHg', 'reading_unit'),
    @('unit MPa for vacuum', 'vacuum', '-60', 'MPa', 'reading_unit'),
    @('unit kgf/cm2 for vacuum', 'vacuum', '-60', 'kgf/cm2', 'reading_unit')
)
foreach ($c in $refusals) {
    $r = Get-GaugeVerdict $c[1] $c[2] $c[3]
    Check ((-not $r.valid) -and $r.code -eq $c[4]) ('refused by name: ' + $c[0]) ("valid " + $r.valid + " code '" + $r.code + "' problem '" + $r.problem + "'")
}
Check ((($gaugeUnits['air']) -join ',') -eq 'bar,MPa,kPa,psi,kgf/cm2' -and (($gaugeUnits['vacuum']) -join ',') -eq 'kPa,mmHg,inHg,bar,psi') 'the unit lists are the ones the step gives (air: bar, MPa, kPa, psi, kgf/cm2; vacuum: kPa, mmHg, inHg, bar, psi)'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (2) the record"
Remove-Item -LiteralPath $gaugesFile -Force -ErrorAction SilentlyContinue
$script:journal = @()
$res = Invoke-GaugeRecord 'air' '6' 'bar'
Check ($res.ok) 'an air reading of 6 bar is recorded' ($res.text)
$st = Get-GaugesFileState
Check ($st.problem -eq '' -and $st.data.air.value -eq 6 -and $st.data.air.unit -eq 'bar' -and ([string]$st.data.air.at) -match '^\d{4}-\d{2}-\d{2}T') 'the file holds the value, the unit and the time, as typed' ($st.problem)
Check ($null -eq $st.data.vacuum) 'the vacuum reading is still none'
$res = Invoke-GaugeRecord 'vacuum' '-60' 'kPa'
Check ($res.ok) 'a vacuum reading of -60 kPa is recorded'
$st = Get-GaugesFileState
Check ($st.data.air.value -eq 6 -and $st.data.air.unit -eq 'bar' -and $st.data.vacuum.value -eq -60 -and $st.data.vacuum.unit -eq 'kPa') 'the second kind is written and the first is kept as it was'
$res = Invoke-GaugeRecord 'air' '0.55' 'MPa'
$st = Get-GaugesFileState
Check ($res.ok -and $st.data.air.value -eq 0.55 -and $st.data.air.unit -eq 'MPa') 'a new air reading replaces the previous air reading, value and unit as typed'
Check ((@($script:journal).Count -eq 3) -and $script:journal[0].data.what -eq 'hand_reading' -and $script:journal[0].data.section -eq 'setup' -and $script:journal[0].data.kind -eq 'air' -and $script:journal[1].data.kind -eq 'vacuum') 'each reading is journaled once, as a hand reading, in section setup, with its kind' ("count " + @($script:journal).Count)
$res = Invoke-GaugeRecord 'vacuum' '0' 'mmHg'
Check ($res.ok -and (Get-GaugesFileState).data.vacuum.value -eq 0) 'a reading is stored whatever it is: 0 mmHg is written, and nothing judges it'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (3) a refused record writes nothing"
Write-GaugesText '{"version":1,"air":{"value":6,"unit":"bar","at":"2026-10-25T09:00:00Z"},"vacuum":null}'
$before = Read-GaugesText
$script:journal = @()
$res = Invoke-GaugeRecord 'Air' '6' 'bar'
Check ((-not $res.ok) -and $res.code -eq 'reading_kind' -and ((Read-GaugesText) -ceq $before)) 'a bad kind is refused as reading_kind, and the file is byte for byte as it was' ($res.code)
$res = Invoke-GaugeRecord 'air' '1500' 'bar'
Check ((-not $res.ok) -and $res.code -eq 'reading_value' -and ((Read-GaugesText) -ceq $before)) 'a value out of range is refused as reading_value, and the file is not changed' ($res.code)
$res = Invoke-GaugeRecord 'air' '6' 'mmHg'
Check ((-not $res.ok) -and $res.code -eq 'reading_unit' -and ((Read-GaugesText) -ceq $before)) 'a unit the kind does not have is refused as reading_unit, and the file is not changed' ($res.code)
Check (@($script:journal).Count -eq 0) 'and no journal line is written for these refusals'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (4) an unreadable file"
Write-GaugesText '{"version":1,"air":{'
$before = Read-GaugesText
$res = Invoke-GaugeRecord 'air' '6' 'bar'
Check ((-not $res.ok) -and $res.code -eq 'gauges_file' -and ((Read-GaugesText) -ceq $before)) 'a torn gauges.json is refused as gauges_file, not replaced, and left as it was' ($res.code)
Remove-Item -LiteralPath $gaugesFile -Force
Write-GaugesText '{"version":1,"air":null,"vacuum":null}'
Remove-Item -LiteralPath $gaugesFile -Force
[System.IO.File]::WriteAllText($gaugesFile + '.bak', '{"version":1,"air":null,"vacuum":null}', (New-Object System.Text.UTF8Encoding($false)))
$res = Invoke-GaugeRecord 'air' '6' 'bar'
Check ((-not $res.ok) -and $res.code -eq 'gauges_file' -and -not (Test-Path -LiteralPath $gaugesFile)) 'with no gauges.json but a .bak beside it, the server refuses and writes no defaults over it' ($res.code)
Remove-Item -LiteralPath ($gaugesFile + '.bak') -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (5) the read-back and the write"
Write-GaugesText '{"version":1,"air":{"value":6,"unit":"bar","at":"2026-10-25T09:00:00Z"},"vacuum":null}'
$before = Read-GaugesText
$script:forceReadBack = $true
$res = Invoke-GaugeRecord 'vacuum' '-60' 'kPa'
$script:forceReadBack = $false
Check ((-not $res.ok) -and $res.code -eq 'readback_refused' -and ((Read-GaugesText) -ceq $before)) 'a change the reader would refuse is refused as readback_refused, and the file is as it was' ($res.code)
$script:journal = @()
$script:forceSave = $true
$res = Invoke-GaugeRecord 'vacuum' '-60' 'kPa'
$script:forceSave = $false
Check ((-not $res.ok) -and $res.code -eq 'gauges_write' -and ((Read-GaugesText) -ceq $before) -and @($script:journal).Count -eq 0) 'a write that fails is refused as gauges_write, the file is as it was, and no journal line is written' ($res.code)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (6) the file's shape"
Check ((Test-GaugesShape (Complete-GaugesData $null)) -eq '') 'the empty file (both kinds null) passes the shape check'
$good = [ordered]@{ version = 1; air = [ordered]@{ value = 6; unit = 'bar'; at = '2026-10-25T09:00:00Z' }; vacuum = $null }
Check ((Test-GaugesShape $good) -eq '') 'a file with one reading passes the shape check' (Test-GaugesShape $good)
$shapeBad = @(
    @('an unknown kind', [ordered]@{ version = 1; pressure = $null }),
    @('a unit of the other kind', [ordered]@{ version = 1; air = [ordered]@{ value = 6; unit = 'mmHg'; at = '2026-10-25T09:00:00Z' }; vacuum = $null }),
    @('a value as text', [ordered]@{ version = 1; air = [ordered]@{ value = '6'; unit = 'bar'; at = '2026-10-25T09:00:00Z' }; vacuum = $null }),
    @('a value out of range', [ordered]@{ version = 1; air = [ordered]@{ value = 2000; unit = 'bar'; at = '2026-10-25T09:00:00Z' }; vacuum = $null }),
    @('no time', [ordered]@{ version = 1; air = [ordered]@{ value = 6; unit = 'bar' }; vacuum = $null }),
    @('an extra field', [ordered]@{ version = 1; air = [ordered]@{ value = 6; unit = 'bar'; at = '2026-10-25T09:00:00Z'; judged = 'ok' }; vacuum = $null })
)
foreach ($b in $shapeBad) {
    Check ((Test-GaugesShape $b[1]) -ne '') ('refused by shape: ' + $b[0]) (Test-GaugesShape $b[1])
}
Write-GaugesText '{"version":1,"air":{"value":6,"unit":"bar","at":"2026-10-25T09:00:00Z"}}'
$st = Get-GaugesFileState
Check ($st.problem -eq '' -and $st.data.air.value -eq 6 -and $null -eq $st.data.vacuum) 'a file with no vacuum key is read, and the vacuum is none'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (7) the detail sentence"
$s = Get-GaugeReadingSentence $null ''
Check ($s -eq 'هیچ خوانش دستی ثبت نشده است.') 'with no reading recorded, the sentence says none is recorded'
$s = Get-GaugeReadingSentence ([ordered]@{ value = -60; unit = 'kPa'; at = '2026-10-25T09:07:00.1234567Z' }) ''
Check ($s.Contains('آخرین خوانش دستی: ') -and $s.Contains('-۶۰ kPa') -and $s.Contains('۲۰۲۶-۱۰-۲۵ ۰۹:۰۷') -and $s.Contains('نه حسگر') -and $s.Contains('وضعیت این مرحله را تغییر نمی‌دهد')) 'with a reading, the sentence gives the value, the unit and the time, and says it is typed, not sensed, and changes no state' $s
$s = Get-GaugeReadingSentence $null 'gauges.json is not read: x - not replaced'
Check ($s.Contains('خوانده نشد') -and -not $s.Contains('هیچ خوانش')) 'when the file is not read, the sentence says so and does not claim that none is recorded' $s

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (8) the route"
$srvText = $srv.server.text
$routeAt = $srvText.IndexOf('$urlPath -eq "/api/gauges/record"')
Check ($routeAt -gt 0) 'the route /api/gauges/record exists'
if ($routeAt -gt 0) {
    $block = $srvText.Substring($routeAt, [Math]::Min(600, $srvText.Length - $routeAt))
    Check ($block -match '-and \$method -eq "POST"') 'the route answers POST only'
    Check ($block -match 'Invoke-GaugeRecord \(\[string\]\$request\.QueryString\["kind"\]\)' -and $block -match 'QueryString\["value"\]' -and $block -match 'QueryString\["unit"\]') 'it passes the kind, value and unit to the record'
    Check ($block -match 'Send-Refusal \$cr\.text \$cr\.code' -and $block -match 'gauges = \(Get-GaugesView\)') 'a refusal is sent with its code, and a success answers the two readings'
}
$roAt = $srvText.IndexOf('$readOnly = @(')
$roList = if ($roAt -gt 0) { $srvText.Substring($roAt, [Math]::Min(400, $srvText.Length - $roAt)) } else { '' }
Check ($roAt -gt 0 -and $roList -notmatch '/api/gauges') 'the record is not on the busy gate''s read-only list (refused while a run runs)'

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($fails -gt 0) { Write-Output ("FAILED: " + $fails); exit 1 }
Write-Output "ALL PASS"
