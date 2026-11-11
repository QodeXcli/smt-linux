# Offline test of the head PLC stop leg in the stop core, the homing stop and the second stop door (docs/HEAD-BACKEND.md section 6.2,
# step S6). It reads webui-server.ps1 by its syntax tree and runs the functions it needs against stubs for the journal and the stop core's
# frames. It also runs the leg for real against head-plc/host/mock_plc_serve.py on 127.0.0.1, to show the legs of one software stop reach
# two of three once the PLC has acknowledged STOP_REQ and the ZMC's return codes are 0.
#
#   pwsh -NoProfile -File scripts/test_head_plc_stop_core.ps1                                    (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_stop_core.ps1  (the machine PC, 5.1)
#
# Nothing reaches a machine. The only socket is to 127.0.0.1, to the mock PLC this test starts. No ZMC, no board and no real PLC is
# contacted, and no motion is commanded. The test writes one temporary head-backend.json under the system temp folder and removes it.
#
# Cases. (1) The static call graph: Invoke-Stop and Stop-HomingSearch each fire the head PLC leg once, after Set-StopHalts and before any
# board or ZMC call, and neither calls Test-StopRequested. (2) Invoke-StopHeadPlcFire records a fire under plc-sim and under plc-bench, the two
# modes the stop leg is gated on (combined review fix, report item g1-7): under vendor-udp, plc-t13, plc-machine and a refused latch that
# replaced no PLC mode it records nothing, and with no leg started it records a NOT_SENT with the start's reason; a refused latch that
# replaced plc-sim or plc-bench still fires. (3) New-StopLegs reads SENT, COALESCED and NOT_SENT from the record, under each of the two modes
# and under a latch that replaced either; a fire with no verdict is never counted as acknowledged; plc-t13 and plc-machine read as not fired.
# (4) The PLC software-stop text is built from the legs: it names the head leg's state, the unsent gantry frames, the ZMC clause and the 106r
# warning word for word, and it lists an unsent head write in the journal. (5) Under vendor-udp the text is the vendor statement, unchanged.
# (6) Against the mock PLC, under plc-sim and under plc-bench: the legs reach 2 of 3 after the tick's verdict update, and a verdict is taken
# once. (7) The tick's link step (Update-HeadPlcLink) runs under the two PLC modes and under no other, and so does Test-GantryTokenMode.
# (8) A static pin: every function of webui-server.ps1 and headplc.ps1 names 'plc-sim' and 'plc-bench' the same number of times (the one
# exception, a loopback rule that belongs to plc-sim alone, is named), and so do the top-level statements together. (9) Mutants: plc-bench
# dropped from each gate of the stop leg, one at a time, in a copy of that function's text; the case that runs it under plc-bench must fail
# (the cases of (2) to (4), (6) and (7) are the same functions that (9) runs again).
#
# WARNING: this is not a safety function. ACKNOWLEDGED means that the PLC latched STOP_REQ and consumed it. It does not show that any axis
# stopped (residual 11 of docs/HEAD-BACKEND.md). The standing residuals hold: the E-stop is single-channel and needs a person, and it is the
# only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive
# enforces a travel limit; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
#
# This file does not name the stop leg's type by its static name. It takes the name from headplc.ps1, as webui-server.ps1 does, and test (9)
# of test_head_plc_stop_leg.ps1 checks that no other .ps1 file names it.

param([string]$Server = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}

# ---- (1) the call graph of the stop core, from the server's syntax tree ----
$parseTokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$parseTokens, [ref]$parseErrors)
$parseErrCount = 0
if ($null -ne $parseErrors) { $parseErrCount = @($parseErrors).Count }
$top = @($ast.EndBlock.Statements)
Check ($parseErrCount -eq 0) ('webui-server.ps1 parses with no error (errors ' + $parseErrCount + ')')

function Get-TopFn([string]$name) {
    return @($top | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $name) })
}
function Get-CallOffsets($fnAst, [string]$name) {
    $hits = @($fnAst.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst]) -and ([string]$n.GetCommandName() -ceq $name) }, $true))
    return @($hits | ForEach-Object { [int]$_.Extent.StartOffset })
}

$invokeStopFns = @(Get-TopFn 'Invoke-Stop')
$homingFns = @(Get-TopFn 'Stop-HomingSearch')
Check (($invokeStopFns.Count -eq 1) -and ($homingFns.Count -eq 1)) 'webui-server.ps1 defines Invoke-Stop and Stop-HomingSearch once each'
if (($invokeStopFns.Count -eq 1) -and ($homingFns.Count -eq 1)) {
    foreach ($pair in @(@('Invoke-Stop', $invokeStopFns[0]), @('Stop-HomingSearch', $homingFns[0]))) {
        $fnName = [string]$pair[0]
        $fnAst = $pair[1]
        $fires = @(Get-CallOffsets $fnAst 'Invoke-StopHeadPlcFire')
        $sets = @(Get-CallOffsets $fnAst 'Set-StopHalts')
        $sends = @(Get-CallOffsets $fnAst 'Send-StopBoardFrames') + @(Get-CallOffsets $fnAst 'Send-StopRapid') + @(Get-CallOffsets $fnAst 'Disable-Drives')
        $firstSend = -1
        foreach ($o in $sends) { if (($firstSend -lt 0) -or ($o -lt $firstSend)) { $firstSend = $o } }
        $firstSet = -1
        foreach ($o in $sets) { if (($firstSet -lt 0) -or ($o -lt $firstSet)) { $firstSet = $o } }
        $fireAt = -1
        if ($fires.Count -ge 1) { $fireAt = $fires[0] }
        Check (($fires.Count -ge 1) -and ($firstSet -ge 0) -and ($firstSet -lt $fireAt) -and ($fireAt -lt $firstSend)) ($fnName + ': the head PLC fire comes after Set-StopHalts and before any board or ZMC call (fires ' + $fires.Count + ', positions ' + $firstSet + ', ' + $fireAt + ', ' + $firstSend + ')')
        Check ((@(Get-CallOffsets $fnAst 'Test-StopRequested')).Count -eq 0) ($fnName + ': makes no Test-StopRequested call, and requests no gantry token')
    }
}

# ---- load the functions the cases run, from the server, and the leg's own functions from headplc.ps1 ----
$wanted = @('New-StopLegs', 'Get-StopLegsSummary', 'Get-StopLegWord', 'Get-StopZmcCallText', 'Invoke-StopHeadPlcFire', 'Invoke-SoftwareStop', 'Update-HeadPlcLink', 'Test-GantryTokenMode')
$loadFns = @()
foreach ($w in $wanted) { $loadFns += @(Get-TopFn $w) }
Check ($loadFns.Count -eq $wanted.Count) ('the server defines the ' + $wanted.Count + ' functions this test runs (found ' + $loadFns.Count + ')')
. ([scriptblock]::Create((@($loadFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))
. (Join-Path $Root 'headplc.ps1')

# The stop core's neighbours, stubbed: the journal, the machine state and the stop itself (Invoke-SoftwareStop reads the stop's frames and legs).
$script:journalCalls = New-Object System.Collections.ArrayList
$script:journalRoute = '/api/stop'
$script:journalReq = [long]1
$script:journalStopReq = $null
$script:stubStop = $null
$controllerConnected = $false
$machineState = @{ homing_active = $true; last = '' }
function Write-Journal([string]$kind, [string]$msg = '', $data = $null, [string]$subj = '') {
    [void]$script:journalCalls.Add(@{ kind = $kind; msg = $msg; data = $data })
}
function Invoke-Stop([string]$reason, [string]$cause = 'other', [string]$via = '') {
    $script:lastStop = $script:stubStop
}

function New-TestRecord {
    return @{ t0 = [double]0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null; zmc = @{ rapid = $null; wdog = $null } }
}
function Add-TestFrame($rec, [string]$f, $ok) {
    [void]$rec.frames.Add(@{ f = $f; ms = [double]0; ok = $ok })
}
# A record of one software stop: the ZMC's two calls returned 0, the gantry's first cancel did not leave this PC, and the head leg's fire is $headOutcome.
function New-PlcRecord([string]$headOutcome) {
    $rec = New-TestRecord
    $rec['zmc']['rapid'] = @{ rc = 0 }
    $rec['zmc']['wdog'] = @{ rc = 0 }
    Add-TestFrame $rec '013k gantry' $false
    Add-TestFrame $rec '101n gantry' $true
    Add-TestFrame $rec 'RAPIDSTOP(2)' $true
    Add-TestFrame $rec 'WDOG=0' $true
    $why = ''
    if ($headOutcome -ceq 'NOT_SENT') { $why = 'the STOP_REQ write did not leave this PC' }
    $rec['head_plc'] = @{ outcome = $headOutcome; seq = 1; why = $why }
    return $rec
}

# ---- results: the cases of (2) to (4) and (6) are functions of the backend, so that plc-sim and plc-bench run the very same cases, and so that (9) can run
# them again on a copy of the server's text with plc-bench dropped from one gate (combined review fix, report item g1-7, docs/SAFETY-RESIDUALS.md, 2026-11-05,
# "combined review fixes: tests"). A result is @{ ok; name }. ----
function New-Res([bool]$ok, [string]$name) { return @{ ok = $ok; name = $name } }
function Show-Res([string]$label, $results) { foreach ($x in @($results)) { Check ([bool]$x.ok) ($label + ': ' + [string]$x.name) } }
function Get-BadCount($results) {
    $n = 0
    foreach ($x in @($results)) { if (-not [bool]$x.ok) { $n = $n + 1 } }
    return $n
}

# The frames of a software stop that reached the PLC leg: the head PLC write is not a frame, so the record's frames are the gantry's and the ZMC's.
$framesPlc = @((New-PlcRecord 'SENT').frames)
$framesPlc += @{ f = '106r head'; ok = $null; na = $true; ms = [double]0 }
function Invoke-SoftwareStopCase([string]$backend, $frames, $legs) {
    $script:headBackend = $backend
    $script:journalCalls.Clear()
    $script:stubStop = @{ frames = @($frames); legs = $legs }
    $machineState.last = ''
    Invoke-SoftwareStop 'test' '/api/stop' 'software_stop'
    $data = $null
    foreach ($j in @($script:journalCalls)) { if ($j.kind -ceq 'stop.software') { $data = $j.data } }
    return @{ last = [string]$machineState.last; data = $data }
}

# ---- (2), (3) and (4) for one PLC mode: the fire with no leg started, the legs read from the record, the software stop's console text and journal row ----
function Get-StopPathResults([string]$mode) {
    $res = New-Object System.Collections.ArrayList
    $script:headBackendPre = $null
    $script:headBackend = $mode
    $script:headPlcStopType = ''
    $script:headPlcStopWhy = 'stub: the leg was not started'
    $r7 = New-TestRecord
    Invoke-StopHeadPlcFire $r7 'main'
    [void]$res.Add((New-Res (($r7['head_plc'].outcome -ceq 'NOT_SENT') -and ($r7['head_plc'].why -ceq 'stub: the leg was not started')) 'with no leg started the fire is recorded as NOT_SENT, with the reason the start left'))

    $L1 = New-StopLegs (New-TestRecord)
    [void]$res.Add((New-Res (($L1.head.st -ceq 'NOT SENT') -and ($L1.head.why -like '*not wired yet*pending decision 16*')) 'with no fire recorded the head leg is NOT SENT, and says it is not wired yet'))
    $r2 = New-TestRecord
    $r2['head_plc'] = @{ outcome = 'SENT'; seq = 3; why = '' }
    $L2 = New-StopLegs $r2
    [void]$res.Add((New-Res (($L2.head.st -ceq 'SENT NOT CONFIRMED') -and (-not $L2.head.coalesced) -and (@($L2.head.unsent).Count -eq 0)) 'SENT: the head leg is SENT NOT CONFIRMED, not coalesced, nothing unsent'))
    $r3 = New-TestRecord
    $r3['head_plc'] = @{ outcome = 'COALESCED'; seq = 4; why = '' }
    $L3 = New-StopLegs $r3
    [void]$res.Add((New-Res (($L3.head.st -ceq 'SENT NOT CONFIRMED') -and $L3.head.coalesced) 'COALESCED: the head leg is SENT NOT CONFIRMED and says it is coalesced'))
    $L4 = New-StopLegs (New-PlcRecord 'NOT_SENT')
    [void]$res.Add((New-Res (($L4.head.st -ceq 'NOT SENT') -and (@($L4.head.unsent) -contains 'STOP_REQ head PLC') -and ($L4.head.why -like '*did not leave this PC*')) 'NOT_SENT: the head leg is NOT SENT, and its write is listed as unsent'))
    [void]$res.Add((New-Res ($L2.acknowledged -eq 0) 'a head leg with a fire and no verdict yet is not counted as acknowledged'))

    $c1 = Invoke-SoftwareStopCase $mode $framesPlc (New-StopLegs (New-PlcRecord 'SENT'))
    [void]$res.Add((New-Res ($c1.last.StartsWith('SOFTWARE STOP (head PLC): the head PLC leg is SENT NOT CONFIRMED. ')) 'the PLC text names the head PLC leg and its state'))
    [void]$res.Add((New-Res ($c1.last.Contains('NOT SENT (this PC could not send them): 013k gantry. ')) 'the PLC text names the gantry frame that did not leave'))
    [void]$res.Add((New-Res ($c1.last.Contains('RAPIDSTOP(2) and WDOG=0 went to the ZMC. ')) 'the PLC text keeps the ZMC clause'))
    [void]$res.Add((New-Res ($c1.last.EndsWith('WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.')) 'the PLC text ends with the 106r warning, word for word'))
    [void]$res.Add((New-Res (-not $c1.last.Contains('106r head')) 'the PLC text does not name the vendor head frame'))
    [void]$res.Add((New-Res (($c1.data.frames_not_sent -join ',') -ceq '013k gantry') 'a head PLC write that left is not listed as unsent; the gantry frame that did not leave is'))
    $c2 = Invoke-SoftwareStopCase $mode $framesPlc (New-StopLegs (New-PlcRecord 'NOT_SENT'))
    [void]$res.Add((New-Res ($c2.last.StartsWith('SOFTWARE STOP (head PLC): the head PLC leg is NOT SENT. ')) 'the PLC text says NOT SENT when the head write did not leave'))
    [void]$res.Add((New-Res (($c2.data.frames_not_sent -contains 'STOP_REQ head PLC') -and ($c2.data.head_plc_leg -ceq 'NOT SENT')) 'the journal lists the head PLC write among frames_not_sent when it did not leave'))
    $script:headBackend = 'vendor-udp'
    return $res
}

# ---- (2) and (3) for every backend that is not one of the two PLC modes: nothing is recorded, and the legs say the head leg was not fired ----
function Get-NothingResults {
    $res = New-Object System.Collections.ArrayList
    foreach ($b in @('vendor-udp', 'plc-t13', 'plc-machine', '')) {
        $script:headBackendPre = $null
        $script:headBackend = $b
        $rr = New-TestRecord
        Invoke-StopHeadPlcFire $rr 'main'
        [void]$res.Add((New-Res (-not $rr.ContainsKey('head_plc')) ('backend "' + $b + '": a stop records no head PLC fire')))
    }
    foreach ($pre in @($null, '', 'vendor-udp', 'plc-t13')) {
        $script:headBackend = 'refused'
        $script:headBackendPre = $pre
        $rr = New-TestRecord
        Invoke-StopHeadPlcFire $rr 'main'
        [void]$res.Add((New-Res (-not $rr.ContainsKey('head_plc')) ('refused (replaced "' + [string]$pre + '"): a stop records no head PLC fire')))
    }
    foreach ($pre in @('plc-sim', 'plc-bench')) {
        $script:headBackend = 'refused'
        $script:headBackendPre = $pre
        $script:headPlcStopType = ''
        $script:headPlcStopWhy = 'stub: the leg was not started'
        $rr = New-TestRecord
        Invoke-StopHeadPlcFire $rr 'main'
        [void]$res.Add((New-Res (($rr.ContainsKey('head_plc')) -and ($rr['head_plc'].outcome -ceq 'NOT_SENT') -and ($rr['head_plc'].why -ceq 'stub: the leg was not started')) ('refused (replaced ' + $pre + '): the stop still fires the leg it had open, and records it')))
        $rf = New-TestRecord
        $rf['head_plc'] = @{ outcome = 'SENT'; seq = 5; why = '' }
        $Lr = New-StopLegs $rf
        [void]$res.Add((New-Res ($Lr.head.st -ceq 'SENT NOT CONFIRMED') ('refused (replaced ' + $pre + '): the legs read the fire as a fire')))
    }
    foreach ($b in @('plc-t13', 'plc-machine')) {
        $script:headBackendPre = $null
        $script:headBackend = $b
        $Lb = New-StopLegs (New-TestRecord)
        [void]$res.Add((New-Res (($Lb.head.st -ceq 'NOT SENT') -and ($Lb.head.why -like ('*not fired under ' + $b + '*'))) ($b + ': the head leg is NOT SENT and says that no leg is fired under ' + $b)))
        $rf2 = New-TestRecord
        $rf2['head_plc'] = @{ outcome = 'SENT'; seq = 6; why = '' }
        $Lb2 = New-StopLegs $rf2
        [void]$res.Add((New-Res ($Lb2.head.st -ceq 'NOT SENT') ($b + ': even a fire in the record is not read as sent (no leg is fired under ' + $b + ')')))
    }
    $script:headBackendPre = $null
    $script:headBackend = 'vendor-udp'
    return $res
}

# ---- (5) under vendor-udp the text is the vendor statement, unchanged ----
$c3 = Invoke-SoftwareStopCase 'vendor-udp' $framesPlc (New-StopLegs (New-PlcRecord 'SENT'))
Check ($c3.last.StartsWith('SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), ')) '(5) under vendor-udp the text is the vendor statement, unchanged'
Check (-not $c3.data.Contains('head_plc_leg')) '(5) under vendor-udp the journal carries no head_plc_leg'
$script:headBackend = 'vendor-udp'

# ---- the mock PLC, for (6) ----
function Find-HeadPython {
    foreach ($candidate in @('python3', 'python', 'C:\Python314\python.exe')) {
        $cmd = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $cmd) { continue }
        $probe = @(& $cmd.Source -I -c 'import sys; print(sys.version_info[0] * 1000 + sys.version_info[1])' 2>$null)
        $probeCode = $LASTEXITCODE
        $number = 0
        if (($probeCode -eq 0) -and ($probe.Count -ge 1) -and [int]::TryParse(([string]$probe[0]).Trim(), [ref]$number) -and ($number -ge 3008)) {
            return $cmd.Source
        }
    }
    return ''
}
function Start-StubPlc([string]$python, [string]$inject) {
    $mock = Join-Path (Join-Path (Join-Path $Root 'head-plc') 'host') 'mock_plc_serve.py'
    $argText = '-I "' + $mock + '"'
    foreach ($name in @($inject -split ' ' | Where-Object { $_ -ne '' })) { $argText = $argText + ' --inject ' + $name }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $python
    $psi.Arguments = $argText
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $line = ''
    $task = $proc.StandardOutput.ReadLineAsync()
    if ($task.Wait(8000)) { $line = [string]$task.Result }
    if ($line -cmatch '^MOCK READY port=([1-9][0-9]*)$') {
        return @{ Proc = $proc; Port = [int]$Matches[1] }
    }
    try { $proc.Kill() } catch { }
    throw ('the mock PLC did not start (its first line was: ' + $line + ')')
}
function Stop-StubPlc($stub) {
    if ($null -eq $stub) { return }
    try { $stub.Proc.StandardInput.Close() } catch { }
    if (-not $stub.Proc.WaitForExit(3000)) { try { $stub.Proc.Kill() } catch { } }
}
function Wait-Until([scriptblock]$cond, [int]$ms) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($ms)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (& $cond) { return $true }
        [System.Threading.Thread]::Sleep(10)
    }
    return $false
}

# ---- (6) against the mock PLC, under one PLC mode: the legs reach 2 of 3 ----
$python = Find-HeadPython
Check ($python -ne '') 'a python 3.8 or later is found, to run the mock PLC'
function Get-LiveResults([string]$mode) {
    $res = New-Object System.Collections.ArrayList
    if ($python -eq '') { [void]$res.Add((New-Res $false 'no python, so the live case cannot run')); return $res }
    $stub = $null
    $leg = $null
    $tmpJson = Join-Path ([System.IO.Path]::GetTempPath()) ('smt-s6-stop-core-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $stub = Start-StubPlc $python ''
        [System.IO.File]::WriteAllText($tmpJson, ('{"schema":1,"head":{"backend":"' + $mode + '"},"plc":{"host":"127.0.0.1","port":' + [string]$stub.Port + '}}'))
        $script:headBackendPre = $null
        $script:headBackend = $mode
        $started = Start-HeadPlcStopLeg $tmpJson
        [void]$res.Add((New-Res ([bool]$started.ok) ('the stop leg compiles and its keeper starts against the mock PLC (' + [string]$started.why + ')')))
        $leg = $script:HeadPlcStopLegType -as [type]
        if (([bool]$started.ok) -and ($null -ne $leg)) {
            [void]$res.Add((New-Res (Wait-Until { $leg::LinkUp } 3000) 'the keeper connects to the mock PLC'))
            $live = New-TestRecord
            $live['zmc']['rapid'] = @{ rc = 0 }
            $live['zmc']['wdog'] = @{ rc = 0 }
            Add-TestFrame $live '101n gantry' $true
            Invoke-StopHeadPlcFire $live 'main'
            $fire = $live['head_plc']
            [void]$res.Add((New-Res (($null -ne $fire) -and (@('SENT', 'COALESCED') -contains [string]$fire.outcome) -and ([int]$fire.seq -ge 1)) ('the live fire is SENT or COALESCED, with a sequence number (found ' + [string]$fire.outcome + ')')))
            [void]$leg::WaitForVerdict(3000)
            $script:lastStop = @{ cause = 'software_stop'; head_seq = [int]$fire.seq; legs = (New-StopLegs $live) }
            $changed = Update-HeadPlcStopVerdict
            [void]$res.Add((New-Res ($null -ne $changed) 'the verdict is taken by the tick once the keeper has published it'))
            [void]$res.Add((New-Res (($null -ne $changed) -and ($changed.head.st -ceq 'ACKNOWLEDGED')) 'the mock PLC acknowledges STOP_REQ: the head leg reads ACKNOWLEDGED'))
            [void]$res.Add((New-Res (($null -ne $changed) -and ($changed.acknowledged -eq 2) -and ($changed.zmc.st -ceq 'ACKNOWLEDGED') -and ($changed.gantry.st -ceq 'SENT NOT CONFIRMED')) 'the legs reach 2 of 3: the ZMC and the head PLC acknowledged, the gantry sent and not confirmed'))
            [void]$res.Add((New-Res ((Get-StopLegsSummary $changed).Contains('2/3')) 'the legs summary says 2/3'))
            [void]$res.Add((New-Res ($null -eq (Update-HeadPlcStopVerdict)) 'a verdict is taken once: the next tick returns nothing'))
        }
    } catch {
        [void]$res.Add((New-Res $false ('the live case threw: ' + $_.Exception.Message)))
    } finally {
        try { $leg = $script:HeadPlcStopLegType -as [type]; if ($null -ne $leg) { [void]$leg::Reset() } } catch { }
        Stop-StubPlc $stub
        if (Test-Path -LiteralPath $tmpJson) { Remove-Item -LiteralPath $tmpJson -Force }
        $script:headBackend = 'vendor-udp'
        $script:lastStop = $null
    }
    return $res
}

# ---- (7) the tick's link step and the token mode, under each backend ----
$script:stepCalls = 0
function Step-HeadPlcLink([bool]$armed) { $script:stepCalls = $script:stepCalls + 1; return '' }
function Get-TickResults([string]$mode) {
    $res = New-Object System.Collections.ArrayList
    $inMode = (($mode -ceq 'plc-sim') -or ($mode -ceq 'plc-bench'))
    $script:headBackend = $mode
    $script:headBackendPre = $null
    $script:stepCalls = 0
    $machineState.armed = $false
    Update-HeadPlcLink
    [void]$res.Add((New-Res (([int]$script:stepCalls -ge 1) -eq $inMode) ('Update-HeadPlcLink runs the link step ' + $(if ($inMode) { 'under ' } else { 'under no PLC mode: not under ' }) + $mode + ' (calls ' + $script:stepCalls + ')')))
    [void]$res.Add((New-Res ((Test-GantryTokenMode) -eq $inMode) ('Test-GantryTokenMode is ' + $inMode + ' under ' + $mode)))
    $script:headBackend = 'vendor-udp'
    return $res
}

# ---- run the cases ----
foreach ($m in @('plc-sim', 'plc-bench')) {
    Show-Res ('(2)-(4) ' + $m) (Get-StopPathResults $m)
}
Show-Res '(2)-(3) other backends' (Get-NothingResults)
foreach ($m in @('plc-sim', 'plc-bench')) {
    Show-Res ('(6) ' + $m) (Get-LiveResults $m)
}
foreach ($m in @('plc-sim', 'plc-bench', 'vendor-udp', 'plc-t13', 'plc-machine', 'refused')) {
    Show-Res ('(7) ' + $m) (Get-TickResults $m)
}

# ---- (8) a static pin: every function names 'plc-sim' and 'plc-bench' the same number of times ----
# The stop leg is gated on plc-sim OR plc-bench in many places. A pair of tests that runs one function under each mode cannot cover them all, so this
# counts the quoted literals in each function of the two product files and in the top-level statements together. A gate that loses its plc-bench term
# changes a count. The exception is named: the loopback rule of Get-HeadPlcEndpointFromConfig is plc-sim's alone (a bench PLC is not on this PC).
function Get-TwinProblems([string]$path, [string[]]$exceptions) {
    $tk = $null
    $er = $null
    $fa = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $probs = New-Object System.Collections.ArrayList
    $fnsAll = @($fa.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($f in $fnsAll) {
        if ($exceptions -ccontains [string]$f.Name) { continue }
        $a = [regex]::Matches($f.Extent.Text, '[''"]plc-sim[''"]').Count
        $b = [regex]::Matches($f.Extent.Text, '[''"]plc-bench[''"]').Count
        if ($a -ne $b) { [void]$probs.Add([string]$f.Name + ' (plc-sim ' + $a + ', plc-bench ' + $b + ')') }
    }
    $ta = 0
    $tb = 0
    foreach ($st in @($fa.EndBlock.Statements)) {
        if ($st -is [System.Management.Automation.Language.FunctionDefinitionAst]) { continue }
        $ta = $ta + [regex]::Matches($st.Extent.Text, '[''"]plc-sim[''"]').Count
        $tb = $tb + [regex]::Matches($st.Extent.Text, '[''"]plc-bench[''"]').Count
    }
    if ($ta -ne $tb) { [void]$probs.Add('(top-level statements: plc-sim ' + $ta + ', plc-bench ' + $tb + ')') }
    return @($probs)
}
$twinServer = @(Get-TwinProblems $Server @())
Check ($twinServer.Count -eq 0) ('(8) webui-server.ps1: every function and the top-level statements name plc-sim and plc-bench the same number of times' + $(if ($twinServer.Count -gt 0) { ' [' + ($twinServer -join '; ') + ']' } else { '' }))
$twinHead = @(Get-TwinProblems (Join-Path $Root 'headplc.ps1') @('Get-HeadPlcEndpointFromConfig'))
Check ($twinHead.Count -eq 0) ('(8) headplc.ps1: the same, but for Get-HeadPlcEndpointFromConfig, whose loopback rule is plc-sim''s alone' + $(if ($twinHead.Count -gt 0) { ' [' + ($twinHead -join '; ') + ']' } else { '' }))
$headplcText = [System.IO.File]::ReadAllText((Join-Path $Root 'headplc.ps1'))
$epMatch = [regex]::Match($headplcText, "if \(\(\`$mode -ceq 'plc-sim'\) -and \(-not \(Test-HeadLoopbackLiteral \`$h\)\)\)")
Check ($epMatch.Success) '(8) the exception is what it says: Get-HeadPlcEndpointFromConfig refuses a non-loopback host for plc-sim alone'
# The pin itself is shown to fail: a copy of a function with one plc-bench term dropped has unequal counts.
$sampleText = [string](@($top | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq 'Update-HeadPlcLink') })[0].Extent.Text)
$sampleMut = $sampleText.Replace(" -and (`$script:headBackend -cne 'plc-bench')", '')
$sa = [regex]::Matches($sampleMut, '[''"]plc-sim[''"]').Count
$sb = [regex]::Matches($sampleMut, '[''"]plc-bench[''"]').Count
Check (($sampleMut -cne $sampleText) -and ($sa -ne $sb)) '(8) shown: Update-HeadPlcLink with the plc-bench term dropped has unequal counts'

# ---- (9) mutants: plc-bench dropped from each gate of the stop leg, in a copy of that function's text; the case that runs it under plc-bench must fail ----
$hpTokens = $null
$hpErrors = $null
$hpAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'headplc.ps1'), [ref]$hpTokens, [ref]$hpErrors)
function Get-FnTextFrom($fileAst, [string]$name) {
    $hits = @($fileAst.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($n.Name -ceq $name) }, $true))
    if ($hits.Count -ne 1) { throw ('function ' + $name + ' is defined ' + $hits.Count + ' times') }
    return [string]$hits[0].Extent.Text
}
$gateMutants = @(
    @{ fn = 'Invoke-StopHeadPlcFire'; src = 'server'; from = " -and (`$hbFire -cne 'plc-bench')"; probe = 'path' },
    @{ fn = 'New-StopLegs'; src = 'server'; from = " -or (`$fireBackend -ceq 'plc-bench')"; probe = 'path' },
    @{ fn = 'Invoke-HeadPlcStopFire'; src = 'headplc'; from = " -and (`$hbStop -cne 'plc-bench')"; probe = 'path' },
    @{ fn = 'Update-HeadPlcLink'; src = 'server'; from = " -and (`$script:headBackend -cne 'plc-bench')"; probe = 'tick' },
    @{ fn = 'Test-GantryTokenMode'; src = 'server'; from = " -or ([string]`$script:headBackend -ceq 'plc-bench')"; probe = 'tick' },
    @{ fn = 'Start-HeadPlcStopLeg'; src = 'headplc'; from = " -and (`$script:headBackend -cne 'plc-bench')"; probe = 'live' },
    @{ fn = 'Read-HeadPlcStopEndpoint'; src = 'headplc'; from = " -and (`$mode -cne 'plc-bench')"; probe = 'live' },
    @{ fn = 'Update-HeadPlcStopVerdict'; src = 'headplc'; from = " -and (`$hbStop -cne 'plc-bench')"; probe = 'live' }
)
foreach ($gm in $gateMutants) {
    $fa2 = $ast
    if ([string]$gm.src -ceq 'headplc') { $fa2 = $hpAst }
    $orig = Get-FnTextFrom $fa2 ([string]$gm.fn)
    $mutText = $orig
    $applies = ($orig.IndexOf([string]$gm.from) -ge 0)
    Check $applies ('(9) the gate of ' + [string]$gm.fn + ' has the plc-bench term the mutant drops')
    if (-not $applies) { continue }
    $mutText = $orig.Replace([string]$gm.from, '')
    $bad = -1
    try {
        . ([scriptblock]::Create($mutText))
        $r = @()
        if ([string]$gm.probe -ceq 'path') { $r = @(Get-StopPathResults 'plc-bench') + @(Get-NothingResults) }
        elseif ([string]$gm.probe -ceq 'tick') { $r = @(Get-TickResults 'plc-bench') }
        else { $r = @(Get-LiveResults 'plc-bench') }
        $bad = Get-BadCount $r
    } finally {
        . ([scriptblock]::Create($orig))
        $script:headBackend = 'vendor-udp'
        $script:headBackendPre = $null
    }
    Check ($bad -ge 1) ('(9) mutant: plc-bench dropped from the gate of ' + [string]$gm.fn + ' fails ' + $bad + ' case(s) under plc-bench')
}
# After the mutants the unmutated functions pass again.
Check ((Get-BadCount (Get-StopPathResults 'plc-bench')) -eq 0) '(9) after the mutants, the restored functions pass the plc-bench stop path again'
Check ((Get-BadCount (Get-TickResults 'plc-bench')) -eq 0) '(9) after the mutants, the restored functions pass the plc-bench tick again'

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
exit ([int]($script:fails -ne 0))
