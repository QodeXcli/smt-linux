# Offline test of the ruler window check (production-cycle plan step 5, 2026-10-25): the operator brings a nozzle over a feeder's pocket,
# reads with a ruler the offset between the nozzle tip and the pocket centre, and types dx and dy. The server takes the radius of that
# offset, compares it with the limit (Get-FeederWindowVerdict) and writes the result into the feeder's record in feeders.json
# (Invoke-FeederWindowRecord). The checklist's feeder_window stage counts a feeder only when its check passed AT ITS CURRENT taught
# position (Get-SetupWindowState, Get-SetupFeederTally 'window'). docs/CYCLE-DATA.md (the window_* fields), docs/SETUP-STATUS.md (feeder_window).
#
# It loads the REAL functions with scripts/lib/load_server.ps1 and the REAL assignments the test reads. The feeders file is a REAL file in a
# temp folder of this test's own, read and written by the server's own readers and writers, so a fixture the server would refuse is refused
# here too. Write-Journal is a recorder. The read-back and the write are seams: each wraps the real function and can be told to refuse, so
# the refusal path that no fixture reaches by itself can still be tested. Nothing here sends a frame, moves a motor or starts a stroke.
#
#   (1)  the verdict: an offset at the limit is within, 0.5001 is not; the radius is rounded at 1e-6 mm, and 0.3 and 0.4 read as exactly 0.5;
#        the signs are kept; the largest offsets (10 mm) are accepted;
#   (2)  the verdict refuses a value out of its range by name: the nozzle (1 to the fitted count, whole), dx and dy (-10 to 10 mm);
#        text, a comma, NaN, Infinity and an empty box are refused;
#   (3)  the record writes the nine window fields with the values it judged and the taught X and Y, keeps every other field of the feeder
#        (the pitch fields included), reads back as the reader accepts it, and journals once;
#   (4)  a check outside the limit is written as failing (window_ok false) and journaled as outside the limit;
#   (5)  a refused record writes nothing: the file is byte for byte as it was, and no journal line is written (a bad value, a feeder that
#        is not taught, a feeder number that is not a feeder);
#   (6)  an unreadable feeders.json is refused and left as it was, and a missing one with a .bak beside it is not replaced;
#   (7)  the read-back and the write each refuse by name (readback_refused, feeders_write) and leave the file as it was;
#   (8)  the record's shape: the nine window fields are known and checked, a field of the wrong kind is refused, and an older feeders.json
#        with none of them is read as never checked;
#   (9)  the state of one check against the taught position: never, ok, failed, stale (re-taught after the check, whatever it said), and a
#        word 'true' does not count; the tally counts only ok, and the stage is missing, partial or done with the required count;
#   (10) the route: POST only, it passes id, nozzle, dx and dy to the record and answers the cycle view, and it is NOT on the busy gate's
#        read-only list (a record is a write, refused while a run runs).
#
# WARNING None of this is a safety function, and it adds none. A green run says the server judges and records what it is written to, against
# fixtures. The offset is the operator's ruler reading, and the server does not see the nozzle, the pocket or the ruler. The limit (0.50 mm) is
# an ASSUMPTION, not measured on this machine. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is
# no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing. Not verified here: Windows PowerShell 5.1, a real pocket, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_feeder_window.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_feeder_window.ps1)
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers this step reads and writes must not depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cycleFeederCount', 'headCfg', 'feederWindowLimitMm', 'feederWindowMaxOffsetMm'))))

$fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { Write-Output ("PASS " + $name) }
    else { Write-Output ("FAIL " + $name + $(if ($detail) { " (" + $detail + ")" } else { '' })); $script:fails++ }
}

# The temp folder of this test, and the feeders file the server's functions read (they read $feedersFile from this scope).
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("feederwindow-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$feedersFile = Join-Path $tmp 'feeders.json'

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

function Write-FeedersText([string]$text) { [System.IO.File]::WriteAllText($feedersFile, $text, (New-Object System.Text.UTF8Encoding($false))) }
function Read-FeedersText { if (Test-Path -LiteralPath $feedersFile) { return [System.IO.File]::ReadAllText($feedersFile, [System.Text.Encoding]::UTF8) } return '<absent>' }
function Get-FeederRec([int]$n) { $st = Get-FeedersFileState; if ($st.problem) { return $null }; return $st.data.feeders[[string]$n] }

# A feeder 3 taught at (100.5, 200.25) with a passing pitch test, as an older run of the server left it.
$taught = '{"version":1,"feeders":{"3":{"x_mm":100.5,"y_mm":200.25,"kind":"pneumatic","pitch_mm":4,"pitch_strokes":20,"pitch_measured_mm":80,"pitch_error_mm":0,"pitch_limit_mm":0.1,"pitch_ok":true,"pitch_at":"2026-10-24T10:00:00Z"}}}'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (1) the verdict"
Check ($feederWindowLimitMm -eq 0.5) 'the limit is 0.50 mm (an assumption, written with every result)' ([string]$feederWindowLimitMm)
$v = Get-FeederWindowVerdict '3' '0' '0'
Check ($v.valid -and $v.within -and $v.error_mm -eq 0 -and $v.nozzle -eq 3) 'a zero offset on nozzle 3 is within the limit' ("valid " + $v.valid + " error " + $v.error_mm)
$v = Get-FeederWindowVerdict '3' '0.5' '0'
Check ($v.valid -and $v.within -and $v.error_mm -eq 0.5) 'exactly the limit along X is within' ("error " + $v.error_mm)
$v = Get-FeederWindowVerdict '3' '0' '-0.5'
Check ($v.valid -and $v.within) 'exactly the limit along -Y is within'
$v = Get-FeederWindowVerdict '3' '0.3' '0.4'
Check ($v.valid -and $v.within -and $v.error_mm -eq 0.5) 'a radius of exactly 0.5, made of 0.3 and 0.4, is within' ("error " + $v.error_mm + " within " + $v.within)
$v = Get-FeederWindowVerdict '3' '0.5001' '0'
Check ($v.valid -and -not $v.within -and $v.error_mm -eq 0.5001) '0.5001 mm is not within the limit' ("error " + $v.error_mm + " within " + $v.within)
$v = Get-FeederWindowVerdict '1' '0.36' '0.36'
Check ($v.valid -and -not $v.within) 'a radius of 0.509 mm (0.36 and 0.36) is not within the limit' ("error " + $v.error_mm)
$v = Get-FeederWindowVerdict '8' '-0.3' '-0.4'
Check ($v.valid -and $v.within -and $v.dx_mm -eq -0.3 -and $v.dy_mm -eq -0.4) 'the signs are kept: dx -0.3 and dy -0.4 stay as read, the radius is 0.5' ("dx " + $v.dx_mm + " dy " + $v.dy_mm)
$v = Get-FeederWindowVerdict '2' '10' '-10'
Check ($v.valid -and -not $v.within -and $v.dx_mm -eq 10 -and $v.dy_mm -eq -10) 'the largest offsets (10 mm, -10 mm) are accepted, and far outside the limit' ("valid " + $v.valid + " " + $v.problem)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (2) refusals by name"
$cases = @(
    @('nozzle 0', '0', '0', '0'),
    @('nozzle above the fitted count (8)', '9', '0', '0'),
    @('nozzle not whole', '1.5', '0', '0'),
    @('nozzle empty', '', '0', '0'),
    @('nozzle a word', 'two', '0', '0'),
    @('dx above 10', '3', '10.01', '0'),
    @('dx below -10', '3', '-10.01', '0'),
    @('dx NaN', '3', 'NaN', '0'),
    @('dx empty', '3', '', '0'),
    @('dx with a comma', '3', '0,5', '0'),
    @('dx a word', '3', 'x', '0'),
    @('dy Infinity', '3', '0', 'Infinity'),
    @('dy beyond the range', '3', '0', '-10.5'),
    @('dy a number too large for the range', '3', '0', '1e400')
)
foreach ($c in $cases) {
    $r = Get-FeederWindowVerdict $c[1] $c[2] $c[3]
    Check ((-not $r.valid) -and ([string]$r.problem -ne '')) ('refused: ' + $c[0]) ("valid " + $r.valid + " problem '" + $r.problem + "'")
}

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (3) the record"
Write-FeedersText $taught
$script:journal = @()
$res = Invoke-FeederWindowRecord '3' '2' '0.3' '0.1'
Check ($res.ok) 'a check within the limit is accepted' ($res.text)
$rec = Get-FeederRec 3
Check ($null -ne $rec -and $rec.window_ok -eq $true -and $rec.window_nozzle -eq 2 -and $rec.window_dx_mm -eq 0.3 -and $rec.window_dy_mm -eq 0.1) 'the record holds the nozzle and the offset it was judged on' ($(if ($rec) { "ok " + $rec.window_ok + " nozzle " + $rec.window_nozzle } else { 'no record' }))
Check ($null -ne $rec -and [Math]::Abs([double]$rec.window_error_mm - [Math]::Sqrt(0.1)) -lt 1e-5 -and $rec.window_limit_mm -eq 0.5 -and ([string]$rec.window_at) -match '^\d{4}-\d{2}-\d{2}T') 'it holds the radius, the limit it was judged against and the time' ("error " + $rec.window_error_mm)
Check ($null -ne $rec -and $rec.window_x_mm -eq 100.5 -and $rec.window_y_mm -eq 200.25) 'it holds the feeder''s taught X and Y at that moment' ("x " + $rec.window_x_mm + " y " + $rec.window_y_mm)
# The time of the pitch test is the same instant after the round trip: the server writes a time in its round-trip form (ConvertTo-CycleStored).
Check ($null -ne $rec -and $rec.x_mm -eq 100.5 -and $rec.kind -eq 'pneumatic' -and $rec.pitch_ok -eq $true -and $rec.pitch_strokes -eq 20 -and ([string]$rec.pitch_at).StartsWith('2026-10-24T10:00:00')) 'every other field of the feeder is kept, the pitch test included'
Check (@($script:journal).Count -eq 1 -and $script:journal[0].data.what -eq 'feeder_window_check' -and $script:journal[0].data.within -eq $true -and $script:journal[0].data.nozzle -eq 2) 'the check is journaled once, as a feeder window check, with its nozzle and within' ("count " + @($script:journal).Count)

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (4) a failing check"
$script:journal = @()
$res = Invoke-FeederWindowRecord '3' '2' '1' '0'
$rec = Get-FeederRec 3
Check ($res.ok -and $rec.window_ok -eq $false -and $rec.window_error_mm -eq 1) 'a check 1 mm off is written as failing, with its radius' ("ok " + $rec.window_ok + " error " + $rec.window_error_mm)
Check (@($script:journal).Count -eq 1 -and $script:journal[0].data.within -eq $false) 'and journaled as outside the limit'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (5) a refused record writes nothing"
Write-FeedersText $taught
$before = Read-FeedersText
$script:journal = @()
$res = Invoke-FeederWindowRecord '3' '9' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_value') 'nozzle 9 (of 8) is refused as feeder_value' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'the file is byte for byte as it was after the refusal'
Check (@($script:journal).Count -eq 0) 'and no journal line is written'
$res = Invoke-FeederWindowRecord '3' '2' '11' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_value') 'dx 11 is refused as feeder_value' ($res.code)
$res = Invoke-FeederWindowRecord '81' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'feeder 81 is refused as feeder_id, before the file is read' ($res.code)
$res = Invoke-FeederWindowRecord '0' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'feeder 0 is refused as feeder_id' ($res.code)
$res = Invoke-FeederWindowRecord 'three' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_id') 'a feeder that is not a number is refused as feeder_id' ($res.code)
$res = Invoke-FeederWindowRecord '5' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_not_taught' -and ((Read-FeedersText) -ceq $before)) 'feeder 5, which has no record, is refused as feeder_not_taught, and the file is not changed' ($res.code)
Write-FeedersText '{"version":1,"feeders":{"3":{"kind":"pneumatic"}}}'
$before = Read-FeedersText
$res = Invoke-FeederWindowRecord '3' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeder_not_taught' -and ((Read-FeedersText) -ceq $before)) 'a feeder with no taught X and Y is refused as feeder_not_taught, and the file is not changed' ($res.code)
Check (@($script:journal).Count -eq 0) 'and no journal line is written for any of these refusals'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (6) an unreadable file"
Write-FeedersText '{"version":1,"feeders":{'
$before = Read-FeedersText
$res = Invoke-FeederWindowRecord '3' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeders_file') 'a torn feeders.json is refused as feeders_file, not replaced' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'and it is left byte for byte as it was'
Remove-Item -LiteralPath $feedersFile -Force
Write-FeedersText '{"version":1,"feeders":{}}'
Remove-Item -LiteralPath $feedersFile -Force
[System.IO.File]::WriteAllText($feedersFile + '.bak', $taught, (New-Object System.Text.UTF8Encoding($false)))
$res = Invoke-FeederWindowRecord '3' '2' '0' '0'
Check ((-not $res.ok) -and $res.code -eq 'feeders_file' -and -not (Test-Path -LiteralPath $feedersFile)) 'with no feeders.json but a .bak beside it, the server refuses and writes no defaults over it' ($res.code)
Remove-Item -LiteralPath ($feedersFile + '.bak') -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (7) the read-back and the write"
Write-FeedersText $taught
$before = Read-FeedersText
$script:forceReadBack = $true
$res = Invoke-FeederWindowRecord '3' '2' '0.3' '0.1'
$script:forceReadBack = $false
Check ((-not $res.ok) -and $res.code -eq 'readback_refused') 'a change the reader would refuse is refused as readback_refused' ($res.code)
Check ((Read-FeedersText) -ceq $before) 'and the file is byte for byte as it was'
$script:journal = @()
$script:forceSave = $true
$res = Invoke-FeederWindowRecord '3' '2' '0.3' '0.1'
$script:forceSave = $false
Check ((-not $res.ok) -and $res.code -eq 'feeders_write') 'a write that fails is refused as feeders_write' ($res.code)
Check ((Read-FeedersText) -ceq $before -and @($script:journal).Count -eq 0) 'the file is as it was, and no journal line is written'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (8) the record's shape"
$fresh = New-FeederRecord
$windowKeys = @('window_nozzle', 'window_dx_mm', 'window_dy_mm', 'window_error_mm', 'window_limit_mm', 'window_ok', 'window_x_mm', 'window_y_mm', 'window_at')
Check (@($windowKeys | Where-Object { $fresh.Keys -contains $_ -and $null -eq $fresh[$_] }).Count -eq 9) 'a new feeder record has the nine window fields, all empty'
Check ((Test-FeederRecordShape $fresh) -eq '') 'an empty record passes the shape check'
$ok = New-FeederRecord
$ok.window_nozzle = 2; $ok.window_dx_mm = 0.3; $ok.window_dy_mm = 0.1; $ok.window_error_mm = 0.3162; $ok.window_limit_mm = 0.5; $ok.window_ok = $true
$ok.window_x_mm = 100.5; $ok.window_y_mm = 200.25; $ok.window_at = '2026-10-25T10:00:00Z'
Check ((Test-FeederRecordShape $ok) -eq '') 'a checked record passes the shape check' (Test-FeederRecordShape $ok)
$bad = @(
    @('nozzle 0', 'window_nozzle', 0),
    @('nozzle 13', 'window_nozzle', 13),
    @('dx 11', 'window_dx_mm', 11),
    @('dy as a word', 'window_dy_mm', 'x'),
    @('error above 20', 'window_error_mm', 21),
    @('ok as a word', 'window_ok', 'true'),
    @('x as text', 'window_x_mm', '100'),
    @('at as a number', 'window_at', 5)
)
foreach ($b in $bad) {
    $r = New-FeederRecord; $r[$b[1]] = $b[2]
    Check ((Test-FeederRecordShape $r) -ne '') ('refused by shape: ' + $b[0]) (Test-FeederRecordShape $r)
}
Write-FeedersText '{"version":1,"feeders":{"5":{"x_mm":10,"y_mm":20,"kind":"pneumatic"}}}'
$st = Get-FeedersFileState
Check ($st.problem -eq '' -and $null -eq $st.data.feeders['5'].window_ok -and $null -eq $st.data.feeders['5'].window_x_mm) 'an older feeders.json with no window fields is read, and the feeder is never checked'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (9) the state of a check, and the tally"
Check ((Get-SetupWindowState $null) -eq 'never' -and (Get-SetupWindowState (New-FeederRecord)) -eq 'never') 'no record, or a record with no check, is never checked'
$r = New-FeederRecord; $r.x_mm = 100; $r.y_mm = 200; $r.window_ok = $true; $r.window_x_mm = 100; $r.window_y_mm = 200
Check ((Get-SetupWindowState $r) -eq 'ok') 'a check within the limit at the taught position is ok'
$r.window_ok = $false
Check ((Get-SetupWindowState $r) -eq 'failed') 'a check outside the limit at the taught position is failed'
$r.window_ok = 'true'
Check ((Get-SetupWindowState $r) -eq 'never') 'the word true is not a check'
$r.window_ok = $true; $r.x_mm = 101
Check ((Get-SetupWindowState $r) -eq 'stale') 'a feeder taught again (X moved) after its check is stale, and does not count'
$r.x_mm = 100; $r.y_mm = 200.5
Check ((Get-SetupWindowState $r) -eq 'stale') 'a feeder taught again (Y moved) after its check is stale'
$r.x_mm = 100; $r.y_mm = 200; $r.window_ok = $false; $r.window_x_mm = 99
Check ((Get-SetupWindowState $r) -eq 'stale') 'a failed check made at an older position is stale, not failed'
$r.window_x_mm = 100
$r.x_mm = $null
Check ((Get-SetupWindowState $r) -eq 'stale') 'a feeder with no taught position now is stale'
$recs = @{ 1 = (New-FeederRecord); 2 = (New-FeederRecord); 3 = (New-FeederRecord) }
$recs[1].x_mm = 100; $recs[1].y_mm = 200; $recs[1].window_ok = $true; $recs[1].window_x_mm = 100; $recs[1].window_y_mm = 200
$recs[2].x_mm = 100; $recs[2].y_mm = 200; $recs[2].window_ok = $true; $recs[2].window_x_mm = 100; $recs[2].window_y_mm = 199
$t = Get-SetupFeederTally @(1, 2, 3) $recs 'window'
Check ($t.good -eq 1 -and $t.total -eq 3 -and (($t.bad -join ',') -eq '2,3')) 'one current check of three: good 1, total 3, bad 2 and 3 (2 is stale, 3 was never checked)' ("good " + $t.good + " bad " + ($t.bad -join ','))
Check ((Get-SetupCountState 0 3) -eq 'missing' -and (Get-SetupCountState 1 3) -eq 'partial' -and (Get-SetupCountState 3 3) -eq 'done') 'the stage is missing with none, partial with some, done with all required'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (10) the route"
$srvText = $srv.server.text
$routeAt = $srvText.IndexOf('$urlPath -eq "/api/feeder/window"')
Check ($routeAt -gt 0) 'the route /api/feeder/window exists'
if ($routeAt -gt 0) {
    $block = $srvText.Substring($routeAt, [Math]::Min(700, $srvText.Length - $routeAt))
    Check ($block -match '-and \$method -eq "POST"') 'the route answers POST only'
    Check ($block -match 'Invoke-FeederWindowRecord \(\[string\]\$request\.QueryString\["id"\]\)' -and $block -match 'QueryString\["nozzle"\]' -and $block -match 'QueryString\["dx"\]' -and $block -match 'QueryString\["dy"\]') 'it passes the id, nozzle, dx and dy values to the record'
    Check ($block -match 'Send-Refusal \$cr\.text \$cr\.code' -and $block -match 'Send-Json \(Get-CycleAnswer \$cr\.message\)') 'a refusal is sent with its code, and a success answers the cycle view'
}
$roAt = $srvText.IndexOf('$readOnly = @(')
$roList = if ($roAt -gt 0) { $srvText.Substring($roAt, [Math]::Min(400, $srvText.Length - $roAt)) } else { '' }
Check ($roAt -gt 0 -and $roList -notmatch '/api/feeder/window') 'the record is not on the busy gate''s read-only list (refused while a run runs)'

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($fails -gt 0) { Write-Output ("FAILED: " + $fails); exit 1 }
Write-Output "ALL PASS"
