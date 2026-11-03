# Offline test of the cycle executor (production-cycle plan step 18, 2026-10-22), on the machine simulator.
#
# The executor (cycle.ps1, below the RUN EXECUTOR BEGIN marker) is stepped by the server's tick and moves the machine through the
# server's own primitives (Start-GantryMoveTo, Move-NozzleZ, Move-NozzleR) in AIR mode: the head goes to a feeder, lowers a nozzle to hover
# above where it would pick, goes to the place point, lowers to hover above where it would place, and turns R by the part's angle and back.
# Nothing is picked: no vacuum, no feeder stroke, no pump. (Plan step 20's pick_to_reject mode - feeder strokes, vacuum, a part picked and
# dropped at the reject station - is tested in scripts/test_cycle_pick.ps1 and scripts/test_cycle_pick_sweeps.ps1 on the same simulator; the
# air-mode checks below are unchanged by it, and (0) pins where in the executor each of its new hardware calls may be made.)
# This test runs it against scripts/sim/machine_sim.ps1, which models the three
# controllers and the world and WATCHES THE PHYSICAL STATE (not the server's belief): the real server functions, the real tick
# (Invoke-MachineTick), the real stop core (Invoke-Stop) and the real second stop door's functions run on the model's clock, and every ZMC
# call, board datagram and board report goes to the model. No socket is opened, no address is contacted, and nothing is slept for.
#
#   (0)  the files: the executor's code (below the marker) names no sender, no socket, no sleep and none of the frames the cycle never
#        sends, reaches hardware only through nine server primitives (the gantry move, Z, R, the stop, the vacuum, the two ends of the blow
#        pair, the feeder stroke and the lower lamp - plan step 20 added the last five), each called from exactly the places pinned in (0),
#        and every safety-relevant comment block restates the standing residuals;
#        the simulator is UTF-8 with a BOM and LF and its C# is C# 5;
#   (1)  the monitors FIRE: each one is shown to catch the thing it watches (a monitor that cannot fire proves nothing);
#   (2)  the machine comes up in the simulator the way the operator brings it up;
#   (3)  a full air run of 2 boards x 6 parts completes with no drag, no crash and nothing closer to the board than hover, never sleeps,
#        never runs more than 8 ops in a tick, sends no vacuum, no feeder stroke, no pump and none of the forbidden frames, and leaves the net
#        R of every nozzle at zero; the same with the head's z,<p>,s reports on; the journal and the checkpoint say what happened;
#   (4)  every fault is injected at three places in a run (before the first op, before a pick descent, before the place move of a part whose
#        R is turned) and ends 'stopped' with its code, the board frames BEFORE the ZMC's RAPIDSTOP(2), nothing sent after the stop, every
#        feeder at rest, and a checkpoint that agrees with the physical R;
#   (5)  negative tests: a Z model faster than the lift IS caught by the drag monitor, and a wrong nozzle offset IS caught at the pocket;
#   (6)  what the executor cannot see: a datagram lost on the way, and a gantry board that restarted in air mode;
#   (7)  the status block makes no ZMC call during a run;
#   (8)  a restart mid-run loads the run as 'interrupted' and sends nothing;
#   (9)  the refusals of Start-Run, the preflight's code for each condition, and the pause / resume / abandon API;
#  (10)  a STOP or a lost ZMC while paused ends the run stopped; nothing resumes by itself;
#  (11)  the console's presence branch by branch (plan step 19);
#  (12)  the review of step 19: the first-run record on every ending and when it cannot be written, the console_lost branches of Resume-Run
#        and Request-Pause, the resume's check of the three data files (run_files_changed), a finished run's pause request, and the plan
#        check that asks the ZMC nothing while a run steps.
#
# The STOP-at-every-op sweeps and the pause-at-every-op sweeps are in scripts/test_cycle_sweeps.ps1 (same simulator, a file of their own so
# that each stays inside the runner's time limit); the guards of the review rounds (exact frames, holds and bounds, restart states, limit
# and R counts, the run block in a STOP's answer, the unreadable checkpoint) are in scripts/test_cycle_guards.ps1.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor does what it is written to do against that model; it measures nothing about the real machine. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected on the
# machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of 106r on a Z lift is
# unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. The first real run happens only with hamed present and
# a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_sim.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_cycle_sim.ps1 - it opens no socket and contacts no address)
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
# The operator's culture: no number the executor formats or parses may depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
# A check that lists what was wrong when it fails.
function Get-SinceMark([int]$mark) { return ([MachineSim]::Timeline.Count - $mark) }
function Check-Clean($problems, [string]$what) {
    $list = @($problems | Where-Object { $null -ne $_ -and [string]$_ -ne "" })
    if ($list.Count -eq 0) { Check $true $what } else { Check $false ($what + " - " + ($list -join " | ")) }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclesim-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

# =====================================================================================================================
# (0) The files
# =====================================================================================================================
$cyclePath = Join-Path $Root "cycle.ps1"
$simPath = Join-Path $PSScriptRoot "sim/machine_sim.ps1"
$cycleText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $cyclePath).Path, [System.Text.Encoding]::UTF8)
$marker = "# === RUN EXECUTOR BEGIN"
$mi = $cycleText.IndexOf($marker)
Check ($mi -gt 0 -and $cycleText.IndexOf($marker, $mi + 1) -lt 0) "(0) cycle.ps1 has the executor marker once"
$execText = $cycleText.Substring($mi)
$tokens = $null; $perr = $null
$execAst = [System.Management.Automation.Language.Parser]::ParseInput($execText, [ref]$tokens, [ref]$perr)
Check (@($perr).Count -eq 0) "(0) the executor's code parses clean"
$simBytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $simPath).Path)
$cycleBytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $cyclePath).Path)
Check ($simBytes.Length -gt 3 -and $simBytes[0] -eq 0xEF -and $simBytes[1] -eq 0xBB -and $simBytes[2] -eq 0xBF) "(0) machine_sim.ps1 is UTF-8 with a BOM"
Check (-not ($simBytes -contains 13)) "(0) machine_sim.ps1 has LF line ends"
Check (-not ($cycleBytes -contains 13)) "(0) cycle.ps1 has LF line ends"
$simNonAscii = 0
for ($i = 3; $i -lt $simBytes.Length; $i++) { if ($simBytes[$i] -gt 127) { $simNonAscii++ } }
Check ($simNonAscii -eq 0) "(0) machine_sim.ps1 is plain ASCII after its BOM (Windows PowerShell 5.1 reads a BOM file as UTF-8)"
$simErr = $null; $simTok = $null
$simAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $simPath).Path, [ref]$simTok, [ref]$simErr)
Check (@($simErr).Count -eq 0) "(0) machine_sim.ps1 parses clean"

# The model's C# must compile as C# 5 (Windows PowerShell 5.1's compiler): no C# 6 and later constructs.
$cs = [string]$script:MachineSimSource
# Strings and comments are taken out first: a regular expression inside a string literal is not a C# construct.
$csCode = [regex]::Replace($cs, '"(?:[^"\\\r\n]|\\.)*"', '""')
$csCode = [regex]::Replace($csCode, '//[^\r\n]*', '')
$csRules = @(
    @{ re = '\?\.'; what = 'the null-conditional operator (?.)' }
    @{ re = '\$"'; what = 'an interpolated string ($"")' }
    @{ re = 'nameof\s*\('; what = 'nameof' }
    @{ re = '\)\s*=>\s*[^{\s]'; what = 'an expression-bodied member or lambda body without braces after a parameter list' }
    @{ re = '\{\s*get;\s*(set;)?\s*\}\s*='; what = 'an auto-property initializer' }
    @{ re = '\bis\s+[A-Za-z_][A-Za-z0-9_<>]*\s+[a-z_][A-Za-z0-9_]*\s*[)&|]'; what = 'a pattern-matching "is Type name"' }
    @{ re = '\bthrow\s+[^;]*\?\?'; what = 'a throw expression' }
    @{ re = '\?\['; what = 'the null-conditional index (?[])' }
    @{ re = '\bdefault\s*\)'; what = 'a bare default literal' }
    @{ re = '\bvar\s*\('; what = 'a deconstruction' }
)
foreach ($rule in $csRules) { Check (-not [regex]::IsMatch($csCode, $rule.re)) ("(0) the model's C# uses no " + $rule.what) }
$outDecl = @($csCode -split "`n" | Where-Object { $_ -match '\bout\s+(var|int|long|double|float|string|bool|char)\s+\w+' -and $_ -notmatch '\b(static|public|private|protected|internal)\b' })
Check ($outDecl.Count -eq 0) "(0) the model's C# declares no out variable in a call (only in method signatures)"
Check ($cs.Contains('using System;')) "(0) the model's C# is a plain compilation unit (using System)"

# What the executor may call. Its commands, from the AST (comments are not code).
$cmdNames = @{}
# Every call of the executor's code, with the function it is made in and its text (plan step 20 pins the call sites of the new hardware
# calls below: where a call is made is part of what makes it safe, not only that it is made).
$allCalls = @()
foreach ($c in $execAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
    $nm = $c.GetCommandName()
    if ($null -ne $nm) {
        $cmdNames[$nm] = $true
        $inFn = ''
        $up = $c.Parent
        while ($null -ne $up) {
            if ($up -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFn = [string]$up.Name; break }
            $up = $up.Parent
        }
        $allCalls += ,@{ name = [string]$nm; fn = $inFn; text = ([regex]::Replace([string]$c.Extent.Text, '\s+', ' ')) }
    }
}
function Get-CallSitesOf([string]$name) { return @($allCalls | Where-Object { $_.name -ceq $name }) }
# The server primitives the executor reaches the machine through. Plan step 20 added five to the four of step 18: the vacuum, the two ends
# of the blow pair, the feeder stroke and the lower lamp. Each is called from the places pinned below and from no other, and nothing else
# the executor calls reaches a board or the ZMC (the denied list and the Send-*/Zmc-*/Udp rule below).
$hardware = @('Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Set-NozzleVacuum', 'Start-BlowPair', 'End-BlowPair', 'Add-FeederStroke', 'Set-Lamp')
$denied = @('Send-Head-Udp', 'Send-Gantry-Udp', 'Send-VacuumFrame', 'Send-SentinelFrame', 'Send-StopFrame', 'Zmc-Exec', 'Start-Sleep', 'Invoke-Arm', 'Invoke-HeadInit', 'Set-Datum',
            'Disable-Drives', 'Enter-SafeState', 'Invoke-SoftwareStop', 'Clear-FeederQueue',
            'Invoke-WebRequest', 'Invoke-RestMethod', 'Test-Connection', 'Set-Content', 'Add-Content', 'Out-File', 'Remove-Item', 'Invoke-Expression', 'Start-Process',
            'Invoke-GantryMoveCommand', 'Cancel-GantryAxis', 'Set-GantryProfileChecked', 'Move-GantryAxis')
$hit = @()
foreach ($d in $denied) { if ($cmdNames.ContainsKey($d)) { $hit += $d } }
Check ($hit.Count -eq 0) ("(0) the executor calls no sender, sleep, stop-core internal or file command, and no frame sender of its own: " + ($hit -join ", "))
# Send-GantryTokRequest is the one Send-* name the executor may call (plan step S10b, section 5.1): it sends the TOK request to the head-PLC
# sidecar and nothing to a board or the ZMC. The reachability check below proves that (it is not one of the nine primitives), and its one
# call site is pinned with the others. The exemption was added in step S10c; see docs/SAFETY-RESIDUALS.md (2026-11-03, step S10c).
$sendLike = @($cmdNames.Keys | Where-Object { ($_ -like 'Send-*' -and $_ -ne 'Send-GantryTokRequest') -or $_ -like 'Zmc-*' -or $_ -like '*Udp*' })
Check ($sendLike.Count -eq 0) ("(0) the executor calls nothing named Send-*, Zmc-* or *Udp* except Send-GantryTokRequest (pinned below): " + ($sendLike -join ", "))
$pumpLike = @($cmdNames.Keys | Where-Object { $_ -match 'Pump' })
Check ($pumpLike.Count -eq 0) ("(0) the executor calls nothing that names the pump (the cycle never switches it): " + ($pumpLike -join ", "))
# The call sites, exactly. A site is 'function | the call as written': a new call, a moved call and a call with other arguments each fail.
function Test-CallSites([string]$what, [string]$name, $expected) {
    $got = @(Get-CallSitesOf $name | ForEach-Object { $_.fn + ' | ' + $_.text })
    $want = @($expected)
    $ok = ($got.Count -eq $want.Count) -and (@($want | Where-Object { $got -ccontains $_ }).Count -eq $want.Count)
    Check $ok ("(0) " + $what + " (found: " + ($got -join ' ; ') + ")")
}
function Test-CallFunctions([string]$what, [string]$name, $expectedFns) {
    $got = @(Get-CallSitesOf $name | ForEach-Object { $_.fn })
    $want = @($expectedFns)
    $ok = ($got.Count -eq $want.Count) -and (@($want | Where-Object { $got -ccontains $_ }).Count -eq $want.Count)
    Check $ok ("(0) " + $what + " (found in: " + ($got -join ', ') + ")")
}
Test-CallFunctions "Start-GantryMoveTo is called once, from Invoke-RunOp" 'Start-GantryMoveTo' @('Invoke-RunOp')
Test-CallFunctions "Move-NozzleZ is called once, from Invoke-RunOp" 'Move-NozzleZ' @('Invoke-RunOp')
Test-CallFunctions "Move-NozzleR is called once, from Invoke-RunOp" 'Move-NozzleR' @('Invoke-RunOp')
Test-CallFunctions "Invoke-Stop is called once, from Stop-RunFault (the only way the executor stops the machine)" 'Invoke-Stop' @('Stop-RunFault')
Test-CallSites "Set-NozzleVacuum is called twice and only in Invoke-RunOp: on for the pick (vacuum_on), off at the drop (vacuum_off)" 'Set-NozzleVacuum' @('Invoke-RunOp | Set-NozzleVacuum $n $true', 'Invoke-RunOp | Set-NozzleVacuum $n $false')
Test-CallSites "Start-BlowPair is called once, only in Invoke-RunOp (blow_on)" 'Start-BlowPair' @('Invoke-RunOp | Start-BlowPair $n')
Test-CallSites "End-BlowPair is called once, only in Invoke-RunOp (blow_off)" 'End-BlowPair' @('Invoke-RunOp | End-BlowPair $n')
Test-CallSites "Add-FeederStroke is called once, only in Add-CycleFeederStroke (the guarded stroke)" 'Add-FeederStroke' @('Add-CycleFeederStroke | Add-FeederStroke $fd $intervalMs')
Test-CallSites "Add-CycleFeederStroke is called once, only in Invoke-RunOp (the feed op)" 'Add-CycleFeederStroke' @('Invoke-RunOp | Add-CycleFeederStroke $r ([int]$op.feeder) ([int]$op.interval_ms)')
Test-CallSites "Set-Lamp is called once, only in Set-RunLowerLampOff and only to switch the lower lamp OFF" 'Set-Lamp' @("Set-RunLowerLampOff | Set-Lamp 'lower' `$false")
Test-CallSites "Set-RunLowerLampOff is called once, only in Complete-Run (a run that completed)" 'Set-RunLowerLampOff' @('Complete-Run | Set-RunLowerLampOff $r')
Test-CallFunctions "Test-FeederAtRest (the one fact of a stroke) is read once, in Invoke-RunOp (waitfeed)" 'Test-FeederAtRest' @('Invoke-RunOp')
# The gantry token request (plan step S10b, section 5.1): the executor asks the server for G from Step-GantryTokenRequest, and from nowhere else.
Test-CallSites "Send-GantryTokRequest is called once, only in Step-GantryTokenRequest (the TOK request to the sidecar; it sends no motion)" 'Send-GantryTokRequest' @('Step-GantryTokenRequest | Send-GantryTokRequest')
# Nothing starts or steers a run by itself: the server calls the executor's four entry points only from the four POST run routes of plan
# step 19, each from its own route and once (no start-up code, no tick, no helper function and no other route does), and the page's
# only reference to the start route is the production card's. A run starts only when a person presses Start (step 19's page test).
$srvErr = $null; $srvTok = $null
$srvAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'webui-server.ps1'), [ref]$srvTok, [ref]$srvErr)
$entryPoints = @('Start-Run', 'Resume-Run', 'Request-Pause', 'Abandon-Run')
$entryRoute = @{ 'Start-Run' = '/api/run/start'; 'Request-Pause' = '/api/run/pause'; 'Resume-Run' = '/api/run/resume'; 'Abandon-Run' = '/api/run/abandon' }
$srvCallAsts = @($srvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $null -ne $n.GetCommandName() -and $entryPoints -contains $n.GetCommandName() }, $true))
$strayCalls = @()
$callCount = @{}
foreach ($ca in $srvCallAsts) {
    $nm = $ca.GetCommandName()
    $callCount[$nm] = 1 + [int]$callCount[$nm]
    $inRoute = $false
    $up = $ca.Parent
    while ($null -ne $up) {
        if ($up -is [System.Management.Automation.Language.FunctionDefinitionAst]) { break }
        if ($up -is [System.Management.Automation.Language.IfStatementAst]) {
            foreach ($cl in $up.Clauses) {
                $condText = $cl.Item1.Extent.Text
                $body = $cl.Item2.Extent
                if ($condText.Contains('"' + $entryRoute[$nm] + '"') -and $condText.Contains('"POST"') -and $body.StartOffset -le $ca.Extent.StartOffset -and $ca.Extent.EndOffset -le $body.EndOffset) { $inRoute = $true }
            }
        }
        $up = $up.Parent
    }
    if (-not $inRoute) { $strayCalls += $nm }
}
Check ($strayCalls.Count -eq 0) ("(0) webui-server.ps1 calls Start-Run, Request-Pause, Resume-Run and Abandon-Run only from their own POST routes: no start-up code, no tick and no other route starts or steers a run (stray: " + ($strayCalls -join ", ") + ")")
$onceEach = $true
foreach ($e in $entryPoints) { if ([int]$callCount[$e] -ne 1) { $onceEach = $false } }
Check $onceEach ("(0) each of the four entry points is called exactly once in webui-server.ps1 (" + (($entryPoints | ForEach-Object { $_ + "=" + [int]$callCount[$_] }) -join ", ") + ")")
$srvRaw = [System.IO.File]::ReadAllText((Join-Path $Root 'webui-server.ps1'))
$pageRaw = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '../webui/index.html'))
$routeDefs = @('start', 'pause', 'resume', 'abandon') | ForEach-Object { ([regex]::Matches($srvRaw, [regex]::Escape('$urlPath -eq "/api/run/' + $_ + '" -and $method -eq "POST"'))).Count }
Check ((@($routeDefs | Where-Object { $_ -eq 1 }).Count -eq 4) -and ([regex]::Matches($srvRaw, [regex]::Escape('$urlPath -eq "/api/run/status" -and $method -eq "GET"'))).Count -eq 1) "(0) the server defines each run route (start, pause, resume, abandon as POST; status as GET) exactly once"
Check (([regex]::Matches($pageRaw, [regex]::Escape("'/api/run/start'"))).Count -eq 1) "(0) the page names the start route in exactly one place (the production card's constant)"
$reach = @($hardware | Where-Object { $cmdNames.ContainsKey($_) })
Check ($reach.Count -eq 9) ("(0) the executor reaches hardware through exactly nine server primitives: Start-GantryMoveTo, Move-NozzleZ, Move-NozzleR, Invoke-Stop (plan step 18) and Set-NozzleVacuum, Start-BlowPair, End-BlowPair, Add-FeederStroke, Set-Lamp (plan step 20) (found " + ($reach -join ", ") + ")")
# ... and nothing else the executor calls can reach a board or the ZMC, however indirectly: the server's call graph is worked out from its
# own source (a function reaches a sender when its body calls Send-Head-Udp, Send-Gantry-Udp or Zmc-Exec, or calls a function that does),
# and the executor's calls into it that reach a sender are exactly the nine and one reader (Test-AxesIdle asks the ZMC where the axes are;
# it moves nothing). A tenth would have to be named here by a person who has read it.
$srvCalls = @{}
foreach ($f in $srvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    $set = @{}
    foreach ($c in $f.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $cn = $c.GetCommandName()
        if ($null -ne $cn) { $set[[string]$cn] = $true }
    }
    $srvCalls[[string]$f.Name] = $set
}
$canSend = @{ 'Send-Head-Udp' = $true; 'Send-Gantry-Udp' = $true; 'Zmc-Exec' = $true }
$grew = $true
while ($grew) {
    $grew = $false
    foreach ($fnName in @($srvCalls.Keys)) {
        if ($canSend.ContainsKey($fnName)) { continue }
        foreach ($cn in @($srvCalls[$fnName].Keys)) {
            if ($canSend.ContainsKey($cn)) { $canSend[$fnName] = $true; $grew = $true; break }
        }
    }
}
$execOwn = @{}
foreach ($f in $execAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $execOwn[[string]$f.Name] = $true }
$reachesSenders = @($cmdNames.Keys | Where-Object { -not $execOwn.ContainsKey($_) -and $canSend.ContainsKey($_) } | Sort-Object)
$expectedReach = @($hardware + @('Test-AxesIdle') | Sort-Object)
Check (($reachesSenders -join ',') -ceq ($expectedReach -join ',')) ("(0) the server functions the executor calls that can reach a board or the ZMC are the nine and Test-AxesIdle, and no others (found: " + ($reachesSenders -join ", ") + ")")
$types = @($execAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] }, $true) | ForEach-Object { $_.TypeName.FullName })
$netTypes = @($types | Where-Object { $_ -match 'Net\.|Socket|Ping|IO\.Ports' })
Check ($netTypes.Count -eq 0) ("(0) the executor names no network, socket or serial type: " + ($netTypes -join ", "))
$strings = @($tokens | Where-Object { $_.Kind -eq 'StringLiteral' -or $_.Kind -eq 'StringExpandable' } | ForEach-Object { [string]$_.Value })
$forbiddenFrames = @('10185q', '10186k', '10187q', '101r', '10188k', '10188q', '1025q', '102w')
$badStr = @($strings | Where-Object { $forbiddenFrames -contains $_.Trim() -or $_ -match '^(00|01|10)[0-9-]+[A-Za-z]$' })
Check ($badStr.Count -eq 0) ("(0) no string of the executor's code is a board frame: " + ($badStr -join ", "))
# The forbidden frames are named where the header says they are never sent, and in no line of code.
$codeLines = @($execText -split "`n" | Where-Object { $_.TrimStart() -notmatch '^#' })
$frameInCode = @($codeLines | Where-Object { $line = $_; @($forbiddenFrames | Where-Object { $line -match [regex]::Escape($_) }).Count -gt 0 })
Check ($frameInCode.Count -eq 0) "(0) none of the frames the cycle never sends appears in a line of the executor's code"
Check ($execText -match '10185q' -and $execText -match '1025q' -and $execText -match '102w') "(0) the executor's header names the frames the cycle never sends"

# Every safety-relevant comment block restates the standing residuals (CLAUDE.md: a warning is never softened or dropped).
function Get-LeadingComment([string]$text, [string]$fn) {
    $m = [regex]::Match($text, '(?m)^function ' + [regex]::Escape($fn) + '\b')
    if (-not $m.Success) { return $null }
    $lines = $text.Substring(0, $m.Index).Split("`n")
    $keep = New-Object System.Collections.ArrayList
    for ($i = $lines.Count - 2; $i -ge 0; $i--) {
        if ($lines[$i].TrimStart().StartsWith('#')) { [void]$keep.Insert(0, $lines[$i]) } else { break }
    }
    return [regex]::Replace(($keep -join "`n"), '\s*\n\s*#\s*', ' ')
}
$headerComment = [regex]::Replace($execText.Substring(0, $execText.IndexOf('function Get-RunExecLimits')), '\s*\n#\s*', ' ')
$residualRules = @(
    @{ re = 'single-channel'; what = 'the single-channel E-stop that needs a person' }
    @{ re = '\bEDM\b|external device monitoring'; what = 'no external device monitoring (EDM)' }
    @{ re = 'guard interlock'; what = 'no guard interlock' }
    @{ re = 'travel limit'; what = 'no controller- or drive-enforced travel limit' }
    @{ re = '[Rr]acking'; what = 'racking undetected' }
    @{ re = 'acknowledge'; what = 'the vendor boards acknowledge nothing' }
    @{ re = '106r'; what = 'the effect of 106r on a Z lift is unproven' }
)
foreach ($rule in $residualRules) { Check ($headerComment -match $rule.re) ("(0) the executor's header restates " + $rule.what) }
foreach ($fn in @('Get-RunPreflightProblem', 'Get-RunWatchProblem', 'Invoke-RunOp', 'Stop-ActiveRun', 'Start-Run', 'Resume-Run', 'New-RunPickBatchOps', 'Add-CycleFeederStroke', 'Set-RunLowerLampOff')) {
    $blk = Get-LeadingComment $execText $fn
    $missing = @()
    if ($null -eq $blk) { $missing = @('the function') }
    else { foreach ($rule in $residualRules) { if ($blk -notmatch $rule.re) { $missing += $rule.what } } }
    Check ($missing.Count -eq 0) ("(0) the comment block of " + $fn + " restates the standing residuals" + $(if ($missing.Count -gt 0) { " - missing: " + ($missing -join "; ") } else { "" }))
}
$simAll = [System.Text.Encoding]::UTF8.GetString($simBytes, 3, $simBytes.Length - 3)
$simHeader = [regex]::Replace($simAll.Substring(0, $simAll.IndexOf('$script:MachineSimSource')), '\s*\n#\s*', ' ')
foreach ($rule in $residualRules) { Check ($simHeader -match $rule.re) ("(0) the simulator's header restates " + $rule.what) }

# The codes the executor can raise are the codes it lists, and nothing else (the page's table and the journal are keyed by them).
$codes = Get-RunFaultCodes
$raised = @{}
foreach ($m in [regex]::Matches($execText, "Stop-RunFault\s+\`$r\s+'([a-z_]+)'")) { $raised[$m.Groups[1].Value] = $true }
foreach ($m in [regex]::Matches($execText, "\`$fc\s*=\s*'([a-z_]+)'")) { $raised[$m.Groups[1].Value] = $true }
foreach ($m in [regex]::Matches($execText, "New-RunRefusal\s+\(?'([a-z_]+)'")) { $raised[$m.Groups[1].Value] = $true }
$unlisted = @($raised.Keys | Where-Object { @($codes.faults) -cnotcontains $_ -and @($codes.refusals) -cnotcontains $_ -and $_ -cne 'abandoned' })
Check ($unlisted.Count -eq 0) ("(0) every code the executor raises is in Get-RunFaultCodes: " + ($unlisted -join ", "))
Check ((@($codes.faults) | Sort-Object -Unique).Count -eq @($codes.faults).Count -and (@($codes.refusals) | Sort-Object -Unique).Count -eq @($codes.refusals).Count) "(0) the code lists have no duplicates"
Check (@($codes.faults | Where-Object { $codes.refusals -contains $_ }).Count -eq 0) "(0) no code is both a fault and a refusal"
$declaredNever = @($codes.faults | Where-Object { -not $raised.ContainsKey($_) -and $execText -notmatch ("'" + $_ + "'") })
Check ($declaredNever.Count -eq 0) ("(0) every listed fault code appears in the executor's code: " + ($declaredNever -join ", "))
Check (-not (@($codes.faults) -contains 'program_mismatch')) "(0) the fault list holds no code nothing raises (program_mismatch was removed)"

# =====================================================================================================================
# (1) The monitors FIRE
# =====================================================================================================================
$cfgBoardX = 160.0; $cfgBoardY = 150.0
Reset-SimWorld
$null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(-5000)"
Advance-Sim 2000
Check ([MachineSim]::ViolationCount('move_drives_off') -eq 0) "(1) a MOVE with the drives on is not a violation"

Reset-SimWorld
[MachineSim]::Wdog = $false
$null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(-5000)"
Check ([MachineSim]::ViolationCount('move_drives_off') -eq 1) "(1) the monitor sees a MOVE with the drives off (WDOG=0)"

Reset-SimWorld
$null = Zmc-Exec "BASE(1)"; $null = Zmc-Exec "MOVE(900000)"
Advance-Sim 12000
Check ([MachineSim]::ViolationCount('end_stop') -ge 1) "(1) the monitor sees the gantry driven past the end of the machine"

Reset-SimWorld
$null = Zmc-Exec "BASE(2)"; $null = Zmc-Exec "MOVE(20000)"
Check ([MachineSim]::ViolationCount('y2_moved_alone') -ge 1) "(1) the monitor sees a MOVE on Y2 while it follows Y1"

# A nozzle that goes down over the bed, away from every pocket.
Reset-SimWorld
$null = [MachineSim]::HeadSend("00-1500A")
Advance-Sim 3000
Check ([MachineSim]::ViolationCount('descent_off_target') -ge 1) "(1) the monitor sees a nozzle go below clear away from a pocket and a place point"
Check ([MachineSim]::ViolationCount('crash') -ge 1) "(1) the monitor sees a nozzle deeper than the bed under it"

# A nozzle down while the gantry moves.
Reset-SimWorld
$null = [MachineSim]::HeadSend("00-1500A")
Advance-Sim 3000
$null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(-20000)"
Advance-Sim 500
Check ([MachineSim]::ViolationCount('drag') -ge 1) "(1) the monitor sees a nozzle dragged across the bed (down while the gantry moves)"

# A Z-down datagram while the gantry moves.
Reset-SimWorld
$null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(-150000)"
Advance-Sim 100
Check ([MachineSim]::GantryMoving()) "(1) fixture: the gantry is still moving 100 ms into a 300 mm move"
$null = [MachineSim]::HeadSend("00-500A")
Check ([MachineSim]::ViolationCount('z_down_moving') -ge 1) "(1) the monitor sees a Z-down datagram reach the head board while the gantry moves"

# Closer to a surface than hover: over the board plane, 7 mm below home where the surface is at about 10.4 mm (hover 5 mm).
Reset-SimWorld
$null = Start-GantryMoveTo 160.0 150.0
$ok = Invoke-SimUntil { $null -eq $script:gantryTarget } 200
Check $ok "(1) the gantry arrives over the board (fixture)"
$null = [MachineSim]::HeadSend("00-800A")
Advance-Sim 3000
Check ([MachineSim]::ViolationCount('below_hover') -ge 1 -and [MachineSim]::ViolationCount('crash') -eq 0) "(1) the monitor sees a nozzle closer to the board than hover (and no crash)"

# A frame after the stop.
Reset-SimWorld
$null = [MachineSim]::HeadSend("106r")
$null = [MachineSim]::HeadSend("00500a")
$null = [MachineSim]::GantrySend("10188q")
$null = [MachineSim]::GantrySend("0105q")
$null = [MachineSim]::HeadSend("0011k")
Check ([MachineSim]::ViolationCount('after_stop') -ge 4) "(1) the monitor sees an R frame, a pump switch, a feeder pulse and a valve opened after a stop frame"
Reset-SimWorld
$null = Zmc-Exec "RAPIDSTOP(2)"
$null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(-1000)"
Check ([MachineSim]::ViolationCount('after_stop') -ge 1) "(1) the monitor sees a MOVE after a stop"

# The frames the cycle never sends.
Reset-SimWorld
foreach ($f in $forbiddenFrames) { $null = [MachineSim]::HeadSend($f) }
foreach ($f in $forbiddenFrames) { $null = [MachineSim]::GantrySend($f) }
Check ([MachineSim]::Forbidden.Count -eq 14) "(1) the monitor sees each of the seven forbidden frames on each board"

# A feeder left energised, and the physical R.
Reset-SimWorld
$null = [MachineSim]::GantrySend("0103q")
Check (@([MachineSim]::LeftOn()).Count -eq 1) "(1) a feeder energised and not released is seen"
$null = [MachineSim]::GantrySend("0103k")
Check (@([MachineSim]::LeftOn()).Count -eq 0) "(1) a feeder released is not"
Reset-SimWorld
$null = [MachineSim]::HeadSend("001778a")
Check ((Get-SimNetR) -eq 1778) "(1) the model counts the R steps a lift was turned by"

# The second door's frames reach the model through the senders, and the stop core's go first.
Reset-SimWorld
$mark = [MachineSim]::Mark()
Invoke-SimDoorStop 'self-test'
$f = Get-SimStopFrames $mark
Check ($f.head106 -ge 0 -and $f.gantry101n -ge 0 -and $f.gantry102n -ge 0 -and $f.gantry106 -ge 0) "(1) the second stop door's frames reach both boards in the model"
Check ($f.rapid -lt 0) "(1) the second door itself sends nothing to the ZMC (the main thread's stop core does)"
Invoke-SimTicks 2
$f = Get-SimStopFrames $mark
Check ($f.rapid -gt $f.head106 -and $f.rapid -gt $f.gantry106) "(1) the main thread's stop then sends RAPIDSTOP(2) after the door's board frames"

# =====================================================================================================================
# (2) The machine comes up
# =====================================================================================================================
Reset-SimWorld
Check ([bool]$machineState.armed -and [bool]$machineState.gantry_enabled -and [bool]$machineState.datum_set) "(2) the simulated machine is armed, enabled and has a datum"
Check ([MachineSim]::Wdog -and [MachineSim]::Link) "(2) the drives are enabled in the model and Y2 follows Y1"
Check ([bool]$machineState.z_homed -and @($machineState.z_unhomed).Count -eq 0) "(2) every nozzle is homed after the head reset"
Check ([double](Get-MonoMs) -gt 100000.0 -and $script:simTicks -ge 20) "(2) the clock is the model's and the warm-up ticked"
Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0 -and $script:simJournal.Count -eq 0) "(2) the bring-up left no violation, no fault and no journal line in the scenario's record"
$pre = Get-RunPreflightProblem @(1, 2, 3, 4) $false
Check ($null -eq $pre) "(2) the preflight finds nothing wrong with the idle simulated machine"

# =====================================================================================================================
# (3) A full air run
# =====================================================================================================================
function Get-Hex64([string]$path) { return (Get-RunFileSha256 $path) }

Reset-SimWorld
$plan = New-SimPlan 2 6 4 $false 'air' 'off'
$mark = [MachineSim]::Mark()
# cycle.json as it is before the run: a COMPLETED run records first_run_done in it (plan step 19), so the file's hash at the start is not the one at the end.
$cycleShaBefore = Get-Hex64 $script:cycleFile
$cycleBefore = [string](Get-Content -LiteralPath $script:cycleFile -Raw -Encoding UTF8)
$res = Start-SimRun $plan
Check ($res.ok -and [string]$script:run.state -ceq 'running' -and [int]$script:run.total -eq 12) "(3) Start-Run starts a 2 x 6 air run: 12 placements"
Check ((Get-SinceMark $mark) -eq 0) "(3) Start-Run sends nothing: the first op is issued by the next tick"
Check ((Test-RunActive) -and [bool]$script:runActive) "(3) the server's busy flag is set"
Check ($null -ne $machineState.run -and [string]$machineState.run.state -ceq 'running') "(3) the machine state carries the run block"
$sleeps0 = $script:simSleeps
$opsMax = 0
$ticksRun = 0
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($ticksRun -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) {
    $before = [int]$script:run.op_seq
    Invoke-SimTick
    $ticksRun++
    $d = [int]$script:run.op_seq - $before
    if ($d -gt $opsMax) { $opsMax = $d }
}
Invoke-SimTicks 2
"note: the 2 x 6 run took $ticksRun ticks, $([int]($sw.ElapsedMilliseconds)) ms of wall time, $([int]([MachineSim]::Now - 100000.0)) ms on the model's clock"
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 12) "(3) the 2 x 6 air run completes: 12 of 12"
Check ($script:simFaults.Count -eq 0) ("(3) the run raised no tick fault and no exception: " + ($script:simFaults -join " | "))
Check ($ticksRun -gt 200 -and @(Get-SimJournal 'run.paused').Count -eq 0 -and [string]$script:run.why.code -ceq "") "(3) the run took more than 10 s of model time and was never paused: the model's console polls on every tick ($ticksRun ticks of 50 ms), as the page does every 250 ms (plan step 19)"
Check ((Get-SimViolations).Count -eq 0) ("(3) the monitors saw nothing: no drag, no crash, nothing below hover, no frame after a stop: " + ((Get-SimViolations) -join " | "))
Check ([MachineSim]::MinAirMm -ge ([MachineSim]::HoverMm - [MachineSim]::HoverSlackMm) -and [MachineSim]::MinAirMm -le ([MachineSim]::HoverMm + 0.5)) ("(3) the nozzles came down to hover and no closer (the least air under a tip was " + [Math]::Round([MachineSim]::MinAirMm, 2) + " mm, hover is " + [MachineSim]::HoverMm + " mm)")
Check ($opsMax -le 8 -and $opsMax -ge 1) "(3) no tick ran more than 8 ops ($opsMax)"
Check ($script:simSleeps -eq $sleeps0) "(3) the run never slept (the executor waits on deadlines, a completed run makes no Start-Sleep)"
Check ((Get-SimNetR) -eq 0) "(3) every nozzle ends with zero net R: what the run turned it turned back"
Check ([MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0 -and [MachineSim]::ValveFrames -eq 0) "(3) no valve frame of any kind was sent (no vacuum, no blow)"
$qs = 0; for ($i = 1; $i -le 80; $i++) { $qs += [int][MachineSim]::FeederQs[$i] + [int][MachineSim]::Strokes[$i] }
Check ($qs -eq 0 -and @([MachineSim]::LeftOn()).Count -eq 0) "(3) no feeder was energised and none is left on"
Check ([MachineSim]::PumpFrames -eq 0) "(3) the pump was not switched"
Check ([MachineSim]::Forbidden.Count -eq 0) ("(3) none of 10185q, 10186k, 10187q, 101r, 10188k, 1025q or 102w was sent: " + ([MachineSim]::Forbidden -join ", "))
Check ([MachineSim]::GantryFrames -eq 0) "(3) the gantry board received no datagram at all in air mode"
Check ([MachineSim]::ZDownCmds -eq 24 -and [MachineSim]::ZUpCmds -ge 24) ("(3) 24 Z-down commands (a pick and a place for each of 12 parts), ups " + [MachineSim]::ZUpCmds + " (the head reset's are counted)")
$rowsWithR = 0
foreach ($k in $script:run.rows.Keys) { if ($null -ne $script:run.rows[$k].r_delta_deg -and [Math]::Abs([double]$script:run.rows[$k].r_delta_deg) -gt 0.0001) { $rowsWithR++ } }
Check ($rowsWithR -gt 0 -and [MachineSim]::RCmds -eq (2 * $rowsWithR)) ("(3) R was turned and turned back for each of the $rowsWithR parts that need it: " + [MachineSim]::RCmds + " R datagrams")
Check ([MachineSim]::StopMismatches.Count -eq 0) "(3) the run made no stop"
Check ([bool]$machineState.armed -and [bool]$machineState.gantry_enabled -and [bool]$machineState.datum_set -and [MachineSim]::Wdog) "(3) the machine is still armed, enabled and homed after the run: the operator disarms"
Check (-not (Test-RunActive)) "(3) the busy flag is clear after the run"
$sr = Get-RunStatus
Check ([string]$sr.state -ceq 'completed' -and [int]$sr.done -eq 12 -and [int]$sr.total -eq 12 -and $null -ne $sr.ms_per_part -and [int]$sr.ms_per_part -gt 0) "(3) the status block says completed, 12 of 12, with a time per part"
Check ([string]$sr.beliefs.z_height -ceq 'timed_model' -and [string]$sr.beliefs.r_angle -ceq 'open_loop' -and [string]$sr.beliefs.vacuum -ceq 'not_switched' -and [string]$sr.beliefs.feeders -ceq 'not_stroked' -and [string]$sr.beliefs.part_check -ceq 'off') "(3) the status block labels what is a belief: Z timed, R open loop, no vacuum, no feeder stroke, part check off"
$starts = @(Get-SimJournal 'run.start')
$ends = @(Get-SimJournal 'run.end')
$places = @(Get-SimJournal 'cycle.place')
Check ($starts.Count -eq 1 -and $ends.Count -eq 1 -and $places.Count -eq 12) "(3) the journal holds one run.start, 12 cycle.place and one run.end"
$others = @($script:simJournal | Where-Object { $_.kind -notin @('run.start', 'cycle.place', 'run.end') })
Check ($others.Count -eq 1 -and [string]$others[0].kind -ceq 'config.changed' -and [string]$others[0].data.what -ceq 'first_run_done' -and [string]$others[0].data.mode -ceq 'air') "(3) nothing else was journaled during the run: no per-tick events, and one config.changed that says the first air run is recorded (plan step 19)"
Check ([string]$starts[0].data.mode -ceq 'air' -and [string]$starts[0].data.kind -ceq 'route_test' -and [int]$starts[0].data.placements -eq 12 -and [int]$starts[0].data.batches -eq 4) "(3) run.start names the mode, the kind (route_test), 12 placements and 4 batches"
Check ([string]$starts[0].data.plan_sha256 -match '^[0-9a-f]{64}$' -and [string]$starts[0].data.plan_sha256 -ceq [string]$script:run.plan_sha256) "(3) run.start carries the plan's sha256"
Check ([string]$starts[0].data.files.feeders_sha256 -ceq (Get-Hex64 $script:feedersFile) -and [string]$starts[0].data.files.cycle_sha256 -ceq $cycleShaBefore -and [string]$starts[0].data.files.calibration_sha256 -ceq (Get-Hex64 $script:calibFile) -and ([string]$starts[0].data.files.cycle_sha256).Length -eq 64) "(3) run.start carries the sha256 of feeders.json, cycle.json and nozzle-calibration.json"
Check ([string]$starts[0].data.settings.part_check -ceq 'off' -and [int]$starts[0].data.settings.batch -eq 4 -and -not [bool]$starts[0].data.settings.pause_each) "(3) run.start carries the settings, the part check off among them"
$cycleAfter = $null
try { $cycleAfter = (Get-Content -LiteralPath $script:cycleFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { $cycleAfter = $null }
Check ($null -ne $cycleAfter -and $cycleAfter.first_run_done.air -eq $true -and $cycleAfter.first_run_done.pick_to_reject -eq $false -and $cycleAfter.first_run_done.production -eq $false -and (Get-Hex64 $script:cycleFile) -cne $cycleShaBefore) "(3) the completed run recorded first_run_done.air in cycle.json (the other two modes still false), which is why the file's hash moved (plan step 19)"
$cycleWas = $cycleBefore | ConvertFrom-Json
if ($null -ne $cycleAfter) { $cycleAfter.first_run_done.air = $false }
# Compared as data, not as text: the server writes 3.0 where the simulator wrote 3, and the order of the keys is not a change.
function Get-JsonDiff($a, $b, [string]$path) {
    if ($null -eq $a -and $null -eq $b) { return "" }
    if ($null -eq $a -or $null -eq $b) { return ($path + ": one side is null") }
    $aObj = $a -is [System.Management.Automation.PSCustomObject]
    $bObj = $b -is [System.Management.Automation.PSCustomObject]
    if ($aObj -or $bObj) {
        if (-not ($aObj -and $bObj)) { return ($path + ": object against a value") }
        $an = @($a.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object)
        $bn = @($b.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object)
        if (($an -join "|") -cne ($bn -join "|")) { return ($path + ": the keys differ (" + ($an -join ",") + " against " + ($bn -join ",") + ")") }
        foreach ($n in $an) { $d = Get-JsonDiff $a.$n $b.$n ($path + "." + $n); if ($d -ne "") { return $d } }
        return ""
    }
    if (($a -is [System.Array]) -or ($b -is [System.Array])) {
        $aa = @($a); $ba = @($b)
        if ($aa.Count -ne $ba.Count) { return ($path + ": " + $aa.Count + " items against " + $ba.Count) }
        for ($k = 0; $k -lt $aa.Count; $k++) { $d = Get-JsonDiff $aa[$k] $ba[$k] ($path + "[" + $k + "]"); if ($d -ne "") { return $d } }
        return ""
    }
    $numeric = @([int], [long], [double], [decimal])
    if ($numeric -contains $a.GetType() -and $numeric -contains $b.GetType()) {
        if ([Math]::Abs([double]$a - [double]$b) -lt 1e-9) { return "" }
        return ($path + ": " + $a + " against " + $b)
    }
    if ([string]$a -ceq [string]$b) { return "" }
    return ($path + ": '" + $a + "' against '" + $b + "'")
}
$jsonDiff = "no cycle.json after the run"
if ($null -ne $cycleAfter) { $jsonDiff = Get-JsonDiff $cycleAfter $cycleWas "cycle" }
Check ($jsonDiff -eq "") ("(3) and that is the only change the run made to cycle.json: with that flag put back, the file is what it was before the run" + $(if ($jsonDiff -eq "") { "" } else { " (" + $jsonDiff + ")" }))
Check ([string]$starts[0].data.datum_id -ceq 'D1') "(3) run.start names the datum it ran in"
Check ([string]$ends[0].data.end_state -ceq 'completed' -and [int]$ends[0].data.done -eq 12 -and [int]$ends[0].data.total -eq 12 -and [int]$ends[0].data.move_ms -gt 0 -and [int]$ends[0].data.z_ms -gt 0 -and [int]$ends[0].data.r_ms -gt 0 -and @($ends[0].data.r_open).Count -eq 0) "(3) run.end says completed 12 of 12 with the move, Z and R timers and nothing left turned"
Check (@($places | Where-Object { [bool]$_.data.picked }).Count -eq 0 -and @($places | ForEach-Object { [int]$_.data.idx } | Sort-Object -Unique).Count -eq 12) "(3) each of the 12 cycle.place events is a different placement and none says a part was picked"
$st = Read-SimRunState
Check ($null -ne $st -and [string]$st.state -ceq 'completed' -and [int]$st.done -eq 12 -and [int]$st.total -eq 12 -and [string]$st.plan_sha256 -ceq [string]$script:run.plan_sha256 -and [int]$st.version -eq 1) "(3) run-state.json says completed 12 of 12 with the plan's hash"
$rp = $null
try { $rp = [System.IO.File]::ReadAllText($script:runPlanFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $rp = $null }
Check ($null -ne $rp -and [string]$rp.run_uid -ceq [string]$plan.run_uid -and @($rp.plan.placements).Count -eq 12) "(3) run-plan.json holds the plan that ran"
Check (-not (Test-Path -LiteralPath ($script:runStateFile + ".tmp")) -and (Test-Path -LiteralPath ($script:runStateFile + ".bak"))) "(3) run-state.json was written atomically (no leftover temp file, the previous one kept as .bak)"

# The same plan again, from the same world: the model is deterministic.
$timeline1 = [MachineSim]::Timeline.Count
Reset-SimWorld
$null = Start-SimRun $plan
$null = Wait-SimRunEnd 3000
Check ([MachineSim]::Timeline.Count -eq $timeline1 -and [string]$script:run.state -ceq 'completed') "(3) the same plan in a fresh world gives the same number of commands (the model is deterministic)"

# With the head's z,<p>,s reports on: the listener queue fills with them and the run is undisturbed.
Reset-SimWorld @{ zReports = $true }
$null = Start-SimRun (New-SimPlan 1 3 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
$headReports = [long]$script:boardRx.stats['head'].n
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 3 -and $headReports -gt 3 -and (Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0) "(3) with the head board's z,<p>,s reports on, a run completes undisturbed ($headReports head reports heard)"

# A plan of one board with a batch of one: every placement is its own batch (the preflight runs between them).
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 4 1 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 4 -and [int]$script:run.batch_count -eq 4 -and (Get-SimViolations).Count -eq 0) "(3) four batches of one part complete (the preflight runs before each batch)"
# Part 0 needs no R turn: its 15 ops are the minimum, and a part with R is 17.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([int]$script:run.op_seq -eq 32) ("(3) a 1 x 2 plan (one part without R, one with) takes 15 + 17 = 32 ops (took " + [int]$script:run.op_seq + ")")

# The per-tick bound, proven on ops that finish at once. A real plan cannot show it: its waits end each tick's work long before eight ops
# have been issued. So the run's first batch is replaced by thirty boundary ops that pause nothing, and the tick steps them: no more
# than max_ops_per_step (8) per tick, and no more than step_budget_ms (5 ms of the model's clock, advanced 3 ms by the test's seam after
# each op) per tick. The ops send nothing. The mutation "max_ops_per_step = 1000" is what this catches.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$synthOps = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 30; $i++) { [void]$synthOps.Add(@{ k = 'boundary'; n = 0; ref = 'S'; feeder = 0; label = 'synthetic'; each = $false; last = $false }) }
$script:run.ops = $synthOps
$script:run.op_i = 0
$script:run.op_seq = 0
$mark = [MachineSim]::Mark()
Invoke-SimTick
Check ([int]$script:run.op_seq -eq 8 -and [int]$script:run.op_i -eq 8) ("(3) one tick issues at most 8 ops when each finishes at once (issued " + [int]$script:run.op_seq + ")")
Invoke-SimTick
Check ([int]$script:run.op_seq -eq 16) ("(3) the next tick issues 8 more (op " + [int]$script:run.op_seq + ")")
$script:runOpHook = { param($r, $op) Advance-Sim 3.0 }
Invoke-SimTick
$script:runOpHook = $null
Check ([int]$script:run.op_seq -eq 18) ("(3) with 3 ms spent per op, one tick stops at the 5 ms budget after 2 ops (op " + [int]$script:run.op_seq + ")")
Check ((Get-SinceMark $mark) -eq 0 -and [string]$script:run.state -ceq 'running') "(3) the synthetic ops sent nothing and the run is still running"

# =====================================================================================================================
# (4) Faults, each injected at three places in a run
# =====================================================================================================================
$script:hookFired = 0
$script:hookKind = ""; $script:hookRef = ""; $script:hookLabel = ""; $script:hookAct = $null
# Arms the executor's test seam: $act runs once, after the op that makes the NEXT op the given kind (of the given placement and phase).
function Set-HookBeforeOp([string]$kind, [string]$ref, [string]$label, [scriptblock]$act) {
    $script:hookKind = $kind; $script:hookRef = $ref; $script:hookLabel = $label; $script:hookAct = $act; $script:hookFired = 0
    $script:runOpHook = {
        param($r, $op)
        if ($script:hookFired -gt 0) { return }
        if ([int]$r.op_i -ge $r.ops.Count) { return }
        $next = $r.ops[[int]$r.op_i]
        if ([string]$next.k -ceq $script:hookKind -and ($script:hookRef -eq "" -or [string]$next.ref -ceq $script:hookRef) -and ($script:hookLabel -eq "" -or [string]$next.label -ceq $script:hookLabel)) {
            $script:hookFired = 1
            & $script:hookAct $r $next
        }
    }
}

$faults = @(
    @{ name = 'ZMC lost'; code = 'zmc_not_answering'; cause = @('zmc_not_answering', 'cycle_fault'); zmc = $false; act = { [MachineSim]::DeadAtMs = [MachineSim]::Now } }
    @{ name = 'ZMC calls throw'; code = 'zmc_not_answering'; cause = @('zmc_not_answering', 'cycle_fault'); zmc = $false; act = { [MachineSim]::DeadMode = 1; [MachineSim]::DeadAtMs = [MachineSim]::Now } }
    @{ name = 'MOVE refused (rc 4)'; code = 'zmc_move_refused'; cause = 'cycle_fault'; act = { [MachineSim]::RefusePrefix = 'MOVE('; [MachineSim]::RefuseRc = 4 } }
    @{ name = 'axis alarm'; code = 'axis_alarm'; cause = 'axis_alarm'; act = { [MachineSim]::AlarmAtMs = [MachineSim]::Now; [MachineSim]::AlarmAxis = 1 } }
    @{ name = 'dropped pulses'; code = 'gantry_off_target'; cause = 'cycle_fault'; act = { [MachineSim]::ShortNext = 2000.0 } }
    @{ name = 'stalled axis'; code = 'move_timeout'; cause = 'move_timeout'; act = { [MachineSim]::Hang = $true } }
    @{ name = 'head board restart'; code = 'head_rebooted'; cause = 'cycle_fault'; warm = 6000; act = { [MachineSim]::RebootHead(); Sync-SimReports } }
    @{ name = 'position stream silent'; code = 'gantry_board_silent'; cause = 'cycle_fault'; positions = @('start', 'pick'); act = { $script:simStreamOn = $false } }
    @{ name = 'throwing step'; code = 'step_exception'; cause = 'cycle_fault'; positions = @('pick', 'place'); act = { throw "injected failure" } }
    @{ name = 'armed cleared'; code = 'not_armed'; cause = 'cycle_fault'; act = { $script:machineState.armed = $false } }
    @{ name = 'gantry_enabled cleared'; code = 'gantry_not_enabled'; cause = 'cycle_fault'; act = { $script:machineState.gantry_enabled = $false } }
    @{ name = 'datum forgotten'; code = 'datum_lost'; cause = 'cycle_fault'; act = { $script:machineState.datum_set = $false } }
    @{ name = 'a datum of another source (set by hand at the corner)'; code = 'datum_changed'; cause = 'cycle_fault'; act = { Set-Datum 301.0 200.0 'corner_manual' } }
    @{ name = 'limit token y+'; code = 'limit_token'; cause = 'cycle_fault'; act = { Send-SimBoardWord 'gantry' 'y+' } }
    @{ name = 'Z datagram does not leave'; code = 'frame_not_sent'; cause = 'cycle_fault'; positions = @('start', 'pick'); act = { [MachineSim]::HeadSendFails = 1 } }
    @{ name = 'head board link down'; code = 'frame_not_sent'; cause = 'cycle_fault'; head = $false; positions = @('start', 'pick'); act = { [MachineSim]::HeadLinkDown = $true } }
    @{ name = 'head board stops answering ping'; code = 'head_unreachable'; cause = 'cycle_fault'; positions = @('start', 'pick'); act = { Set-SimHeadPing $false } }
    @{ name = 'ZMC program restarted'; code = 'zmc_restarted'; cause = 'zmc_restarted'; act = { [MachineSim]::ProgramRunning = $true } }
)
$positions = @(
    @{ id = 'start'; text = 'before the first op' }
    @{ id = 'pick'; text = 'before the pick descent of the first part' }
    @{ id = 'place'; text = 'before the place move of the second part (its R is turned)' }
)
$leftDown = @()
foreach ($f in $faults) {
    foreach ($pos in $positions) {
        if ($f.ContainsKey('positions') -and @($f.positions) -notcontains $pos.id) { continue }
        $o = @{}
        if ($f.ContainsKey('warm')) { $o.warmMs = $f.warm }
        Reset-SimWorld $o
        $null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
        $script:runOpHook = $null
        if ($pos.id -eq 'start') { & $f.act }
        elseif ($pos.id -eq 'pick') { Set-HookBeforeOp 'z_down' 'R1-1' 'z_pick' $f.act }
        else { Set-HookBeforeOp 'move' 'R1-2' 'move_place' $f.act }
        $ended = Wait-SimRunEnd 1500
        $label = "(4) " + $f.name + " " + $pos.text
        $fired = ($pos.id -eq 'start') -or ($script:hookFired -gt 0)
        Check ($fired -and $ended -and [string]$script:run.state -ceq 'stopped') ($label + ": the run ends 'stopped' (state " + [string]$script:run.state + ")")
        Check ([string]$script:run.why.code -ceq [string]$f.code) ($label + ": the code is " + $f.code + " (was " + [string]$script:run.why.code + ")")
        $lastCause = ""
        if ($null -ne $script:lastStop) { $lastCause = [string]$script:lastStop.cause }
        Check (@($f.cause) -ccontains $lastCause) ($label + ": the stop's cause is " + (@($f.cause) -join " or ") + " (was " + $lastCause + ")")
        $zmcAns = $true; if ($f.ContainsKey('zmc')) { $zmcAns = [bool]$f.zmc }
        $headAns = $true; if ($f.ContainsKey('head')) { $headAns = [bool]$f.head }
        Check-Clean (Get-SimStopProblems $zmcAns $headAns) ($label + ": boards before RAPIDSTOP(2), nothing after the stop, feeders at rest, checkpoint agrees with the physical R")
        Advance-Sim 3000
        $leftDown += [int][MachineSim]::NozzlesBelow(0.5)
    }
}
"note: after the 4-series stops (106r ignored by the lifts in the model) the number of nozzles physically left down was: " + (($leftDown | Group-Object | Sort-Object Name | ForEach-Object { $_.Count.ToString() + " stops with " + $_.Name }) -join ", ")

# A dead ZMC cannot be told to stop: the attempt is made and the machine is disarmed anyway, and the model shows the residual.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'z_down' 'R1-1' 'z_pick' { [MachineSim]::DeadAtMs = [MachineSim]::Now }
$null = Wait-SimRunEnd 1500
Check ([MachineSim]::Wdog) "(4) a ZMC that is dead when the stop is sent keeps its drives enabled in the model: the software stop did not reach it (the E-stop is the only stop that does)"
Check (-not [bool]$machineState.armed -and -not [bool]$machineState.gantry_enabled -and -not [bool]$machineState.datum_set) "(4) the server nevertheless disarms, forgets the datum and clears its drive flag"

# Y1 and Y2 brake on the same figures when the stop comes mid-move (the ZMC's RAPIDSTOP ends the Y2 follow link).
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'wait_gantry' 'R1-2' 'move_place' { Invoke-SimDoorStop 'mid-move' }
$null = Wait-SimRunEnd 1500
Check ([MachineSim]::StopMismatches.Count -eq 0 -and [MachineSim]::MaxRackMm -le 0.01) ("(4) a stop in the middle of a move brakes Y1 and Y2 on the same figures: the racking the stop itself could cause is " + [Math]::Round([MachineSim]::MaxRackMm, 3) + " mm")
Check-Clean (Get-SimStopProblems) "(4) a second-door STOP in the middle of a move is consistent"

# =====================================================================================================================
# (5) Negative tests: the monitors catch an executor that is wrong
# =====================================================================================================================
# The server's timing model believes the lift comes UP in 100 ms + 20 ms/mm. The true lift comes down fast (it reaches the bottom within the
# model's time) and goes up 6 times slower than the model believes, so when the model says "up" the nozzle is still below clear and the
# gantry is told to move.
Reset-SimWorld @{ upFactor = 6.0 }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([MachineSim]::ViolationCount('drag') -ge 1) ("(5) a Z model faster than the true lift IS caught by the drag monitor: " + [MachineSim]::ViolationCount('drag') + " drag violation(s)")
Check ([string]$script:run.state -ceq 'completed') "(5) and the executor did not notice: it only knows its model (the head board reports no height)"
Reset-SimWorld @{ trueZ = @(600.0, 120.0) }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ((Get-SimViolations).Count -eq 0 -and [string]$script:run.state -ceq 'completed') ("(5) a lift slower than the model in BOTH directions is harmless in air mode (the nozzle is raised from where it got to, and never reaches the hover depth: the least air under a tip was " + [Math]::Round([MachineSim]::MinAirMm, 1) + " mm): " + ((Get-SimViolations) -join " | "))
Reset-SimWorld @{ trueZ = @(60.0, 12.0) }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ((Get-SimViolations).Count -eq 0 -and [string]$script:run.state -ceq 'completed') "(5) a lift FASTER than the model is safe: the same plan completes with nothing recorded"
# The calibrated offset of nozzle 2 is 2 mm short of the true one: the nozzle comes down 2 mm beside the pocket.
Reset-SimWorld @{ trueOffErr = @{ 2 = @(2.0, 0.0) } }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([MachineSim]::ViolationCount('descent_off_target') -ge 1) "(5) a nozzle offset that is wrong by 2 mm IS caught: the nozzle goes below clear beside the pocket"
Reset-SimWorld @{ trueOffErr = @{ 2 = @(0.3, -0.2) } }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([MachineSim]::ViolationCount('descent_off_target') -eq 0) "(5) an offset error inside the monitor's 0.5 mm tolerance is not a violation"

# =====================================================================================================================
# (6) What the executor cannot see
# =====================================================================================================================
# A datagram lost on the way (UDP, no acknowledgement): the first Z-down frame of the run never arrives, and the run completes.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
[MachineSim]::HeadLossAt = [MachineSim]::HeadSeq + 1
$null = Wait-SimRunEnd 3000
$lostN = 0
foreach ($e in [MachineSim]::Timeline) { if ($e.Link -eq 'head' -and $e.Left -and -not $e.Delivered) { $lostN++ } }
Check ($lostN -eq 1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(6) RESIDUAL: a head datagram lost on the way is invisible to the executor: the run completed 2 of 2 although the first descent never reached the board"
Check ([MachineSim]::ZMaxSeen[1] -lt [MachineSim]::ClearMm) "(6) the lost datagram is the first pick's descent: nozzle 1 never went below clear in the model (only its place descent above the board happened)"

# A new datum from the home switches is the same physical frame (each Set-Datum makes a new id, the rule of the feeder card's confirm): not a fault.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'z_down' 'R1-1' 'z_pick' { $script:machineState.datum_id = 'D9'; $script:machineState.datum_source = 'switch_home' }
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and (Get-SimViolations).Count -eq 0) "(6) a new datum from the home switches (a new id, the same physical frame) is not a fault: the run completes"

# The gantry board restarting is not a fault in air mode (nothing of the gantry board's is used): the run goes on.
Reset-SimWorld @{ warmMs = 6000 }
# The gantry board's init (the ok-handshake push) ran in this session, 6 s ago, so a link-up word now is outside its window.
$script:boardInit['gantry'] = @{ started = $true; startMs = ([double](Get-MonoMs) - 6000.0); endMs = ([double](Get-MonoMs) - 5900.0); before = $null }
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'z_down' 'R1-1' 'z_pick' { Send-SimBoardWord 'gantry' 'ok' }
$null = Wait-SimRunEnd 3000
Check ([bool]$machineState.gantry_board_restarted) "(6) the gantry board's link-up word outside its init window is noticed (gantry_board_restarted)"
Check ([string]$script:run.state -ceq 'completed') "(6) in air mode a restarted gantry board does not stop the run (the pick modes will)"

# =====================================================================================================================
# (7) Status during a run makes no ZMC call
# =====================================================================================================================
$ifst = $srv.server.top | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$urlPath -eq "/api/status"' }, $true) } | Select-Object -First 1
Check ($null -ne $ifst) "(7) the /api/status route is found in the server"
$statusBody = $ifst.Clauses[0].Item2.Extent.Text
$statusBody = $statusBody.Substring(1, $statusBody.Length - 2)
$script:statusJson = $null
function Send-Json($obj) { $script:statusJson = ($obj | ConvertTo-Json -Depth 5) }
$statusFn = [scriptblock]::Create("`$urlPath = '/api/status'`nforeach (`$once in 1) {`n" + $statusBody + "`n}")
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 2 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Check ([string]$script:run.state -ceq 'running') "(7) the run is under way when the status is polled"
$callsBefore = [MachineSim]::ZmcCalls
$polls = 0
for ($i = 0; $i -lt 12; $i++) {
    $script:lastFullSyncMs = [double](Get-MonoMs) - 5000.0
    & $statusFn
    $polls++
}
Check ([MachineSim]::ZmcCalls -eq $callsBefore) ("(7) $polls status polls during a run made no ZMC call (snapshot older than 1 s each time)")
$j = $script:statusJson | ConvertFrom-Json
Check ([string]$j.run.state -ceq 'running' -and [int]$j.run.total -eq 12 -and $null -ne $j.run.why -and [string]$j.run.mode -ceq 'air' -and $null -ne $j.run.current -and $null -ne $j.run.beliefs -and $null -ne $j.snapshot_age_ms) "(7) the answer carries the run block: state, mode, why, total, done, current, beliefs, warnings"
Check ([string]$j.run.uid -ceq [string]$script:run.uid -and [int]$j.run.done -ge 0 -and [string]$j.run.beliefs.z_height -ceq 'timed_model') "(7) the run block survives the answer's depth: its uid and its beliefs are readable"
$null = Wait-SimRunEnd 3000
$callsBefore = [MachineSim]::ZmcCalls
$script:lastFullSyncMs = [double](Get-MonoMs) - 5000.0
& $statusFn
Check ([MachineSim]::ZmcCalls -gt $callsBefore) "(7) control: with no run active the same poll does take the full sync (it does call the ZMC), so the counter works"

# =====================================================================================================================
# (8) A restart mid-run
# =====================================================================================================================
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'move' 'R1-2' 'move_place' { }
$ok = Invoke-SimUntil { $script:hookFired -gt 0 } 400
Check $ok "(8) the run reached the second part (fixture)"
Invoke-SimTicks 1
$uid = [string]$script:run.uid
$fileBefore = Read-SimRunState
Check ([string]$fileBefore.state -ceq 'running' -and @($fileBefore.r_open.PSObject.Properties).Count -eq 1) "(8) the checkpoint says running with one nozzle's R turned (r_open)"
# The server process dies and starts again: no run in memory, the same files, the same journal recorder.
$script:run = $null; $script:runActive = $false; $script:runOpHook = $null
$script:simJournal.Clear()
$mark = [MachineSim]::Mark()
Initialize-RunState
Check ($null -ne $script:run -and [string]$script:run.state -ceq 'interrupted' -and [string]$script:run.uid -ceq $uid) "(8) the restarted server loads the run as 'interrupted' with its uid"
Check ([string]$script:run.why.code -ceq 'server_restarted') "(8) the code is server_restarted"
Check ((Get-SinceMark $mark) -eq 0) "(8) loading the checkpoint sends nothing to any controller"
Check (-not (Test-RunActive)) "(8) an interrupted run does not hold the machine"
$ends = @(Get-SimJournal 'run.end')
Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'interrupted' -and @($ends[0].data.r_open).Count -eq 1) "(8) run.end is journaled once as interrupted, with the nozzle that was left turned"
$fileAfter = Read-SimRunState
Check ([string]$fileAfter.state -ceq 'interrupted' -and [string]$fileAfter.why.code -ceq 'server_restarted') "(8) the checkpoint is written back as interrupted"
Invoke-SimTicks 20
Check ((Get-SinceMark $mark) -eq 0) "(8) 20 ticks after the restart still send nothing: an interrupted run is not resumed, and nothing starts by itself"
Check ([bool](Get-RunStatus).resumable) "(8) the interrupted run is resumable (step 21: its checkpoint keeps the placement ledger, and air is a mode this build runs)"
# A second load of the same file does not journal the end again.
$script:simJournal.Clear()
$script:run = $null
Initialize-RunState
Check ([string]$script:run.state -ceq 'interrupted' -and (Get-SimJournal 'run.end').Count -eq 0) "(8) a second restart loads the interrupted run and does not journal its end a second time"
# Step 21: the stop recovery takes an interrupted run up again. The simulator's machine is still armed and has its datum (a server restart does not
# change that), so the preflight passes: the R turn the run left is undone first, then the placements the ledger does not count are done.
$mark = [MachineSim]::Mark()
$rs = Resume-Run
$endRs = $false
if ($rs.ok) { $endRs = Wait-SimRunEnd 3000 }
Check ($rs.ok -and $endRs -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and @($script:run.r_open.Keys).Count -eq 0 -and (Get-SinceMark $mark) -gt 0) "(8) Resume-Run takes the interrupted run up again: the R turn is undone first and the run completes 2 of 2 with no nozzle left turned (what was left undone is step 21's)"
# And a new run can be started once the operator has reset and armed again; the nozzle the old run left turned is a warning.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'move' 'R1-2' 'move_place' { Invoke-SimDoorStop 'for r_open' }
$null = Wait-SimRunEnd 1500
Check (@($script:run.r_open.Keys).Count -eq 1 -and [int]$script:run.r_open[2] -ne 0) "(8) fixture: the stopped run left nozzle 2 turned"
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check ($res.ok -eq $false -and [string]$res.code -ceq 'run_check_failed') "(8) a new run is refused while the machine is disarmed after the stop (the plan check says so)"
$hi = Invoke-HeadInit 30
$null = Invoke-Arm
Set-Datum 300.0 200.0 'switch_home'
$machineState.datum_id = 'D1'
Invoke-SimTicks 20
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check ($res.ok) ("(8) after a head reset, ARM and a datum a new run starts: " + [string]$res.code + " " + [string]$res.text)
$wc = @($res.status.warnings | ForEach-Object { [string]$_.code })
Check ($wc -contains 'r_not_returned') "(8) and the new run carries the warning r_not_returned: the old run left R turned, and R has no home to read"

# A checkpoint that cannot be read is loaded as an interrupted run of unknown uid and is not overwritten.
Reset-SimWorld
Write-SimText $script:runStateFile "{ this is not json"
$bad = [System.IO.File]::ReadAllText($script:runStateFile)
$script:run = $null
Initialize-RunState
Check ([string]$script:run.state -ceq 'interrupted' -and [string]$script:run.why.code -ceq 'state_unreadable') "(8) an unreadable checkpoint is loaded as interrupted (state_unreadable)"
Check ([System.IO.File]::ReadAllText($script:runStateFile) -ceq $bad) "(8) and the unreadable file is left as it was"
$script:run = $null

# =====================================================================================================================
# (9) Refusals, the preflight, and the pause / resume / abandon API
# =====================================================================================================================
# A run is already in progress.
Reset-SimWorld
$p1 = New-SimPlan 1 2 4 $false 'air' 'off'
$null = Start-SimRun $p1
$mark = [MachineSim]::Mark()
$again = Start-Run (ConvertTo-SimPlanObject $p1)
Check (-not $again.ok -and [string]$again.code -ceq 'run_active') "(9) Start-Run while a run holds the machine is refused: run_active"
Check ([string]$script:run.state -ceq 'running' -and (Get-SinceMark $mark) -eq 0) "(9) and the run in progress is untouched"

# A mode the plan validator knows and this build does not run is refused with run_mode_unavailable, whatever the plan. Plan step 20 built
# pick_to_reject and plan step 21 built production, so every mode the validator knows is built now and the refusal has nothing left to refuse in
# the real build: the mechanism is pinned by hiding production from the build's list for these checks (the list the page reads as modes_built),
# then the real list is restored and asserted - three modes, nothing hidden.
$script:realModesBuilt = ${function:Get-RunModesBuilt}
function Get-RunModesBuilt { return @('air', 'pick_to_reject') }
foreach ($mode in @('production')) {
    Reset-SimWorld
    $mark = [MachineSim]::Mark()
    $res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false $mode 'off'))
    Check (-not $res.ok -and [string]$res.code -ceq 'run_mode_unavailable' -and $null -eq $script:run -and (Get-SinceMark $mark) -eq 0 -and -not (Test-Path -LiteralPath $script:runStateFile)) "(9) a mode the build does not run ($mode, hidden from the list for this check) is refused with run_mode_unavailable: nothing sent, no run, no file"
}
Set-Item -Path function:Get-RunModesBuilt -Value $script:realModesBuilt
Check ((@(Get-RunModesBuilt) -join ',') -ceq 'air,pick_to_reject,production') "(9) the build runs exactly air, pick_to_reject and production (plan step 20 added the second, step 21 the third)"
# pick_to_reject is no longer refused for its mode (it was, with run_mode_unavailable, until step 20): in this world (the reject station and
# the pick data taught) it starts, and Start-Run, as always, sends nothing - the first op is the next tick's. The pick run is tested in
# test_cycle_pick.ps1; here the operator's STOP ends this one at once, and nothing is left running for the next part.
Reset-SimWorld
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'pick_to_reject' 'off'))
Check ($res.ok -and [string]$res.code -cne 'run_mode_unavailable' -and $null -ne $script:run -and [string]$script:run.state -ceq 'running' -and [string]$script:run.mode -ceq 'pick_to_reject' -and (Get-SinceMark $mark) -eq 0) ("(9) pick_to_reject is accepted (ok=" + [string]$res.ok + " code=" + [string]$res.code + "): the run is running and Start-Run sent nothing")
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped') "(9) ... and the operator's STOP ended it stopped before it moved"
$script:run = $null

# A plan the check refuses (a feeder nothing was taught for).
Reset-SimWorld
$bad = New-SimPlan 1 2 4 $false 'air' 'off'
$bad.placements[0].feeder = 9
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject $bad)
Check (-not $res.ok -and [string]$res.code -ceq 'run_check_failed' -and @($res.check.problems).Count -gt 0 -and $null -eq $script:run -and (Get-SinceMark $mark) -eq 0 -and -not (Test-Path -LiteralPath $script:runStateFile)) "(9) a plan the check refuses is run_check_failed with its problem list: nothing sent, no run, no file"

# The files cannot be written: the run is not started and nothing is sent.
Reset-SimWorld
$script:runPlanFile = Join-Path (Join-Path $simDir "no-such-folder") "run-plan.json"
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check (-not $res.ok -and [string]$res.code -ceq 'run_files_unavailable' -and $null -eq $script:run -and -not (Test-RunActive) -and (Get-SinceMark $mark) -eq 0) "(9) a run that cannot write run-plan.json is not started (run_files_unavailable): no run, no busy flag, nothing sent"

# A STOP polled during the check.
Reset-SimWorld
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off')) { return $true }
Check (-not $res.ok -and [string]$res.code -ceq 'run_check_stopped' -and $null -eq $script:run) "(9) a STOP carried out while the plan is checked refuses the start (run_check_stopped)"
Check (@((Get-RunFaultCodes).refusals) -ccontains 'run_check_stopped') "(9) and run_check_stopped is a listed refusal"

# The two preflight refusals Start-Run reaches itself (the plan check refuses the others first).
Reset-SimWorld
$machineState.z_heights['z_1'] = 1500
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check (-not $res.ok -and [string]$res.code -ceq 'nozzle_not_up' -and $null -eq $script:run) "(9) a nozzle believed down refuses the start (nozzle_not_up)"
Reset-SimWorld
$machineState.gantry_stream_silent = $true
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check (-not $res.ok -and [string]$res.code -ceq 'gantry_board_silent' -and $null -eq $script:run) "(9) a silent gantry position stream refuses the start (gantry_board_silent)"

# The preflight, condition by condition (Get-RunPreflightProblem).
function Test-Preflight([string]$name, [string]$expect, [scriptblock]$set, [bool]$pickMode = $false) {
    Reset-SimWorld
    & $set
    $pf = Get-RunPreflightProblem @(1, 2) $pickMode
    $got = ""
    if ($null -ne $pf) { $got = [string]$pf.code }
    Check ($got -ceq $expect) ("(9) preflight: " + $name + " -> " + $(if ($expect -eq "") { "no problem" } else { $expect }) + $(if ($got -cne $expect) { " (was '" + $got + "')" } else { "" }))
}
Test-Preflight 'a clean machine' '' { }
Test-Preflight 'not armed' 'not_armed' { $script:machineState.armed = $false }
Test-Preflight 'drives not enabled' 'gantry_not_enabled' { $script:machineState.gantry_enabled = $false }
Test-Preflight 'no datum' 'datum_lost' { $script:machineState.datum_set = $false }
Test-Preflight 'a STOP the door accepted and the main thread has not carried out' 'stop_pending' { Invoke-SimDoorStop 'preflight' }
Test-Preflight 'a machine a STOP halted' 'stop_halted' { $script:stopSync.halt = $true }
Test-Preflight 'the head board announced itself again' 'head_rebooted' { $script:machineState.head_needs_reset = $true }
Test-Preflight 'the head board does not answer the tick ping' 'head_unreachable' { Set-SimHeadPing $false; $script:headPing.seenMs = (Get-MonoMs) - 60000.0 }
Test-Preflight 'a nozzle with no known height' 'nozzle_unhomed' { $script:machineState.z_unhomed = @(2) }
Test-Preflight 'no nozzle homed since the head reset' 'nozzle_unhomed' { $script:machineState.z_homed = $false }
Test-Preflight 'a nozzle believed down' 'nozzle_not_up' { $script:machineState.z_heights['z_2'] = 1500 }
Test-Preflight 'a nozzle still inside its busy window' 'nozzle_not_up' { $script:machineState.z_state['z_1'] = @{ busy_until_ms = ((Get-MonoMs) + 500.0); left = $true } }
Test-Preflight 'the ZMC not connected' 'zmc_silent' { $script:controllerConnected = $false }
Test-Preflight 'the ZMC gave no return code on its last call' 'zmc_silent' { $script:zmcLast = @{ rc = $null } }
Test-Preflight 'a gantry move still awaited' 'gantry_busy' { $script:gantryTarget = @{ px = 1; py = 1; t0 = 0.0; predictedMs = 1.0; deadlineMs = 99.0 } }
Test-Preflight 'a gantry move that ended off target' 'gantry_off_target' { $script:gantryOffTarget = "ended off target" }
Test-Preflight 'a gantry axis moving' 'axes_not_idle' { $null = Zmc-Exec "BASE(0)"; $null = Zmc-Exec "MOVE(50000)" }
Test-Preflight 'the gantry board position stream silent' 'gantry_board_silent' { $script:machineState.gantry_stream_silent = $true }
Test-Preflight 'a restarted gantry board (air mode)' '' { $script:machineState.gantry_board_restarted = $true }
Test-Preflight 'a restarted gantry board (a pick mode)' 'gantry_board_restarted' { $script:machineState.gantry_board_restarted = $true } $true
Test-Preflight 'a never-heard gantry board is not flagged' '' { $script:machineState.gantry_stream_silent = $false }

# The pause / resume / abandon API with no run.
Reset-SimWorld
$script:run = $null
Check ([string](Request-Pause).code -ceq 'run_not_active' -and [string](Resume-Run).code -ceq 'run_not_active' -and [string](Abandon-Run).code -ceq 'run_not_active') "(9) with no run, Request-Pause, Resume-Run and Abandon-Run refuse with run_not_active"
Check ($null -eq (Get-RunStatus) -and $null -eq $machineState.run) "(9) with no run there is no status block"

# A pause is requested, honoured at a boundary, and withdrawn or resumed; abandon needs a paused run.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Invoke-SimTicks 3
$pa = Abandon-Run
Check (-not $pa.ok -and [string]$pa.code -ceq 'run_not_active' -and [string]$script:run.state -ceq 'running') "(9) a running run cannot be abandoned: pause or stop it first"
$rq = Request-Pause 'operator'
Check ($rq.ok -and ([string]$script:run.state -ceq 'pausing' -or [string]$script:run.state -ceq 'running') -and [bool]$script:run.pause_req) "(9) Request-Pause is accepted and recorded; the pause waits for a boundary"
$wd = Resume-Run
Check ($wd.ok -and [string]$script:run.state -ceq 'running' -and -not [bool]$script:run.pause_req) "(9) Resume-Run on a run that is only pausing withdraws the pause"
$null = Request-Pause 'operator'
$ok = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Check $ok "(9) a requested pause is honoured at the next boundary: the run is 'paused'"
Check ((Get-SimJournal 'run.paused').Count -eq 1 -and [string](Get-SimJournal 'run.paused')[0].data.reason -ceq 'operator') "(9) run.paused is journaled once with its reason"
Check ([bool]$machineState.armed -and [bool]$machineState.gantry_enabled -and [bool]$machineState.datum_set -and [MachineSim]::Wdog) "(9) a pause keeps the arm, the drives and the datum (no re-homing on resume)"
$again = Request-Pause
Check ($again.ok -and [string]$script:run.state -ceq 'paused') "(9) a pause requested while paused changes nothing"
Check ((Test-RunActive) -and [bool]$script:runActive) "(9) a paused run still holds the machine (busy flag set)"
$mark = [MachineSim]::Mark()
Invoke-SimTicks 40
Check ((Get-SinceMark $mark) -eq 0) "(9) 40 ticks while paused send nothing to any controller"
Check ([int](Get-RunStatus).ops_issued -eq [int]$script:run.op_seq) "(9) the status block counts the ops issued"
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled' -and [string]$script:run.why.code -ceq 'abandoned' -and -not (Test-RunActive)) "(9) a paused run is abandoned: 'cancelled', the busy flag clear"
$ends = @(Get-SimJournal 'run.end')
Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'cancelled') "(9) run.end is journaled once as cancelled"
Check ([string](Read-SimRunState).state -ceq 'cancelled') "(9) the checkpoint says cancelled"
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'run_not_resumable') "(9) a cancelled run cannot be resumed (run_not_resumable)"
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Check ([string]$script:run.state -ceq 'running') "(9) a new run can be started once the old one has ended"
$null = Wait-SimRunEnd 1500
Check ([string]$script:run.state -ceq 'completed') "(9) and it completes"

# Resume is refused when the machine is not as the run left it; it sends nothing and the run stays paused.
foreach ($case in @(
        @{ name = 'the head board restarted'; code = 'head_rebooted'; set = { $script:machineState.head_needs_reset = $true } }
        @{ name = 'the drives were disabled'; code = 'gantry_not_enabled'; set = { $script:machineState.gantry_enabled = $false } }
        @{ name = 'a datum of another source was set'; code = 'datum_changed'; set = { Set-Datum 301.0 200.0 'corner_manual' } }
        @{ name = 'the gantry position stream went silent'; code = 'gantry_board_silent'; set = { $script:machineState.gantry_stream_silent = $true } }
        @{ name = 'a nozzle is believed down'; code = 'nozzle_not_up'; set = { $script:machineState.z_heights['z_1'] = 1500 } }
    )) {
    Reset-SimWorld
    $null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
    $null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
    & $case.set
    $mark = [MachineSim]::Mark()
    $rs = Resume-Run
    Check (-not $rs.ok -and [string]$rs.code -ceq $case.code -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) ("(9) Resume-Run is refused when " + $case.name + " (" + $case.code + "): the run stays paused, nothing is sent")
}
# A limit token the gantry board reports while the run is PAUSED is not forgiven by the resume: the run's baseline is the count read at its
# start, and a report of an end switch means the ZMC's counted position and the datum are no longer to be trusted. The resume is refused
# (limit_token), sends nothing, and the run stays paused; the operator abandons it.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Send-SimBoardWord 'gantry' 'y+'
Invoke-SimTicks 2
$mark = [MachineSim]::Mark()
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'limit_token' -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) "(9) a limit token reported while paused refuses the resume (limit_token): the run stays paused, nothing is sent"
Check (@(Get-SimJournal 'run.resumed').Count -eq 0) "(9) and no run.resumed is journaled"
Invoke-SimTicks 20
Check ([string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) "(9) 20 more ticks: still paused, still nothing sent (a refused resume is not retried by itself)"
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled') "(9) the operator abandons that run: cancelled"
# A limit token that was already counted BEFORE the run started is not held against it (the baseline is read at the start).
Reset-SimWorld
Send-SimBoardWord 'gantry' 'x-'
Invoke-SimTicks 2
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
$rs = Resume-Run
Check ($rs.ok -and [string]$script:run.state -ceq 'running') "(9) a limit token counted before the run started does not refuse its resume"
$null = Wait-SimRunEnd 1500
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(9) and the run then finishes"

# =====================================================================================================================
# (10) A stop while paused
# =====================================================================================================================
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Invoke-SimDoorStop 'while paused'
$null = Wait-SimRunEnd 200
Check ([string]$script:run.state -ceq 'stopped' -and (Get-SimStopProblems).Count -eq 0) ("(10) a second-door STOP while paused ends the run stopped: " + ((Get-SimStopProblems) -join " | "))
$markR = [MachineSim]::Mark()
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'run_check_failed' -and [string]$rs.text -match 'not resumed' -and (@($rs.check.problems | ForEach-Object { [string]$_.code }) -contains 'gantry_not_ready') -and (Get-SinceMark $markR) -eq 0 -and [string]$script:run.state -ceq 'stopped') "(10) a stopped run is resumable in principle (step 21), but a stop disarms: Resume-Run is refused by the plan's own check (run_check_failed, gantry_not_ready, 'the run was not resumed'), sends nothing and leaves the run stopped"
$mark = [MachineSim]::Mark()
Invoke-SimTicks 20
Check ((Get-SinceMark $mark) -eq 0) "(10) nothing resumes by itself after a stop"
$pa = Abandon-Run
$ends = @(Get-SimJournal 'run.end')
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled' -and $ends.Count -eq 2 -and [string]$ends[0].data.end_state -ceq 'stopped' -and [string]$ends[1].data.end_state -ceq 'cancelled') "(10) a stopped run can be abandoned: cancelled, after the stop's own run.end"

# Step 21: the same stop, then the vendor's reset (arm, head reset, datum), and the run is taken up again and finishes (an air run: no part, nothing to carry).
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Invoke-SimDoorStop 'while paused'
$null = Wait-SimRunEnd 200
$null = Invoke-SimReset
$rs = Resume-Run
$endRs = $false
if ($rs.ok) { $endRs = Wait-SimRunEnd 3000 }
Check ($rs.ok -and $endRs -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and (Get-SimViolations).Count -eq 0) "(10) after the reset a run stopped while paused is taken up again and completes 2 of 2 (step 21)"

Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200
Check ([string]$script:run.state -ceq 'stopped' -and (Get-SimStopProblems).Count -eq 0) ("(10) the operator's STOP while paused ends the run stopped: " + ((Get-SimStopProblems) -join " | "))

Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
[MachineSim]::DeadAtMs = [MachineSim]::Now
$null = Wait-SimRunEnd 200
Check ([string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'zmc_not_answering') "(10) a ZMC lost while paused stops the run (the tick supervises a paused run too): zmc_not_answering"
Check-Clean (Get-SimStopProblems $false) "(10) and that stop sent the board frames before the RAPIDSTOP(2) it attempted"

# =====================================================================================================================
# (11) The console's presence (plan step 19), branch by branch on the model's clock. scripts/test_cycle_http.ps1 pins the same pause over
# the real request loop; this pins Update-RunPresence itself. Every other section of this file runs with the model's console looking
# ($script:simConsoleOn, which stamps the server's console time on every tick); here it is silenced.
# =====================================================================================================================
Reset-SimWorld
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
$st = Get-RunStatus
Check ([bool]$script:run.presence -and [bool]$st.presence.enabled -and [int]$st.presence.limit_ms -eq 10000) "(11) a run starts with the presence pause on and the limit at 10000 ms (cycle.json console_presence_pause defaults to true)"
$null = Invoke-SimUntil { [int](Get-RunStatus).presence.silent_ms -ge 9400 } 400
$st = Get-RunStatus
Check ([string]$st.state -ceq 'running' -and -not [bool]$st.pause_requested -and [int]$st.presence.silent_ms -ge 9400 -and [int]$st.presence.silent_ms -lt 10000) ("(11) after 9.4 s of silence the run is still running and no pause is asked for (silent " + [int]$st.presence.silent_ms + " ms)")
$null = Invoke-SimUntil { [bool]$script:run.pause_req } 40
$sil = [int]$script:run.console_silent_ms
Check ([bool]$script:run.pause_req -and [string]$script:run.pause_reason -ceq 'console_lost' -and $sil -ge 10000 -and $sil -lt 10100) ("(11) the pause is asked for at 10 s of silence and not before: console_lost after " + $sil + " ms")
Check ([string]$script:run.state -ceq 'pausing' -and [string]$script:run.why.code -ceq 'console_lost' -and [string](Get-RunStatus).pause_reason -ceq 'console_lost') "(11) the run is pausing with the why console_lost (it is a pause: not stopped, not faulted)"
Check (-not (Update-RunPresence)) "(11) a run that is already pausing is not asked again"
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 600
$st = Get-RunStatus
Check ([string]$st.state -ceq 'paused' -and [string]$st.paused_for -ceq 'console_lost' -and [string]$st.why.code -ceq 'console_lost' -and $null -eq $st.presence.silent_ms) "(11) it is honoured at the next boundary: paused, paused_for console_lost, no silence figure while paused"
Check ([bool]$machineState.armed -and [bool]$machineState.gantry_enabled -and [bool]$machineState.datum_set -and [MachineSim]::Wdog -and [MachineSim]::StopMismatches.Count -eq 0 -and (Get-SimViolations).Count -eq 0) "(11) nothing was stopped: still armed, enabled and homed, the WDOG on, no stop frame, no monitor fired"
$pausedEv = @(Get-SimJournal 'run.paused')
Check ($pausedEv.Count -eq 1 -and [string]$pausedEv[0].data.reason -ceq 'console_lost' -and [int]$pausedEv[0].data.silent_ms -ge 10000) "(11) run.paused says console_lost and for how long the console was silent"
$doneP = [int]$script:run.done
$mark = [MachineSim]::Mark()
Invoke-SimTicks 100
Check ((Get-SinceMark $mark) -eq 0 -and [string]$script:run.state -ceq 'paused' -and [int]$script:run.done -eq $doneP -and -not (Update-RunPresence)) "(11) paused for the console, nothing is sent or moved in the next 5 s and nothing asks again"
$rs = Resume-Run
Check ($rs.ok -and [string]$script:run.state -ceq 'running' -and [string]$script:run.why.code -ceq "" -and [string](Get-RunStatus).paused_for -ceq "") "(11) a resume goes back to running and clears the why"
$null = Invoke-SimUntil { [int](Get-RunStatus).presence.silent_ms -ge 9400 } 400
$st = Get-RunStatus
Check ([string]$st.state -ceq 'running' -and -not [bool]$st.pause_requested -and [int]$st.presence.silent_ms -ge 9400 -and [int]$st.presence.silent_ms -lt 10000) ("(11) the resume re-armed the silence: 9.4 s later it is not paused again (silent " + [int]$st.presence.silent_ms + " ms)")
$null = Invoke-SimUntil { [bool]$script:run.pause_req } 40
$sil2 = [int]$script:run.console_silent_ms
Check ([bool]$script:run.pause_req -and $sil2 -ge 10000 -and $sil2 -lt 10100) ("(11) and 10 s after the resume it is paused again (" + $sil2 + " ms)")
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200
Check ([string]$script:run.state -ceq 'stopped' -and (Get-SimStopProblems).Count -eq 0) ("(11) a STOP still ends a run that is pausing for the console: " + ((Get-SimStopProblems) -join " | "))

# A status poll that reaches the server keeps the run going, however long it takes.
Reset-SimWorld
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
for ($i = 0; $i -lt 5; $i++) {
    $script:consolePollMs = [double][MachineSim]::Now
    Invoke-SimTicks 150
}
Check ([string]$script:run.state -ceq 'running' -and -not [bool]$script:run.pause_req -and [int]$script:run.done -gt 0 -and @(Get-SimJournal 'run.paused').Count -eq 0) ("(11) a poll every 7.5 s for 37.5 s of model time keeps the run going without a pause (" + [int]$script:run.done + " of 24 placed, state " + [string]$script:run.state + ")")
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200

# The setting off: the run never pauses for it, and the status says so.
Reset-SimWorld @{ cycleEdit = { param($c) $c.console_presence_pause = $false } }
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
Invoke-SimTicks 400
$st = Get-RunStatus
Check ([string]$st.state -ceq 'running' -and -not [bool]$st.presence.enabled -and $null -eq $st.presence.silent_ms -and -not [bool]$st.pause_requested -and (Update-RunPresence) -eq $false) "(11) with console_presence_pause off, 20 s of silence pause nothing, and the status says the pause is off (never silently)"
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200

# An operator's pause keeps its own reason: the console's silence does not rewrite it.
Reset-SimWorld
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
$null = Request-Pause 'operator'
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 600
Invoke-SimTicks 400
$st = Get-RunStatus
Check ([string]$st.state -ceq 'paused' -and [string]$st.paused_for -ceq 'operator' -and [string]$st.why.code -cne 'console_lost') "(11) a run the operator paused stays paused for the operator through 20 s of silence"
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200
$script:simConsoleOn = $true

# =====================================================================================================================
# (12) The review of plan step 19 (2026-10-22): what the first-run record does on every kind of ending and when it cannot be written, the
# console_lost branches of Resume-Run and Request-Pause, the resume's check of the data files, a finished run's pause request, and the
# plan check that makes no ZMC read while a run steps. Each part below was run against a mutant of the code it guards (docs/CYCLE.md).
# =====================================================================================================================
function Get-FirstDoneEvents { return @(Get-SimJournal 'config.changed' | Where-Object { [string]$_.data.what -ceq 'first_run_done' }) }
function Get-FirstDoneFlags {
    try { return ((Get-Content -LiteralPath $script:cycleFile -Raw -Encoding UTF8) | ConvertFrom-Json).first_run_done } catch { return $null }
}
# The first-run record is as it was: cycle.json byte for byte, every mode still false, nothing journaled about it.
function Test-FirstDoneUntouched([string]$name, [string]$shaBefore) {
    $fl = Get-FirstDoneFlags
    $flagsOk = ($null -ne $fl -and $fl.air -eq $false -and $fl.pick_to_reject -eq $false -and $fl.production -eq $false)
    Check ($flagsOk -and (Get-Hex64 $script:cycleFile) -ceq $shaBefore -and (Get-FirstDoneEvents).Count -eq 0 -and @(Get-SimJournal 'state.write_failed').Count -eq 0) ("(12) " + $name + ": cycle.json is byte for byte as it was, first_run_done is false for every mode, and nothing was journaled about it")
}

# --- the first-run record is written by a run that COMPLETES, and by nothing else
Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
# Production is built (plan step 21), so a start refused for its mode is made by hiding a mode from the build's list for the fixture (see (9)).
$script:realModesBuilt = ${function:Get-RunModesBuilt}
function Get-RunModesBuilt { return @('air', 'pick_to_reject') }
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'production' 'off'))
Set-Item -Path function:Get-RunModesBuilt -Value $script:realModesBuilt
Check (-not $res.ok -and [string]$res.code -ceq 'run_mode_unavailable') "(12) fixture: a start refused for its mode"
Test-FirstDoneUntouched "a start refused for its mode (run_mode_unavailable)" $sha0
$bad = New-SimPlan 1 2 4 $false 'air' 'off'
$bad.placements[0].feeder = 9
$res = Start-Run (ConvertTo-SimPlanObject $bad)
Check (-not $res.ok -and [string]$res.code -ceq 'run_check_failed') "(12) fixture: a start refused by the plan check"
Test-FirstDoneUntouched "a start refused by the plan check (run_check_failed)" $sha0
$machineState.armed = $false
$res = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off'))
Check (-not $res.ok) "(12) fixture: a start refused for a machine that is not armed"
Test-FirstDoneUntouched "a start refused for the machine's state" $sha0

Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Test-FirstDoneUntouched "a run that has only STARTED (the start records nothing)" $sha0
Invoke-SimTicks 30
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped') "(12) fixture: the operator's STOP ended the run stopped"
Test-FirstDoneUntouched "a run the operator STOPPED" $sha0

Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Invoke-SimDoorStop 'first-run record'
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped') "(12) fixture: the second door's STOP ended the run stopped"
Test-FirstDoneUntouched "a run the second stop door STOPPED" $sha0

Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Send-SimBoardWord 'gantry' 'y+'
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'limit_token') "(12) fixture: a limit report faulted the run (limit_token), which stopped it"
Test-FirstDoneUntouched "a run a FAULT stopped" $sha0

Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Test-FirstDoneUntouched "a run that is PAUSED" $sha0
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled') "(12) fixture: the paused run was abandoned"
Test-FirstDoneUntouched "a run the operator ABANDONED (cancelled)" $sha0

Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
Invoke-SimTicks 40
$script:run = $null; $script:runActive = $false; $script:runOpHook = $null
Initialize-RunState
Check ($null -ne $script:run -and [string]$script:run.state -ceq 'interrupted') "(12) fixture: a restart mid-run loaded the run as interrupted"
Test-FirstDoneUntouched "a run a server restart INTERRUPTED" $sha0

# A second completed run of a mode that is already recorded writes nothing: not cycle.json, not its .bak, not a journal line.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 1500
Check ([string]$script:run.state -ceq 'completed' -and (Get-FirstDoneEvents).Count -eq 1) "(12) fixture: the first completed air run recorded first_run_done.air once"
$shaCyc1 = Get-Hex64 $script:cycleFile
$shaBak1 = Get-Hex64 ($script:cycleFile + ".bak")
Check ($shaBak1.Length -eq 64 -and $shaCyc1.Length -eq 64 -and $shaBak1 -cne $shaCyc1) "(12) fixture: the first record left cycle.json and, beside it, the previous file as cycle.json.bak"
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 1500
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(12) fixture: a second air run completed"
Check ((Get-Hex64 $script:cycleFile) -ceq $shaCyc1 -and (Get-Hex64 ($script:cycleFile + ".bak")) -ceq $shaBak1 -and (Get-FirstDoneEvents).Count -eq 1 -and @(Get-SimJournal 'state.write_failed').Count -eq 0) "(12) a second completed run of a mode already recorded writes nothing: cycle.json and its .bak are byte for byte as they were, and no second config.changed"

# --- a run that completes when the record cannot be made: it completes, the file is left as it is, and the reason is journaled once a minute
$script:journalClockMs = [pscustomobject]@{ ElapsedMilliseconds = [long]0 }
function Start-FirstDoneRun { $null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off'); return (Wait-SimRunEnd 1500) }
function Get-WriteFailed { return @(Get-SimJournal 'state.write_failed' | Where-Object { [string]$_.data.file -ceq 'cycle.json' }) }

$script:journalSync = @{ rate = @{}; clock = $script:journalClockMs }
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Write-SimText $script:cycleFile "{ this is not json"
$garbage = Get-Hex64 $script:cycleFile
$null = Wait-SimRunEnd 1500
$wf = @(Get-WriteFailed)
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and (Get-Hex64 $script:cycleFile) -ceq $garbage -and (Get-FirstDoneEvents).Count -eq 0) "(12) cycle.json made unreadable during the run: the run completes, the file is left exactly as it is (it is never replaced), and nothing is recorded as done"
Check ($wf.Count -eq 1 -and [string]$wf[0].data.error -like '*not readable*' -and [string]$wf[0].msg -like '*first air run is not recorded*') "(12) ... and the reason is journaled (state.write_failed): the file is not readable, so the first air run is not recorded"

$script:journalSync = @{ rate = @{}; clock = $script:journalClockMs }
$origReadBack = ${function:Get-ReadBackProblem}
function Get-ReadBackProblem([string]$leaf, $obj) { return "forced: the record would not read back" }
Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$ended = Start-FirstDoneRun
Set-Item -Path Function:\Get-ReadBackProblem -Value $origReadBack
$wf = @(Get-WriteFailed)
Check ($ended -and [string]$script:run.state -ceq 'completed' -and (Get-Hex64 $script:cycleFile) -ceq $sha0 -and (Get-FirstDoneEvents).Count -eq 0) "(12) a record that would not read back (the check the server makes before it writes): the run completes and cycle.json is not touched"
Check ($wf.Count -eq 1 -and [string]$wf[0].data.error -like '*would not read back*') "(12) ... and the reason is journaled once (state.write_failed)"

$script:journalSync = @{ rate = @{}; clock = $script:journalClockMs }
$origSave = ${function:Save-CycleFile}
function Save-CycleFile([string]$path, $obj) { return "could not write cycle.json: forced (the disk is full)" }
Reset-SimWorld
$sha0 = Get-Hex64 $script:cycleFile
$ended = Start-FirstDoneRun
$wf = @(Get-WriteFailed)
Check ($ended -and [string]$script:run.state -ceq 'completed' -and (Get-Hex64 $script:cycleFile) -ceq $sha0 -and (Get-FirstDoneEvents).Count -eq 0) "(12) a write that fails: the run completes and cycle.json is not touched"
Check ($wf.Count -eq 1 -and [string]$wf[0].data.error -like '*forced*' -and [long]$wf[0].data.suppressed -eq 0 -and [string]$wf[0].subj -ceq 'system') "(12) ... and the failure is journaled once, in the system category (state.write_failed)"
$ended = Start-FirstDoneRun
Check ($ended -and [string]$script:run.state -ceq 'completed' -and @(Get-WriteFailed).Count -eq 1) "(12) a second failing completion within a minute is not journaled again"
$script:journalClockMs.ElapsedMilliseconds = [long]61000
$ended = Start-FirstDoneRun
$wf = @(Get-WriteFailed)
Check ($ended -and $wf.Count -eq 2 -and [long]$wf[1].data.suppressed -eq 1) "(12) a failure a minute later is journaled again, with the one held back counted"
Set-Item -Path Function:\Save-CycleFile -Value $origSave
$ended = Start-FirstDoneRun
$fl = Get-FirstDoneFlags
Check ($ended -and $fl.air -eq $true -and (Get-FirstDoneEvents).Count -eq 1) "(12) once the file can be written again, the next completed run records it"
$script:journalSync = $null

# --- the console_lost branches of Request-Pause and Resume-Run
# (b) The operator presses pause while the run is already pausing for the console: the press adds nothing, and the pause that happens is
# the console's (paused_for console_lost), with its why.
Reset-SimWorld
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
$null = Invoke-SimUntil { [bool]$script:run.pause_req } 400
Check ([string]$script:run.state -ceq 'pausing' -and [string]$script:run.pause_reason -ceq 'console_lost' -and [string]$script:run.why.code -ceq 'console_lost') "(12) fixture: the run is pausing for the console (console_lost)"
$rq = Request-Pause 'operator'
Check ($rq.ok -and [string]$script:run.state -ceq 'pausing' -and [string]$script:run.pause_reason -ceq 'console_lost' -and [string]$script:run.why.code -ceq 'console_lost') "(12) the operator's pause while the run is pausing for the console keeps the console_lost reason and why (the press adds nothing to it)"
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 600
$st = Get-RunStatus
Check ([string]$st.state -ceq 'paused' -and [string]$st.paused_for -ceq 'console_lost' -and [string]$st.why.code -ceq 'console_lost') "(12) ... and the pause that happens is the console's: paused_for console_lost, not operator"
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200

# (a) A pause for the console that is withdrawn (Resume-Run on a run that is only pausing): the console_lost why and reason are cleared and
# the 10 s start again from the moment of the withdrawal.
Reset-SimWorld
$script:simConsoleOn = $false
$null = Start-SimRun (New-SimPlan 1 24 4 $false 'air' 'off')
$null = Invoke-SimUntil { [bool]$script:run.pause_req } 400
Check ([string]$script:run.state -ceq 'pausing' -and [string]$script:run.why.code -ceq 'console_lost') "(12) fixture: the run is pausing for the console again"
$wd = Resume-Run
$st = Get-RunStatus
Check ($wd.ok -and [string]$script:run.state -ceq 'running' -and -not [bool]$script:run.pause_req -and [string]$st.why.code -ceq '' -and [string]$st.pause_reason -ceq 'operator' -and -not [bool]$st.pause_requested -and $null -eq $script:run.console_silent_ms) "(12) a withdrawn pause for the console: running again, and the console_lost why, the reason and the silence figure are gone"
Check ([int]$st.presence.silent_ms -lt 1000) ("(12) ... and the silence counts from the withdrawal, not from the run's start (" + [int]$st.presence.silent_ms + " ms)")
Invoke-SimTicks 2
Check ([string]$script:run.state -ceq 'running' -and -not [bool]$script:run.pause_req) "(12) ... so the run is not paused again at once"
$null = Invoke-SimUntil { [int](Get-RunStatus).presence.silent_ms -ge 9400 } 400
Check ([string]$script:run.state -ceq 'running' -and -not [bool]$script:run.pause_req) "(12) ... and 9.4 s after the withdrawal it is still running"
$null = Invoke-SimUntil { [bool]$script:run.pause_req } 40
Check ([bool]$script:run.pause_req -and [string]$script:run.pause_reason -ceq 'console_lost' -and [string]$script:run.why.code -ceq 'console_lost') "(12) ... and 10 s after it the silence pauses the run for the console again"
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200
$script:simConsoleOn = $true

# --- a finished run has no pause pending
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
Set-HookBeforeOp 'move' 'R1-2' 'move_place' { $null = Request-Pause 'operator' }
$null = Wait-SimRunEnd 1500
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(12) fixture: a pause asked for during the LAST placement is not honoured (there is nothing left to pause before), and the run completes"
$st = Get-RunStatus
Check (-not [bool]$script:run.pause_req -and -not [bool]$st.pause_requested) "(12) a completed run has no pause pending: pause_req is cleared and the status says pause_requested false"
foreach ($endState in @('completed', 'stopped', 'cancelled', 'interrupted', 'paused')) {
    $script:run.state = $endState
    $script:run.pause_req = $true
    $s = Get-RunStatus
    Check (-not [bool]$s.pause_requested) ("(12) the status reports pause_requested false for a run in state " + $endState + " even if the flag were left set (it is reported only while running or pausing)")
}
foreach ($live in @('running', 'pausing')) {
    $script:run.state = $live
    $script:run.pause_req = $true
    Check ([bool](Get-RunStatus).pause_requested) ("(12) ... and true while the run is " + $live)
}
$script:run.state = 'completed'; $script:run.pause_req = $false

# --- the resume checks the data the run was computed from
function Test-ResumeFilesCase([string]$name, [string]$path, [scriptblock]$edit) {
    Reset-SimWorld
    $null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
    $null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
    $orig = [System.IO.File]::ReadAllBytes($path)
    & $edit
    $mark = [MachineSim]::Mark()
    $rs = Resume-Run
    $leaf = Split-Path -Leaf $path
    Check (-not $rs.ok -and [string]$rs.code -ceq 'run_files_changed' -and [string]$rs.text -like ("*" + $leaf + "*") -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0 -and @(Get-SimJournal 'run.resumed').Count -eq 0) ("(12) " + $name + " while the run is paused: the resume is refused (run_files_changed), names " + $leaf + ", the run stays paused, nothing is sent, no run.resumed is journaled")
    Invoke-SimTicks 20
    Check ([string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) ("(12) ... " + $name + ": 20 ticks later it is still paused and nothing was sent (a refused resume is not retried by itself)")
    [System.IO.File]::WriteAllBytes($path, $orig)
    $rs2 = Resume-Run
    Check ($rs2.ok -and [string]$script:run.state -ceq 'running') ("(12) ... " + $name + ": with the file put back byte for byte the resume goes through")
    $null = Wait-SimRunEnd 1500
    Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) ("(12) ... " + $name + ": and the run completes")
}
Test-ResumeFilesCase "feeders.json edited" $script:feedersFile { Write-SimText $script:feedersFile ([System.IO.File]::ReadAllText($script:feedersFile) + "`n") }
Test-ResumeFilesCase "cycle.json edited" $script:cycleFile { Write-SimText $script:cycleFile ([System.IO.File]::ReadAllText($script:cycleFile) + "`n") }
Test-ResumeFilesCase "nozzle-calibration.json edited" $script:calibFile { Write-SimText $script:calibFile ([System.IO.File]::ReadAllText($script:calibFile) + "`n") }
Test-ResumeFilesCase "feeders.json deleted" $script:feedersFile { Remove-Item -LiteralPath $script:feedersFile -Force }

# A value edited through the data (not a stray byte): feeder 3's X moved by half a millimetre.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
$fj = [System.IO.File]::ReadAllText($script:feedersFile) | ConvertFrom-Json
$fj.feeders.'3'.x_mm = [double]$fj.feeders.'3'.x_mm + 0.5
Write-SimText $script:feedersFile ($fj | ConvertTo-Json -Depth 8)
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'run_files_changed' -and [string]$rs.text -like '*feeders.json*' -and [string]$rs.text -notlike '*cycle.json*' -and [string]$rs.text -notlike '*nozzle-calibration.json*') "(12) a feeder's X taught again while the run is paused is refused at the resume, and only feeders.json is named"
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled') "(12) ... and the way on is to abandon the run (cancelled)"
Check (@((Get-RunFaultCodes).refusals) -ccontains 'run_files_changed') "(12) run_files_changed is a listed refusal"
# And with nothing edited, a pause and resume go through as before.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
$rs = Resume-Run
Check ($rs.ok -and [string]$script:run.state -ceq 'running') "(12) with no file touched, a paused run resumes (the file check does not refuse a run that was left alone)"
$null = Wait-SimRunEnd 1500

# --- the plan check asks the ZMC nothing while a run steps
Reset-SimWorld
$q0 = [MachineSim]::ZmcQueries
$f0 = Get-RunPlanFacts
Check ([MachineSim]::ZmcQueries -gt $q0 -and $null -eq $f0.gantry_problem) "(12) fixture: on an idle machine the facts for a plan check read the ZMC's idle flags (the gate)"
$null = Start-SimRun (New-SimPlan 1 12 4 $false 'air' 'off')
Invoke-SimTicks 5
Check ((Test-RunBusy) -and [string]$script:run.state -ceq 'running') "(12) fixture: a run is running"
$q0 = [MachineSim]::ZmcQueries
$f1 = Get-RunPlanFacts
Check ([MachineSim]::ZmcQueries -eq $q0 -and [bool]$f1.run_active) "(12) while a run is RUNNING the facts for a plan check make no ZMC query (the main thread is not held behind a ZMC read), and say a run is active"
$ck = Test-RunPlanAgainst (ConvertTo-SimPlanObject (New-SimPlan 1 2 4 $false 'air' 'off')) $f1
Check (-not [bool]$ck.ok -and (@($ck.problems | ForEach-Object { [string]$_.code }) -contains 'run_active')) "(12) ... and a plan check made then answers run_active"
$null = Request-Pause 'operator'
Check ([string]$script:run.state -ceq 'pausing' -or [string]$script:run.state -ceq 'running') "(12) fixture: a pause is asked for"
$q0 = [MachineSim]::ZmcQueries
$null = Get-RunPlanFacts
Check ([MachineSim]::ZmcQueries -eq $q0) "(12) ... and while it is PAUSING the facts make no ZMC query either"
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
$q0 = [MachineSim]::ZmcQueries
$null = Get-RunPlanFacts
Check ((-not (Test-RunBusy)) -and [MachineSim]::ZmcQueries -gt $q0) "(12) while the run is PAUSED (idle: nothing is stepping) the facts read the gate again"
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 200

# =====================================================================================================================
# (13) The air-run ledger (air-runs.jsonl, docs/SETUP-STATUS.md, 2026-10-24): one line when an AIR run COMPLETES, written by Complete-Run
# alone (Write-AirRunLedger), never by a stop, a refusal or a fault, and never by a write that fails or throws, which does not stop the run.
# =====================================================================================================================
function Get-LedgerLines {
    if (-not (Test-Path -LiteralPath $script:airRunsFile)) { return @() }
    return @([System.IO.File]::ReadAllLines($script:airRunsFile, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() -ne '' })
}
# The callers of a command, and the containers of a variable, in the server and the executor files: the name of the function each one is in,
# or <top> for code outside any function (the route clauses of the main loop are <top>). A variable's own assignment is not a use.
function Get-AstContainers($ast, [scriptblock]$match) {
    $out = @()
    foreach ($n in $ast.FindAll($match, $true)) {
        $fn = '<top>'
        $up = $n.Parent
        while ($null -ne $up) {
            if ($up -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = [string]$up.Name; break }
            $up = $up.Parent
        }
        $out += $fn
    }
    return @($out)
}
$ledgerAsts = @()
foreach ($lf in @('webui-server.ps1', 'cycle.ps1')) {
    $lt = $null; $le = $null
    $ledgerAsts += ,[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $lf), [ref]$lt, [ref]$le)
}
$addCallers = @(); $writeCallers = @(); $fileUses = @(); $readCallers = @()
foreach ($la in $ledgerAsts) {
    $addCallers += Get-AstContainers $la { param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Add-AirRunLedgerLine' }
    $writeCallers += Get-AstContainers $la { param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Write-AirRunLedger' }
    $readCallers += Get-AstContainers $la { param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Read-SetupAirRuns' }
    # The variable under any scope prefix ($airRunsFile, $script:airRunsFile, $global:airRunsFile), so a scoped use cannot slip past the guard.
    $fileUses += Get-AstContainers $la { param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and (([string]$n.VariablePath.UserPath) -replace '^(script|global|local|private):', '') -ceq 'airRunsFile' -and -not ($n.Parent -is [System.Management.Automation.Language.AssignmentStatementAst] -and [object]::ReferenceEquals($n.Parent.Left, $n)) }
}
Check (@($addCallers) -join ',' -ceq 'Write-AirRunLedger') ("(13) the ledger's one writer, Add-AirRunLedgerLine, is called from Write-AirRunLedger and nowhere else (found in: " + (@($addCallers) -join ', ') + ")")
Check (@($writeCallers) -join ',' -ceq 'Complete-Run') ("(13) Write-AirRunLedger is called from Complete-Run alone, so a run writes its line once, at its completion (found in: " + (@($writeCallers) -join ', ') + ")")
# The checklist's reader is called from Get-SetupStatus, and once at server start (the top level of webui-server.ps1, which primes the count
# so the first answer during a wait is incremental). Nothing else reads the ledger.
Check ((@($readCallers | Sort-Object) -join ',') -ceq ((@('<top>', 'Get-SetupStatus') | Sort-Object) -join ',')) ("(13) the checklist's reader, Read-SetupAirRuns, is called from Get-SetupStatus and from the server's start (<top>) alone (found in: " + (@($readCallers) -join ', ') + ")")
Check ((@($fileUses | Select-Object -Unique | Sort-Object) -join ',') -ceq 'Add-AirRunLedgerLine,Read-SetupAirRuns') ("(13) only the writer and the checklist's reader name the ledger's path: no route, no tick and no other function does (found in: " + (@($fileUses | Select-Object -Unique | Sort-Object) -join ', ') + ")")
# The literal file name (not the variable) appears only where it must: the path's own assignment, the checklist's missing-file note and
# the executor's journal field. A new function that spells out the path to write it would show up here. (The variable check above does
# not see a literal path, so this one is needed.)
$literalUses = @()
for ($li = 0; $li -lt $ledgerAsts.Count; $li++) {
    $litFile = @('webui-server.ps1', 'cycle.ps1')[$li]
    foreach ($fnName in (Get-AstContainers $ledgerAsts[$li] { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -ceq 'air-runs.jsonl' })) {
        $literalUses += ($litFile + ':' + $fnName)
    }
}
$expectLiteral = @('cycle.ps1:Write-AirRunLedger', 'webui-server.ps1:<top>', 'webui-server.ps1:Get-SetupStatus') | Sort-Object
Check (((@($literalUses | Select-Object -Unique | Sort-Object)) -join ',') -ceq (@($expectLiteral) -join ',')) ("(13) the literal name air-runs.jsonl is spelled out only in the path's own assignment, the checklist's missing-file note and the executor's journal field (found in: " + ((@($literalUses | Select-Object -Unique | Sort-Object)) -join ', ') + ")")

# Only an air run writes: the function itself, called for another mode, writes nothing and says nothing.
Reset-SimWorld
$nonAir = Write-AirRunLedger @{ mode = 'pick_to_reject'; uid = 'nonair-1'; done = 2; total = 2; board_n = 1; batch_count = 1; nozzles = @(1); started_wall_ms = [long](Get-RunWallMs); resumed = $false }
$nonAirProd = Write-AirRunLedger @{ mode = 'production'; uid = 'nonair-2'; done = 2; total = 2; board_n = 1; batch_count = 1; nozzles = @(1); started_wall_ms = [long](Get-RunWallMs); resumed = $false }
Check (-not [bool]$nonAir -and -not [bool]$nonAirProd -and (Get-LedgerLines).Count -eq 0 -and -not (Test-Path -LiteralPath $script:airRunsFile)) "(13) Write-AirRunLedger writes nothing for a pick-to-reject run or a production run (no line, no file)"

# (13a) a completed air run: exactly one line, that names the run and its plan
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$null = Wait-SimRunEnd 1500
$uid1 = [string]$script:run.uid
$led1 = @(Get-LedgerLines)
Check ([string]$script:run.state -ceq 'completed' -and $led1.Count -eq 1) ("(13a) a completed air run writes exactly one ledger line (state " + [string]$script:run.state + ", lines " + $led1.Count + ")")
$le1 = $null
if ($led1.Count -ge 1) { $le1 = $led1[0] | ConvertFrom-Json }
Check ($null -ne $le1 -and [string]$le1.run_uid -ceq $uid1 -and [string]$le1.mode -ceq 'air' -and [string]$le1.outcome -ceq 'complete' -and [int]$le1.version -eq 1 -and [int]$le1.plan.placements -eq 2 -and [int]$le1.plan.placed -eq 2 -and [int]$le1.plan.boards -eq 1 -and [bool]$le1.resumed -eq $false) "(13a) the line names the run, its mode (air), its outcome (complete), its plan counts (2 placed of 2 on 1 board) and that it was not resumed"
Check ($led1.Count -ge 1 -and $led1[0] -match '"started_at":"\d{4}-\d\d-\d\dT[\d:.]+Z","ended_at":"\d{4}-\d\d-\d\dT[\d:.]+Z"') "(13a) the line carries the wall-clock start and end as UTC text (ISO-8601)"
Check ((Get-SimJournal 'state.write_failed').Count -eq 0) "(13a) a line written is journaled as nothing: no state.write_failed and no event of its own"

# A second completed air run adds its own line: two lines, two run ids, each the run it names. New-SimPlan gives every plan the same
# run_uid, so the second plan is given its own.
$planTwo = New-SimPlan 1 2 4 $false 'air' 'off'
$planTwo.run_uid = '5f0c2e7a-1b3d-4c9e-8a6f-2d4b6c8e0f13'
$null = Start-SimRun $planTwo
$null = Wait-SimRunEnd 1500
$uid2 = [string]$script:run.uid
$led2 = @(Get-LedgerLines)
Check ([string]$script:run.state -ceq 'completed' -and $led2.Count -eq 2 -and ($led2[1] | ConvertFrom-Json).run_uid -ceq $uid2 -and $uid2 -cne $uid1) ("(13a) a second completed air run adds one line for itself (lines " + $led2.Count + ")")

# (13a) an air run the operator STOPPED: no line
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Invoke-SimOperatorStop
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped' -and (Get-LedgerLines).Count -eq 0) "(13a) an air run the operator STOPPED writes no ledger line"

# (13a) an air run a second stop door STOPPED: no line
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Invoke-SimDoorStop 'ledger'
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped' -and (Get-LedgerLines).Count -eq 0) "(13a) an air run the second stop door STOPPED writes no ledger line"

# (13a) an air run a FAULT stopped: no line
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 6 4 $false 'air' 'off')
Invoke-SimTicks 30
Send-SimBoardWord 'gantry' 'y+'
$null = Wait-SimRunEnd 300
Check ([string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'limit_token' -and (Get-LedgerLines).Count -eq 0) "(13a) an air run a FAULT stopped (limit_token) writes no ledger line"

# (13a) a start REFUSED by the plan check: no run, no line
Reset-SimWorld
$badPlan = New-SimPlan 1 2 4 $false 'air' 'off'
$badPlan.placements[0].feeder = 9
$resRefused = Start-Run (ConvertTo-SimPlanObject $badPlan)
Check (-not $resRefused.ok -and (Get-LedgerLines).Count -eq 0 -and -not (Test-Path -LiteralPath $script:airRunsFile)) ("(13a) a start refused by the plan check (" + [string]$resRefused.code + ") writes no ledger line and no file")

# (13a) an air run stopped while paused, reset, and taken up again: one line, when it COMPLETES, and it says it was resumed
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 2 4 $true 'air' 'off')
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Invoke-SimDoorStop 'ledger resume'
$null = Wait-SimRunEnd 200
$linesStopped = (Get-LedgerLines).Count
$null = Invoke-SimReset
$rsL = Resume-Run
$endL = $false
if ($rsL.ok) { $endL = Wait-SimRunEnd 3000 }
$ledR = @(Get-LedgerLines)
Check ($linesStopped -eq 0 -and $rsL.ok -and $endL -and [string]$script:run.state -ceq 'completed' -and $ledR.Count -eq 1 -and [bool](($ledR[0] | ConvertFrom-Json).resumed)) ("(13a) a run stopped while paused and then taken up again writes its one line only when it completes, marked resumed (lines before " + $linesStopped + ", after " + $ledR.Count + ")")

# (13b) a ledger write that FAILS does not stop the run: it completes, its end is on record, and the reason is journaled once. Three ways:
# a throw from the writer, a refusal from it, and a throw while the line is built. Each is put back after its case.
$origAddLine = ${function:Add-AirRunLedgerLine}
$origNewLine = ${function:New-AirRunLedgerLine}
function Test-LedgerFailureCase([string]$name) {
    $script:journalSync = @{ rate = @{}; clock = $script:journalClockMs }
    Reset-SimWorld
    $null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
    $ended = Wait-SimRunEnd 1500
    $wfL = @(Get-SimJournal 'state.write_failed' | Where-Object { [string]$_.data.file -ceq 'air-runs.jsonl' })
    $ledgerNow = @(Get-LedgerLines)
    $runEnds = @(Get-SimJournal 'run.end')
    $doneOk = ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2)
    Check ($doneOk -and $ledgerNow.Count -eq 0 -and $wfL.Count -eq 1 -and [string]$wfL[0].subj -ceq 'system' -and $runEnds.Count -eq 1 -and [string]$runEnds[0].data.end_state -ceq 'completed') ("(13b) " + $name + ": the run completes (2 of 2) and its end is on record, no line is written, and the reason is journaled once in the system category (state.write_failed)")
}
function Add-AirRunLedgerLine([string]$line) { throw "forced: the ledger disk is full" }
Test-LedgerFailureCase "the writer throws"
Set-Item -Path Function:\Add-AirRunLedgerLine -Value $origAddLine
function Add-AirRunLedgerLine([string]$line) { return @{ ok = $false; error = "forced: the ledger refused the line" } }
Test-LedgerFailureCase "the writer refuses the line"
Set-Item -Path Function:\Add-AirRunLedgerLine -Value $origAddLine
function New-AirRunLedgerLine($r) { throw "forced: the line cannot be built" }
Test-LedgerFailureCase "the line cannot be built"
Set-Item -Path Function:\New-AirRunLedgerLine -Value $origNewLine
Check ((${function:Add-AirRunLedgerLine}).ToString() -ceq $origAddLine.ToString() -and (${function:New-AirRunLedgerLine}).ToString() -ceq $origNewLine.ToString()) "(13b) the writer and the line builder are back to the server's own after the failure cases"

# (13c) the run's end THROWS after a completed air run: the ledger line is still written (it sits in the finally around Complete-RunEnd),
# and the exception goes on out of Complete-Run as it did before the ledger existed. Complete-RunEnd is put back after the case.
Reset-SimWorld
$origRunEnd = ${function:Complete-RunEnd}
function Complete-RunEnd($r, [string]$endState) { throw "forced: the run end cannot be written" }
$thrownEnd = $false
$rEnd = @{ mode = 'air'; uid = 'end-throws-1'; state = 'running'; pick_mode = $false; done = 2; total = 2; board_n = 1; batch_count = 1; nozzles = @(1); started_wall_ms = [long](Get-RunWallMs); resumed = $false; pause_req = $false; why = @{ code = ''; msg = '' }; timers = @{ move_ms = 0; z_ms = 0; r_ms = 0 } }
try { Complete-Run $rEnd } catch { $thrownEnd = $true }
Set-Item -Path Function:\Complete-RunEnd -Value $origRunEnd
$ledEnd = @(Get-LedgerLines)
$lineEnd = $null
if ($ledEnd.Count -eq 1) { $lineEnd = $ledEnd[0] | ConvertFrom-Json }
Check ($thrownEnd -and $ledEnd.Count -eq 1 -and $null -ne $lineEnd -and [string]$lineEnd.run_uid -ceq 'end-throws-1') ("(13c) a completed air run whose run end throws still writes its ledger line, and the exception still leaves Complete-Run (threw " + $thrownEnd + ", lines " + $ledEnd.Count + ")")
Check ((${function:Complete-RunEnd}).ToString() -ceq $origRunEnd.ToString()) "(13c) Complete-RunEnd is back to the executor's own after the case"

# The writer's own guard: a path that is not set writes nothing, and the run's end is unchanged (it is journaled as a failure, not raised).
$keepAir = $script:airRunsFile
$script:airRunsFile = ""
Reset-SimWorld
$script:airRunsFile = ""
$null = Start-SimRun (New-SimPlan 1 2 4 $false 'air' 'off')
$endNoPath = Wait-SimRunEnd 1500
$script:airRunsFile = $keepAir
Check ($endNoPath -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(13b) with no ledger path set the air run still completes 2 of 2"

# =====================================================================================================================
# Clean up, and the verdict
# =====================================================================================================================
Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
