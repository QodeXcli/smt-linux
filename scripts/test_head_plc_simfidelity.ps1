# Combined review fixes, tests (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"; items g1-44 to g1-50): the fidelity of the fake sidecar
# and PLC of scripts/sim/head_plc_sim.ps1. NOT A SAFETY FUNCTION and not a test of the server: it tests the TEST DOUBLE, so that a test which passes against it is
# not passing on a behaviour the real sidecar (head_link_service.py) or PLC (head-plc/host/mock_plc.py) does not have.
#
# WARNING: the fake is the AUTHOR'S MODEL of the sidecar and of the PLC behind it, and so is every expectation below, built from the same reading of
# head_link_service.py, mock_plc.py and head-plc/INTERFACE.md as the fake. A green run says the fake does what its author meant. It measures nothing about the PLC, a
# lift, a valve or a nozzle. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against
# Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of three controllers) is open.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion.
#
# What it checks, each with a mutant (a copy of one function of the fake with one change, run in a child scope: a mutant that survives its probe fails the test):
#   (A) g1-49  the REFUSED vocabulary is read from head_link_service.py and regmap.json, holds the words the real sidecar writes and not z_limit, and an injection
#              outside it throws; every REFUSED word the fake writes anywhere in this file is in it.
#   (B) g1-44  a REQ queued when a STOPPED line arrives ends DROPPED why=stop, never moves an axis, and leaves no ledger entry; a REQ already being written is past the
#              sidecar's last look and ends ACKED (regression review rank 17, which corrected the first version of this section).
#   (C) g1-45  VALVE_SET: the state gate for an ON bit, the 0xFF mask rule, the sidecar's parse-time valve_mask, and DROP zeroing VALVE_CMD at a stop (HOLD not).
#   (D) g1-46  a REQ refused at dispatch, rejected by the PLC or expired leaves the Z ledger, so the next TOK is granted.
#   (E) g1-47  link down and up (forms equal to the real wire vectors, ST stopped, no_link, link_down), a PLC restart (RESTART boot=, rehome_required until ACKRESTART),
#              and a contract mismatch that withdraws G.
#   (F) g1-48  a PLC that latches nothing (the stop verdict is read from what the PLC did), and CLEAR_FAULT on a PLC with no latch.
#   (G) g1-49  SUSPECT with an id is answered at once; LEASE and REL are parsed like _on_lease and _on_rel; TOK needs a numeric id.
#   (H) g1-50  an aborted axis reads DONE = 0, ABORTED = 1, COUNT_VALID = 0, and the section citations of the fake are 5.1.
#   (I) regression review ranks 18 and 41: a TOK while G is held runs the first-grant refusals (DENY with G kept), and the two known differences of the fake's header, the age of the
#              ST line and the busy form, each with a check and a mutant.
#   g1-51 is record only (the R axes are not mirrored into machine_sim; recorded in the fake's header and in docs/SAFETY-RESIDUALS.md): nothing here, nothing changes.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_simfidelity.ps1

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
$mutTotal = 0
$mutKilled = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$headPath = Join-Path $Root 'headplc.ps1'

$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. $headPath
. ([scriptblock]::Create((Get-ServerAssignText $srv @('script:gantryMotionVerbPattern'))))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hpfid-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
$script:fakePath = Join-Path $PSScriptRoot 'sim/head_plc_sim.ps1'
. $script:fakePath
$fakeText = [System.IO.File]::ReadAllText($script:fakePath)
# Re-review of fix chain 2, item 13 (tests-05): a checkout with core.autocrlf=true holds the fake with CRLF line ends, and a regex that wants "\n\n" then finds no blank line. The text the line-based checks read is taken as LF.
$fakeTextLf = $fakeText.Replace("`r`n", "`n")

# ---- the harness ----
$script:inMutant = $false
$script:caseCache = @{}
$script:caseDefs = @{}
$script:allRefused = @{}

function Get-Case([string]$name) {
    if ((-not $script:inMutant) -and $script:caseCache.ContainsKey($name)) { return $script:caseCache[$name] }
    $v = & $script:caseDefs[$name]
    if (-not $script:inMutant) { $script:caseCache[$name] = $v }
    return $v
}

# The text of a function of the FAKE (the fake replaces two of headplc.ps1's functions and shares the name of a third, so only its own file is read).
function Get-FakeFunctionText([string]$name) {
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:fakePath, [ref]$tk, [ref]$er)
    $hit = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
    if ($hit.Count -ne 1) { throw ('function ' + $name + ' is not in the fake exactly once (' + $hit.Count + ')') }
    # Re-review of fix chain 2, item 13: the mutants below name their multi-line source text with an explicit "`n", so the function text is taken as LF too (a checkout of the fake with CRLF line ends gives the same text).
    return ([string]$hit[0].Extent.Text).Replace("`r`n", "`n")
}

# A mutant of one function of the fake, with each of its probes (a probe is @{ name; run }; its run answers $true when the check it stands for holds). The unchanged
# function must hold every probe, and the mutant must break each one (a probe that throws under the mutant is counted as broken).
function Test-MutantW([string]$label, [string]$fnName, [string]$from, [string]$to, [hashtable[]]$probes) {
    $orig = Get-FakeFunctionText $fnName
    $i = $orig.IndexOf($from)
    if (($i -lt 0) -or ($orig.IndexOf($from, $i + 1) -ge 0)) {
        'FAIL  (mutant) ' + $label + ': its source text is not in ' + $fnName + ' exactly once'
        $script:fails = $script:fails + 1
        return
    }
    $mut = $orig.Replace($from, $to)
    foreach ($pr in $probes) {
        $script:mutTotal = $script:mutTotal + 1
        $script:inMutant = $false
        $origHeld = $false
        try { $origHeld = [bool](& $pr.run) } catch { $origHeld = $false }
        if (-not $origHeld) {
            'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ': the probe fails on the unchanged ' + $fnName
            $script:fails = $script:fails + 1
            continue
        }
        $script:inMutant = $true
        $mutHeld = $true
        $threw = ''
        try { $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $pr.run) } } catch { $mutHeld = $false; $threw = ' (the probe threw: ' + ($_.Exception.Message -replace '\s+', ' ') + ')' }
        $script:inMutant = $false
        if (-not $mutHeld) { '  ok    (mutant) ' + $label + ' / ' + $pr.name + ' is killed' + $threw; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ' survives: its check passed on the mutated ' + $fnName; $script:fails = $script:fails + 1 }
    }
}

# ---- the worlds ----
# A world under the fake, brought up under vendor-udp by machine_sim and switched, with the server's tick run a few times so the link is up. $plcOpts is Install-HeadPlcSim's.
# From here the checks write HL1 lines to the fake by hand (Send-HeadLinkLine is the fake's), and advance the model clock WITHOUT the server's tick (Advance-Sim), so the
# lines the fake wrote are the fake's and nothing else answers them.
$script:leaseN = 0
function New-FakeWorld([hashtable]$plcOpts = @{}) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{}
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    $arm = ($o.ContainsKey('armModel') -and [bool]$o.armModel)
    # The arm model's host heartbeat window is a long one here, so that a state that is not ARMED does not trip the fake's watchdog while a check waits.
    if ($arm -and (-not $o.ContainsKey('wdog'))) { $o.wdog = 5000 }
    Install-HeadPlcSim $o
    if ($arm) {
        # As the arm test brings its world up: the machine is disarmed and halted, so that the server's own tick does not fire a stop on a PLC that is not ARMED.
        $script:headPlcValvePolicy = 'hold'
        $script:headPlcLastArmedPolicy = [long]-1
        $script:HeadPlcCfgWdogMs = 500
        $script:headPlcArmCall = $null
        $script:machineState.armed = $false
        $script:machineState.gantry_enabled = $false
        $script:feederSync.halt = $true
        $script:stopSync.halt = $true
    }
    Invoke-SimTicks 6
    $script:leaseN = 100
}
function Send-Hp([string]$line) { [void](Send-HeadLinkLine $null $line) }
function Send-Lease([string]$tail = ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=1', $tid = $null) {
    if ($null -eq $tid) { $tid = [int]$script:headLink.mainTid }
    $script:leaseN = $script:leaseN + 1
    Send-Hp ('LEASE n=' + [string]$script:leaseN + ' tid=' + [string]$tid + $tail)
}
# Model time with a fresh lease every 50 ms (the arbiter's lease is 1.5 s and the arm model's beat needs it).
function Step-Fake([int]$ms) {
    $left = $ms
    while ($left -gt 0) {
        $d = [Math]::Min(50, $left)
        Send-Lease
        Advance-Sim ([double]$d)
        $left = $left - $d
    }
}
function Get-OutTexts { return @(Get-HeadPlcSimOutLog | ForEach-Object { [string]$_.text }) }
function Test-OutHas([string]$pattern) {
    foreach ($l in (Get-OutTexts)) { if ($l -match $pattern) { return $true } }
    return $false
}
function Get-OutCount([string]$pattern) {
    $n = 0
    foreach ($l in (Get-OutTexts)) { if ($l -match $pattern) { $n = $n + 1 } }
    return $n
}
function Get-StField([string]$line, [string]$name) {
    $m = [regex]::Match($line, '(^| )' + [regex]::Escape($name) + '=([^ ]*)')
    if ($m.Success) { return [string]$m.Groups[2].Value }
    return $null
}
# The ST line of a poll taken now.
function Get-FreshSt {
    Invoke-HpPoll ([double][MachineSim]::Now)
    return (Get-HpStLine)
}
# Every REFUSED word the fake wrote in this world is noted, for the vocabulary check of (A).
function Save-RefusedWords { foreach ($w in @(Get-HeadPlcSimRefusedWords)) { $script:allRefused[$w] = $true } }
# The fake's last answer to a TOK: GRANT or DENY with its why.
function Send-Tok([int]$id) {
    $n = @(Get-OutTexts).Count
    Send-Hp ('TOK id=' + [string]$id + ' want=G')
    $all = @(Get-OutTexts)
    for ($i = $n; $i -lt $all.Count; $i++) {
        if (([string]$all[$i] -match '^GRANT ') -or ([string]$all[$i] -match '^DENY ')) { return [string]$all[$i] }
    }
    return ''
}

$zReq = ' tgt=-1000 spd=1000 acc=20000 want=Z'

# ============ (A) g1-49: the REFUSED vocabulary ============
$vocab = Get-HeadPlcRefusedVocabulary
$words = @($vocab.Keys)
Check ($words.Count -ge 30) ('(A) the vocabulary holds ' + $words.Count + ' words, read from head_link_service.py and head-plc/regmap.json')
foreach ($w in @('limit', 'valve_mask', 'wdog_tripped', 'stop_latched', 'not_armed', 'count_invalid', 'busy', 'rehome_required', 'link_down', 'write_failed', 'bad_cfg', 'token', 'unresolved', 'abort_hold', 'lease', 'not_reset', 'link_refused', 'bad_req', 'bad_op')) {
    Check $vocab.ContainsKey($w) ("(A) '" + $w + "' is a word the real sidecar writes")
}
Check (-not $vocab.ContainsKey('z_limit')) '(A) z_limit is not (the word test_head_plc_cycle.ps1 injected until this fix; the real word is limit)'
Check (-not $vocab.ContainsKey('stop')) '(A) stop is not a REFUSED word (a refusal for a stop is written DROPPED why=stop)'
$py = [System.IO.File]::ReadAllText((Join-Path $Root 'head_link_service.py'))
Check (([regex]::Matches($py, 'REFUSED why=')).Count -ge 10) '(A) head_link_service.py still writes REFUSED words as literals (the extraction has something to read)'
New-FakeWorld @{ armModel = $true; startState = 'ARMED'; policy = 1 }
$threwBad = $false
try { Set-HeadPlcSimRefuseNext 'z_limit' } catch { $threwBad = $true }
Check $threwBad '(A) Set-HeadPlcSimRefuseNext refuses to inject z_limit'
$threwGood = $false
try { Set-HeadPlcSimRefuseNext 'limit' } catch { $threwGood = $true }
Check (-not $threwGood) '(A) ... and takes limit'

$script:caseDefs['vocab'] = {
    $script:hpsimVocab = $null
    $r = @{}
    $r.limit = [bool](Test-HeadPlcRefusedWord 'limit')
    $r.zlimit = [bool](Test-HeadPlcRefusedWord 'z_limit')
    $r.valve = [bool](Test-HeadPlcRefusedWord 'valve_mask')
    $script:hpsimVocab = $null
    return $r
}
Test-MutantW 'vocab-accepts-anything' 'Test-HeadPlcRefusedWord' "return (Get-HeadPlcRefusedVocabulary).ContainsKey(`$word)" 'return $true' @(
    @{ name = 'z_limit-is-refused'; run = { $c = Get-Case 'vocab'; (-not $c.zlimit) -and $c.limit } }
)
Test-MutantW 'vocab-without-regmap' 'Get-HeadPlcRefusedVocabulary' '-ge 10)' '-ge 100000)' @(
    @{ name = 'limit-is-in-it'; run = { $script:hpsimVocab = $null; $ok = $false; try { $ok = [bool](Test-HeadPlcRefusedWord 'limit') } catch { $ok = $false }; $script:hpsimVocab = $null; $ok } }
)

# ============ (B) g1-44: a stop drops what is queued behind it (and, since regression review rank 17, only that) ============
# Three Z-down REQs at once (ids 1 to 3, axes 0 to 2): the writer takes one at a time, so after 60 ms the first is WRITING and the other two are QUEUED.
# Regression review rank 17 (sim-contract-02): the first version of this section dropped the WRITING REQ too ("the safe side"). The sidecar emits WRITING inside the write, after
# the generation check of QueuedWriter._run_one, so a REQ that is WRITING when the stop arrives is past the last look: its command goes to the PLC and the ticket ends ACKED.
# Only the queued REQs end DROPPED why=stop. (This scenario sends the STOPPED line alone, without a PLC stop, so the written command's move runs: that is the model, and the
# sidecar would do the same; a stop that also latches the PLC aborts the move through Stop-HpMoves, which is section (F)'s ground.)
$script:caseDefs['stopped'] = {
    New-FakeWorld
    Step-Fake 200
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Send-Hp ('REQ id=2 op=MOVE_ABS ax=1' + $zReq)
    Send-Hp ('REQ id=3 op=MOVE_ABS ax=2' + $zReq)
    Step-Fake 60
    $pre = @(Get-OutTexts)
    $hp0 = $script:hpsim
    $r = @{ preWriting = ($pre -contains 'RES id=1 st=WRITING'); preQueued2 = ($pre -contains 'RES id=2 st=QUEUED'); preAcked = (@($pre | Where-Object { $_ -match 'st=ACKED' }).Count) }
    $r.preLedger = [int]$script:hpsim.ledger.Count
    Send-Hp 'STOPPED epoch=1'
    $r.ledgerAtStop = [int]$script:hpsim.ledger.Count
    Step-Fake 2500
    $post = @(Get-OutTexts)
    $r.dropped1 = ($post -contains 'RES id=1 st=DROPPED why=stop')
    $r.dropped2 = ($post -contains 'RES id=2 st=DROPPED why=stop')
    $r.dropped3 = ($post -contains 'RES id=3 st=DROPPED why=stop')
    $r.acked1 = (@($post | Where-Object { $_ -match '^RES id=1 st=ACKED seq=[0-9]+$' }).Count)
    $r.acked = (@($post | Where-Object { $_ -match 'st=ACKED' }).Count)
    $r.counts = @((Get-HeadPlcSimCount 0), (Get-HeadPlcSimCount 1), (Get-HeadPlcSimCount 2))
    $r.moves = [int]$script:hpsim.moves.Count
    $r.ledger = [int]$script:hpsim.ledger.Count
    $r.moveEnd1 = (Get-HeadPlcSimMoveEnd 1)
    $r.moveEnd2 = (Get-HeadPlcSimMoveEnd 2)
    $r.moveEnd3 = (Get-HeadPlcSimMoveEnd 3)
    $r.cmds = [int]$script:hpsim.cmds.Count
    Save-RefusedWords
    return $r
}
$script:caseDefs['nostop'] = {
    New-FakeWorld
    Step-Fake 200
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Send-Hp ('REQ id=2 op=MOVE_ABS ax=1' + $zReq)
    Send-Hp ('REQ id=3 op=MOVE_ABS ax=2' + $zReq)
    Step-Fake 2500
    return @{ acked = (Get-OutCount 'st=ACKED'); counts = @((Get-HeadPlcSimCount 0), (Get-HeadPlcSimCount 1), (Get-HeadPlcSimCount 2)) }
}
$stp = Get-Case 'stopped'
$nos = Get-Case 'nostop'
Check ($nos.acked -eq 3 -and $nos.counts[0] -eq -1000 -and $nos.counts[1] -eq -1000 -and $nos.counts[2] -eq -1000) '(B) control: with no stop the same three REQs are ACKED and the three lifts reach -1000 counts'
Check ($stp.preWriting -and $stp.preQueued2 -and ($stp.preAcked -eq 0) -and ($stp.preLedger -eq 3)) '(B) before the stop: the first REQ is WRITING, the second QUEUED, none ACKED, three Z items in the ledger (the scenario is the one the finding names)'
Check ($stp.dropped2 -and $stp.dropped3) '(B) the STOPPED line ends both queued REQs DROPPED why=stop'
Check ((-not $stp.dropped1) -and ($stp.acked1 -eq 1)) '(B) the REQ that was WRITING is NOT dropped: it is past the writer''s last look, so it ends ACKED with its SEQ (regression review rank 17)'
Check (($stp.acked -eq 1) -and ($stp.cmds -eq 1)) '(B) exactly one REQ is ACKED afterwards, and one SEQ was issued'
Check (($stp.counts[0] -eq -1000) -and ($stp.counts[1] -eq 0) -and ($stp.counts[2] -eq 0) -and ($stp.moves -eq 0) -and ($null -ne $stp.moveEnd1) -and ($null -eq $stp.moveEnd2) -and ($null -eq $stp.moveEnd3)) '(B) only the written command moved its axis: counts -1000, 0, 0, no move in flight, a move end for the ACKED REQ and none for the two dropped ones'
Check (($stp.ledgerAtStop -eq 0) -and ($stp.ledger -eq 0)) '(B) the Z ledger is emptied by the stop and the late ACKED does not put the item back'
Test-MutantW 'stopped-drops-nothing' 'Send-HeadLinkLine' "if (@('queued') -ccontains [string]`$qt.state) {" 'if ($false) {' @(
    @{ name = 'queued-reqs-end-dropped'; run = { $c = Get-Case 'stopped'; $c.dropped2 -and $c.dropped3 } }
    @{ name = 'only-the-written-axis-moves'; run = { $c = Get-Case 'stopped'; ($c.counts[1] -eq 0) -and ($c.counts[2] -eq 0) -and ($c.acked -eq 1) } }
)
Test-MutantW 'stopped-drops-the-writing-req-too' 'Send-HeadLinkLine' "@('queued') -ccontains" "@('queued', 'writing') -ccontains" @(
    @{ name = 'the-writing-req-ends-acked'; run = { $c = Get-Case 'stopped'; (-not $c.dropped1) -and ($c.acked1 -eq 1) } }
    @{ name = 'the-written-command-moved-its-axis'; run = { $c = Get-Case 'stopped'; $c.counts[0] -eq -1000 } }
)

# ============ (C) g1-45: VALVE_SET ============
function Invoke-ValveCase([string]$startState, [string]$line, [int]$policy = 0) {
    New-FakeWorld @{ armModel = $true; startState = $startState; policy = $policy }
    Step-Fake 200
    Send-Hp $line
    Step-Fake 400
    $o = @{ out = @(Get-OutTexts); cmd = [long]$script:hpsim.valveCmd; state = [long]$script:hpsim.valveState }
    Save-RefusedWords
    return $o
}
$script:caseDefs['valve_latched_on'] = { Invoke-ValveCase 'STOP_LATCHED' 'REQ id=5 op=VALVE_SET mask=1 value=1' }
$script:caseDefs['valve_wdog_on'] = { Invoke-ValveCase 'WDOG_TRIPPED' 'REQ id=5 op=VALVE_SET mask=1 value=1' }
$script:caseDefs['valve_idle_on'] = { Invoke-ValveCase 'IDLE' 'REQ id=5 op=VALVE_SET mask=1 value=1' }
$script:caseDefs['valve_armed_on'] = { Invoke-ValveCase 'ARMED' 'REQ id=5 op=VALVE_SET mask=1 value=1' }
$script:caseDefs['valve_latched_off'] = { Invoke-ValveCase 'STOP_LATCHED' 'REQ id=5 op=VALVE_SET mask=1 value=0' }
$script:caseDefs['valve_mask0'] = { Invoke-ValveCase 'ARMED' 'REQ id=5 op=VALVE_SET mask=0 value=0' }
$script:caseDefs['valve_high'] = { Invoke-ValveCase 'ARMED' 'REQ id=5 op=VALVE_SET mask=256 value=0' }
$script:caseDefs['valve_outside'] = { Invoke-ValveCase 'ARMED' 'REQ id=5 op=VALVE_SET mask=1 value=2' }
$script:caseDefs['valve_after_stop'] = {
    # DROP policy (1): a vacuum valve is on, the stop fires, the PLC zeroes VALVE_CMD, and a second ON is refused.
    New-FakeWorld @{ armModel = $true; startState = 'ARMED'; policy = 1 }
    Step-Fake 200
    Send-Hp 'REQ id=5 op=VALVE_SET mask=1 value=1'
    Step-Fake 400
    $r = @{ cmdBefore = [long]$script:hpsim.valveCmd }
    [void](Invoke-HeadPlcStopFire 'fidelity')
    $r.cmdAfter = [long]$script:hpsim.valveCmd
    $r.stateAfter = [long]$script:hpsim.valveState
    $r.stLine = (Get-FreshSt)
    Send-Hp 'REQ id=6 op=VALVE_SET mask=1 value=1'
    Step-Fake 400
    $r.cmdOn2 = [long]$script:hpsim.valveCmd
    $r.out = @(Get-OutTexts)
    $r.state = [string]$script:hpsim.state
    Save-RefusedWords
    return $r
}
$script:caseDefs['valve_hold_after_stop'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED'; policy = 0 }
    Step-Fake 200
    Send-Hp 'REQ id=5 op=VALVE_SET mask=1 value=1'
    Step-Fake 400
    [void](Invoke-HeadPlcStopFire 'fidelity')
    return @{ cmdAfter = [long]$script:hpsim.valveCmd }
}
$vl = Get-Case 'valve_latched_on'
Check (($vl.out -contains 'RES id=5 st=REFUSED why=stop_latched') -and ($vl.cmd -eq 0) -and ($vl.state -eq 0)) '(C) a vacuum-on VALVE_SET in STOP_LATCHED is REFUSED stop_latched and VALVE_CMD stays 0'
$vw = Get-Case 'valve_wdog_on'
Check (($vw.out -contains 'RES id=5 st=REFUSED why=wdog_tripped') -and ($vw.cmd -eq 0)) '(C) ... in WDOG_TRIPPED: REFUSED wdog_tripped'
$vi = Get-Case 'valve_idle_on'
Check (($vi.out -contains 'RES id=5 st=REFUSED why=not_armed') -and ($vi.cmd -eq 0)) '(C) ... in IDLE (cleared, not armed): REFUSED not_armed'
$va = Get-Case 'valve_armed_on'
Check (($va.out -contains 'RES id=5 st=ACKED seq=1') -and ($va.cmd -eq 1) -and ($va.state -eq 1)) '(C) ... in ARMED it is ACKED, and VALVE_CMD reads 1'
$vo = Get-Case 'valve_latched_off'
Check (($vo.out -contains 'RES id=5 st=ACKED seq=1') -and ($vo.cmd -eq 0)) '(C) a valve-OFF (no ON bit) needs no state gate: it is ACKED in STOP_LATCHED'
$v0 = Get-Case 'valve_mask0'
Check ($v0.out -contains 'RES id=5 st=REFUSED why=valve_mask') '(C) mask 0 is REFUSED valve_mask'
$vh = Get-Case 'valve_high'
Check ($vh.out -contains 'RES id=5 st=REFUSED why=valve_mask') '(C) a mask bit above 0xFF is REFUSED valve_mask'
$vx = Get-Case 'valve_outside'
Check (($vx.out -contains 'RES id=5 st=REFUSED why=valve_mask') -and (-not ($vx.out -contains 'RES id=5 st=QUEUED'))) '(C) a value bit outside the mask is refused valve_mask at receipt, as parse_req does (never QUEUED)'
$vs = Get-Case 'valve_after_stop'
Check (($vs.cmdBefore -eq 1) -and ($vs.cmdAfter -eq 0) -and ($vs.stateAfter -eq 0)) '(C) under DROP a stop zeroes VALVE_CMD and VALVE_STATE (1 before, 0 after)'
Check ((Get-StField $vs.stLine 'valve_cmd') -eq '0') '(C) ... and the ST line says valve_cmd=0'
Check (($vs.out -contains 'RES id=6 st=REFUSED why=stop_latched') -and ($vs.cmdOn2 -eq 0) -and ($vs.state -ceq 'STOP_LATCHED')) '(C) a vacuum-on after the stop is REFUSED stop_latched and VALVE_CMD stays 0'
$vh2 = Get-Case 'valve_hold_after_stop'
Check ($vh2.cmdAfter -eq 1) '(C) under HOLD (0) a stop leaves VALVE_CMD as it was (1)'
Test-MutantW 'valve-no-state-gate' 'Get-HpPlcRejection' '$g = Get-HpPlcGate' '$g = ""' @(
    @{ name = 'valve-on-after-stop-is-refused'; run = { $c = Get-Case 'valve_latched_on'; ($c.out -contains 'RES id=5 st=REFUSED why=stop_latched') -and ($c.cmd -eq 0) } }
    @{ name = 'valve-on-in-wdog-is-refused'; run = { $c = Get-Case 'valve_wdog_on'; ($c.out -contains 'RES id=5 st=REFUSED why=wdog_tripped') } }
)
Test-MutantW 'valve-no-mask-rule' 'Get-HpPlcRejection' '-or ((($vm -bor $vv) -band 0xFF00) -ne 0)' '' @(
    @{ name = 'mask-above-0xFF-is-refused'; run = { $c = Get-Case 'valve_high'; ($c.out -contains 'RES id=5 st=REFUSED why=valve_mask') } }
)
Test-MutantW 'valve-mask-zero-allowed' 'Get-HpPlcRejection' '($vm -eq 0) -or ' '' @(
    @{ name = 'mask-0-is-refused'; run = { $c = Get-Case 'valve_mask0'; ($c.out -contains 'RES id=5 st=REFUSED why=valve_mask') } }
)
Test-MutantW 'valve-parse-unchecked' 'Receive-HpReq' '-band (-bnot $pm)) -ne 0) {' '-band (-bnot $pm)) -ne 0 -and $false) {' @(
    @{ name = 'value-outside-mask-is-refused-at-receipt'; run = { $c = Get-Case 'valve_outside'; ($c.out -contains 'RES id=5 st=REFUSED why=valve_mask') -and (-not ($c.out -contains 'RES id=5 st=QUEUED')) } }
)
Test-MutantW 'stop-leaves-valves-under-drop' 'Invoke-HeadPlcStopFire' '[long]$hp.activePolicy -eq 1' '$false' @(
    @{ name = 'drop-zeroes-valve-cmd'; run = { $c = Get-Case 'valve_after_stop'; ($c.cmdAfter -eq 0) -and ($c.stateAfter -eq 0) } }
)
Test-MutantW 'stop-drops-valves-under-hold' 'Invoke-HeadPlcStopFire' '[long]$hp.activePolicy -eq 1' '$true' @(
    @{ name = 'hold-leaves-valve-cmd'; run = { $c = Get-Case 'valve_hold_after_stop'; ($c.cmdAfter -eq 1) } }
)

# ============ (D) g1-46: a refused, rejected or expired REQ leaves the ledger ============
# A Z-down the PLC rejects (limit: a target below the configured zlo of -4200) on a homed axis, then a TOK: it must be GRANTed.
$script:caseDefs['ledger_plc'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    Send-Hp 'REQ id=1 op=MOVE_ABS ax=0 tgt=-9000 spd=1000 acc=20000 want=Z'
    Step-Fake 300
    $r = @{ out = @(Get-OutTexts); ledger = [int]$script:hpsim.ledger.Count }
    $r.tok = (Send-Tok 9)
    Save-RefusedWords
    return $r
}
# A Z-down refused at dispatch (a PLC restart that nobody acknowledged: rehome_required), then a TOK.
$script:caseDefs['ledger_dispatch'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    Set-HeadPlcSimBoot 2
    Step-Fake 100
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Step-Fake 300
    $r = @{ out = @(Get-OutTexts); ledger = [int]$script:hpsim.ledger.Count }
    $r.tok = (Send-Tok 9)
    Save-RefusedWords
    return $r
}
# A Z-down that EXPIRES in the queue (5 s), then a TOK (the old behaviour, kept: a control).
$script:caseDefs['ledger_expired'] = {
    New-FakeWorld
    Step-Fake 200
    Set-HeadPlcSimExpireNext
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Step-Fake 5300
    $r = @{ out = @(Get-OutTexts); ledger = [int]$script:hpsim.ledger.Count }
    $r.tok = (Send-Tok 9)
    return $r
}
# The same Z-down with nothing in the way, then a TOK while it is in flight: DENIED z_queued or z_inflight (the ledger does hold a live item).
$script:caseDefs['ledger_live'] = {
    New-FakeWorld
    Step-Fake 200
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Step-Fake 100
    return @{ tok = (Send-Tok 9); ledger = [int]$script:hpsim.ledger.Count }
}
$lp = Get-Case 'ledger_plc'
Check (($lp.out -contains 'RES id=1 st=REFUSED why=limit') -and ($lp.ledger -eq 0)) '(D) a Z-down the PLC rejects (limit) leaves the ledger empty'
Check ($lp.tok -match '^GRANT id=9 tok=G') ('(D) ... and the next TOK is GRANTed (got: ' + $lp.tok + ')')
$ld = Get-Case 'ledger_dispatch'
Check (($ld.out -contains 'RES id=1 st=REFUSED why=rehome_required') -and ($ld.ledger -eq 0)) '(D) a Z-down refused at dispatch (rehome_required) leaves the ledger empty'
Check ($ld.tok -match '^GRANT id=9 tok=G') ('(D) ... and the next TOK is GRANTed (got: ' + $ld.tok + ')')
$le = Get-Case 'ledger_expired'
Check (($le.out -contains 'RES id=1 st=EXPIRED') -and ($le.ledger -eq 0) -and ($le.tok -match '^GRANT id=9 tok=G')) ('(D) an EXPIRED Z-down leaves the ledger empty and the next TOK is GRANTed (got: ' + $le.tok + ')')
$ll = Get-Case 'ledger_live'
Check (($ll.ledger -eq 1) -and ($ll.tok -match '^DENY id=9 why=z_(queued|inflight)')) ('(D) control: a live Z-down is in the ledger and the TOK is DENIED z_queued or z_inflight (got: ' + $ll.tok + ')')
Test-MutantW 'plc-rejection-keeps-ledger' 'Step-HeadPlcSim' "(GantryArbiter.settle: REJECTED leaves the ledger).`n                        [void]`$hp.ledger.Remove([string]`$t.id)" '(GantryArbiter.settle: REJECTED leaves the ledger).' @(
    @{ name = 'rejected-z-then-tok-grants'; run = { $c = Get-Case 'ledger_plc'; ($c.ledger -eq 0) -and ($c.tok -match '^GRANT id=9 tok=G') } }
)
Test-MutantW 'dispatch-refusal-keeps-ledger' 'Step-HeadPlcSim' "so the next TOK is judged on what is still in flight.`n                    [void]`$hp.ledger.Remove([string]`$t.id)" 'so the next TOK is judged on what is still in flight.' @(
    @{ name = 'refused-z-then-tok-grants'; run = { $c = Get-Case 'ledger_dispatch'; ($c.ledger -eq 0) -and ($c.tok -match '^GRANT id=9 tok=G') } }
)

# ============ (E) g1-47: link down and up, a PLC restart, a contract mismatch ============
$wire = [System.IO.File]::ReadAllText((Join-Path $Root 'head-plc/host/sidecar_wire_vectors.txt'))
$linkForms = @{}
foreach ($m in [regex]::Matches($wire, '(?m)^link (\S+) (LINK .*)$')) { $linkForms[[string]$m.Groups[1].Value] = [string]$m.Groups[2].Value }
$script:caseDefs['link'] = {
    New-FakeWorld
    Step-Fake 200
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=8 tgt=500 spd=5900 acc=118000')
    Send-Hp ('REQ id=2 op=MOVE_ABS ax=9 tgt=500 spd=5900 acc=118000')
    Advance-Sim 10.0
    # A poll has happened that nobody has read (no read since the world came up): the ST it made must not be written once the link is down.
    $r = @{ pending = ([long]$script:hpsim.pollSeq -gt [long]$script:hpsim.stSentSeq) }
    Set-HeadPlcSimLinkDown
    $r.queuedRefused = ((Get-OutTexts) -contains 'RES id=2 st=REFUSED why=link_down')
    $polls0 = [long]$script:hpsim.pollSeq
    $r.stPending = (@(Read-HeadLinkLines $null | Where-Object { [string]$_ -match '^ST ' }).Count)
    Step-Fake 500
    $r.pollsWhileDown = ([long]$script:hpsim.pollSeq - $polls0)
    $r.stWhileDown = (@(Read-HeadLinkLines $null | Where-Object { [string]$_ -match '^ST ' }).Count)
    $r.tokDown = (Send-Tok 5)
    Send-Hp 'REQ id=3 op=MOVE_ABS ax=8 tgt=500 spd=5900 acc=118000'
    Step-Fake 300
    $r.reqDown = ((Get-OutTexts) -contains 'RES id=3 st=REFUSED why=link_down')
    $r.linkLine = (@(Get-OutTexts | Where-Object { $_ -match '^LINK ' }) -join '|')
    Set-HeadPlcSimLinkUp
    Step-Fake 300
    $r.stAfterUp = (@(Read-HeadLinkLines $null | Where-Object { [string]$_ -match '^ST ' }).Count)
    $r.tokUp = (Send-Tok 6)
    $r.linkLines = @(Get-OutTexts | Where-Object { $_ -match '^LINK ' })
    Save-RefusedWords
    return $r
}
$lk = Get-Case 'link'
Check ($lk.linkLines[-2] -ceq $linkForms['down'] -and $lk.linkLines[-1] -ceq $linkForms['up'] -and $linkForms['down'] -ceq 'LINK st=down') ('(E) the fake writes the LINK forms the real sidecar writes (sidecar_wire_vectors.txt: ' + $linkForms['up'] + ', ' + $linkForms['down'] + ')')
Check $lk.queuedRefused '(E) a REQ queued when the link goes down is REFUSED link_down at once (the vector scenario queued_request_refused_at_link_down)'
Check ($lk.pending -and ($lk.stPending -eq 0) -and ($lk.stWhileDown -eq 0) -and ($lk.pollsWhileDown -eq 0)) '(E) while the link is down the fake polls nothing and writes no ST (not even the one a poll made just before)'
Check ($lk.tokDown -ceq 'DENY id=5 why=no_link') ('(E) ... a TOK is DENIED no_link (got: ' + $lk.tokDown + ')')
Check $lk.reqDown '(E) ... a REQ sent while it is down is REFUSED link_down at its dispatch'
Check ($lk.stAfterUp -ge 1) '(E) after LINK st=up the ST lines come again'
Check ($lk.tokUp -match '^GRANT id=6 tok=G') ('(E) ... and a TOK is judged on the arbiter again (got: ' + $lk.tokUp + ')')
$vecScenario = [regex]::Match($wire, '(?ms)^scenario queued_request_refused_at_link_down\r?\n(.*?)^end')
Check ($vecScenario.Success -and ($vecScenario.Groups[1].Value -match 'RES id=40 st=REFUSED why=link_down')) '(E) the real vector scenario writes REFUSED why=link_down for a queued REQ at link down (the form the fake copies)'
# Through the server's own parser: the link reads down, then up.
$script:caseDefs['link_server'] = {
    New-FakeWorld
    Invoke-SimTicks 4
    $r = @{ before = [bool]$script:headLink.linkUp }
    Set-HeadPlcSimLinkDown
    Invoke-SimTicks 3
    $r.down = [bool]$script:headLink.linkUp
    Set-HeadPlcSimLinkUp
    Invoke-SimTicks 4
    $r.up = [bool]$script:headLink.linkUp
    return $r
}
$lsv = Get-Case 'link_server'
Check ($lsv.before -and (-not $lsv.down) -and $lsv.up) '(E) the server''s real parser reads the link up, then down (linkUp false), then up again'
Test-MutantW 'link-down-keeps-link-up' 'Set-HeadPlcSimLinkDown' '$hp.linkUp = $false' '$hp.linkUp = $true' @(
    @{ name = 'tok-denied-no_link'; run = { $c = Get-Case 'link'; $c.tokDown -ceq 'DENY id=5 why=no_link' } }
    @{ name = 'req-refused-link_down'; run = { $c = Get-Case 'link'; $c.reqDown } }
)
Test-MutantW 'link-down-keeps-st-flowing' 'Read-HeadLinkLines' '(-not [bool]$hp.silent) -and [bool]$hp.linkUp -and ($null -ne $hp.snap)' '(-not [bool]$hp.silent) -and ($null -ne $hp.snap)' @(
    @{ name = 'no-st-written-while-down'; run = { $c = Get-Case 'link'; $c.pending -and ($c.stPending -eq 0) -and ($c.stWhileDown -eq 0) } }
)
Test-MutantW 'link-down-keeps-polling' 'Step-HeadPlcSim' '[bool]$hp.linkUp -and ($now -ge [double]$hp.nextPollAt)' '($now -ge [double]$hp.nextPollAt)' @(
    @{ name = 'no-poll-while-down'; run = { $c = Get-Case 'link'; $c.pollsWhileDown -eq 0 } }
)
Test-MutantW 'link-down-leaves-queue' 'Stop-HpLinkWork' "if ([string]`$t.state -ceq 'queued') {" 'if ($false) {' @(
    @{ name = 'queued-req-refused-at-once'; run = { $c = Get-Case 'link'; $c.queuedRefused } }
)
Test-MutantW 'dispatch-ignores-link' 'Get-HpLinkRefusal' "if (-not [bool]`$hp.linkUp) { return 'link_down' }" '' @(
    @{ name = 'req-refused-link_down'; run = { $c = Get-Case 'link'; $c.reqDown } }
)
Test-MutantW 'link-up-writes-nothing' 'Set-HeadPlcSimLinkUp' "Add-HpOut 'LINK st=up'" '' @(
    @{ name = 'link-up-line'; run = { $c = Get-Case 'link'; $c.linkLines[-1] -ceq 'LINK st=up' } }
)

# A PLC restart: RESTART boot=2 is written, a move and an ON valve are refused rehome_required until an ACKRESTART that names the boot is answered; an OFF valve is not.
$script:caseDefs['boot'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    Set-HeadPlcSimBoot 2
    Step-Fake 100
    Send-Hp 'REQ id=1 op=MOVE_ABS ax=8 tgt=500 spd=5900 acc=118000'
    Send-Hp 'REQ id=2 op=VALVE_SET mask=1 value=1'
    Send-Hp 'REQ id=3 op=VALVE_SET mask=1 value=0'
    Step-Fake 600
    $r = @{ restart = ((Get-OutTexts) -contains 'RESTART boot=2'); out1 = @(Get-OutTexts) }
    Send-Hp 'ACKRESTART id=20 boot=2 by=operator'
    Step-Fake 300
    Send-Hp 'REQ id=4 op=MOVE_ABS ax=8 tgt=500 spd=5900 acc=118000'
    Send-Hp 'REQ id=5 op=VALVE_SET mask=1 value=1'
    Step-Fake 600
    $r.out2 = @(Get-OutTexts)
    Save-RefusedWords
    return $r
}
$bt = Get-Case 'boot'
Check ($bt.restart -and ($py.Contains('sc.emit_ordered("RESTART boot=%d" % st.boot_count)'))) '(E) a changed BOOT_COUNT is written RESTART boot=2, the form head_link_service.py writes (sc.emit_ordered("RESTART boot=%d" % st.boot_count))'
Check (($bt.out1 -contains 'RES id=1 st=REFUSED why=rehome_required') -and ($bt.out1 -contains 'RES id=2 st=REFUSED why=rehome_required')) '(E) until acknowledged, a move and an ON valve are REFUSED rehome_required'
Check ($bt.out1 -contains 'RES id=3 st=ACKED seq=1') '(E) ... an OFF valve is not (plc_link refuses only a move and an ON bit)'
Check (($bt.out2 -contains 'RES id=20 st=DONE outcome=acknowledged boot=2') -and ($bt.out2 -contains 'RES id=4 st=ACKED seq=2') -and ($bt.out2 -contains 'RES id=5 st=ACKED seq=3')) '(E) after an ACKRESTART that names boot 2, the move and the ON valve are ACKED'
Test-MutantW 'boot-does-not-block' 'Set-HeadPlcSimBoot' '$script:hpsim.rehomePending = $true' '$script:hpsim.rehomePending = $false' @(
    @{ name = 'move-refused-rehome_required'; run = { $c = Get-Case 'boot'; $c.out1 -contains 'RES id=1 st=REFUSED why=rehome_required' } }
)
Test-MutantW 'boot-writes-no-restart' 'Set-HeadPlcSimBoot' "Add-HpOut ('RESTART boot=' + [string]`$boot)" '' @(
    @{ name = 'restart-line'; run = { $c = Get-Case 'boot'; $c.restart } }
)
Test-MutantW 'rehome-blocks-no-valve' 'Get-HpLinkRefusal' "`$onBits = ((`$op -ceq 'VALVE_SET') -and ((`[long]`$t.mask -band [long]`$t.value) -ne 0))" '$onBits = $false' @(
    @{ name = 'on-valve-refused-rehome_required'; run = { $c = Get-Case 'boot'; $c.out1 -contains 'RES id=2 st=REFUSED why=rehome_required' } }
)

# A contract mismatch while G is held: G is withdrawn, the link reads down on the server, a TOK is DENIED no_link, and the server's contract flag is set.
$script:caseDefs['contract'] = {
    New-FakeWorld
    Step-Fake 200
    $r = @{ grant = (Send-Tok 5) }
    $r.heldBefore = [bool]$script:hpsim.held
    $gBefore = [long]$script:hpsim.gepoch
    Set-HeadPlcSimContractMismatch
    $r.heldAfter = [bool]$script:hpsim.held
    $r.gepochMoved = ([long]$script:hpsim.gepoch -gt $gBefore)
    Step-Fake 100
    $r.tokAfter = (Send-Tok 6)
    $r.line = ((Get-OutTexts) -contains 'LINK st=contract_mismatch')
    Invoke-SimTicks 3
    $r.serverBad = [bool]$script:headLink.contractBad
    $r.serverLink = [bool]$script:headLink.linkUp
    Save-RefusedWords
    return $r
}
$ct = Get-Case 'contract'
Check ($ct.grant -match '^GRANT id=5 tok=G' -and $ct.heldBefore) '(E) control: G is granted and held before the mismatch'
Check ($ct.line -and ($linkForms['contract_mismatch'] -ceq 'LINK st=contract_mismatch')) '(E) the mismatch line is the real form (sidecar_wire_vectors.txt: LINK st=contract_mismatch)'
Check ((-not $ct.heldAfter) -and $ct.gepochMoved) '(E) a contract mismatch withdraws G (held false, gepoch moved on)'
Check ($ct.tokAfter -ceq 'DENY id=6 why=no_link') ('(E) ... and the next TOK is DENIED no_link (got: ' + $ct.tokAfter + ')')
Check ($ct.serverBad -and (-not $ct.serverLink)) '(E) the server''s real parser reads it: contractBad true, linkUp false'
Test-MutantW 'mismatch-keeps-g' 'Set-HeadPlcSimContractMismatch' '$hp.held = $false' '' @(
    @{ name = 'g-withdrawn'; run = { $c = Get-Case 'contract'; (-not $c.heldAfter) } }
)
Test-MutantW 'mismatch-keeps-link' 'Set-HeadPlcSimContractMismatch' '$hp.linkUp = $false' '' @(
    @{ name = 'tok-denied-no_link'; run = { $c = Get-Case 'contract'; $c.tokAfter -ceq 'DENY id=6 why=no_link' } }
)

# ============ (F) g1-48: a PLC that latches nothing; CLEAR_FAULT with no latch ============
function Invoke-FireCase([bool]$noLatch, [bool]$legUp = $true) {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    if ($noLatch) { Set-HeadPlcSimNoStopLatch }
    if (-not $legUp) { Set-HeadPlcSimLegUp $false }
    $epoch0 = [long]$script:hpsim.epoch
    $fire = Invoke-HeadPlcStopFire 'fidelity'
    Advance-Sim 250.0
    $v = Get-HeadPlcFireVerdict ([int]$fire.seq)
    $o = @{ outcome = [string]$fire.outcome; state = [string]$script:hpsim.state; epochMoved = ([long]$script:hpsim.epoch -ne $epoch0); verdict = [string]$v.verdict; done = [bool]$v.done }
    return $o
}
$script:caseDefs['fire_normal'] = { Invoke-FireCase $false }
$script:caseDefs['fire_nolatch'] = { Invoke-FireCase $true }
$script:caseDefs['fire_notsent'] = { Invoke-FireCase $false $false }
$fn = Get-Case 'fire_normal'
Check (($fn.outcome -ceq 'SENT') -and ($fn.state -ceq 'STOP_LATCHED') -and $fn.epochMoved -and $fn.done -and ($fn.verdict -ceq 'ACKNOWLEDGED')) ('(F) a stop the PLC latches: STOP_LATCHED, STOP_EPOCH moved, and the verdict read from that is ACKNOWLEDGED (got: ' + $fn.verdict + ')')
$fl = Get-Case 'fire_nolatch'
Check (($fl.outcome -ceq 'SENT') -and ($fl.state -ceq 'ARMED') -and (-not $fl.epochMoved) -and $fl.done -and ($fl.verdict -ceq 'SENT NOT CONFIRMED')) ('(F) a stop the PLC consumes and does not latch: the PLC is still ARMED, STOP_EPOCH did not move, and the verdict is SENT NOT CONFIRMED (got: ' + $fl.verdict + ', state ' + $fl.state + ')')
$fs = Get-Case 'fire_notsent'
Check (($fs.outcome -ceq 'NOT_SENT') -and ($fs.verdict -ceq 'NOT SENT')) ('(F) a stop that was not written: NOT_SENT, and the verdict is NOT SENT (got: ' + $fs.verdict + ')')
Test-MutantW 'nolatch-ignored' 'Invoke-HeadPlcStopFire' 'if (-not [bool]$hp.noStopLatch) {' 'if ($true) {' @(
    @{ name = 'plc-stays-armed'; run = { $c = Get-Case 'fire_nolatch'; ($c.state -ceq 'ARMED') -and (-not $c.epochMoved) } }
)
Test-MutantW 'verdict-always-acknowledged' 'Get-HeadPlcFireVerdict' "if (`$mode -ceq 'auto') {" "if (`$mode -ceq 'auto') { `$v = 'ACKNOWLEDGED' } elseif (`$false) {" @(
    @{ name = 'verdict-follows-the-plc'; run = { $a = Get-Case 'fire_nolatch'; $b = Get-Case 'fire_normal'; ($a.verdict -ceq 'SENT NOT CONFIRMED') -and ($b.verdict -ceq 'ACKNOWLEDGED') } }
)
Test-MutantW 'verdict-ignores-latch' 'Get-HeadPlcFireVerdict' "elseif ([bool]`$fr.latched) { `$v = 'ACKNOWLEDGED' }" "elseif (`$true) { `$v = 'ACKNOWLEDGED' }" @(
    @{ name = 'unlatched-stop-is-not-acknowledged'; run = { $a = Get-Case 'fire_nolatch'; ($a.verdict -ceq 'SENT NOT CONFIRMED') } }
)

# CLEAR_FAULT on a PLC that holds no latch (ARMED): ACKED, the PLC still ARMED. On a latched PLC with the right epoch: IDLE.
function Invoke-ClearCase([string]$startState) {
    New-FakeWorld @{ armModel = $true; startState = $startState }
    Step-Fake 200
    Send-Hp ('REQ id=3 op=CLEAR_FAULT epoch=' + [string]$script:hpsim.epoch)
    Step-Fake 500
    $o = @{ state = [string]$script:hpsim.state; out = @(Get-OutTexts); session = @(Get-HeadPlcSimSession) }
    Save-RefusedWords
    return $o
}
$script:caseDefs['clear_armed'] = { Invoke-ClearCase 'ARMED' }
$script:caseDefs['clear_latched'] = { Invoke-ClearCase 'STOP_LATCHED' }
$ca = Get-Case 'clear_armed'
Check (($ca.out -contains 'RES id=3 st=ACKED seq=1') -and ($ca.state -ceq 'ARMED') -and (@($ca.session | Where-Object { $_.what -ceq 'clear_fault_noop' }).Count -eq 1)) '(F) CLEAR_FAULT on a PLC with no latch is ACKED (returns 0) and does not disarm it (still ARMED)'
$cl = Get-Case 'clear_latched'
Check (($cl.out -contains 'RES id=3 st=ACKED seq=1') -and ($cl.state -ceq 'IDLE')) '(F) control: CLEAR_FAULT on a latched PLC with the right epoch leaves IDLE'
Test-MutantW 'clear-fault-disarms-an-armed-plc' 'Invoke-HpSessionEffect' '-cnotcontains [string]$hp.state) {' '-cnotcontains [string]$hp.state -and $false) {' @(
    @{ name = 'armed-plc-stays-armed'; run = { $c = Get-Case 'clear_armed'; ($c.state -ceq 'ARMED') } }
)

# ============ (G) g1-49: SUSPECT is answered at once; LEASE, REL and TOK are parsed like the sidecar's ============
$script:caseDefs['suspect'] = {
    New-FakeWorld
    Step-Fake 100
    Set-HeadPlcSimSuspectLost 8
    $n = @(Get-OutTexts).Count
    Send-Hp 'SUSPECT id=30 axes=1:2'
    $at = @(Get-OutTexts)
    $r = @{ immediate = @($at[$n..($at.Count - 1)]) }
    return $r
}
$script:caseDefs['suspect_arm'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 100
    Set-HeadPlcSimSuspectLost 4
    Send-Hp 'SUSPECT id=31 axes=none'
    Send-Hp 'STOPPED epoch=1'
    Step-Fake 300
    return @{ out = @(Get-OutTexts) }
}
$sp = Get-Case 'suspect'
Check (($sp.immediate.Count -eq 2) -and ($sp.immediate[0] -ceq 'SUBMITTED id=30') -and ($sp.immediate[1] -ceq 'RES id=30 st=DONE suspect=14')) ('(G) SUSPECT with an id is answered at once, before any time passes: SUBMITTED, then RES st=DONE with the effective mask 14 (the server''s 6 and the sidecar''s own 8; got: ' + ($sp.immediate -join ' | ') + ')')
$spa = Get-Case 'suspect_arm'
Check (($spa.out -contains 'RES id=31 st=DONE suspect=4') -and (@($spa.out | Where-Object { $_ -match 'id=31 st=DROPPED' }).Count -eq 0)) '(G) under the arm model the answer is not a verb job: a stop right after it does not drop it'
Test-MutantW 'suspect-not-answered' 'Send-HeadLinkLine' 'if ($sid -ge 1) {' 'if ($false) {' @(
    @{ name = 'answered-at-once'; run = { $c = Get-Case 'suspect'; ($c.immediate.Count -eq 2) -and ($c.immediate[1] -ceq 'RES id=30 st=DONE suspect=14') } }
)

# LEASE: a good lease gives a GRANT; a lease with a field missing, out of range, or from another thread changes nothing (and is counted).
function Invoke-LeaseCase([string]$tail, [int]$tidDelta = 0) {
    New-FakeWorld
    Step-Fake 100
    $tid = [int]$script:headLink.mainTid + $tidDelta
    # The world's own lease has aged out: only the lease under test counts.
    $script:hpsim.leaseAt = $null
    $script:hpsim.r8ok = $false
    Send-Lease $tail $tid
    Advance-Sim 60.0
    $o = @{ tok = (Send-Tok 8); wire = (Get-HeadPlcSimWireCounts) }
    return $o
}
$script:caseDefs['lease_good'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=1' }
$script:caseDefs['lease_noarmgen'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 fit=255 r8ok=1' }
$script:caseDefs['lease_fit256'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 armgen=0 fit=256 r8ok=1' }
$script:caseDefs['lease_r8ok2'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=2' }
$script:caseDefs['lease_resetwin2'] = { Invoke-LeaseCase ' resetwin=2 stopgen=0 armgen=0 fit=255 r8ok=1' }
$script:caseDefs['lease_wrongtid'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=1' 1 }
$script:caseDefs['lease_nofit'] = { Invoke-LeaseCase ' resetwin=0 stopgen=0 armgen=0' }
$lg = Get-Case 'lease_good'
Check (($lg.tok -match '^GRANT id=8 tok=G') -and ($lg.wire.bad_lease -eq 0) -and ($lg.wire.bad_lease_tid -eq 0)) ('(G) control: a well-formed lease from the main thread is taken (TOK is GRANTed: ' + $lg.tok + ')')
foreach ($bad in @(@('lease_noarmgen', 'a lease with no armgen', 'bad_lease'), @('lease_fit256', 'a lease with fit=256', 'bad_lease'), @('lease_r8ok2', 'a lease with r8ok=2', 'bad_lease'), @('lease_resetwin2', 'a lease with resetwin=2', 'bad_lease'), @('lease_wrongtid', 'a lease from another thread', 'bad_lease_tid'))) {
    $cb = Get-Case $bad[0]
    Check (($cb.tok -match '^DENY id=8 why=(lease|stale_st)') -and ([int]$cb.wire[$bad[2]] -eq 1)) ('(G) ' + $bad[1] + ' is dropped and counted as ' + $bad[2] + ' (the TOK is DENIED: ' + $cb.tok + ')')
}
$lnf = Get-Case 'lease_nofit'
Check ($lnf.tok -match '^DENY id=8 why=r8_undeclared') ('(G) a lease with fit and r8ok absent is taken as fit 255 and no declaration (r8_undeclared, as _on_lease reads it: ' + $lnf.tok + ')')
Test-MutantW 'lease-fields-unchecked' 'Send-HeadLinkLine' 'if (-not $leaseOk) {' 'if ($false) {' @(
    @{ name = 'lease-without-armgen-is-dropped'; run = { $c = Get-Case 'lease_noarmgen'; ($c.tok -match '^DENY') -and ([int]$c.wire.bad_lease -eq 1) } }
    @{ name = 'lease-with-fit-256-is-dropped'; run = { $c = Get-Case 'lease_fit256'; ($c.tok -match '^DENY') -and ([int]$c.wire.bad_lease -eq 1) } }
)
Test-MutantW 'lease-tid-unchecked' 'Send-HeadLinkLine' '-ne [long]$script:headLink.mainTid) {' '-eq [long]-777) {' @(
    @{ name = 'lease-from-another-thread-is-dropped'; run = { $c = Get-Case 'lease_wrongtid'; ($c.tok -match '^DENY') -and ([int]$c.wire.bad_lease_tid -eq 1) } }
)

# REL: only tok=G with a numeric gepoch and idle 0 or 1 is a REL; the arbiter releases only on the current gepoch with idle=1.
$script:caseDefs['rel'] = {
    New-FakeWorld
    Step-Fake 100
    $g = Send-Tok 5
    $ge = [regex]::Match($g, 'gepoch=(\d+)').Groups[1].Value
    $r = @{ grant = $g }
    Send-Hp ('REL tok=Z gepoch=' + $ge + ' idle=1 att_ms=0')
    $r.heldAfterWrongTok = [bool]$script:hpsim.held
    Send-Hp ('REL tok=G gepoch=x idle=1 att_ms=0')
    $r.heldAfterBadGepoch = [bool]$script:hpsim.held
    Send-Hp ('REL tok=G gepoch=' + $ge + ' idle=7 att_ms=0')
    $r.heldAfterBadIdle = [bool]$script:hpsim.held
    $r.bad = [int](Get-HeadPlcSimWireCounts).bad_rel
    Send-Hp ('REL tok=G gepoch=' + $ge + ' idle=1 att_ms=0')
    $r.heldAfterGood = [bool]$script:hpsim.held
    return $r
}
$rl = Get-Case 'rel'
Check ($rl.grant -match '^GRANT' -and $rl.heldAfterWrongTok -and $rl.heldAfterBadGepoch -and $rl.heldAfterBadIdle -and ($rl.bad -eq 3)) '(G) a REL with tok=Z, a gepoch that is not digits, or idle=7 is malformed: G stays held and three are counted'
Check (-not $rl.heldAfterGood) '(G) ... and a well-formed REL for the current gepoch with idle=1 releases G'
Test-MutantW 'rel-tok-unchecked' 'Send-HeadLinkLine' "([string]`$f['tok'] -cne 'G') -or " '' @(
    @{ name = 'rel-with-tok-z-is-malformed'; run = { $c = Get-Case 'rel'; $c.heldAfterWrongTok -and ($c.bad -eq 3) } }
)
Test-MutantW 'rel-idle-unchecked' 'Send-HeadLinkLine' "(@('0', '1') -cnotcontains [string]`$f['idle'])" '$false' @(
    @{ name = 'rel-with-idle-7-is-malformed'; run = { $c = Get-Case 'rel'; $c.heldAfterBadIdle -and ($c.bad -eq 3) } }
)

# TOK: an id that is not digits is malformed and not answered.
$script:caseDefs['tok_bad'] = {
    New-FakeWorld
    Step-Fake 100
    $n = @(Get-OutTexts).Count
    Send-Hp 'TOK id=abc want=G'
    $o = @(Get-OutTexts)
    return @{ answered = ($o.Count -gt $n); bad = [int](Get-HeadPlcSimWireCounts).bad_tok }
}
$tb = Get-Case 'tok_bad'
Check ((-not $tb.answered) -and ($tb.bad -eq 1)) '(G) a TOK whose id is not digits is malformed: no answer, counted'
Test-MutantW 'tok-id-unchecked' 'Send-HeadLinkLine' "if (-not [regex]::IsMatch(`$id, '^[0-9]{1,18}`$')) {" 'if ($false) {' @(
    @{ name = 'tok-with-bad-id-is-unanswered'; run = { $c = Get-Case 'tok_bad'; (-not $c.answered) -and ($c.bad -eq 1) } }
)

# ============ (H) g1-50: an aborted axis reads DONE = 0, ABORTED = 1, COUNT_VALID = 0 ============
$script:caseDefs['abort'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Step-Fake 400
    $r = @{ busyBefore = (Get-StField (Get-FreshSt) 'busy') }
    [void](Invoke-HeadPlcStopFire 'fidelity')
    $st = Get-FreshSt
    $r.busy = [int](Get-StField $st 'busy')
    $r.done = [int](Get-StField $st 'done')
    $r.aborted = [int](Get-StField $st 'aborted')
    $r.cv = [int](Get-StField $st 'cv')
    $r.state = [string]$script:hpsim.state
    Save-RefusedWords
    return $r
}
$ab = Get-Case 'abort'
Check (([int]$ab.busyBefore -band 1) -eq 1) '(H) control: axis 0 is BUSY before the stop (the move is in flight)'
Check ((($ab.busy -band 1) -eq 0) -and (($ab.done -band 1) -eq 0) -and (($ab.aborted -band 1) -eq 1) -and (($ab.cv -band 1) -eq 0)) ('(H) after the stop axis 0 reads BUSY 0, DONE 0, ABORTED 1, COUNT_VALID 0 (INTERFACE.md section 5.1; busy=' + $ab.busy + ' done=' + $ab.done + ' aborted=' + $ab.aborted + ' cv=' + $ab.cv + ')')
Test-MutantW 'abort-sets-done' 'Stop-HpMoves' '$hp.doneBit[$a] = $false' '$hp.doneBit[$a] = $true' @(
    @{ name = 'aborted-axis-is-not-done'; run = { $c = Get-Case 'abort'; (($c.done -band 1) -eq 0) -and (($c.aborted -band 1) -eq 1) } }
)
$bad44 = [regex]::Matches($fakeText, '(\(|: )INTERFACE\.md section 4\.4\)')
Check ($bad44.Count -eq 0) '(H) the fake no longer cites INTERFACE.md section 4.4 (the order inside one scan) for the abort rule'
Check (([regex]::Matches($fakeText, 'INTERFACE\.md section 5\.1')).Count -ge 3) '(H) ... it cites section 5.1 (stop events and what a latch does), which says DONE = 0, ABORTED = 1'
$iface = [System.IO.File]::ReadAllText((Join-Path $Root 'head-plc/INTERFACE.md'))
Check ($iface -match 'BUSY = 0, DONE = 0, ABORTED = 1, COUNT_VALID = 0') '(H) head-plc/INTERFACE.md section 5.1 still says BUSY = 0, DONE = 0, ABORTED = 1, COUNT_VALID = 0 (the contract the fake follows)'

# ============ (I) regression review ranks 18 and 41 ============
# Rank 18 (sim-contract-03): a TOK while G is held. GantryArbiter.grant runs the refusals of a first grant before it looks at `held` (review item 5): the server forgets its
# grant when it resets and the sidecar does not, so the state under the held G may have changed. A refusal live gives DENY and G stays held (nothing is revoked, so no Z move
# is admitted that was refused before); none gives a GRANT with the gepoch G already has. The fake used to answer GRANT whenever G was held. The refusal made live here is an
# undeclared R8 (a LEASE with r8ok = 0), the first refusal after the axes that are up.
$script:caseDefs['tokheld'] = {
    New-FakeWorld
    Step-Fake 200
    $r = @{}
    $r.first = Send-Tok 1
    $r.heldFirst = [bool]$script:hpsim.held
    $r.gepochFirst = [long]$script:hpsim.gepoch
    $r.again = Send-Tok 2
    $r.gepochAgain = [long]$script:hpsim.gepoch
    Send-Lease ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=0'
    $r.denied = Send-Tok 3
    $r.heldDenied = [bool]$script:hpsim.held
    $r.gepochDenied = [long]$script:hpsim.gepoch
    Send-Hp ('REQ id=9 op=MOVE_ABS ax=0' + $zReq)
    $r.zRefused = (@(Get-OutTexts) -contains 'RES id=9 st=REFUSED why=token')
    Send-Lease ' resetwin=0 stopgen=0 armgen=0 fit=255 r8ok=1'
    $r.regrant = Send-Tok 4
    $r.gepochRegrant = [long]$script:hpsim.gepoch
    return $r
}
$th = Get-Case 'tokheld'
Check (($th.first -match '^GRANT id=1 tok=G gepoch=[0-9]+$') -and $th.heldFirst) '(I) rank 18 control: the first TOK is a GRANT and G is held'
Check (($th.again -ceq ('GRANT id=2 tok=G gepoch=' + $th.gepochFirst)) -and ($th.gepochAgain -eq $th.gepochFirst)) '(I) rank 18: a TOK while G is held and no refusal is live is a GRANT with the same gepoch'
Check ($th.denied -ceq 'DENY id=3 why=r8_undeclared ax=4') ('(I) rank 18: a TOK while G is held with a refusal live is DENY (r8_undeclared, ax=4), not GRANT (' + $th.denied + ')')
Check ($th.heldDenied -and ($th.gepochDenied -eq $th.gepochFirst)) '(I) rank 18: the DENY keeps G held and the gepoch where it was (nothing is revoked)'
Check ($th.zRefused) '(I) rank 18: a Z move is still refused why=token while G is held after the DENY'
Check (($th.regrant -ceq ('GRANT id=4 tok=G gepoch=' + $th.gepochFirst)) -and ($th.gepochRegrant -eq $th.gepochFirst)) '(I) rank 18: with the refusal gone the same TOK is a GRANT with the same gepoch again'
Test-MutantW 'tok-held-grants-unconditionally' 'Send-HeadLinkLine' '        $rf = Get-HpArbiterRefusal $now
' "        if ([bool]`$hp.held) { Add-HpOut ('GRANT id=' + `$id + ' tok=G gepoch=' + [string]`$hp.gepoch); return 'sent' }
        `$rf = Get-HpArbiterRefusal `$now
" @(
    @{ name = 'held-and-refused-is-denied'; run = { $c = Get-Case 'tokheld'; $c.denied -ceq 'DENY id=3 why=r8_undeclared ax=4' } }
    @{ name = 'held-and-refused-keeps-g'; run = { $c = Get-Case 'tokheld'; ($c.denied -match '^DENY ') -and $c.heldDenied } }
)
Test-MutantW 'tok-held-denial-revokes-g' 'Send-HeadLinkLine' '            Add-HpOut $dl
            return ''sent''
        }
        if ([bool]$hp.held) {' '            $hp.held = $false
            Add-HpOut $dl
            return ''sent''
        }
        if ([bool]$hp.held) {' @(
    @{ name = 'a-denial-keeps-g-held'; run = { $c = Get-Case 'tokheld'; $c.heldDenied -and ($c.gepochDenied -eq $c.gepochFirst) } }
)

# Rank 41 (sim-contract-05): the two known differences of the fake's header. Entry 1, age_ms: the sidecar writes the age of the STATUS read when it writes the line; the fake writes
# 0 unless the age model is on. Entry 2, the busy form: while a command holds the link lock the sidecar writes an ST from the newest STATUS with its real age and no done, aborted,
# cv, z or r, and no grant sees that STATUS as an axis snapshot.
$script:caseDefs['stage'] = {
    New-FakeWorld
    Step-Fake 200
    $r = @{}
    Invoke-HpPoll ([double][MachineSim]::Now)
    Advance-Sim 80.0
    $r.defaultAge = Get-StField (Get-HpStLine) 'age_ms'
    Set-HeadPlcSimStAge $true 0.0
    $r.modelAge = Get-StField (Get-HpStLine) 'age_ms'
    Set-HeadPlcSimStAge $true 400.0
    $r.modelExtra = Get-StField (Get-HpStLine) 'age_ms'
    Set-HeadPlcSimStAge $false 0.0
    $r.backToZero = Get-StField (Get-HpStLine) 'age_ms'
    return $r
}
$script:caseDefs['staleserver'] = {
    New-FakeWorld
    Invoke-SimTicks 4
    $r = @{}
    $r.before = Get-HeadPlcProblem ([double](Get-MonoMs))
    $r.staleBefore = Test-HeadPlcStStale $script:headLink ([double](Get-MonoMs))
    Set-HeadPlcSimStAge $true 400.0
    Invoke-SimTicks 6
    $r.after = Get-HeadPlcProblem ([double](Get-MonoMs))
    $r.staleAfter = Test-HeadPlcStStale $script:headLink ([double](Get-MonoMs))
    $r.ageSeen = [double]$script:headLink.st.ageMs
    Set-HeadPlcSimStAge $false 0.0
    Invoke-SimTicks 6
    $r.back = Get-HeadPlcProblem ([double](Get-MonoMs))
    return $r
}
$script:caseDefs['busy'] = {
    New-FakeWorld
    Set-HeadPlcSimBusyPasses $true
    Step-Fake 200
    $r = @{}
    Send-Hp ('REQ id=1 op=MOVE_ABS ax=0' + $zReq)
    Step-Fake 60
    $tx = @(Get-OutTexts)
    $r.writing = ($tx -contains 'RES id=1 st=WRITING') -and (@($tx | Where-Object { $_ -match '^RES id=1 st=ACKED' }).Count -eq 0)
    $snapAt0 = $script:hpsim.snapAt
    Advance-Sim 20.0
    Invoke-HpPoll ([double][MachineSim]::Now)
    $r.busyLine = Get-HpStLine
    $r.snapKept = ($script:hpsim.snapAt -eq $snapAt0)
    Step-Fake 400
    Invoke-HpPoll ([double][MachineSim]::Now)
    $r.fullLine = Get-HpStLine
    return $r
}
$sa = Get-Case 'stage'
Check (($sa.defaultAge -ceq '0') -and ($sa.backToZero -ceq '0')) '(I) rank 41 (1): by default the fake writes age_ms=0 even when the snapshot is 80 ms old (the known difference)'
Check (($sa.modelAge -ceq '80') -and ($sa.modelExtra -ceq '480')) ('(I) rank 41 (1): with the age model on, age_ms is the whole ms since the poll (80) plus the extra for a slow axis read (400): ' + $sa.modelAge + ', ' + $sa.modelExtra)
$ss = Get-Case 'staleserver'
Check (([string]$ss.before -ceq '') -and (-not $ss.staleBefore)) '(I) rank 41 (1): control: with the default fake the server reads its newest ST as fresh and the head problem is empty'
Check ($ss.staleAfter -and ([string]$ss.after -like 'head_plc_link_down*no fresh status*') -and ($ss.ageSeen -ge 400.0)) ('(I) rank 41 (1): with lines that arrive 400 ms old the server reads them as stale and its head problem is head_plc_link_down (no fresh status): the stale-ST refusal is produced by the fake (' + $ss.after + ')')
Check ([string]$ss.back -ceq '') '(I) rank 41 (1): with the age model off again the next lines are fresh and the problem is gone'
$bz = Get-Case 'busy'
$bl = [string]$bz.busyLine
$bage = Get-StField $bl 'age_ms'
Check ($bz.writing) '(I) rank 41 (2): before the busy pass the REQ is WRITING and not yet ACKED (the command holds the link lock)'
Check (($bl -match '^ST age_ms=') -and ($null -eq (Get-StField $bl 'done')) -and ($null -eq (Get-StField $bl 'aborted')) -and ($null -eq (Get-StField $bl 'cv')) -and ($null -eq (Get-StField $bl 'z')) -and ($null -eq (Get-StField $bl 'r')) -and ($null -ne (Get-StField $bl 'done_seq')) -and ($null -ne (Get-StField $bl 'suspect')) -and ($null -ne (Get-StField $bl 'afm'))) ('(I) rank 41 (2): a poll that falls while a REQ is WRITING gives the busy form: the status fields and done_seq, suspect, awdog and afm, and no done, aborted, cv, z or r (' + $bl + ')')
Check (($null -ne $bage) -and ([long]$bage -ge 20)) ('(I) rank 41 (2): the busy form carries the real age of the snapshot it repeats, even with the age model off (age_ms=' + $bage + ', at least the 20 ms that passed)')
Check ($bz.snapKept) '(I) rank 41 (2): a busy pass does not refresh the snapshot the arbiter judges a grant on'
$fl = [string]$bz.fullLine
Check (($null -ne (Get-StField $fl 'done')) -and ($null -ne (Get-StField $fl 'aborted')) -and ($null -ne (Get-StField $fl 'cv')) -and ($null -ne (Get-StField $fl 'z')) -and ($null -ne (Get-StField $fl 'r')) -and ((Get-StField $fl 'age_ms') -ceq '0')) '(I) rank 41 (2): once the REQ is no longer being written the next poll gives the full form again, with age_ms=0'
$kdBlock = [regex]::Match($fakeTextLf, '(?s)# KNOWN DIFFERENCES FROM head_link_service\.py\..*?\r?\n\r?\n').Value
$kdEntries = @([regex]::Matches($kdBlock, '(?m)^#   ([0-9]+)\. '))
Check (($kdBlock -ne '') -and ($kdEntries.Count -eq 2) -and ($kdBlock -match 'Set-HeadPlcSimStAge') -and ($kdBlock -match 'Set-HeadPlcSimBusyPasses') -and ($null -ne (Get-Command Set-HeadPlcSimStAge -ErrorAction SilentlyContinue)) -and ($null -ne (Get-Command Set-HeadPlcSimBusyPasses -ErrorAction SilentlyContinue))) '(I) rank 41: the fake''s header lists the two known differences, and each names the setter that turns its model on (both exist)'
Test-MutantW 'age-never-written' 'Get-HpStLine' 'if ([bool]$hp.busyPass -or [bool]$hp.stAgeReal) {' 'if ($false) {' @(
    @{ name = 'age-model-gives-the-snapshot-age'; run = { $c = Get-Case 'stage'; ($c.modelAge -ceq '80') -and ($c.modelExtra -ceq '480') } }
    @{ name = 'the-server-sees-a-stale-line'; run = { $c = Get-Case 'staleserver'; $c.staleAfter } }
    @{ name = 'busy-form-carries-a-real-age'; run = { $c = Get-Case 'busy'; [long](Get-StField ([string]$c.busyLine) 'age_ms') -ge 20 } }
)
Test-MutantW 'busy-age-needs-the-model' 'Get-HpStLine' 'if ([bool]$hp.busyPass -or [bool]$hp.stAgeReal) {' 'if ([bool]$hp.stAgeReal) {' @(
    @{ name = 'busy-form-carries-a-real-age'; run = { $c = Get-Case 'busy'; [long](Get-StField ([string]$c.busyLine) 'age_ms') -ge 20 } }
)
Test-MutantW 'age-extra-ignored' 'Get-HpStLine' '$ageMs = $ageMs + [long][Math]::Floor([double]$hp.stAgeExtraMs)' '$ageMs = $ageMs' @(
    @{ name = 'a-slow-axis-read-adds-its-ms'; run = { $c = Get-Case 'stage'; $c.modelExtra -ceq '480' } }
    @{ name = 'the-server-sees-a-stale-line'; run = { $c = Get-Case 'staleserver'; $c.staleAfter } }
)
Test-MutantW 'busy-form-keeps-axis-fields' 'Get-HpStLine' 'if (-not [bool]$hp.busyPass) {' 'if ($true) {' @(
    @{ name = 'busy-form-has-no-axis-fields'; run = { $c = Get-Case 'busy'; $null -eq (Get-StField ([string]$c.busyLine) 'done') } }
)
Test-MutantW 'busy-pass-never' 'Invoke-HpPoll' 'if ($wr) {' 'if ($false) {' @(
    @{ name = 'busy-form-has-no-axis-fields'; run = { $c = Get-Case 'busy'; $null -eq (Get-StField ([string]$c.busyLine) 'done') } }
    @{ name = 'busy-pass-keeps-the-snapshot'; run = { $c = Get-Case 'busy'; $c.snapKept } }
)
Test-MutantW 'busy-pass-refreshes-the-snapshot' 'Invoke-HpPoll' '            $hp.nextPollAt = $now + 50.0
            return
' '            $hp.nextPollAt = $now + 50.0
' @(
    @{ name = 'busy-pass-keeps-the-snapshot'; run = { $c = Get-Case 'busy'; $c.snapKept } }
)

# Regression review rank 19 support: Set-HeadPlcSimExpireNext takes an op (as Set-HeadPlcSimRefuseNext and Set-HeadPlcSimLostNext do), so that the ARM of the arm sequence can expire
# without the CLEAR_FAULT before it using the injection up. With no op it is what it was: the next REQ, whatever it is.
$script:caseDefs['expireop'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    $script:hpsim.expireAfterMs = 200.0
    $r = @{}
    Set-HeadPlcSimExpireNext $true 'ARM'
    Send-Hp 'REQ id=5 op=VALVE_SET mask=1 value=0'
    Step-Fake 600
    $r.mismatchExpired = (@(Get-OutTexts) -contains 'RES id=5 st=EXPIRED')
    $r.mismatchWritten = (Test-OutHas '^RES id=5 st=(ACKED|DONE)')
    $r.flagKept = [bool]$script:hpsim.expireNext
    Set-HeadPlcSimExpireNext $true 'VALVE_SET'
    Send-Hp 'REQ id=6 op=VALVE_SET mask=1 value=0'
    Step-Fake 600
    $r.matchExpired = (@(Get-OutTexts) -contains 'RES id=6 st=EXPIRED')
    $r.flagUsed = -not [bool]$script:hpsim.expireNext
    Set-HeadPlcSimExpireNext $true
    Send-Hp 'REQ id=7 op=VALVE_SET mask=1 value=0'
    Step-Fake 600
    $r.anyExpired = (@(Get-OutTexts) -contains 'RES id=7 st=EXPIRED')
    return $r
}
$xo = Get-Case 'expireop'
Check ((-not $xo.mismatchExpired) -and $xo.mismatchWritten -and $xo.flagKept) '(I) rank 19 support: an expire-next naming ARM leaves a VALVE_SET REQ alone (it is written, not expired) and stays set for the ARM'
Check ($xo.matchExpired -and $xo.flagUsed) '(I) rank 19 support: an expire-next naming VALVE_SET expires the next VALVE_SET REQ (EXPIRED after the 200 ms the case sets) and is used up'
Check ($xo.anyExpired) '(I) rank 19 support: an expire-next with no op expires the next REQ, whatever its op, as it always did'
Test-MutantW 'expire-op-filter-ignored' 'Receive-HpReq' "(([string]`$hp.expireNextOp -ceq '') -or ([string]`$hp.expireNextOp -ceq `$op))" '$true' @(
    @{ name = 'a-mismatched-op-is-not-expired'; run = { $c = Get-Case 'expireop'; (-not $c.mismatchExpired) -and $c.flagKept } }
)

# ============ (A, last) every REFUSED word the fake wrote in this file is in the real vocabulary ============
$seen = @($script:allRefused.Keys)
$outside = @($seen | Where-Object { -not $vocab.ContainsKey($_) })
Check (($seen.Count -ge 7) -and ($outside.Count -eq 0)) ('(A) every REFUSED word the fake wrote in this file is in the real vocabulary (' + $seen.Count + ' distinct: ' + (($seen | Sort-Object) -join ', ') + '; outside: ' + ($outside -join ', ') + ')')
foreach ($w in @('limit', 'stop_latched', 'wdog_tripped', 'not_armed', 'valve_mask', 'rehome_required', 'link_down')) {
    Check ($script:allRefused.ContainsKey($w)) ("(A) the file made the fake write '" + $w + "' (so the vocabulary check is not vacuous)")
}
$script:caseDefs['emit'] = {
    New-FakeWorld @{ armModel = $true; startState = 'ARMED' }
    Step-Fake 200
    Send-Hp 'REQ id=5 op=VALVE_SET mask=256 value=0'
    Step-Fake 400
    return @{ words = @(Get-HeadPlcSimRefusedWords) }
}
Test-MutantW 'invented-refusal-word' 'Get-HpPlcRejection' "{ return 'valve_mask' }" "{ return 'valve_bad' }" @(
    @{ name = 'emitted-words-are-real'; run = { $c = Get-Case 'emit'; $o = @($c.words | Where-Object { -not (Test-HeadPlcRefusedWord $_) }); ($c.words.Count -ge 1) -and ($o.Count -eq 0) } }
)

# ============ the isolation rule: the fake's new code opens nothing ============
Check ($fakeText -notmatch '(?i)Net\.Sockets|TcpClient|UdpClient|Invoke-WebRequest|Start-Process|\bping\b|192\.168\.') '(isolation) the fake names no socket, no process, no ping and no machine address'
Check ($fakeText -notmatch '\?\.|\?\?') '(isolation) the fake uses no null-conditional or null-coalescing operator (not in Windows PowerShell 5.1)'

Remove-HeadPlcSim

# Regression review rank 51 (tests-06): the temporary folder made at the top of this file is removed before the summary, as test_head_plc_arm.ps1 and test_server_review.ps1 remove theirs
# (Remove-HeadPlcSim resets the fake's state and removes no folder). A folder that cannot be removed is not a failure of the checks above; the next check says whether it is gone.
# [Re-review of fix chain 2, item 15 (tests-06): the second check that stood here, a Contains() of the removal's text on this file's own text (and the variable that held it), tested that this file contains a string that sat on its own line, so deleting the
# removal left it green; it is deleted. "Gone" is the real check: $simDir is made at the top of the file, so a removal that is deleted or commented out leaves the folder and fails it.]
$simDirGone = $false
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$simDirGone = -not (Test-Path -LiteralPath $simDir)
Check $simDirGone '(cleanup) the temporary folder this run made (hpfid-...) is gone'
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal
'failures: ' + $fails
if ($fails -gt 0) { exit 1 }
