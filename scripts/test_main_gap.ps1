# Offline test of the server's main-thread gap measurement (head-backend design step S1, 2026-11-03): Note-MainAlive records the time since the
# previous lease point (the tick, Test-StopRequested, Wait-AxesIdle) into a ring buffer, and the end of the tick (Write-MainGapRow) writes one
# server.main_gap journal row a minute with the largest gap, p50, p99, p99.9 and the sample count. docs/HEAD-BACKEND.md section 7.2; the entry in
# docs/SAFETY-RESIDUALS.md (2026-11-03, step S1); docs/JOURNAL.md (the kind).
#
# It loads the REAL functions with scripts/lib/load_server.ps1 (every top-level function of webui-server.ps1 and cycle.ps1) and the REAL state
# assignment ($mainGap). Where a case needs a clock it patches the text of the one place each function reads the performance counter, and
# puts a fake clock there; every other line is the server's own. The journal is a recorder, and the senders (Send-Head-Udp, Send-Gantry-Udp,
# Zmc-Exec) are recorders that must stay empty. Nothing here sends a frame, moves a motor or touches a controller.
#
#   (1)  no state (what a test that loads every function but never runs the server's top level has): both functions do nothing, emit nothing
#        and do not throw;
#   (2)  the first call has no predecessor and records no gap; a clock that goes backwards records a gap of zero, never a negative one;
#   (3)  the numbers: for a series of gaps, the largest gap, p50, p99 and p99.9 (nearest rank), the sample count and kept, against values
#        computed in Python with the same rule: 1..1000, a series with a long tail, one gap, and a ring smaller than the series (the newest
#        gaps are kept, the largest stays exact), and the real 65536 ring over 70000 gaps;
#   (4)  one row a minute: none before 60 s, one at 60 s or later, with window_ms; the state is cleared by the row and the last call's time
#        is kept (a gap that straddles the boundary is counted in the new minute); a minute without a gap writes no row and starts the next;
#   (5)  the row: kind, subject, the message, the eight data fields, the number format under a culture that is not the invariant one;
#   (6)  Test-StopRequested: one call of Note-MainAlive per call, after the second stop door's check (a door STOP returns before it), and a
#        stand-in that throws, or no function at all, changes nothing in the answer;
#   (7)  Wait-AxesIdle: one call per pass, after its door check, and the same two stand-ins change nothing;
#   (8)  the tick: Note-MainAlive right after Update-BoardReports and before the other steps, Write-MainGapRow last of all, each in its own
#        guard; a throwing Note-MainAlive is swallowed, a throwing Write-MainGapRow is recorded as a tick fault 'main_gap' and keeps no other
#        step back, a throwing step does not keep the row writer back, and the tick emits nothing;
#   (9)  with the real functions and a fake clock, three ticks write one row, at the third, and nothing is sent to any board or the ZMC;
#   (10) static: exactly three calls of Note-MainAlive in both files, in Test-StopRequested, Wait-AxesIdle and Invoke-MachineTick, each the
#        exact guard line, at the positions of (6) to (8); exactly one call of Write-MainGapRow, in the tick, last; Note-MainAlive holds no
#        command at all and Write-MainGapRow only New-Object and Write-Journal; no token Windows PowerShell 5.1 cannot parse in the new code;
#        journal_store.py registers the kind, docs/JOURNAL.md names it and docs/SAFETY-RESIDUALS.md has the entry;
#   (11) INFO only: what the guarded call costs on the shell that runs this test.
#
# WARNING None of this is a safety function, and it adds none. A green run says the measurement computes and wires what it is written to,
# against fixtures and a fake clock. It does not say what the real gaps are: nothing has been measured on the machine, and the cost of a call
# is not measured on Windows PowerShell 5.1 x86 unless this test is run there. The measurement changes no behaviour and sends nothing. The
# standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
# controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking
# (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the head leg of a software stop reaches no
# device today; the effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_main_gap.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_main_gap.ps1)
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers in the row's message must not depend on it.
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR') } catch { Write-Output 'INFO the fa-IR culture is not available here, so the number format is checked under the current culture' }

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$stateText = Get-ServerAssignText $srv @('mainGap')
$noteReal = Get-ServerFunctionText $srv @('Note-MainAlive')
$rowReal = Get-ServerFunctionText $srv @('Write-MainGapRow')

$fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { Write-Output ("PASS " + $name) }
    else { Write-Output ("FAIL " + $name + $(if ($detail) { " (" + $detail + ")" } else { '' })); $script:fails++ }
}
function Test-Near($a, $b, [double]$tol = 0.006) { return ([Math]::Abs([double]$a - [double]$b) -le $tol) }

# ---------------------------------------------------------------------------------------------------------------------------------
# The fake clock: the one place each function reads the performance counter is replaced by Get-FakeTick. A tick is a microsecond here
# (msPerTick = 0.001 in the state the helpers make), so a gap of 42.5 ms is 42500 ticks.
$clockLit = '[System.Diagnostics.Stopwatch]::GetTimestamp()'
Check ([regex]::Matches($noteReal, [regex]::Escape($clockLit)).Count -eq 1) 'Note-MainAlive reads the performance counter in exactly one place'
Check ([regex]::Matches($rowReal, [regex]::Escape($clockLit)).Count -eq 1) 'Write-MainGapRow reads the performance counter in exactly one place'
$noteFake = $noteReal.Replace($clockLit, '(Get-FakeTick)')
$rowFake = $rowReal.Replace($clockLit, '(Get-FakeTick)')
$script:fakeTick = [long]0
$script:clockMs = 100000.0
function Get-FakeTick { return [long]$script:fakeTick }
. ([scriptblock]::Create($noteFake + "`n`n" + $rowFake))

# The recorder of the journal. It is defined after the server's own, so it replaces it.
$script:journal = @()
function Write-Journal { param($kind, $msg, $data = $null, $subj = '') $script:journal += ,@{ kind = $kind; msg = $msg; data = $data; subj = $subj } }
function Get-GapRows { return @($script:journal | Where-Object { $_.kind -eq 'server.main_gap' }) }

# Senders: recorders that must stay empty.
$script:sent = New-Object System.Collections.ArrayList
function Send-Head-Udp { [void]$script:sent.Add('head'); return $true }
function Send-Gantry-Udp { [void]$script:sent.Add('gantry'); return $true }
function Zmc-Exec { [void]$script:sent.Add('zmc'); return '' }

# A fresh state, made from the server's own assignment text, with the test clock's scale, a window and (when above 0) a smaller ring.
function New-GapState([double]$windowMs, [int]$cap) {
    $s = & ([scriptblock]::Create($stateText + "`n" + '$mainGap'))
    $s.msPerTick = 0.001
    $s.windowMs = $windowMs
    if ($cap -gt 0) { $s.cap = $cap }
    $script:mainGap = $s
    $script:journal = @()
    $script:clockMs = 100000.0
}
function Set-GapClock([double]$ms) { $script:fakeTick = [long][Math]::Round($ms * 1000.0) }
function Add-Gaps([double[]]$gaps) {
    foreach ($gp in $gaps) {
        $script:clockMs = $script:clockMs + $gp
        Set-GapClock $script:clockMs
        Note-MainAlive
    }
}
function Format-GapRow($row) { $d = $row.data; return ("samples=" + $d.samples + " kept=" + $d.kept + " max=" + $d.max_ms + " p50=" + $d.p50_ms + " p99=" + $d.p99_ms + " p999=" + $d.p999_ms) }
# One series through a window of zero: the first call and the window start, the gaps, then the close one millisecond later. Returns the rows.
function Invoke-GapCase([double[]]$gaps, [int]$cap) {
    New-GapState 0.0 $cap
    Set-GapClock $script:clockMs
    Note-MainAlive
    Write-MainGapRow
    Add-Gaps $gaps
    $script:clockMs = $script:clockMs + 1.0
    Set-GapClock $script:clockMs
    Write-MainGapRow
    return (Get-GapRows)
}

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (1) no state"
$script:mainGap = $null
$script:journal = @()
$threw = $false
try { $o1 = @(Note-MainAlive); $o2 = @(Write-MainGapRow) } catch { $threw = $true }
Check (-not $threw) 'without the state, neither function throws'
Check ((-not $threw) -and $o1.Count -eq 0 -and $o2.Count -eq 0) 'without the state, neither function emits anything'
Check (@(Get-GapRows).Count -eq 0) 'without the state, no row is written'
$st = & ([scriptblock]::Create($stateText + "`n" + '$mainGap'))
Check ($st.cap -eq 65536 -and $st.buf.Length -eq 65536 -and $st.windowMs -eq 60000.0 -and $st.last -eq -1 -and $st.since -eq -1 -and $st.n -eq 0) 'the server''s own state: a ring of 65536, a window of 60000 ms, nothing noted yet'
Check ($st.msPerTick -gt 0.0 -and $st.hiRes -is [bool]) 'the state carries the counter''s scale and whether it is high resolution'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (2) the first call, and a clock that goes backwards"
New-GapState 60000.0 0
Set-GapClock 5000.0
$o1 = @(Note-MainAlive)
Check ($script:mainGap.n -eq 0 -and $script:mainGap.last -eq 5000000 -and $o1.Count -eq 0) 'the first call records no gap, only the time'
Set-GapClock 4000.0
Note-MainAlive
Check ($script:mainGap.n -eq 1 -and $script:mainGap.maxMs -eq 0.0 -and $script:mainGap.buf[0] -eq 0.0) 'a clock that went backwards is recorded as a gap of zero, never a negative one'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (3) the numbers"
# Expected values: scratch Python mirror of the same rule (nearest rank, rank = ceil(kept x q), floor((kept x per-mille + 999) / 1000)).
$rows = @(Invoke-GapCase (1..1000) 0)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 1000 -and $d.kept -eq 1000 -and (Test-Near $d.max_ms 1000) -and (Test-Near $d.p50_ms 500) -and (Test-Near $d.p99_ms 990) -and (Test-Near $d.p999_ms 999)) 'gaps 1..1000 ms: samples 1000, largest 1000, p50 500, p99 990, p99.9 999' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))
$tail = New-Object 'System.Collections.Generic.List[double]'
for ($k = 0; $k -lt 990; $k++) { $tail.Add(10.0) }
for ($k = 0; $k -lt 9; $k++) { $tail.Add(20.0) }
$tail.Add(500.0)
$rows = @(Invoke-GapCase ($tail.ToArray()) 0)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 1000 -and (Test-Near $d.max_ms 500) -and (Test-Near $d.p50_ms 10) -and (Test-Near $d.p99_ms 10) -and (Test-Near $d.p999_ms 20)) '990 gaps of 10, 9 of 20 and one of 500: the largest is 500 and p99.9 is 20, so one slow gap is the maximum and nothing else' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))
$rows = @(Invoke-GapCase @(42.5) 0)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 1 -and $d.kept -eq 1 -and (Test-Near $d.max_ms 42.5) -and (Test-Near $d.p50_ms 42.5) -and (Test-Near $d.p99_ms 42.5) -and (Test-Near $d.p999_ms 42.5)) 'one gap of 42.5 ms: every figure is 42.5' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))
$rows = @(Invoke-GapCase (1..20) 8)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 20 -and $d.kept -eq 8 -and (Test-Near $d.max_ms 20) -and (Test-Near $d.p50_ms 16) -and (Test-Near $d.p99_ms 20) -and (Test-Near $d.p999_ms 20)) 'a ring of 8 over gaps 1..20: samples 20, kept 8 (the newest, 13..20), largest 20, p50 16' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))
$rows = @(Invoke-GapCase @(1000.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0) 4)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 10 -and $d.kept -eq 4 -and (Test-Near $d.max_ms 1000)) 'a largest gap that the ring has overwritten is still the largest: the maximum is exact when the percentiles are over the newest gaps' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))
# The real ring: 70000 gaps of (i mod 100) + 1 ms. Python mirror: samples 70000, kept 65536, largest 100, p50 51, p99 100, p99.9 100.
$cyc = New-Object 'double[]' 70000
for ($k = 0; $k -lt 70000; $k++) { $cyc[$k] = [double](($k % 100) + 1) }
$rows = @(Invoke-GapCase $cyc 0)
$d = $rows[0].data
Check ($rows.Count -eq 1 -and $d.samples -eq 70000 -and $d.kept -eq 65536 -and (Test-Near $d.max_ms 100) -and (Test-Near $d.p50_ms 51) -and (Test-Near $d.p99_ms 100) -and (Test-Near $d.p999_ms 100)) 'the real 65536 ring over 70000 gaps: samples 70000, kept 65536, largest 100, p50 51' ($(if ($rows.Count -eq 1) { Format-GapRow $rows[0] } else { "rows " + $rows.Count }))

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (4) one row a minute"
New-GapState 60000.0 0
$script:clockMs = 1000.0
Set-GapClock $script:clockMs
Note-MainAlive
Write-MainGapRow
Add-Gaps @(10.0, 20.0, 30.0)
Check ($script:clockMs -eq 1060.0 -and @(Get-GapRows).Count -eq 0) 'no row is written at the end of a pass inside the first second'
Set-GapClock 30000.0
Write-MainGapRow
Check (@(Get-GapRows).Count -eq 0) 'no row at 29 s into the window'
Set-GapClock 60999.0
Write-MainGapRow
Check (@(Get-GapRows).Count -eq 0) 'no row at 59.999 s into the window'
Set-GapClock 61001.0
Write-MainGapRow
$rows = @(Get-GapRows)
Check ($rows.Count -eq 1) 'one row at 60.001 s into the window' ("rows " + $rows.Count)
if ($rows.Count -eq 1) {
    $d = $rows[0].data
    Check ($d.samples -eq 3 -and $d.kept -eq 3 -and (Test-Near $d.max_ms 30) -and (Test-Near $d.p50_ms 20) -and (Test-Near $d.p99_ms 30) -and (Test-Near $d.p999_ms 30) -and (Test-Near $d.window_ms 60001 0.2)) 'the row carries the three gaps (10, 20, 30 ms) and the real length of the window' ((Format-GapRow $rows[0]) + " window=" + $d.window_ms)
}
Write-MainGapRow
Check (@(Get-GapRows).Count -eq 1) 'asked again at once, the tick writes no second row'
Check ($script:mainGap.n -eq 0 -and $script:mainGap.pos -eq 0 -and $script:mainGap.maxMs -eq 0.0 -and $script:mainGap.last -eq 1060000) 'the row cleared the count, the position and the largest gap, and kept the time of the last call'
Set-GapClock 70000.0
Note-MainAlive
Check ($script:mainGap.n -eq 1 -and (Test-Near $script:mainGap.maxMs 68940 0.01)) 'the gap that straddled the boundary (the last call before it, the first after) is counted in the new minute' ("n " + $script:mainGap.n + " max " + $script:mainGap.maxMs)
Set-GapClock 80000.0
Note-MainAlive
Set-GapClock 121000.0
Write-MainGapRow
Check (@(Get-GapRows).Count -eq 1) 'the second minute is not over at 59.999 s'
Set-GapClock 121002.0
Write-MainGapRow
$rows = @(Get-GapRows)
Check ($rows.Count -eq 2) 'the second minute writes the second row at 60.001 s' ("rows " + $rows.Count)
if ($rows.Count -eq 2) {
    $d = $rows[1].data
    Check ($d.samples -eq 2 -and (Test-Near $d.max_ms 68940 0.01) -and (Test-Near $d.p50_ms 10000) -and (Test-Near $d.p99_ms 68940 0.01)) 'the second row holds that minute''s two gaps only' (Format-GapRow $rows[1])
}
# A minute with no gap writes no row, and the next minute starts.
New-GapState 60000.0 0
Set-GapClock 1000.0
Write-MainGapRow
Set-GapClock 62000.0
Write-MainGapRow
Check (@(Get-GapRows).Count -eq 0 -and $script:mainGap.since -eq 62000000) 'a minute with no gap writes no row, and the next minute starts from there'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (5) the row"
$rows = @(Invoke-GapCase @(15.62, 15.62, 31.25, 912.34) 0)
Check ($rows.Count -eq 1) 'one row for the case' ("rows " + $rows.Count)
if ($rows.Count -eq 1) {
    $r = $rows[0]
    Check ($r.kind -eq 'server.main_gap' -and $r.subj -eq 'system') 'the row is of kind server.main_gap, subject system'
    $want = @('window_ms', 'samples', 'kept', 'max_ms', 'p50_ms', 'p99_ms', 'p999_ms', 'hi_res')
    $missing = @($want | Where-Object { -not $r.data.ContainsKey($_) })
    Check ($r.data.Count -eq 8 -and $missing.Count -eq 0) 'the data holds exactly the eight fields window_ms, samples, kept, max_ms, p50_ms, p99_ms, p999_ms and hi_res' ("fields " + $r.data.Count + ", missing " + ($missing -join ','))
    Check ($r.data.hi_res -is [bool] -and $r.data.hi_res -eq [bool]$script:mainGap.hiRes) 'hi_res says whether the counter is high resolution'
    Check ($r.msg -match '^Main thread gaps over the last \d+ s: largest 912\.34 ms, p50 15\.62 ms, p99 912\.34 ms, p99\.9 912\.34 ms \(4 samples\)\.$') 'the message is plain English with a dot as the decimal mark, whatever the culture' ([string]$r.msg + " [culture " + [System.Threading.Thread]::CurrentThread.CurrentCulture.Name + "]")
    Check ((Test-Near $r.data.max_ms 912.34) -and (Test-Near $r.data.p50_ms 15.62) -and (Test-Near $r.data.p99_ms 912.34)) 'the figures are rounded to 0.01 ms' (Format-GapRow $r)
}

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (6) Test-StopRequested"
$script:noteCalls = 0
$script:doorPolls = 0
$script:doorStopAt = 0
$script:readyRest = $null
function Note-MainAlive { $script:noteCalls = $script:noteCalls + 1 }
function Invoke-SentinelStopIfRequested { $script:doorPolls = $script:doorPolls + 1; return ($script:doorStopAt -gt 0 -and $script:doorPolls -ge $script:doorStopAt) }
$script:takeCalls = 0
function Take-OneCompletedRequest { $script:takeCalls = $script:takeCalls + 1; return $false }
$out = @(Test-StopRequested)
Check ($out.Count -eq 1 -and $out[0] -eq $false -and $script:noteCalls -eq 1) 'a poll with no STOP answers false and notes one lease point' ("answers " + $out.Count + ", notes " + $script:noteCalls)
for ($k = 0; $k -lt 9; $k++) { [void](Test-StopRequested) }
Check ($script:noteCalls -eq 10) 'ten polls note ten lease points' ("notes " + $script:noteCalls)
$script:noteCalls = 0; $script:doorPolls = 0; $script:doorStopAt = 1
$out = @(Test-StopRequested)
Check ($out.Count -eq 1 -and $out[0] -eq $true -and $script:noteCalls -eq 0) 'a STOP the second stop door took returns true before the lease point is noted' ("answers " + $out.Count + ", notes " + $script:noteCalls)
$script:doorStopAt = 0
function Note-MainAlive { $script:noteCalls = $script:noteCalls + 1; throw 'the measurement failed (a test stand-in)' }
$script:noteCalls = 0
$script:takeCalls = 0
$threw = $false
try { $out = @(Test-StopRequested) } catch { $threw = $true }
Check ((-not $threw) -and $out.Count -eq 1 -and $out[0] -eq $false -and $script:noteCalls -eq 1) 'a Note-MainAlive that throws is swallowed: the answer is the same, false' ("threw " + $threw)
Check ($script:takeCalls -eq 1) 'and the listener is still looked at after it (the code after the call runs)' ("listener looks " + $script:takeCalls)
Remove-Item -Path 'Function:\Note-MainAlive'
Check ($null -eq ${function:Note-MainAlive}) 'the test removed Note-MainAlive (the function drive finds none)'
$threw = $false
try { $out = @(Test-StopRequested) } catch { $threw = $true }
Check ((-not $threw) -and $out.Count -eq 1 -and $out[0] -eq $false) 'with no Note-MainAlive at all, Test-StopRequested still answers as before'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (7) Wait-AxesIdle"
$script:idleAfter = 4
$script:idlePolls = 0
function Test-AxesIdle { $script:idlePolls = $script:idlePolls + 1; return ($script:idlePolls -ge $script:idleAfter) }
function Note-MainAlive { $script:noteCalls = $script:noteCalls + 1 }
$script:noteCalls = 0; $script:doorPolls = 0; $script:doorStopAt = 0
$out = @(Wait-AxesIdle 5000)
Check ($out.Count -eq 1 -and $out[0] -eq $true -and $script:noteCalls -eq 4 -and $script:idlePolls -eq 4) 'four passes until the axes are idle: true, and one lease point noted per pass' ("answers " + $out.Count + ", notes " + $script:noteCalls + ", polls " + $script:idlePolls)
$script:noteCalls = 0; $script:doorPolls = 0; $script:doorStopAt = 2; $script:idlePolls = 0; $script:idleAfter = 1000
$out = @(Wait-AxesIdle 5000)
Check ($out.Count -eq 1 -and $out[0] -eq $false -and $script:noteCalls -eq 1 -and $script:idlePolls -eq 1) 'a STOP the door took on the second pass ends the wait with false, before that pass is noted' ("answers " + $out.Count + ", notes " + $script:noteCalls + ", polls " + $script:idlePolls)
$script:noteCalls = 0; $script:doorPolls = 0; $script:doorStopAt = 0; $script:idlePolls = 0; $script:idleAfter = 1000000
$out = @(Wait-AxesIdle 120)
Check ($out.Count -eq 1 -and $out[0] -eq $false -and $script:noteCalls -ge 1) 'a wait that runs out of time answers false, having noted its passes' ("answers " + $out.Count + ", notes " + $script:noteCalls)
function Note-MainAlive { $script:noteCalls = $script:noteCalls + 1; throw 'the measurement failed (a test stand-in)' }
$script:noteCalls = 0; $script:idlePolls = 0; $script:idleAfter = 2
$threw = $false
try { $out = @(Wait-AxesIdle 5000) } catch { $threw = $true }
Check ((-not $threw) -and $out.Count -eq 1 -and $out[0] -eq $true -and $script:noteCalls -eq 2) 'a Note-MainAlive that throws is swallowed: the wait still answers true when the axes are idle' ("threw " + $threw + ", notes " + $script:noteCalls)
Remove-Item -Path 'Function:\Note-MainAlive'
$script:idlePolls = 0; $script:idleAfter = 2
$threw = $false
try { $out = @(Wait-AxesIdle 5000) } catch { $threw = $true }
Check ((-not $threw) -and $out.Count -eq 1 -and $out[0] -eq $true) 'with no Note-MainAlive at all, Wait-AxesIdle still answers as before'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (8) the tick"
$script:order = New-Object System.Collections.ArrayList
$script:faults = New-Object System.Collections.ArrayList
$script:stepThrows = ''
$stepNames = @('Invoke-SentinelStopOutside', 'Write-StopSentinelRefusals', 'Set-StopDoorStatus', 'Update-HeadPing', 'Update-BoardLiveness', 'Invoke-GantryArrivalCheck', 'Invoke-Supervision', 'Update-RunPresence', 'Step-Run', 'Update-BoardReports')
foreach ($sn in $stepNames) {
    . ([scriptblock]::Create('function ' + $sn + ' { [void]$script:order.Add(''' + $sn + '''); if ($script:stepThrows -eq ''' + $sn + ''') { throw ''a step failed (a test stand-in)'' } }'))
}
function Write-TickFault($err, [string]$where) { [void]$script:faults.Add($where) }
function Write-JournalException($err, $route, $extra) { [void]$script:faults.Add('exception') }
function Note-MainAlive { [void]$script:order.Add('Note-MainAlive') }
function Write-MainGapRow { [void]$script:order.Add('Write-MainGapRow') }
function Get-TickIndex([string]$name) { return $script:order.IndexOf($name) }

$out = @(Invoke-MachineTick)
$o = @($script:order.ToArray())
Check ($out.Count -eq 0) 'the tick emits nothing'
Check (@($o | Where-Object { $_ -eq 'Note-MainAlive' }).Count -eq 1 -and @($o | Where-Object { $_ -eq 'Write-MainGapRow' }).Count -eq 1) 'the tick notes one lease point and writes the row once' ($o -join ' > ')
Check ((Get-TickIndex 'Update-BoardReports') -ge 0 -and (Get-TickIndex 'Note-MainAlive') -eq ((Get-TickIndex 'Update-BoardReports') + 1) -and (Get-TickIndex 'Invoke-SentinelStopOutside') -eq ((Get-TickIndex 'Note-MainAlive') + 1)) 'the lease point is right after Update-BoardReports and before the other steps' ($o -join ' > ')
Check ((Get-TickIndex 'Write-MainGapRow') -eq ($o.Count - 1) -and (Get-TickIndex 'Step-Run') -ge 0 -and (Get-TickIndex 'Step-Run') -lt (Get-TickIndex 'Write-MainGapRow')) 'the row writer is the last thing the tick does, after the run executor''s step' ($o -join ' > ')
$allThere = $true
foreach ($sn in $stepNames) { if ((Get-TickIndex $sn) -lt 0) { $allThere = $false } }
Check ($allThere -and $script:faults.Count -eq 0) 'every other step still runs, and nothing is recorded as a fault' ($o -join ' > ')

function Note-MainAlive { [void]$script:order.Add('Note-MainAlive'); throw 'the measurement failed (a test stand-in)' }
$script:order.Clear(); $script:faults.Clear()
$threw = $false
try { $out = @(Invoke-MachineTick) } catch { $threw = $true }
$o = @($script:order.ToArray())
Check ((-not $threw) -and $out.Count -eq 0 -and (Get-TickIndex 'Step-Run') -ge 0 -and (Get-TickIndex 'Write-MainGapRow') -eq ($o.Count - 1) -and $script:faults.Count -eq 0) 'a Note-MainAlive that throws is swallowed in the tick: every step and the row writer still run, and no fault is recorded' ($o -join ' > ')
function Note-MainAlive { [void]$script:order.Add('Note-MainAlive') }

function Write-MainGapRow { [void]$script:order.Add('Write-MainGapRow'); throw 'the row writer failed (a test stand-in)' }
$script:order.Clear(); $script:faults.Clear()
$threw = $false
try { $out = @(Invoke-MachineTick) } catch { $threw = $true }
$o = @($script:order.ToArray())
Check ((-not $threw) -and $out.Count -eq 0 -and $script:faults.Count -eq 1 -and $script:faults[0] -eq 'main_gap' -and (Get-TickIndex 'Step-Run') -ge 0) 'a row writer that throws is recorded as the tick fault main_gap, and keeps no other step back' ("faults " + ($script:faults.ToArray() -join ','))
function Write-MainGapRow { [void]$script:order.Add('Write-MainGapRow') }

$script:order.Clear(); $script:faults.Clear()
$script:stepThrows = 'Step-Run'
$threw = $false
try { $out = @(Invoke-MachineTick) } catch { $threw = $true }
$o = @($script:order.ToArray())
Check ((-not $threw) -and $script:faults.Count -eq 1 -and $script:faults[0] -eq 'run_step' -and (Get-TickIndex 'Write-MainGapRow') -eq ($o.Count - 1)) 'a step that throws does not keep the row writer back' ("faults " + ($script:faults.ToArray() -join ',') + "; " + ($o -join ' > '))
$script:stepThrows = ''

Remove-Item -Path 'Function:\Write-MainGapRow'
$script:order.Clear(); $script:faults.Clear()
$threw = $false
try { $out = @(Invoke-MachineTick) } catch { $threw = $true }
Check ((-not $threw) -and $script:faults.Count -eq 0 -and (Get-TickIndex 'Step-Run') -ge 0) 'with no Write-MainGapRow at all, the tick still runs every step'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (9) the real functions and a fake clock, through the real tick"
. ([scriptblock]::Create($noteFake + "`n`n" + $rowFake))
New-GapState 60000.0 0
$script:sent.Clear()
$script:order.Clear(); $script:faults.Clear()
Set-GapClock 1000.0
[void](Invoke-MachineTick)
Set-GapClock 31000.0
[void](Invoke-MachineTick)
Check (@(Get-GapRows).Count -eq 0) 'two ticks 30 s apart write no row'
Set-GapClock 61001.0
[void](Invoke-MachineTick)
$rows = @(Get-GapRows)
Check ($rows.Count -eq 1) 'the third tick, 60.001 s after the first, writes the row' ("rows " + $rows.Count)
if ($rows.Count -eq 1) {
    $d = $rows[0].data
    Check ($d.samples -eq 2 -and (Test-Near $d.max_ms 30001 0.01) -and (Test-Near $d.p50_ms 30000 0.01) -and (Test-Near $d.p99_ms 30001 0.01) -and $rows[0].subj -eq 'system') 'the row holds the two gaps between the three ticks' (Format-GapRow $rows[0])
}
Check ($script:sent.Count -eq 0) 'nothing was sent to the head board, the gantry board or the ZMC' ("sent " + ($script:sent.ToArray() -join ','))
Check ($script:faults.Count -eq 0) 'and the tick recorded no fault'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (10) static"
$tokensS = $null; $errsS = $null
$astS = [System.Management.Automation.Language.Parser]::ParseInput($srv.server.text, [ref]$tokensS, [ref]$errsS)
$tokensC = $null; $errsC = $null
$astC = [System.Management.Automation.Language.Parser]::ParseInput($srv.cycle.text, [ref]$tokensC, [ref]$errsC)
function Find-Text([string]$text, [string]$what) { return $text.IndexOf($what, [System.StringComparison]::Ordinal) }
function Get-TopFunctions($srvFile) { return @($srvFile.top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] }) }
$topS = Get-TopFunctions $srv.server
$topC = Get-TopFunctions $srv.cycle
function Get-OwnerName($funcs, [int]$offset) {
    foreach ($f in $funcs) { if ($offset -ge $f.Extent.StartOffset -and $offset -lt $f.Extent.EndOffset) { return [string]$f.Name } }
    return '(top level)'
}
function Get-CallOwners([string]$name) {
    $owners = New-Object System.Collections.ArrayList
    foreach ($pair in @(@($tokensS, $topS), @($tokensC, $topC))) {
        foreach ($t in $pair[0]) {
            if ($t.Text -ne $name -or $t.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment) { continue }
            $o = Get-OwnerName $pair[1] $t.Extent.StartOffset
            if ($o -eq $name) { continue }   # the function's own name in its definition
            [void]$owners.Add($o)
        }
    }
    return @($owners.ToArray())
}
$noteOwners = Get-CallOwners 'Note-MainAlive'
Check ((($noteOwners | Sort-Object) -join ',') -eq 'Invoke-MachineTick,Test-StopRequested,Wait-AxesIdle') 'Note-MainAlive is called in exactly three places: the tick, Test-StopRequested and Wait-AxesIdle (none of the other waits has a call of its own)' ($noteOwners -join ',')
$rowOwners = Get-CallOwners 'Write-MainGapRow'
Check (($rowOwners -join ',') -eq 'Invoke-MachineTick') 'Write-MainGapRow is called in exactly one place: the tick' ($rowOwners -join ',')

$guard = 'if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } }'
$rowLine = 'try { if ($null -ne ${function:Write-MainGapRow}) { Write-MainGapRow } } catch { Write-TickFault $_ "main_gap" }'
$tText = Get-ServerFunctionText $srv @('Test-StopRequested')
$wText = Get-ServerFunctionText $srv @('Wait-AxesIdle')
$kText = Get-ServerFunctionText $srv @('Invoke-MachineTick')
foreach ($pair in @(@('Test-StopRequested', $tText), @('Wait-AxesIdle', $wText), @('Invoke-MachineTick', $kText))) {
    Check ([regex]::Matches($pair[1], [regex]::Escape($guard)).Count -eq 1) ($pair[0] + ' carries the guard line exactly once, in the exact form') 
}
$iDoor = Find-Text $tText 'Invoke-SentinelStopIfRequested)) { return $true }'
$iNote = Find-Text $tText $guard
$iTake = Find-Text $tText '[void](Take-OneCompletedRequest)'
Check ($iDoor -ge 0 -and $iNote -gt $iDoor -and $iTake -gt $iNote) 'in Test-StopRequested the call is after the second stop door''s check and before the listener is looked at'
$iDoor = Find-Text $wText 'Invoke-SentinelStopIfRequested)) { return $false }'
$iNote = Find-Text $wText $guard
$iIdle = Find-Text $wText 'if (Test-AxesIdle)'
Check ($iDoor -ge 0 -and $iNote -gt $iDoor -and $iIdle -gt $iNote) 'in Wait-AxesIdle the call is after the door check and before the idle test'
$m = [regex]::Match($kText, '(?m)^\s*Update-BoardReports\s*$')
$iBoard = $m.Index
$iNote = Find-Text $kText $guard
$iSent = Find-Text $kText 'try { Invoke-SentinelStopOutside }'
Check ($m.Success -and $iNote -gt $iBoard -and $iSent -gt $iNote) 'in the tick the call is after the Update-BoardReports step and before the first step that follows it'
$iStep = Find-Text $kText 'try { if ($null -ne ${function:Step-Run}) { Step-Run } }'
$iRow = Find-Text $kText $rowLine
Check ($iStep -ge 0 -and $iRow -gt $iStep) 'in the tick the row writer follows the run executor''s step, in a block of its own that records its failure as the tick fault main_gap'
$after = ''
if ($iRow -ge 0) { $after = $kText.Substring($iRow + $rowLine.Length) }
Check ($iRow -ge 0 -and $after -notmatch 'Write-TickFault' -and $after -notmatch 'Step-Run' -and $after -notmatch 'Invoke-' -and $after -notmatch 'Update-') 'and nothing but the tick''s own closing follows it: the row writer is the last step'
Check ($tText -notmatch 'Write-MainGapRow' -and $wText -notmatch 'Write-MainGapRow') 'neither stop poll writes a row: the sort and the journal call are never inside one'

$fnMap = Get-ServerFunctionAsts $srv
function Get-CommandNames($fnAst) {
    return @($fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [string]$_.GetCommandName() })
}
$noteCmds = @(Get-CommandNames ($fnMap['Note-MainAlive'].ast))
Check ($noteCmds.Count -eq 0) 'Note-MainAlive holds no command at all, so it cannot send, sort or write anything' ($noteCmds -join ',')
$rowCmds = @(Get-CommandNames ($fnMap['Write-MainGapRow'].ast))
$extra = @($rowCmds | Where-Object { @('New-Object', 'Write-Journal') -notcontains $_ })
Check ($extra.Count -eq 0 -and @($rowCmds | Where-Object { $_ -eq 'Write-Journal' }).Count -eq 1) 'Write-MainGapRow holds only New-Object and one Write-Journal: no Send-, no Zmc-Exec' ($rowCmds -join ',')

# What Windows PowerShell 5.1 cannot parse, in the new code, comments left out.
$codeLines = @(($stateText + "`n" + $noteReal + "`n" + $rowReal) -split "`n" | Where-Object { -not $_.TrimStart().StartsWith('#') })
$codeText = $codeLines -join "`n"
$bad = @()
foreach ($pat in @('\?\?', '\?\.', '&&', '\|\|', '-AsHashtable', '-Parallel', 'Join-String', '\)\s*\?\s')) { if ($codeText -match $pat) { $bad += $pat } }
Check ($bad.Count -eq 0) 'the new code has no ternary, ??, ?., &&, ||, -AsHashtable, -Parallel or Join-String (Windows PowerShell 5.1 cannot parse them)' ($bad -join ' ')

$root = Split-Path -Parent $srv.server.path
$jsText = [System.IO.File]::ReadAllText((Join-Path $root 'journal_store.py'), [System.Text.Encoding]::UTF8)
Check ($jsText.Contains('("server.main_gap", "system", "info",')) 'journal_store.py registers the kind server.main_gap (system, info)'
$docText = [System.IO.File]::ReadAllText((Join-Path $root 'docs/JOURNAL.md'), [System.Text.Encoding]::UTF8)
Check ($docText.Contains('`server.main_gap`')) 'docs/JOURNAL.md names the kind'
$srText = [System.IO.File]::ReadAllText((Join-Path $root 'docs/SAFETY-RESIDUALS.md'), [System.Text.Encoding]::UTF8)
Check ($srText -match '(?m)^## 2026-11-03 \(software, nothing fitted\) - step S1: ') 'docs/SAFETY-RESIDUALS.md has the entry for this step (docs first)'

# ---------------------------------------------------------------------------------------------------------------------------------
Write-Output "== (11) the cost of the guarded call (information only)"
. ([scriptblock]::Create($noteReal + "`n`n" + $rowReal))
$script:mainGap = & ([scriptblock]::Create($stateText + "`n" + '$mainGap'))
$calls = 20000
$sw = [System.Diagnostics.Stopwatch]::StartNew()
for ($k = 0; $k -lt $calls; $k++) { if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } } }
$sw.Stop()
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$perCall = $sw.Elapsed.TotalMilliseconds * 1000.0 / $calls
Write-Output ("INFO the guarded call cost " + $perCall.ToString('0.0', $inv) + " us a call on this shell (" + $PSVersionTable.PSEdition + " " + $PSVersionTable.PSVersion + "), counter high resolution: " + $script:mainGap.hiRes + ". NOT measured on Windows PowerShell 5.1 x86 unless this ran there.")
Check ($script:mainGap.n -eq ($calls - 1)) 'the real functions, on the real counter, noted every call but the first' ("noted " + $script:mainGap.n)

if ($fails -gt 0) { Write-Output ("FAILED: " + $fails); exit 1 }
Write-Output "ALL PASS"
