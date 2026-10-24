# Offline test of the test placement report (production-cycle plan step 3, 2026-10-24): after a run the operator enters where each part
# landed, and the server compares every point with the saved job's own CSV point for that ref, in the board's frame, and judges it against
# the limits the operator states (Get-TestPlacementReport). The points are kept in test-placement.json with the job's sha256
# (Invoke-TestPlacementMeasure), and the report and the checklist's test_placement stage read them back (Get-TestPlacementView,
# Get-TestPlacementStage). docs/CYCLE-DATA.md, docs/SETUP-STATUS.md (test_placement).
#
# It loads the REAL functions with scripts/lib/load_server.ps1, and the REAL assignments the test reads. The job file and the measured file
# are REAL files in a temp folder of this test's own, read and written by the server's own readers and writers, so a fixture the server
# would refuse is refused here too. Write-Journal is a recorder. Nothing here moves a motor, sends a frame or touches a controller.
#
#   (1)  the angle between two rotations is taken the short way, in [-180, 180);
#   (2)  the report: a point within the limits passes, one outside fails, a part with no point is not measured, and the summary counts them,
#        the mean offset, the RMS, the largest distance and the largest angle error; a point the job does not hold is unmatched and the
#        report is not complete;
#   (3)  the angle is judged only where a point gives one, and where it does it is judged against the rotation limit;
#   (4)  the CSV reads a header, blank lines and three or four fields, and refuses by line: a field count, a ref, a number out of range, NaN,
#        text, a rotation out of range, an empty text, and more points than the limit;
#   (5)  the job's parts are the ones the page places (top side, not skipped); a ref twice among them is refused; a part with no usable x
#        or y is refused; a job that cannot be read is named as such; no job is said to be no job;
#   (6)  the measurement is refused by name, with nothing written (the file is byte for byte as it was): a limit out of range, no job, a
#        text that does not read, a ref listed twice, a point for a part the job does not hold, a job with no part the page places;
#   (7)  a measurement that is accepted is written with the job's sha256, the limits and the points, reads back, and journals once;
#   (8)  the view says why it has no report (no job, the job unreadable, the file unreadable, no measurement) and gives the report when it
#        has both, and says whether the job is the one measured;
#   (9)  the checklist's stage: missing with no measurement, partial while a part is not measured, out of limit, unmatched or the job has
#        changed, done only when every part is in limit and the job is the one measured;
#   (10) the shape the reader accepts: the version, the sha256, the limits, the points; a file of another shape is refused and not replaced;
#   (11) the route: GET for the report and POST for the measurement, both answered as the view; it is not on the busy gate's read-only list
#        (the measurement is a write), and the report is refused while a run runs, as the other reads are.
#
# WARNING None of this is a safety function, and it adds none. A green run says the server compares and records what it is given, against
# fixtures. The points are the operator's reading: the server reads nothing on the board. The limits are the operator's, stated on the card;
# the defaults on the card are assumptions, not measured on this machine. The standing residuals are unchanged: the E-stop is single-channel
# and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit;
# racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing. Not verified here: Windows PowerShell 5.1, a real board, and
# anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_test_placement.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_test_placement.ps1)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cycleFeederCount', 'testPlacementMaxParts'))))

$fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { Write-Output ("PASS " + $name) }
    else { Write-Output ("FAIL " + $name + $(if ($detail) { " (" + $detail + ")" } else { '' })); $script:fails++ }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("testplacement-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$jobFile = Join-Path $tmp 'job.json'
$testPlacementFile = Join-Path $tmp 'test-placement.json'
$utf8 = New-Object System.Text.UTF8Encoding($false)

$script:journal = @()
function Write-Journal { param($kind, $msg, $data = $null, $cat = $null) $script:journal += ,@{ kind = $kind; msg = $msg; data = $data } }

function Write-Text([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, $utf8) }
function Read-Text([string]$path) { if (Test-Path -LiteralPath $path) { return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } return '<absent>' }
function Write-Job($components) { Write-Text $jobFile (@{ components = @($components) } | ConvertTo-Json -Depth 6) }
function New-Part([string]$ref, [double]$x, [double]$y, $rot = 0.0, [string]$side = 'top', $skip = $false) {
    return @{ ref = $ref; x = $x; y = $y; rot = $rot; side = $side; skip = $skip; val = ''; pkg = '0201'; feeder = 1; nozzle = 1; verified = $true }
}
function Reset-Files { foreach ($p in @($jobFile, $testPlacementFile, ($testPlacementFile + '.bak'))) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } } }

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (1) the angle between two rotations"
Check ((Get-TestPlacementAngleDelta 10 0) -eq 10) 'ten degrees is ten degrees' ([string](Get-TestPlacementAngleDelta 10 0))
Check ((Get-TestPlacementAngleDelta -170 170) -eq 20) 'from 170 to -170 is the short way, plus twenty' ([string](Get-TestPlacementAngleDelta -170 170))
Check ((Get-TestPlacementAngleDelta 180 0) -eq -180) 'a half turn is taken as minus 180, the range is [-180, 180)' ([string](Get-TestPlacementAngleDelta 180 0))
Check ((Get-TestPlacementAngleDelta 0 -90) -eq 90) 'minus ninety to zero is plus ninety' ([string](Get-TestPlacementAngleDelta 0 -90))

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (2) the report"
$jobRows = @(
    @{ ref = 'A'; x = 0.0; y = 0.0; rot = 0.0 },
    @{ ref = 'B'; x = 10.0; y = 10.0; rot = 90.0 },
    @{ ref = 'C'; x = 20.0; y = 0.0; rot = 0.0 }
)
$meas = @{ A = @{ x = 0.05; y = 0.0; rot = 0.2 }; B = @{ x = 10.2; y = 10.0; rot = 90.6 } }
$rep = Get-TestPlacementReport $jobRows $meas 0.10 0.5
$s = $rep.summary
$byRef = @{}; foreach ($r in $rep.rows) { $byRef[$r.ref] = $r }
Check ($byRef['A'].status -eq 'pass' -and [Math]::Abs($byRef['A'].dist - 0.05) -lt 1e-9) 'a point 0.05 mm away with a 0.2 degree turn passes' ([string]$byRef['A'].status)
Check ($byRef['B'].status -eq 'fail') 'a point 0.2 mm away fails the 0.10 mm limit' ([string]$byRef['B'].status)
Check ($byRef['C'].status -eq 'not_measured') 'a part with no point is not measured, and is not a pass' ([string]$byRef['C'].status)
Check ($s.parts -eq 3 -and $s.measured -eq 2 -and $s.pass -eq 1 -and $s.fail -eq 1 -and $s.not_measured -eq 1) 'the summary counts three parts, two measured, one pass, one fail, one not measured' ("parts $($s.parts) measured $($s.measured) pass $($s.pass) fail $($s.fail) nm $($s.not_measured)")
Check ($s.complete -eq $false -and $s.all_pass -eq $false) 'with a part not measured the report is neither complete nor all pass' ("complete $($s.complete) all_pass $($s.all_pass)")
Check ([Math]::Abs($s.mean_dx - 0.125) -lt 1e-9 -and [Math]::Abs($s.mean_dy) -lt 1e-9) 'the mean offset is the mean of the two measured dx and dy' ("mean $($s.mean_dx) $($s.mean_dy)")
Check ([Math]::Abs($s.max_dist - 0.2) -lt 1e-9) 'the largest distance is 0.2 mm' ([string]$s.max_dist)
Check ([Math]::Abs($s.rms - [Math]::Sqrt((0.0025 + 0.04) / 2)) -lt 1e-9) 'the RMS distance is over the two measured parts' ([string]$s.rms)
Check ($s.rot_measured -eq 2 -and [Math]::Abs($s.max_abs_drot - 0.6) -lt 1e-9) 'two angles were read and the largest error is 0.6 degrees' ("n $($s.rot_measured) max $($s.max_abs_drot)")
$all = Get-TestPlacementReport $jobRows (@{ A = @{ x = 0.0; y = 0.0; rot = 0.0 }; B = @{ x = 10.0; y = 10.0; rot = 90.0 }; C = @{ x = 20.0; y = 0.05; rot = $null } }) 0.10 0.5
Check ($all.summary.complete -and $all.summary.all_pass -and $all.summary.fail -eq 0) 'every part measured and within the limits is complete and all pass' ("complete $($all.summary.complete) all_pass $($all.summary.all_pass)")
$un = Get-TestPlacementReport $jobRows (@{ A = @{ x = 0.0; y = 0.0; rot = 0.0 }; B = @{ x = 10.0; y = 10.0; rot = 90.0 }; C = @{ x = 20.0; y = 0.0; rot = 0.0 }; Z = @{ x = 1.0; y = 1.0; rot = $null } }) 0.10 0.5
Check ($un.summary.unmatched -eq 1 -and $un.summary.complete -eq $false -and $un.summary.all_pass -eq $false -and @($un.summary.unmatched_refs)[0] -eq 'Z') 'a point for a ref the job does not hold is unmatched, and the report is not complete' ("unmatched $($un.summary.unmatched)")

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (3) the angle is judged only where a point gives one"
$noRot = Get-TestPlacementReport @($jobRows[0]) @{ A = @{ x = 0.05; y = 0.0; rot = $null } } 0.10 0.5
Check ($noRot.rows[0].status -eq 'pass' -and $noRot.summary.rot_measured -eq 0 -and $null -eq $noRot.summary.max_abs_drot) 'a point with no angle passes on its position, and no angle is counted' ([string]$noRot.rows[0].status)
$badRot = Get-TestPlacementReport @($jobRows[1]) @{ B = @{ x = 10.0; y = 10.0; rot = 90.6 } } 0.10 0.5
Check ($badRot.rows[0].status -eq 'fail') 'a 0.6 degree turn fails the 0.5 degree limit even when the position is exact' ([string]$badRot.rows[0].status)
$wrap = Get-TestPlacementReport @(@{ ref = 'W'; x = 0.0; y = 0.0; rot = 179.8 }) @{ W = @{ x = 0.0; y = 0.0; rot = -179.9 } } 0.10 0.5
Check ($wrap.rows[0].status -eq 'pass') 'an angle of 179.8 against -179.9 is 0.3 degrees apart, across the wrap, and passes' ([string]$wrap.rows[0].drot)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (4) the CSV"
$c1 = ConvertFrom-TestPlacementCsv "ref,x_mm,y_mm`nR1,1.5,2`n`nR2,3,4,90`n"
Check ($c1.ok -and @($c1.rows).Count -eq 2 -and $c1.rows[0].ref -eq 'R1' -and $null -eq $c1.rows[0].rot -and $c1.rows[1].rot -eq 90) 'a header, a blank line, three fields and four fields read' ([string]$c1.problem)
$c2 = ConvertFrom-TestPlacementCsv "R1,1,2"
Check ($c2.ok -and @($c2.rows).Count -eq 1) 'a header is optional' ([string]$c2.problem)
$c3 = ConvertFrom-TestPlacementCsv "REF,X_MM,Y_MM`nR1,1,2"
Check ($c3.ok -and @($c3.rows).Count -eq 1 -and $c3.rows[0].ref -eq 'R1') 'a header in any letter case is skipped' ([string]$c3.problem)
$c3b = ConvertFrom-TestPlacementCsv "Ref,1,2"
Check ($c3b.ok -and @($c3b.rows).Count -eq 1 -and $c3b.rows[0].ref -eq 'Ref') 'a first line with a number in x_mm is a point, even when its ref is Ref' ([string]$c3b.problem)
$bad = @(
    @{ t = "R1,1"; w = 'has 2 fields' },
    @{ t = "R1,1,2,3,4"; w = 'has 5 fields' },
    @{ t = "R1,abc,2"; w = 'x_mm must be a number' },
    @{ t = "R1,1,abc"; w = 'y_mm must be a number' },
    @{ t = "R1,1,2,abc"; w = 'rot_deg must be a number' },
    @{ t = ",1,2"; w = 'the ref is empty' },
    @{ t = ("R" * 65) + ",1,2"; w = 'longer than 64' },
    @{ t = "R1,1e9,2"; w = 'x_mm must be a number from -10000 to 10000' },
    @{ t = "R1,NaN,2"; w = 'x_mm must be a number' },
    @{ t = "R1,1,2,400"; w = 'rot_deg must be a number from -360 to 360' },
    @{ t = "`n`n"; w = 'no points' }
)
foreach ($b in $bad) {
    $r = ConvertFrom-TestPlacementCsv $b.t
    Check ((-not $r.ok) -and ([string]$r.problem).Contains($b.w)) ("refused by line: " + $b.w) ([string]$r.problem)
}
$many = (1..($testPlacementMaxParts + 1) | ForEach-Object { "P$_,1,2" }) -join "`n"
$rm = ConvertFrom-TestPlacementCsv $many
Check ((-not $rm.ok) -and ([string]$rm.problem).Contains('more than')) 'more points than the limit are refused' ([string]$rm.problem)
$lines = (1..3 | ForEach-Object { "P$_,1,2" }) -join "`r`n"
Check ((ConvertFrom-TestPlacementCsv $lines).ok) 'CRLF line ends are read' ''

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (5) the job's parts"
Reset-Files
Write-Job @((New-Part 'A' 0 0), (New-Part 'B' 10 10 90 'bottom'), (New-Part 'C' 20 0 0 'top' $true), (New-Part 'D' 30 5 $null))
$jr = Get-TestPlacementJobRows
Check ($jr.present -and $jr.problem -eq '' -and (@($jr.rows).Count -eq 2) -and $jr.rows[0].ref -eq 'A' -and $jr.rows[1].ref -eq 'D' -and $jr.rows[1].rot -eq 0) 'the page places A and D: bottom-side B and skipped C are left out, and a missing rot is zero' ("rows $(@($jr.rows).Count) problem '$($jr.problem)'")
Check ($jr.sha -match '^[0-9a-f]{64}$') 'the job has the sha256 of its bytes' $jr.sha
Write-Job @((New-Part 'A' 0 0), (New-Part 'A' 5 5))
$dup = Get-TestPlacementJobRows
Check ($dup.problem -match 'more than once') 'a ref twice among the parts the page places is refused' $dup.problem
Write-Job @((New-Part 'A' 0 0), (New-Part 'A' 5 5 0 'bottom'))
Check ((Get-TestPlacementJobRows).problem -eq '') 'a ref twice where one part is on the bottom is not a problem: the bottom part is not compared'
Write-Job @((New-Part 'A' 0 0), @{ ref = 'B'; y = 2.0; rot = 0; side = 'top'; skip = $false })
Check ((Get-TestPlacementJobRows).problem -match 'no usable x or y') 'a part with no x is refused' (Get-TestPlacementJobRows).problem
Write-Text $jobFile '{ this is not json'
Check ((Get-TestPlacementJobRows).problem -match 'cannot be read') 'a job that does not parse is named as unreadable' (Get-TestPlacementJobRows).problem
Remove-Item -LiteralPath $jobFile -Force
$none = Get-TestPlacementJobRows
Check ((-not $none.present) -and $none.problem -eq '') 'no job file is no job, not a problem' $none.problem

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (6) the measurement is refused by name and writes nothing"
Reset-Files
Write-Job @((New-Part 'A' 0 0), (New-Part 'B' 10 10 90), (New-Part 'D' 30 5 $null))
$okCsv = "A,0.05,0,0.2`nB,10.2,10,90.6"
$cases = @(
    @{ n = 'xy limit zero'; t = $okCsv; xy = '0'; rot = '0.5'; code = 'placement_value' },
    @{ n = 'xy limit empty'; t = $okCsv; xy = ''; rot = '0.5'; code = 'placement_value' },
    @{ n = 'rot limit above 5'; t = $okCsv; xy = '0.1'; rot = '6'; code = 'placement_value' },
    @{ n = 'a ref not in the job'; t = "A,0,0`nQ9,1,1"; xy = '0.1'; rot = '0.5'; code = 'placement_csv' },
    @{ n = 'a ref listed twice'; t = "A,0,0`nA,0.1,0"; xy = '0.1'; rot = '0.5'; code = 'placement_csv' },
    @{ n = 'a text that does not read'; t = "A,x,0"; xy = '0.1'; rot = '0.5'; code = 'placement_csv' }
)
foreach ($c in $cases) {
    $before = Read-Text $testPlacementFile
    $r = Invoke-TestPlacementMeasure $c.t $c.xy $c.rot
    Check ((-not $r.ok) -and $r.code -eq $c.code -and ((Read-Text $testPlacementFile) -eq $before)) ("refused by name, nothing written: " + $c.n) ("code '$($r.code)' text '$($r.text)'")
}
Remove-Item -LiteralPath $jobFile -Force
$r = Invoke-TestPlacementMeasure $okCsv '0.1' '0.5'
Check ((-not $r.ok) -and $r.code -eq 'placement_job' -and -not (Test-Path -LiteralPath $testPlacementFile)) 'with no job saved the measurement is refused, and nothing is written' ([string]$r.text)
Write-Job @((New-Part 'B' 10 10 90 'bottom'))
$r = Invoke-TestPlacementMeasure 'B,10,10' '0.1' '0.5'
Check ((-not $r.ok) -and $r.code -eq 'placement_job') 'a job with no part the page places is refused' ([string]$r.text)
Write-Job @((New-Part 'A' 0 0), (New-Part 'A' 5 5))
$r = Invoke-TestPlacementMeasure 'A,0,0' '0.1' '0.5'
Check ((-not $r.ok) -and $r.code -eq 'placement_job') 'a job that names a ref twice is refused' ([string]$r.text)
Write-Job @((New-Part 'A' 0 0), (New-Part 'B' 10 10 90), (New-Part 'D' 30 5 $null))

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (7) an accepted measurement is written, read back and journalled"
$script:journal = @()
$r = Invoke-TestPlacementMeasure $okCsv '0.1' '0.5'
Check ($r.ok -and (Test-Path -LiteralPath $testPlacementFile)) 'the measurement of two parts of three is accepted and written' ([string]$r.text)
$stored = Get-TestPlacementFileState
Check ($stored.problem -eq '' -and $stored.data.job_sha256 -eq (Get-TestPlacementJobRows).sha -and [double]$stored.data.limits.xy_mm -eq 0.1 -and [double]$stored.data.limits.rot_deg -eq 0.5 -and @($stored.data.measured).Count -eq 2) 'the file holds the job sha256, the two limits and the two points' ([string]$stored.problem)
Check (@($script:journal | Where-Object { $_.kind -eq 'config.changed' -and $_.data.what -eq 'test_placement_measured' }).Count -eq 1) 'the measurement journals once, as config.changed (test_placement_measured)'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (8) the view and (9) the checklist stage"
$v = Get-TestPlacementView ''
Check ($v.why -eq 'ok' -and $v.points -eq 2 -and $v.job_matches -eq $true -and $v.report.summary.pass -eq 1 -and $v.report.summary.fail -eq 1 -and $v.report.summary.not_measured -eq 1) 'the view gives the report of the two points against the saved job' ("why $($v.why) points $($v.points)")
$st = Get-TestPlacementStage $v
Check ($st.state -eq 'partial' -and $st.detail -match 'اندازه‌گیری نشده' -and $st.detail -match 'خارج از حد') 'partial while a part is out of its limit and another is not measured, and the detail says which' ([string]$st.detail)
$full = Invoke-TestPlacementMeasure "A,0,0,0`nB,10,10,90`nD,30,5" '0.1' '0.5'
$v2 = Get-TestPlacementView $full.message
$st2 = Get-TestPlacementStage $v2
Check ($full.ok -and $st2.state -eq 'done' -and $v2.report.summary.all_pass) 'every part within the limits, measured for the saved job: done' ([string]$st2.state)
Write-Job @((New-Part 'A' 0 0), (New-Part 'B' 10 10 90), (New-Part 'D' 31 5 $null))
$v3 = Get-TestPlacementView ''
$st3 = Get-TestPlacementStage $v3
Check ($v3.job_matches -eq $false -and $st3.state -eq 'partial' -and $st3.detail -match 'تغییر کرده') 'a job changed since the measurement is partial, and says so, even when its parts still match' ([string]$st3.detail)
Write-Job @((New-Part 'A' 0 0), (New-Part 'B' 10 10 90), (New-Part 'D' 30 5 $null))
Remove-Item -LiteralPath $testPlacementFile -Force
Remove-Item -LiteralPath ($testPlacementFile + '.bak') -Force -ErrorAction SilentlyContinue
$v4 = Get-TestPlacementView ''
$st4 = Get-TestPlacementStage $v4
Check ($v4.why -eq 'no_measurement' -and $st4.state -eq 'missing') 'no measurement yet: missing' ([string]$v4.why)
Write-Text ($testPlacementFile + '.bak') '{ "version": 1, "measured": [] }'
$v4b = Get-TestPlacementView ''
$st4b = Get-TestPlacementStage $v4b
Check ($v4b.why -eq 'file' -and $v4b.file_problem -match 'copy it back' -and $st4b.state -eq 'missing' -and (Read-Text ($testPlacementFile + '.bak')) -eq '{ "version": 1, "measured": [] }') 'a missing measurement with a copy beside it is refused, not replaced, and the copy is left as it was' ([string]$v4b.file_problem)
Remove-Item -LiteralPath ($testPlacementFile + '.bak') -Force
Remove-Item -LiteralPath $jobFile -Force
$v5 = Get-TestPlacementView ''
Check ($v5.why -eq 'no_job' -and (Get-TestPlacementStage $v5).state -eq 'missing') 'no job: missing, and the view says no job' ([string]$v5.why)
Write-Text $testPlacementFile '{ "version": 1, "measured": [ '
$v6 = Get-TestPlacementView ''
$st6 = Get-TestPlacementStage $v6
Check ($v6.why -ne 'ok' -and $st6.state -eq 'missing' -and (Read-Text $testPlacementFile) -eq '{ "version": 1, "measured": [ ') 'an unreadable file is missing and is left as it was' ([string]$v6.why)
Remove-Item -LiteralPath $testPlacementFile -Force

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (10) the shape the reader accepts"
$good = @{ version = 1; at = '2026-10-24T10:00:00Z'; job_sha256 = ('a' * 64); job_parts = 2; limits = @{ xy_mm = 0.1; rot_deg = 0.5 }; measured = @(@{ ref = 'A'; x = 1.0; y = 2.0; rot = $null }) }
Check ((Test-TestPlacementShape $good) -eq '') 'a file of the written shape is read' (Test-TestPlacementShape $good)
function With-Field($base, [hashtable]$over) {
    $c = @{}
    foreach ($k in $base.Keys) { $c[$k] = $base[$k] }
    foreach ($k in $over.Keys) { $c[$k] = $over[$k] }
    return $c
}
$shapes = @(
    @{ n = 'version two'; d = (With-Field $good @{ version = 2 }); w = 'version' },
    @{ n = 'a short sha256'; d = (With-Field $good @{ job_sha256 = 'abc' }); w = 'sha256' },
    @{ n = 'an xy limit of zero'; d = (With-Field $good @{ limits = @{ xy_mm = 0; rot_deg = 0.5 } }); w = 'xy limit' },
    @{ n = 'a rotation limit of 6'; d = (With-Field $good @{ limits = @{ xy_mm = 0.1; rot_deg = 6 } }); w = 'rotation limit' },
    @{ n = 'a point with no x'; d = (With-Field $good @{ measured = @(@{ ref = 'A'; y = 2.0; rot = $null }) }); w = 'point 1' },
    @{ n = 'a point with an empty ref'; d = (With-Field $good @{ measured = @(@{ ref = ''; x = 1.0; y = 2.0; rot = $null }) }); w = 'point 1' }
)
foreach ($s0 in $shapes) {
    $why = Test-TestPlacementShape $s0.d
    Check ($why.Contains($s0.w)) ("refused: " + $s0.n) $why
}

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (11) the route and the busy gate"
$text = $srv.server.text
Check ($text -match '\$urlPath -eq "/api/test-placement/report" -and \$method -eq "GET"') 'GET /api/test-placement/report is routed'
Check ($text -match '\$urlPath -eq "/api/test-placement/measure" -and \$method -eq "POST"') 'POST /api/test-placement/measure is routed'
Check ($text -match 'Invoke-TestPlacementMeasure \$body') 'the measurement reads the body and the xy and rot query values'
Check (-not ($text -match 'readOnly[^\r\n]*test-placement')) 'the report is not on the busy gate''s read-only list (refused while a run runs)'

Reset-Files
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($fails -eq 0) { Write-Output "ALL PASS" } else { Write-Output ("FAILED: " + $fails); exit 1 }
