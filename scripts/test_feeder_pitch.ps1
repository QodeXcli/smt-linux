# Offline test of the tape pitch test (production-cycle plan step 2, 2026-10-24): the feeder's tape is advanced N strokes, the operator
# measures the distance with a ruler, and the server judges it against N x the pitch (Get-FeederPitchVerdict) and writes the result into
# the feeder's record in feeders.json (Invoke-FeederPitchRecord). The checklist's feeder_pitch stage counts the feeders whose last test
# passed (Get-SetupFeederTally 'pitch'). docs/CYCLE-DATA.md (the pitch_* fields), docs/SETUP-STATUS.md (feeder_pitch).
#
# It loads the REAL functions with scripts/lib/load_server.ps1 (every top-level function of webui-server.ps1 and cycle.ps1), and the REAL
# assignments the test reads ($cycleFeederCount, the pitch limits). The feeders file is a REAL file in a temp folder of this test's own,
# read and written by the server's own readers and writers (Get-FeedersFileState, Save-CycleFile, Write-JsonAtomic), so a fixture the
# server would refuse is refused here too. Write-Journal is a recorder. Nothing here sends a frame, moves a motor or starts a stroke.
#
#   (1)  the verdict: a run that matches its pitch passes; the error is the measured distance minus N x pitch, its sign is kept, and
#        the error per stroke is judged in both directions against the limit (0.10 mm), a value at the limit passing;
#   (2)  the verdict refuses a value out of its range by name, and never a value it cannot read: the strokes (10 to 200, whole), the pitch
#        (0.5 to 50 mm), the measured distance (0 to 10000 mm); text, a comma, NaN, Infinity and a negative distance are refused;
#   (3)  the record writes the seven pitch fields with the values it judged, reads back as the reader accepts it, and journals once;
#   (4)  a record that fails is written as failing (pitch_ok false) with its error;
#   (5)  a refused record writes nothing: the file is byte for byte as it was, and no journal line is written;
#   (6)  a feeder number that is not a feeder is refused before the file is read; an unreadable file is refused and left as it was;
#   (7)  the record's shape: the seven fields are known, each is checked, a field of the wrong kind is refused, and a record with none of
#        them (an older feeders.json) is read as untested;
#   (8)  the stage's tally: a feeder counts only when pitch_ok is true (the word 'true' or a missing field does not count), and the stage
#        is missing with none, partial with some, done with all required;
#   (9)  the route: POST only, it answers the cycle view with the pitch values in it, and it is NOT on the busy gate's read-only list (a
#        record is a write, refused while a run runs); the stroke route it relies on is the existing /api/feeder/advance, unchanged.
#
# WARNING None of this is a safety function, and it adds none. A green run says the server judges and records what it is written to,
# against fixtures. The distance is the operator's ruler reading, and the stroke count is what the page says it sent: the server cannot
# see the tape move (the gantry board acknowledges nothing). The limit (0.10 mm a stroke) is an assumption, not measured on this machine.
# The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and
# no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing, so a stroke is commanded and never seen. Not verified here: Windows PowerShell 5.1, a real tape, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_feeder_pitch.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_feeder_pitch.ps1)
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers this step reads and writes must not depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cycleFeederCount', 'feederPitchLimitMm', 'feederPitchMinStrokes', 'feederPitchMaxStrokes'))))

$fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { Write-Output ("PASS " + $name) }
    else { Write-Output ("FAIL " + $name + $(if ($detail) { " (" + $detail + ")" } else { '' })); $script:fails++ }
}

# The temp folder of this test, and the feeders file the server's functions read (they read $feedersFile from this scope).
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("feederpitch-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$feedersFile = Join-Path $tmp 'feeders.json'

# The recorder of the journal. It is defined after the server's own, so it replaces it.
$script:journal = @()
function Write-Journal { param($kind, $msg, $data = $null, $cat = $null) $script:journal += ,@{ kind = $kind; msg = $msg; data = $data } }

function Write-FeedersText([string]$text) { [System.IO.File]::WriteAllText($feedersFile, $text, (New-Object System.Text.UTF8Encoding($false))) }
function Read-FeedersText { if (Test-Path -LiteralPath $feedersFile) { return [System.IO.File]::ReadAllText($feedersFile, [System.Text.Encoding]::UTF8) } return '<absent>' }
function Get-FeederRec([int]$n) { $st = Get-FeedersFileState; if ($st.problem) { return $null }; return $st.data.feeders[[string]$n] }

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (1) the verdict"
$v = Get-FeederPitchVerdict '20' '4' '80'
Check ($v.valid -and $v.within -and $v.error_mm -eq 0 -and $v.expected_mm -eq 80) 'a run that matches its pitch passes with no error' ("valid " + $v.valid + " error " + $v.error_mm)
$v = Get-FeederPitchVerdict '20' '4' '81'
Check ($v.valid -and $v.within -and $v.error_mm -eq 1 -and $v.per_stroke_mm -eq 0.05) 'one millimetre over twenty strokes is 0.05 mm a stroke and passes' ("error " + $v.error_mm + " per " + $v.per_stroke_mm)
$v = Get-FeederPitchVerdict '20' '4' '82'
Check ($v.valid -and $v.within -and $v.per_stroke_mm -eq 0.1) 'exactly the limit passes (0.10 mm a stroke, plus)' ("per " + $v.per_stroke_mm)
$v = Get-FeederPitchVerdict '20' '4' '82.2'
Check ($v.valid -and -not $v.within -and $v.per_stroke_mm -eq 0.11) 'over the limit on the plus side fails' ("per " + $v.per_stroke_mm + " within " + $v.within)
$v = Get-FeederPitchVerdict '20' '4' '78'
Check ($v.valid -and $v.within -and $v.per_stroke_mm -eq -0.1) 'exactly the limit passes on the minus side, and the sign is kept' ("per " + $v.per_stroke_mm)
$v = Get-FeederPitchVerdict '20' '4' '77.8'
Check ($v.valid -and -not $v.within -and $v.error_mm -eq -2.2) 'the tape that went less than the pitch says fails, with a negative error' ("error " + $v.error_mm)
$v = Get-FeederPitchVerdict '10' '8' '81'
Check ($v.valid -and $v.expected_mm -eq 80 -and $v.error_mm -eq 1 -and $v.per_stroke_mm -eq 0.1 -and $v.within) 'ten strokes at 8 mm: a 1 mm error is 0.1 a stroke, exactly the limit, and passes' ("per " + $v.per_stroke_mm + " within " + $v.within)
$v = Get-FeederPitchVerdict '10' '8' '81.5'
Check ($v.valid -and $v.error_mm -eq 1.5 -and $v.per_stroke_mm -eq 0.15 -and -not $v.within) 'ten strokes at 8 mm: 1.5 mm over is 0.15 a stroke and fails' ("per " + $v.per_stroke_mm + " within " + $v.within)
$v = Get-FeederPitchVerdict '20' '4.5' '90'
Check ($v.valid -and $v.expected_mm -eq 90 -and $v.within) 'a decimal pitch is read with a point, under fa-IR too' ("valid " + $v.valid + " " + $v.problem)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (2) refusals by name"
$cases = @(
    @('strokes below 10', '9', '4', '40'),
    @('strokes above 200', '201', '4', '804'),
    @('strokes not whole', '10.5', '4', '42'),
    @('strokes empty', '', '4', '40'),
    @('strokes a word', 'ten', '4', '40'),
    @('pitch below 0.5', '20', '0.4', '8'),
    @('pitch above 50', '20', '50.1', '1002'),
    @('pitch empty', '20', '', '80'),
    @('pitch with a comma', '20', '4,5', '90'),
    @('distance negative', '20', '4', '-1'),
    @('distance above 10000', '20', '4', '10001'),
    @('distance NaN', '20', '4', 'NaN'),
    @('distance Infinity', '20', '4', 'Infinity'),
    @('distance a word', '20', '4', 'eighty')
)
foreach ($c in $cases) {
    $r = Get-FeederPitchVerdict $c[1] $c[2] $c[3]
    Check ((-not $r.valid) -and ([string]$r.problem -ne '')) ('refused: ' + $c[0]) ("valid " + $r.valid + " problem '" + $r.problem + "'")
}
$r = Get-FeederPitchVerdict '20' '4' '0'
Check ($r.valid -and $r.error_mm -eq -80) 'a distance of zero is a reading (the tape did not move), not a refusal'
$r = Get-FeederPitchVerdict '200' '50' '10000'
Check ($r.valid) 'the largest run (200 strokes at 50 mm) is accepted'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (3) the record"
Write-FeedersText ('{"version":1,"feeders":{"3":{"x_mm":100.5,"y_mm":200.25,"kind":"pneumatic"}}}')
$script:journal = @()
$res = Invoke-FeederPitchRecord '3' '20' '4' '80.6'
Check ($res.ok) 'a passing record is accepted' ($res.text)
$rec = Get-FeederRec 3
Check ($null -ne $rec -and $rec.pitch_ok -eq $true -and $rec.pitch_strokes -eq 20 -and $rec.pitch_mm -eq 4 -and $rec.pitch_measured_mm -eq 80.6) 'the record holds the values it was judged on' ($(if ($rec) { "ok " + $rec.pitch_ok + " n " + $rec.pitch_strokes } else { 'no record' }))
Check ($null -ne $rec -and $rec.pitch_error_mm -eq 0.6 -and $rec.pitch_limit_mm -eq 0.1 -and ([string]$rec.pitch_at) -match '^\d{4}-\d{2}-\d{2}T') 'it holds the error, the limit it was judged against, and the time' ("error " + $rec.pitch_error_mm)
Check ($null -ne $rec -and $rec.x_mm -eq 100.5 -and $rec.kind -eq 'pneumatic') 'the feeder''s other fields are kept as they were'
Check (@($script:journal).Count -eq 1 -and $script:journal[0].data.what -eq 'feeder_pitch_test' -and $script:journal[0].data.within -eq $true) 'the record is journaled once, as a feeder pitch test' ("count " + @($script:journal).Count)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (4) a failing record"
$script:journal = @()
$res = Invoke-FeederPitchRecord '3' '20' '4' '90'
$rec = Get-FeederRec 3
Check ($res.ok -and $rec.pitch_ok -eq $false -and $rec.pitch_error_mm -eq 10) 'a run 10 mm over is written as failing, with its error' ("ok " + $rec.pitch_ok + " error " + $rec.pitch_error_mm)
Check (@($script:journal).Count -eq 1 -and $script:journal[0].data.within -eq $false) 'and journaled as outside the limit'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (5) a refused record writes nothing"
Write-FeedersText ('{"version":1,"feeders":{"3":{"x_mm":100.5,"y_mm":200.25,"kind":"pneumatic"}}}')
$before = Read-FeedersText
$script:journal = @()
$res = Invoke-FeederPitchRecord '3' '5' '4' '20'
Check ((-not $res.ok) -and $res.code -eq 'feeder_value') 'strokes 5 is refused as feeder_value' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'the file is byte for byte as it was after the refusal'
Check (@($script:journal).Count -eq 0) 'and no journal line is written'
$res = Invoke-FeederPitchRecord '81' '20' '4' '80'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'feeder 81 is refused as feeder_id, before the file is read' ($res.code)
$res = Invoke-FeederPitchRecord '0' '20' '4' '80'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'feeder 0 is refused as feeder_id' ($res.code)
$res = Invoke-FeederPitchRecord 'three' '20' '4' '80'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'a feeder that is not a number is refused as feeder_id' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'the file is still as it was'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (6) an unreadable file"
Write-FeedersText '{"version":1,"feeders":{'
$before = Read-FeedersText
$res = Invoke-FeederPitchRecord '3' '20' '4' '80'
Check ((-not $res.ok) -and $res.code -eq 'feeders_file') 'a torn feeders.json is refused as feeders_file, not replaced' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'and it is left byte for byte as it was'
Remove-Item -LiteralPath $feedersFile -Force
$res = Invoke-FeederPitchRecord '3' '20' '4' '80'
Check ((-not $res.ok) -and $res.code -eq 'feeders_file' -and -not (Test-Path -LiteralPath $feedersFile)) 'with no feeders.json but a .bak beside it, the server refuses and writes no defaults over it' ($res.code)
Remove-Item -LiteralPath ($feedersFile + '.bak') -Force -ErrorAction SilentlyContinue
$res = Invoke-FeederPitchRecord '3' '20' '4' '80'
Check ($res.ok -and (Test-Path -LiteralPath $feedersFile)) 'with no feeders.json and no .bak, the first test creates the file with the record' ($res.text)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (7) the record's shape"
$fresh = New-FeederRecord
$pitchKeys = @('pitch_mm', 'pitch_strokes', 'pitch_measured_mm', 'pitch_error_mm', 'pitch_limit_mm', 'pitch_ok', 'pitch_at')
Check (@($pitchKeys | Where-Object { $fresh.Keys -contains $_ -and $null -eq $fresh[$_] }).Count -eq 7) 'a new feeder record has the seven pitch fields, all empty'
Check ((Test-FeederRecordShape $fresh) -eq '') 'an empty record passes the shape check'
$ok = New-FeederRecord; $ok.pitch_mm = 4; $ok.pitch_strokes = 20; $ok.pitch_measured_mm = 80; $ok.pitch_error_mm = 0; $ok.pitch_limit_mm = 0.1; $ok.pitch_ok = $true; $ok.pitch_at = '2026-10-24T10:00:00Z'
Check ((Test-FeederRecordShape $ok) -eq '') 'a tested record passes the shape check' (Test-FeederRecordShape $ok)
$bad = @(
    @('pitch below its range', 'pitch_mm', 0.2),
    @('strokes below 10', 'pitch_strokes', 9),
    @('strokes not whole', 'pitch_strokes', 10.5),
    @('ok as a word', 'pitch_ok', 'true'),
    @('at as a number', 'pitch_at', 5),
    @('limit above 10', 'pitch_limit_mm', 11)
)
foreach ($b in $bad) {
    $r = New-FeederRecord; $r[$b[1]] = $b[2]
    Check ((Test-FeederRecordShape $r) -ne '') ('refused by shape: ' + $b[0]) (Test-FeederRecordShape $r)
}
Write-FeedersText ('{"version":1,"feeders":{"5":{"x_mm":10,"y_mm":20,"kind":"pneumatic"}}}')
$st = Get-FeedersFileState
Check ($st.problem -eq '' -and $null -eq $st.data.feeders['5'].pitch_ok -and $null -eq $st.data.feeders['5'].pitch_mm) 'an older feeders.json with no pitch fields is read, and the feeder is untested'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (8) the checklist's tally"
$recs = @{ 1 = (New-FeederRecord); 2 = (New-FeederRecord); 3 = $null }
$recs[1].pitch_ok = $true
$recs[2].pitch_ok = $false
$t = Get-SetupFeederTally @(1, 2, 3) $recs 'pitch'
Check ($t.good -eq 1 -and $t.total -eq 3 -and (($t.bad -join ',') -eq '2,3')) 'one passing feeder of three: good 1, total 3, bad 2 and 3' ("good " + $t.good + " bad " + ($t.bad -join ','))
$recs[1].pitch_ok = 'true'
$t = Get-SetupFeederTally @(1) $recs 'pitch'
Check ($t.good -eq 0) 'the word true does not count: only the boolean true passes'
$recs[1].pitch_ok = $true
Check ((Get-SetupCountState 0 3) -eq 'missing' -and (Get-SetupCountState 1 3) -eq 'partial' -and (Get-SetupCountState 3 3) -eq 'done') 'the stage is missing with none, partial with some, done with all'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (9) the route"
$srvText = $srv.server.text
$routeAt = $srvText.IndexOf('$urlPath -eq "/api/feeder/pitch"')
Check ($routeAt -gt 0) 'the route /api/feeder/pitch exists'
if ($routeAt -gt 0) {
    $block = $srvText.Substring($routeAt, [Math]::Min(700, $srvText.Length - $routeAt))
    Check ($block -match '-and \$method -eq "POST"') 'the route answers POST only'
    Check ($block -match 'Invoke-FeederPitchRecord \(\[string\]\$request\.QueryString\["id"\]\)' -and $block -match 'QueryString\["strokes"\]' -and $block -match 'QueryString\["pitch"\]' -and $block -match 'QueryString\["measured"\]') 'it passes the id, strokes, pitch and measured values to the record'
    Check ($block -match 'Send-Refusal \$cr\.text \$cr\.code' -and $block -match 'Send-Json \(Get-CycleAnswer \$cr\.message\)') 'a refusal is sent with its code, and a success answers the cycle view'
}
$roAt = $srvText.IndexOf('$readOnly = @(')
$roList = if ($roAt -gt 0) { $srvText.Substring($roAt, [Math]::Min(400, $srvText.Length - $roAt)) } else { '' }
Check ($roAt -gt 0 -and $roList -notmatch '/api/feeder/pitch') 'the record is not on the busy gate''s read-only list (refused while a run runs)'
Check ($srvText -match 'urlPath -eq "/api/feeder/advance"') 'the stroke route the page sends is still the existing /api/feeder/advance'

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($fails -gt 0) { Write-Output ("FAILED: " + $fails); exit 1 }
Write-Output "ALL PASS"
