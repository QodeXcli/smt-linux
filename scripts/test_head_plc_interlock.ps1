# Step S10b (docs/HEAD-BACKEND.md sections 5.1 to 5.4 and 9.3): the interlock of the gantry token, on the server side. Not a safety function.
# WARNING: the token is a host rule, enforced by the Zmc-Exec backstop in this process and by the sidecar's grant. Nothing on the ZMC, the head
# PLC or a drive enforces it, and a direct ZMC call that does not pass Zmc-Exec is not held back by it. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device monitoring and no guard
# interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected.
#
# What it checks:
#   (A) static, on the parse trees of webui-server.ps1 and cycle.ps1: the backstop is the first guard in Zmc-Exec and the only call of the
#       DLL; each raw MOVE site has a token request or hold test before it in its function, and a .refused check within two lines after it;
#       the gantry-board init asks for the token and sends no ZMC command (so no .refused check applies, a departure pinned here); the routes
#       that wait (Exit-HomeSensor, Invoke-GantryHome) ask and return before any wait; the bottom-camera route releases G after its arrival wait
#       and before the light; Resolve-RunRefusal maps gantry_token before zmc_move_refused; the executor asks before its move; Invoke-Stop
#       revokes G and asks for nothing.
#   (B) by value, with the ZMC, the sidecar's line, the clock and the STOP flag stubbed: the backstop pattern; Zmc-Exec refuses a bare MOVE with
#       no token, lets a non-motion command through, and lets a MOVE through while the token is held; the route's request (a pending Z, a GRANT,
#       a DENY, no answer, a STOP, vendor); the release after an arrival; the Z-down gate's eight facts in order; the strict belief (unknown,
#       pending, parked, no status); the pending valve; the executor's wait for G.
#   (C) by value, the stop's revoke (report item r1-18): the server's own Invoke-Stop, Revoke-GantryTokenOnStop and Read-GantryTokAnswer are run with the
#       rest of the stop stubbed, under plc-sim, plc-bench, vendor-udp and the refused latch, and the token's held, stops, lastDenyWhy and orphan are read;
#       a GRANT for a TOK sent before the stop is an orphan and a GRANT with no stop between is held; twelve mutants of those three functions are each refused.
#       Item g1-43 adds to (B) one case per alternative of the backstop pattern, and mutants of the pattern itself.
#   Apart from the mutants of (B) and (C), this file does not break the code: test_head_plc_mutation.ps1 does that, and expects each break to fail one of the checks above.
#
# What it does NOT prove: that the sidecar's grant and REL are right (head-plc/host/test_head_arb_model.py and test_head_link_service.py), that the
# order holds on a live machine, or the Persian texts of the new codes (step S13). A green run says that the server refuses what it should refuse,
# with the stubs. It moves nothing, opens no socket and sends nothing.
#
#   pwsh -NoProfile -File scripts/test_head_plc_interlock.ps1                             (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_interlock.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$webPath = Join-Path $Root 'webui-server.ps1'
$cyclePath = Join-Path $Root 'cycle.ps1'
$webText = [System.IO.File]::ReadAllText($webPath)
$cycleText = [System.IO.File]::ReadAllText($cyclePath)
$webLines = [System.IO.File]::ReadAllLines($webPath)

function Get-FileAst([string]$path) {
    $tk = $null
    $er = $null
    return [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
}
function Find-FnAst($ast, [string]$name) {
    return @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
}
$webAst = Get-FileAst $webPath
$cycleAst = Get-FileAst $cyclePath
function Get-FnAstOne([string]$name) {
    $hits = @(Find-FnAst $webAst $name) + @(Find-FnAst $cycleAst $name)
    if ($hits.Count -ne 1) { throw ('function ' + $name + ' is defined ' + $hits.Count + ' times') }
    return $hits[0]
}
function Get-FnText([string]$name) { return (Get-FnAstOne $name).Extent.Text }

# Whether the function (a FunctionDefinitionAst) calls Revoke-GantryTokenOnStop where a stop always reaches it. '' when it does, else the reason it does not. Pure: it
# reads a parse tree. The one condition allowed above the call is the function-exists guard the server writes, with no else; the call must sit in the guarded body.
$script:revokeGuardText = '$null -ne ${function:Revoke-GantryTokenOnStop}'
function Test-RevokeCallReached($fnAst) {
    $calls = @($fnAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ([string]$a.GetCommandName() -ceq 'Revoke-GantryTokenOnStop') }, $true))
    if ($calls.Count -ne 1) { return ('the function calls Revoke-GantryTokenOnStop ' + $calls.Count + ' times, not once') }
    $call = $calls[0]
    $child = $call
    $p = $call.Parent
    while (($null -ne $p) -and (-not [object]::ReferenceEquals($p, $fnAst))) {
        if ($p -is [System.Management.Automation.Language.IfStatementAst]) {
            $guardOk = ($p.Clauses.Count -eq 1) -and ($null -eq $p.ElseClause) -and ($p.Clauses[0].Item1.Extent.Text -ceq $script:revokeGuardText) -and [object]::ReferenceEquals($p.Clauses[0].Item2, $child)
            if (-not $guardOk) { return ('the call sits under a condition other than the function-exists guard: ' + $p.Clauses[0].Item1.Extent.Text) }
        }
        elseif ($p -is [System.Management.Automation.Language.CatchClauseAst]) { return 'the call sits in a catch clause' }
        elseif ($p -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return 'the call sits in a script block that is not run here' }
        elseif (($p -is [System.Management.Automation.Language.WhileStatementAst]) -or ($p -is [System.Management.Automation.Language.DoWhileStatementAst]) -or ($p -is [System.Management.Automation.Language.DoUntilStatementAst]) -or ($p -is [System.Management.Automation.Language.ForStatementAst]) -or ($p -is [System.Management.Automation.Language.ForEachStatementAst]) -or ($p -is [System.Management.Automation.Language.SwitchStatementAst])) { return 'the call sits in a loop or a switch' }
        elseif (($p -is [System.Management.Automation.Language.TryStatementAst]) -and (-not [object]::ReferenceEquals($p.Body, $child))) { return 'the call sits in a finally clause' }
        $child = $p
        $p = $p.Parent
    }
    if ($null -eq $p) { return 'the call is not inside the function' }
    $fire = @($fnAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ([string]$a.GetCommandName() -ceq 'Invoke-StopHeadPlcFire') }, $true))
    if ($fire.Count -lt 1) { return 'the function does not fire the stop leg' }
    if ($call.Extent.StartOffset -gt $fire[0].Extent.StartOffset) { return 'the call comes after the stop leg fires' }
    return ''
}

# ============ (A) static: the backstop, the sites, the routes, the executor ============
try {
    # The motion-verb pattern is read from its assignment, so the test tests the pattern the server uses.
    $patAsg = @($webAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($a.Left.Extent.Text -ceq '$script:gantryMotionVerbPattern') }, $true))
    Check ($patAsg.Count -eq 1) '(A) $script:gantryMotionVerbPattern is assigned once, at the top level of webui-server.ps1'
    if ($patAsg.Count -eq 1) { . ([scriptblock]::Create($patAsg[0].Extent.Text)) }
    $motionPat = [string]$script:gantryMotionVerbPattern
    Check ($motionPat.Contains('CONNECT') -eq $false) '(A) the motion-verb pattern does not name CONNECT (CONNECT( is not held back)'

    Check ((@(Find-FnAst $webAst 'Test-ZmcMotionVerb').Count + @(Find-FnAst $cycleAst 'Test-ZmcMotionVerb').Count) -eq 1) '(A) Test-ZmcMotionVerb is defined once'

    $zmcBody = Get-FnText 'Zmc-Exec'
    $iBack = $zmcBody.IndexOf('Test-ZmcMotionVerb $cmd')
    $iConn = $zmcBody.IndexOf('if (-not $controllerConnected')
    Check (($iBack -gt 0) -and ($iConn -gt $iBack)) '(A) Zmc-Exec: the backstop is tested before the controller is touched'
    Check ($zmcBody.Contains("refused = 'gantry_token'")) '(A) Zmc-Exec: a call the backstop holds back is recorded with refused = gantry_token'
    $dllCalls = [regex]::Matches($webText + "`n" + $cycleText, '\[ZmcHardware\]::ZMC_Execute').Count
    Check ($dllCalls -eq 1) ('(A) the DLL is called from one place only, Zmc-Exec (found ' + $dllCalls + ')')

    # Every ZMC command that moves an axis: the raw MOVE sites of section 5.1.
    $sites = @($webAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ([string]$a.GetCommandName() -ieq 'Zmc-Exec') -and ([regex]::IsMatch($a.Extent.Text, $motionPat)) }, $true))
    $sitesCycle = @($cycleAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ([string]$a.GetCommandName() -ieq 'Zmc-Exec') -and ([regex]::IsMatch($a.Extent.Text, $motionPat)) }, $true))
    Check ($sites.Count -eq 12) ('(A) the raw MOVE sites: 12 Zmc-Exec calls in webui-server.ps1 carry a motion verb (found ' + $sites.Count + ')')
    Check ($sitesCycle.Count -eq 0) '(A) cycle.ps1 sends no raw motion verb (the executor goes through the server)'
    foreach ($s in $sites) {
        $ln = [int]$s.Extent.StartLineNumber
        $p = $s.Parent
        while (($null -ne $p) -and ($p -isnot [System.Management.Automation.Language.FunctionDefinitionAst])) { $p = $p.Parent }
        # The guard is within the 16 lines before the site, and inside its function when it has one (the server's main loop is not a function,
        # so a site there is named by the route path of the nearest `if ($urlPath` above it).
        $fnName = ''
        $lowK = [Math]::Max(1, $ln - 16)
        if ($null -ne $p) { $fnName = [string]$p.Name; $lowK = [Math]::Max([int]$p.Extent.StartLineNumber, $ln - 16) }
        if ($fnName -ceq '') {
            for ($k = $ln - 1; $k -ge 1; $k--) { if ($webLines[$k - 1] -match 'if \(\$urlPath -eq "([^"]+)"') { $fnName = 'route ' + $Matches[1]; break } }
            if ($fnName -ceq '') { $fnName = 'route ?' }
        }
        $guard = $false
        for ($k = $lowK; $k -lt $ln; $k++) { if ($webLines[$k - 1] -match 'Request-GantryToken|Test-GantryTokenHeld') { $guard = $true } }
        $refused = $false
        for ($k = $ln + 1; $k -le [Math]::Min($webLines.Count, $ln + 2); $k++) { if ($webLines[$k - 1] -match 'Test-ZmcRefusedByToken') { $refused = $true } }
        Check $guard ('(A) raw MOVE at line ' + $ln + ' (' + $fnName + '): a token request or hold test comes within the 16 lines before it')
        Check $refused ('(A) raw MOVE at line ' + $ln + ' (' + $fnName + '): a .refused check follows it within two lines')
    }

    # The gantry-board init: it asks for the token, and sends no ZMC command, so it has no .refused check. A MOVE added there needs one.
    $initIdx = $webText.IndexOf('if ($urlPath -eq "/api/gantry-board/init") {')
    $initEnd = $webText.IndexOf('$frames = @("10666r"', [Math]::Max(0, $initIdx))
    Check (($initIdx -gt 0) -and ($initEnd -gt $initIdx)) '(A) gantry-board init block is found'
    if (($initIdx -gt 0) -and ($initEnd -gt $initIdx)) {
        $initText = $webText.Substring($initIdx, $initEnd - $initIdx)
        Check ([regex]::Matches($initText, 'Request-GantryToken').Count -eq 1) '(A) gantry-board init: one token request, under plc'
        Check ($initText.Contains('"gantry_board_zmc_owns_axes"')) '(A) gantry-board init: refused with gantry_board_zmc_owns_axes while the ZMC is connected'
        Check ([regex]::Matches($initText, 'Zmc-Exec').Count -eq 0) '(A) gantry-board init sends no ZMC command, so no .refused check applies (pinned: a MOVE added here needs one)'
    }

    # Exit-HomeSensor and Invoke-GantryHome: the request comes first and its denial returns before any wait.
    $exitText = Get-FnText 'Exit-HomeSensor'
    $iReqE = $exitText.IndexOf('$tkEscape = Request-GantryToken')
    $iRetE = $exitText.IndexOf('return [string]$tkEscape.text')
    $iWaitE = $exitText.IndexOf('Wait-HomeEdge $axis')
    Check (($iReqE -gt 0) -and ($iRetE -gt $iReqE) -and ($iWaitE -gt $iRetE)) '(A) Exit-HomeSensor: the token is requested, and a denial returns, before its wait'
    $homeText = Get-FnText 'Invoke-GantryHome'
    $iReqS = $homeText.IndexOf('$tkSearch = Request-GantryToken')
    $iRetS = $homeText.IndexOf('return @{ err = [string]$tkSearch.text }')
    $iWaitS = $homeText.IndexOf('Wait-HomeEdges $axes')
    Check (($iReqS -gt 0) -and ($iRetS -gt $iReqS) -and ($iWaitS -gt $iRetS)) '(A) Invoke-GantryHome, search: the token is requested, and a denial returns, before its wait'
    $iReqC = $homeText.IndexOf('$tkCreep = Request-GantryToken')
    $iRetC = $homeText.IndexOf('return @{ err = [string]$tkCreep.text }')
    $iWaitC = $homeText.IndexOf('Wait-HomeEdge $a.axis', [Math]::Max(0, $iReqC))
    Check (($iReqC -gt $iReqS) -and ($iRetC -gt $iReqC) -and ($iWaitC -gt $iRetC)) '(A) Invoke-GantryHome, creep: the token is requested, and a denial returns, before its wait'

    # The bottom-camera route: the request before its moves; the release after the arrival wait and before the light (so the Z may follow).
    $bcReq = $webText.IndexOf('$tkBc = Request-GantryToken')
    $bcWait = $webText.IndexOf('Wait-GantryServingStop 20000 "moving to the bottom camera"', [Math]::Max(0, $bcReq))
    $bcRel = $webText.IndexOf('Release-GantryTokenIfSettled', [Math]::Max(0, $bcReq))
    $bcLight = $webText.IndexOf('Send-Gantry-Udp "10190q"', [Math]::Max(0, $bcReq))
    Check (($bcReq -gt 0) -and ($bcWait -gt $bcReq) -and ($bcRel -gt $bcWait) -and ($bcLight -gt $bcRel)) '(A) bottom camera: the request, then the arrival wait, then the release, then the light'

    # Invoke-Stop revokes G and asks for nothing.
    $stopText = Get-FnText 'Invoke-Stop'
    Check ($stopText.Contains('Revoke-GantryTokenOnStop') -and (-not $stopText.Contains('Request-GantryToken'))) '(A) Invoke-Stop revokes the token and makes no token request'
    # Combined review fix (report item r1-18, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"): a substring is not a call. The call must be a command in
    # the parse tree of Invoke-Stop, reached unconditionally (the only condition allowed is the function-exists guard, and the call is in the guarded body, not in a catch, a
    # script block that is never run, or a loop), and it must come before the stop leg fires. The by-value cases in (C) run the revoke and Invoke-Stop themselves.
    $stopCallOk = Test-RevokeCallReached (Get-FnAstOne 'Invoke-Stop')
    Check ($stopCallOk -ceq '') ('(A) Invoke-Stop calls Revoke-GantryTokenOnStop unconditionally, before the stop leg fires' + $(if ($stopCallOk -cne '') { ' [' + $stopCallOk + ']' } else { '' }))

    # The executor and the run's refusal mapping (cycle.ps1).
    $opText = Get-FnText 'Invoke-RunOp'
    $iStep = $opText.IndexOf('Step-GantryTokenRequest $op')
    $iMoveStart = $opText.IndexOf('Start-GantryMoveTo ([double]$op.x)')
    Check (($iStep -gt 0) -and ($iMoveStart -gt $iStep)) '(A) executor: Step-GantryTokenRequest comes before the gantry move is started'
    Check ($opText.Contains("if (`$tkState -ceq 'refused') { return (Resolve-RunRefusal")) '(A) executor: a refused request faults through Resolve-RunRefusal'
    $rrText = Get-FnText 'Resolve-RunRefusal'
    # Step S12: the mapping is code first, through Get-RunFaultForRefusalCode, which names gantry_token as the run fault gantry_token
    # (it was op_refused until S12). The call still comes before the text patterns, so a stop or a vendor text is not changed by it.
    $iGt = $rrText.IndexOf('$codeFc = Get-RunFaultForRefusalCode $code')
    $iZmc = $rrText.IndexOf("`$text -like 'ZMC refused*'")
    $gtFnText = Get-FnText 'Get-RunFaultForRefusalCode'
    Check (($iGt -gt 0) -and ($iZmc -gt $iGt) -and $gtFnText.Contains("if (`$code -ceq 'gantry_token') { return 'gantry_token' }")) '(A) Resolve-RunRefusal maps gantry_token to the run fault gantry_token (code first) before the zmc_move_refused text'
}
catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (B) by value: the functions of section 5.1 to 5.4, with the ZMC, the sidecar and the clock stubbed ============
# The functions are taken from the server by name and defined here at the top level, so the checks run the server's own text.
# headplc.ps1 is dot-sourced first: the stubs below replace its Send-HeadLinkLine, and the rest of its token functions run as they are.
. ([scriptblock]::Create((Get-ServerFunctionText $srv @(
    'Test-ZmcMotionVerb', 'Zmc-Exec', 'New-ActuatorRefusal', 'New-GantryTokenRefusal', 'Test-ZmcRefusedByToken',
    'Test-GantryTokenMode', 'Test-GantryTokenHeld', 'Test-GantryTokenBusy', 'Get-GantryTokenLastDenyWhy',
    'Get-GantryTokenWaitMs', 'Get-GantryTokenRouteMs', 'Test-GantryPendingZ', 'Send-GantryTokRequest', 'Read-GantryTokAnswer',
    'Request-GantryToken', 'Send-GantryTokRelease', 'Release-GantryTokenIfSettled', 'Update-GantryTokenRelease',
    'Revoke-GantryTokenOnStop', 'Reset-GantryTokenState', 'Get-NozzleZDownTokenRefusal', 'Test-NozzleBelievedDownPlc',
    'Test-GantryIdleAttested', 'Test-GantrySettled', 'Get-GantrySettleMs', 'Test-GantryY2Still', 'Step-GantryTokenRequest'
))))
. (Join-Path $Root 'headplc.ps1')

# The stubs. The ZMC answers nothing: Zmc-Exec with no handle returns '' when it lets a call through, and null when the backstop holds it back.
function Get-MonoMs { return [double]$script:fakeNow }
function Test-AxesIdle { return [bool]$script:axesIdle }
function Read-ZmcInteger([string]$cmd) { if ($script:zmcInts.ContainsKey($cmd)) { return $script:zmcInts[$cmd] }; return $null }
function Test-StopRequested { return [bool]$script:stopReq }
function Test-GantryArrived { return $false }
# The sidecar's line: every TOK is recorded, and answered at once with the verb the test set (an empty verb leaves it unanswered).
function Send-HeadLinkLine($sock, [string]$line) {
    $script:sentLines += $line
    if (($line.StartsWith('TOK id=')) -and ([string]$script:tokVerb -cne '')) {
        $tid = $line.Split(' ')[1].Substring(3)
        $script:headLink.tokenAnswers[$tid] = @{ verb = [string]$script:tokVerb; fields = @{ gepoch = [string]$script:tokGepoch; why = [string]$script:tokWhy; ax = [string]$script:tokAx } }
    }
    return 'sent'
}

$script:headBackend = 'plc-sim'
$script:controllerConnected = $true
$script:zmcHandle = [IntPtr]::Zero
$script:fakeNow = [double]100000
$script:axesIdle = $true
$script:zmcInts = @{ '?LINK_AXIS(2)' = 1; '?VP_SPEED(2)' = 0 }
$script:stopReq = $false
$script:gantryTarget = $null
$script:sentLines = @()
$script:tokVerb = ''
$script:tokWhy = ''
$script:tokAx = -1
$script:tokGepoch = 7
$script:headPlcCfg = $null
$motionCfg = @{ z_travel_clear_mm = 1.0 }
$headCfg = @{ z_pulses_per_mm = 100 }
$script:headLink = @{ sock = 'stub'; nextId = [long]0; tickets = @{}; tokenAnswers = @{}; lost = $false; st = $null }

function Set-TestTokState {
    $script:gantryToken = @{ held = $false; gepoch = [long]0; tokId = [long]0; tokSentStops = [long]0; stops = [long]0; grantMs = [double]-1.0; orphan = [long]-1; lastDenyWhy = '' }
    $script:gantryLastMoveMs = [double]-1.0
    $script:headLink.tickets = @{}
    $script:headLink.tokenAnswers = @{}
    $script:headLink.nextId = [long]0
    $script:sentLines = @()
    $script:tokVerb = ''
    $script:stopReq = $false
    $script:gantryTarget = $null
    $script:axesIdle = $true
    $script:zmcInts = @{ '?LINK_AXIS(2)' = 1; '?VP_SPEED(2)' = 0 }
}
function Set-ZdReady([string]$cv) {
    Set-TestTokState
    $script:controllerConnected = $true
    $script:fakeNow = [double]50000
    $script:gantryLastMoveMs = [double]10000
    $script:headLink.st = @{ fields = @{ z = '0:0:0:0:0:0:0:0'; cv = $cv } }
}

try {
    # The backstop pattern, by value.
    $patCases = @(
        @('MOVE(100)', $true), @('MOVE(-5)', $true), @('move(5)', $true), @('MOVE_ABS(3)', $true), @('VMOVE(1,2)', $true),
        @('FORWARD(1)', $true), @('MOVELINK(1)', $true), @('CONNPATH(1)', $true), @('CONNECT(2, 1)', $false), @('DATUM_IN=-1', $false),
        @('?IDLE(0)', $false), @('BASE(0)', $false), @('?DPOS(0)', $false), @('SPEED=100', $false), @('MOVE', $false),
        # Combined review fix (report item g1-43): one positive case for each of the other alternatives of the pattern (REVERSE, DATUM, CAMBOX, CAM, MOVESLINK, MHELICAL,
        # MSPHERICAL, ADDAX), a space before the parenthesis, and negatives that pin the word boundary and the open-parenthesis anchor.
        @('REVERSE(1)', $true), @('DATUM(0)', $true), @('CAMBOX(1)', $true), @('CAM(1)', $true), @('MOVESLINK(1)', $true), @('MHELICAL(1)', $true),
        @('MSPHERICAL(1)', $true), @('ADDAX(1)', $true), @('datum (0)', $true), @('CAM  (1)', $true),
        @('CAMERA(1)', $false), @('REMOVE(1)', $false), @('XDATUM(0)', $false), @('REVERSED(1)', $false), @('ADDAXIS(1)', $false), @('CAM = 1', $false)
    )
    foreach ($pc in $patCases) {
        $got = [bool](Test-ZmcMotionVerb ([string]$pc[0]))
        Check ($got -eq [bool]$pc[1]) ("(B) backstop pattern: '" + [string]$pc[0] + "' matches " + [string]$pc[1])
    }
    # The cases above must pin the pattern: each alternative removed in turn, and each anchor removed, makes at least one case fail. MOVELINK and MOVESLINK are also matched by
    # MOVE\w*, so removing either one alone changes nothing the pattern accepts (an equivalent mutant), and the other eleven must each be pinned by a case.
    $altMatch = [regex]::Match($motionPat, '^\(\?i\)\\b\((?<alts>.*)\)\\s\*\\\($')
    Check ($altMatch.Success) '(B) backstop pattern mutants: the pattern has the shape (?i)\b(alternatives)\s*\('
    if ($altMatch.Success) {
        $alts = @($altMatch.Groups['alts'].Value.Split('|'))
        Check ($alts.Count -eq 13) ('(B) backstop pattern mutants: the pattern names 13 alternatives (found ' + $alts.Count + ')')
        $badCases = { param([string]$pat) $n = 0; foreach ($pc2 in $patCases) { if ([regex]::IsMatch([string]$pc2[0], $pat) -ne [bool]$pc2[1]) { $n = $n + 1 } }; return $n }
        Check ((& $badCases $motionPat) -eq 0) '(B) backstop pattern mutants: the unmutated pattern fails no case'
        foreach ($alt in $alts) {
            $others = @($alts | Where-Object { $_ -cne $alt })
            $mut = '(?i)\b(' + ($others -join '|') + ')\s*\('
            $nBad = [int](& $badCases $mut)
            if (($alt -ceq 'MOVELINK') -or ($alt -ceq 'MOVESLINK')) {
                Check ($nBad -eq 0) ('(B) backstop pattern mutants: removing ' + $alt + ' alone changes nothing (MOVE\w* matches it too), so it is an equivalent mutant')
            }
            else {
                Check ($nBad -ge 1) ('(B) backstop pattern mutants: removing the alternative ' + $alt + ' fails ' + $nBad + ' case(s)')
            }
        }
        Check ((& $badCases ($motionPat.Replace('\b(', '('))) -ge 1) '(B) backstop pattern mutants: removing the word boundary fails a case'
        Check ((& $badCases ($motionPat.Replace('\s*\(', ''))) -ge 1) '(B) backstop pattern mutants: removing the open-parenthesis anchor fails a case'
        Check ((& $badCases ($motionPat.Replace('\s*\(', '\('))) -ge 1) '(B) backstop pattern mutants: requiring the parenthesis with no space before it fails a case'
        Check ((& $badCases ($motionPat.Replace('(?i)', ''))) -ge 1) '(B) backstop pattern mutants: making the pattern case sensitive fails a case'
    }

    # Zmc-Exec under plc-sim with nothing held: a bare MOVE is not sent, and says so.
    Set-TestTokState
    $script:headBackend = 'plc-sim'
    $rMove = Zmc-Exec 'MOVE(500)'
    Check ($null -eq $rMove) '(B) backstop: a bare MOVE under plc-sim with no token is not sent (Zmc-Exec answers null)'
    Check ([string]$script:zmcLast.refused -ceq 'gantry_token') '(B) backstop: the held-back call is recorded as refused = gantry_token'
    Check (Test-ZmcRefusedByToken) '(B) backstop: Test-ZmcRefusedByToken reads that record'
    Check ([double]$script:gantryLastMoveMs -eq -1.0) '(B) backstop: a refused MOVE does not stamp the settle time'

    # With the token held, the MOVE goes on to the controller (here, no handle: an empty answer), and the settle time is stamped.
    Set-TestTokState
    $script:gantryToken.held = $true
    $script:fakeNow = [double]5000
    $rHeld = Zmc-Exec 'MOVE(500)'
    Check (($rHeld -ceq '') -and (-not (Test-ZmcRefusedByToken))) '(B) backstop: a MOVE with the token held goes on to the controller'
    Check ([double]$script:gantryLastMoveMs -eq 5000.0) '(B) backstop: a MOVE with the token held stamps the settle time'

    # Commands that are not motion verbs pass without the token.
    Set-TestTokState
    foreach ($nm in @('CONNECT(2, 1)', 'DATUM_IN=-1', '?IDLE(0)', 'BASE(0)')) {
        $rn = Zmc-Exec $nm
        Check (($rn -ceq '') -and (-not (Test-ZmcRefusedByToken))) ('(B) backstop: ' + $nm + ' is not a motion verb, and passes without the token')
    }

    # The vendor path is unchanged, and plc-bench is held back as plc-sim is.
    Set-TestTokState
    $script:headBackend = 'vendor-udp'
    $rv = Zmc-Exec 'MOVE(500)'
    Check (($rv -ceq '') -and (-not (Test-ZmcRefusedByToken))) '(B) backstop: under vendor-udp a MOVE with no token is not held back (the vendor path is unchanged)'
    Set-TestTokState
    $script:headBackend = 'plc-bench'
    Check ($null -eq (Zmc-Exec 'MOVE(500)')) '(B) backstop: plc-bench holds a bare MOVE back too'
    $script:headBackend = 'plc-sim'

    # The route's request. A Z move pending on the server refuses at once, with no TOK.
    Set-TestTokState
    $script:headLink.tickets = @{ '3' = @{ kind = 'move'; state = 'QUEUED'; axes = @(0); targets = @(-100) } }
    $rq1 = Request-GantryToken
    Check (($null -ne $rq1) -and ([string]$rq1.code -ceq 'gantry_token') -and ($script:sentLines.Count -eq 0)) '(B) request: with a Z move pending on the server, the route is refused at once with gantry_token, and no TOK is sent'
    Check ([string]$rq1.text -like '*a Z move is pending*') '(B) request: the refusal says a Z move is pending'

    # A GRANT: the token is held with its gepoch, one TOK went out, and the grant time is stamped.
    Set-TestTokState
    $script:tokVerb = 'GRANT'
    $script:tokGepoch = 7
    $script:fakeNow = [double]20000
    $rq2 = Request-GantryToken
    Check (($null -eq $rq2) -and (Test-GantryTokenHeld) -and ([long]$script:gantryToken.gepoch -eq 7)) '(B) request: a GRANT is held, with its gepoch'
    Check (($script:sentLines.Count -eq 1) -and ($script:sentLines[0] -ceq 'TOK id=1 want=G')) '(B) request: one TOK want=G is sent, and nothing else'
    Check ([double]$script:gantryToken.grantMs -eq 20000.0) '(B) request: the grant time is stamped, for the settle time'

    # A DENY: refused with gantry_token, nothing held, and the reason names the axis.
    Set-TestTokState
    $script:tokVerb = 'DENY'
    $script:tokWhy = 'the gantry is moving'
    $script:tokAx = 1
    $rq3 = Request-GantryToken
    Check (($null -ne $rq3) -and ([string]$rq3.code -ceq 'gantry_token') -and (-not (Test-GantryTokenHeld))) '(B) request: a DENY is refused with gantry_token, and nothing is held'
    Check ([string]$rq3.text -like '*on axis 1*') '(B) request: the refusal names the axis the DENY gave'

    # No answer: refused after the route's 300 ms, holding nothing.
    Set-TestTokState
    $script:tokVerb = ''
    $rq4 = Request-GantryToken
    Check (($null -ne $rq4) -and ([string]$rq4.text -like '*no answer within 300 ms*') -and (-not (Test-GantryTokenHeld))) '(B) request: with no answer the route refuses after 300 ms, and holds nothing'

    # A STOP served during the wait ends the request.
    Set-TestTokState
    $script:tokVerb = ''
    $script:stopReq = $true
    $rq5 = Request-GantryToken
    Check (($null -ne $rq5) -and ([string]$rq5.text -like '*a STOP was carried out while the request waited*')) '(B) request: a STOP served during the wait ends the request'
    $script:stopReq = $false

    # Already held: answered at once, nothing sent. Vendor: a no-op.
    Set-TestTokState
    $script:gantryToken.held = $true
    Check (($null -eq (Request-GantryToken)) -and ($script:sentLines.Count -eq 0)) '(B) request: a held token is answered at once, with nothing sent'
    Set-TestTokState
    $script:headBackend = 'vendor-udp'
    Check (($null -eq (Request-GantryToken)) -and ($script:sentLines.Count -eq 0)) '(B) request: under vendor-udp the request is a no-op and sends nothing'
    $script:headBackend = 'plc-sim'

    # The release after an arrival: an idle, settled gantry releases G with a REL for its epoch.
    Set-TestTokState
    $script:gantryToken.held = $true
    $script:gantryToken.gepoch = [long]7
    $script:fakeNow = [double]10000
    $script:gantryLastMoveMs = [double]1000
    $relOk = Release-GantryTokenIfSettled
    Check (([bool]$relOk) -and (-not (Test-GantryTokenHeld)) -and (@($script:sentLines) -contains 'REL tok=G gepoch=7 idle=1 att_ms=0')) '(B) release: an idle, settled gantry releases G with REL tok=G gepoch=7 idle=1'

    # A gantry that has not settled keeps G, and nothing is sent.
    Set-TestTokState
    $script:gantryToken.held = $true
    $script:fakeNow = [double]1000
    $script:gantryLastMoveMs = [double]990
    $relN = Release-GantryTokenIfSettled
    Check ((-not [bool]$relN) -and (Test-GantryTokenHeld) -and (@($script:sentLines).Count -eq 0)) '(B) release: a gantry that has not settled keeps G, and no REL is sent'

    # An arrival still awaited keeps G.
    Set-TestTokState
    $script:gantryToken.held = $true
    $script:gantryTarget = @{ x = 1 }
    $relT = Release-GantryTokenIfSettled
    Check ((-not [bool]$relT) -and (Test-GantryTokenHeld)) '(B) release: an arrival still awaited keeps G'
    $script:gantryTarget = $null

    # The Z-down gate of section 5.2, by nozzle: admitted when every fact holds.
    Set-ZdReady '255'
    Check ($null -eq (Get-NozzleZDownTokenRefusal 1)) '(B) Z-down gate: nozzle 1 with every fact true is admitted'
    $zdCases = @(
        @('controllerConnected false', 'z_down_no_gantry_state', { $script:controllerConnected = $false }),
        @('the axes not idle', 'z_down_gantry_moving', { $script:axesIdle = $false }),
        @('Y2 not linked', 'z_down_gantry_moving', { $script:zmcInts = @{ '?LINK_AXIS(2)' = 0; '?VP_SPEED(2)' = 0 } }),
        @('a gantry move awaiting arrival', 'z_down_gantry_moving', { $script:gantryTarget = @{ x = 1 } }),
        @('the gantry not yet settled', 'z_down_gantry_moving', { $script:gantryLastMoveMs = [double]49990 }),
        @('the token held', 'gantry_token', { $script:gantryToken.held = $true }),
        @('a TOK out', 'gantry_token', { $script:gantryToken.tokId = [long]5 }),
        @('the R of the nozzle busy', 'z_down_r_busy', { $script:headLink.tickets = @{ '4' = @{ kind = 'move'; state = 'QUEUED'; axes = @(8); targets = @(100) } } })
    )
    foreach ($zc in $zdCases) {
        Set-ZdReady '255'
        & $zc[2]
        $zr = Get-NozzleZDownTokenRefusal 1
        Check (($null -ne $zr) -and ([string]$zr.code -ceq [string]$zc[1])) ('(B) Z-down gate: with ' + [string]$zc[0] + ' the Z down is refused with ' + [string]$zc[1])
    }
    Set-ZdReady '253'
    $zrU = Get-NozzleZDownTokenRefusal 2
    Check (($null -ne $zrU) -and ([string]$zrU.code -ceq 'z_down_unhomed')) '(B) Z-down gate: nozzle 2 with no valid count is refused as unhomed'
    Set-ZdReady '255'
    $zrP = Get-NozzleZDownTokenRefusal 5
    Check (($null -ne $zrP) -and ([string]$zrP.code -ceq 'z_down_unhomed')) '(B) Z-down gate: a parked nozzle (5) is refused as unhomed'

    # The gate's eight facts, pure: each false one refuses with its own code, and the first false one in section 5.2 order is the one named.
    $allTrue = @{ controllerConnected = $true; gantryIdle = $true; y2Still = $true; gantryTargetClear = $true; settled = $true; tokenFree = $true; rNotBusy = $true; nozzleReady = $true }
    $gOk = Get-HeadPlcZDownGate $allTrue
    Check ([bool]$gOk.ok) '(B) gate: all eight facts true admits the Z down'
    $gateCodes = @(
        @('controllerConnected', 'z_down_no_gantry_state'), @('gantryIdle', 'z_down_gantry_moving'), @('y2Still', 'z_down_gantry_moving'),
        @('gantryTargetClear', 'z_down_gantry_moving'), @('settled', 'z_down_gantry_moving'), @('tokenFree', 'gantry_token'),
        @('rNotBusy', 'z_down_r_busy'), @('nozzleReady', 'z_down_unhomed')
    )
    foreach ($gc in $gateCodes) {
        $f = @{}
        foreach ($k in $allTrue.Keys) { $f[$k] = $allTrue[$k] }
        $f[[string]$gc[0]] = $false
        $gr = Get-HeadPlcZDownGate $f
        Check ((-not [bool]$gr.ok) -and ([string]$gr.code -ceq [string]$gc[1]) -and ([string]$gr.fact -ceq [string]$gc[0])) ('(B) gate: ' + [string]$gc[0] + ' false refuses with ' + [string]$gc[1])
    }
    $f2 = @{}
    foreach ($k in $allTrue.Keys) { $f2[$k] = $allTrue[$k] }
    $f2.y2Still = $false
    $f2.tokenFree = $false
    $gr2 = Get-HeadPlcZDownGate $f2
    Check ([string]$gr2.fact -ceq 'y2Still') '(B) gate: with two facts false, the first in section 5.2 order is the one named'

    # The strict belief (section 5.4), pure: unknown is believed down, a pending move is believed at the deeper of old and target, a
    # parked nozzle is believed down unless the declaration is current. Host steps positive down, 100 pulses per mm, clear at 100 steps.
    $fOk = @{ z = '0:0:0:0:0:0:0:0'; cv = '255' }
    $fUnk = @{ z = '0:0:0:0:0:0:0:0'; cv = '253' }
    $pendZ0 = @{ '3' = @{ kind = 'move'; state = 'SUBMITTED'; axes = @(0); targets = @(-500) } }
    $pendZ1 = @{ '3' = @{ kind = 'move'; state = 'SUBMITTED'; axes = @(1); targets = @(-500) } }
    Check (-not (Test-HeadPlcNozzleBelievedDown 1 $fOk @{} 100.0 100 100 $false)) '(B) belief: a count of 0, valid and nothing pending, is believed up'
    Check (Test-HeadPlcNozzleBelievedDown 1 $fOk $pendZ0 100.0 100 100 $false) '(B) belief: a pending move down is believed down from submit (the deeper target)'
    Check (Test-HeadPlcNozzleBelievedDown 2 $fUnk @{} 100.0 100 100 $false) '(B) belief: an unknown count, nothing pending, is believed down (strict)'
    Check (Test-HeadPlcNozzleBelievedDown 2 $fUnk $pendZ1 100.0 100 100 $false) '(B) belief: an unknown count with a pending move is believed down'
    Check (Test-HeadPlcNozzleBelievedDown 5 $fOk @{} 100.0 100 100 $false) '(B) belief: a parked nozzle is believed down without the declaration'
    Check (-not (Test-HeadPlcNozzleBelievedDown 5 $fOk @{} 100.0 100 100 $true)) '(B) belief: a parked nozzle with a current declaration is not believed down'
    Check (Test-HeadPlcNozzleBelievedDown 1 $null @{} 100.0 100 100 $false) '(B) belief: no status is believed down'

    # Test-NozzleBelievedDownPlc reads the same belief from the live link. With no PLC scale the count cannot be converted, so the nozzle is believed down.
    $script:headLink.st = @{ fields = $fOk }
    $script:headLink.tickets = @{}
    Check (Test-NozzleBelievedDownPlc 1) '(B) belief, live: with no PLC scale set, the count cannot be read and the nozzle is believed down'
    $script:headPlcCfg = @{ z_pulses_per_mm = 100 }
    $script:headLink.tickets = @{}
    Check (-not (Test-NozzleBelievedDownPlc 1)) '(B) belief, live: nozzle 1 with a valid count of 0 and nothing pending is not believed down'
    $script:headLink.tickets = $pendZ0
    Check (Test-NozzleBelievedDownPlc 1) '(B) belief, live: nozzle 1 with a pending move down is believed down, so a feeder stroke is refused'
    $script:headLink.tickets = @{}
    $script:headLink = $null
    Check (Test-NozzleBelievedDownPlc 1) '(B) belief, live: with no link the nozzle is believed down'
    $script:headLink = @{ sock = 'stub'; nextId = [long]0; tickets = @{}; tokenAnswers = @{}; lost = $false; st = $null }

    # The valve belief (section 5.4): a pending VALVE-ON counts as on from submit; a valve-OFF stays on until the readback reads 0.
    $belV = @{ '1' = @{ kind = 'valve'; state = 'SUBMITTED'; value = 1 }; '2' = @{ kind = 'valve'; state = 'ACKED'; value = 0 } }
    Check ([bool](Get-HeadPlcBelievedValveOn $belV 1 @{ valve_state = '0' })) '(B) valve belief: a pending VALVE-ON counts as on from submit'
    Check ([bool](Get-HeadPlcBelievedValveOn $belV 2 @{ valve_state = '2' })) '(B) valve belief: a valve-OFF still reads on while the readback has its bit'
    Check (-not [bool](Get-HeadPlcBelievedValveOn $belV 2 @{ valve_state = '0' })) '(B) valve belief: a valve-OFF with a readback of 0 is off'
    Check (-not [bool](Get-HeadPlcBelievedValveOn $belV 3 @{ valve_state = '0' })) '(B) valve belief: a valve with no pending and a readback of 0 is off'

    # The executor's wait for G (cycle.ps1 Step-GantryTokenRequest): it never waits, it says held, pending, denied or refused.
    Set-TestTokState
    $script:headLink.tickets = @{ '3' = @{ kind = 'move'; state = 'QUEUED'; axes = @(0); targets = @(-100) } }
    $opA = @{}
    $script:fakeNow = [double]1000
    $sA1 = Step-GantryTokenRequest $opA
    Check ($sA1 -ceq 'denied') '(B) executor: a Z move pending on the server makes the gantry move denied, not refused'
    $script:fakeNow = [double]2001
    $sA2 = Step-GantryTokenRequest $opA
    Check ($sA2 -ceq 'refused') '(B) executor: a denial that has lasted 1000 ms is refused (gantry_token)'
    Set-TestTokState
    $script:gantryToken.held = $true
    Check ((Step-GantryTokenRequest @{}) -ceq 'held') '(B) executor: a held token is held'
    Set-TestTokState
    $script:tokVerb = 'GRANT'
    $script:tokGepoch = 9
    $opC = @{}
    $script:fakeNow = [double]1000
    $sC1 = Step-GantryTokenRequest $opC
    Check ($sC1 -ceq 'pending') '(B) executor: with no denial a TOK goes out, and the move is pending'
    $sC2 = Step-GantryTokenRequest $opC
    Check (($sC2 -ceq 'held') -and (Test-GantryTokenHeld)) '(B) executor: the GRANT that came back makes the move held'
    Set-TestTokState
    $script:tokVerb = 'DENY'
    $script:tokWhy = 'the gantry is moving'
    $script:tokAx = 0
    $opD = @{}
    $script:fakeNow = [double]1000
    $sD1 = Step-GantryTokenRequest $opD
    $script:fakeNow = [double]1100
    $sD2 = Step-GantryTokenRequest $opD
    Check ($sD2 -ceq 'denied') '(B) executor: a DENY is requested again while the 1000 ms last'
    $script:fakeNow = [double]2101
    $sD3 = Step-GantryTokenRequest $opD
    Check ($sD3 -ceq 'refused') '(B) executor: a DENY that has lasted 1000 ms since its first answer is refused'
    Set-TestTokState
    $script:headBackend = 'vendor-udp'
    Check ((Step-GantryTokenRequest @{}) -ceq 'held') '(B) executor: under vendor-udp the move is held, and nothing is sent'
    $script:headBackend = 'plc-sim'
}
catch {
    'FAIL  (B) the by-value checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (C) by value: the stop's revoke of the gantry token, run for real (report item r1-18) ============
# Combined review fix (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"). A substring in the text of Invoke-Stop is not a call, and no other test ran the revoke
# and read the token's state afterwards. Here the server's own Invoke-Stop, Revoke-GantryTokenOnStop and Read-GantryTokAnswer are run in a child scope, with every other function
# Invoke-Stop calls replaced by a recorder (so nothing is sent and nothing is written), and the token's state is read. The probe returns the names of the checks that failed, so
# the same probe runs on the server's text (it must fail nothing) and on mutants of that text (each must fail something). Nothing is sent: the sidecar's line is the recorder above.
function Invoke-RevokeProbe([string]$stopFnText, [string]$revokeFnText, [string]$readFnText) {
    $failed = New-Object System.Collections.ArrayList
    $oldOut = [Console]::Out
    [Console]::SetOut([System.IO.TextWriter]::Null)
    try {
        & {
            function New-StopRecord { return @{ frames = @(); cancelled = @(); relink_skipped = $false } }
            function Set-StopHalts { }
            function Invoke-StopHeadPlcFire { }
            function Send-StopRapid { }
            function Send-StopBoardFrames { }
            function Disable-Drives { }
            function New-StopLegs { return $null }
            function Get-StopLegsSummary { return '' }
            function Update-RunBlock { }
            function Apply-HeadPlcTicketRows { }
            function Copy-JournalData { return $null }
            function Write-Journal { }
            . ([scriptblock]::Create($stopFnText))
            . ([scriptblock]::Create($revokeFnText))
            . ([scriptblock]::Create($readFnText))
            $machineState = @{ armed = $true; armed_by = 'probe'; gantry_enabled = $true; datum_set = $true; last = '' }
            $pc = { param([bool]$ok, [string]$what) if (-not $ok) { [void]$failed.Add($what) } }
            $stopIt = { try { Invoke-Stop 'probe' 'other' '' } catch { [void]$failed.Add('Invoke-Stop threw: ' + $_.Exception.Message) } }

            foreach ($mode in @('plc-sim', 'plc-bench')) {
                Set-TestTokState
                $script:headBackend = $mode
                $script:gantryToken.held = $true
                $script:gantryToken.gepoch = [long]7
                & $stopIt
                & $pc (-not [bool]$script:gantryToken.held) ($mode + ': a stop clears held')
                & $pc ([long]$script:gantryToken.stops -eq 1) ($mode + ': a stop counts once in stops')
                & $pc ([string]$script:gantryToken.lastDenyWhy -ceq 'a stop was carried out') ($mode + ': a stop sets lastDenyWhy')
                & $pc (@($script:sentLines).Count -eq 0) ($mode + ': the revoke sends no frame')
                & $stopIt
                & $pc ([long]$script:gantryToken.stops -eq 2) ($mode + ': a second stop counts again')
            }

            # The vendor path is unchanged by a stop: the token state is not touched.
            Set-TestTokState
            $script:headBackend = 'vendor-udp'
            $script:gantryToken.held = $true
            & $stopIt
            & $pc ([bool]$script:gantryToken.held) 'vendor-udp: a stop leaves held alone'
            & $pc (([long]$script:gantryToken.stops -eq 0) -and ([string]$script:gantryToken.lastDenyWhy -ceq '')) 'vendor-udp: a stop leaves stops and lastDenyWhy alone'

            # A backend the evidence latch refused revokes the token its stop belongs to, as the PLC mode it replaced.
            Set-TestTokState
            $script:headBackend = 'refused'
            $script:headBackendPre = 'plc-sim'
            $script:gantryToken.held = $true
            & $stopIt
            & $pc ((-not [bool]$script:gantryToken.held) -and ([long]$script:gantryToken.stops -eq 1)) 'refused (was plc-sim): a stop revokes the token'
            Set-TestTokState
            $script:headBackend = 'refused'
            $script:headBackendPre = 'vendor-udp'
            $script:gantryToken.held = $true
            & $stopIt
            & $pc (([bool]$script:gantryToken.held) -and ([long]$script:gantryToken.stops -eq 0)) 'refused (was vendor-udp): a stop leaves the token alone'
            $script:headBackendPre = $null

            # A GRANT for a TOK sent before a stop is an orphan: not held, released later. The same GRANT with no stop is held (the control).
            Set-TestTokState
            $script:headBackend = 'plc-sim'
            $script:headLink.sock = 'stub'
            $script:tokVerb = ''
            $sent = Send-GantryTokRequest
            & $pc (($sent -ceq 'sent') -and ([long]$script:gantryToken.tokId -gt 0)) 'orphan control: a TOK is out'
            $tokKey = [string][long]$script:gantryToken.tokId
            $script:headLink.tokenAnswers[$tokKey] = @{ verb = 'GRANT'; fields = @{ gepoch = '9'; why = ''; ax = '-1' } }
            $vCtl = Read-GantryTokAnswer
            & $pc (($vCtl -ceq 'GRANT') -and [bool]$script:gantryToken.held -and ([long]$script:gantryToken.gepoch -eq 9)) 'orphan control: with no stop between, the GRANT is held'
            Set-TestTokState
            $script:tokVerb = ''
            $sent2 = Send-GantryTokRequest
            $tokKey2 = [string][long]$script:gantryToken.tokId
            & $stopIt
            $script:headLink.tokenAnswers[$tokKey2] = @{ verb = 'GRANT'; fields = @{ gepoch = '9'; why = ''; ax = '-1' } }
            $vOrph = Read-GantryTokAnswer
            & $pc ($vOrph -ceq 'DENY') 'orphan: a GRANT for a TOK sent before the stop is not granted here'
            & $pc (-not [bool]$script:gantryToken.held) 'orphan: it is not held'
            & $pc ([long]$script:gantryToken.orphan -eq 9) 'orphan: its epoch is recorded for the release'
            & $pc ([string]$script:gantryToken.lastDenyWhy -like '*a stop was carried out after the request*') 'orphan: lastDenyWhy says why'

            # A GRANT that arrives when no TOK is out (the state was reset, the link was lost) is an orphan too, and is not held.
            Set-TestTokState
            $script:tokVerb = ''
            $script:headLink.tokenAnswers['4'] = @{ verb = 'GRANT'; fields = @{ gepoch = '11'; why = ''; ax = '-1' } }
            $vLate = Read-GantryTokAnswer
            & $pc (($vLate -ceq '') -and (-not [bool]$script:gantryToken.held) -and ([long]$script:gantryToken.orphan -eq 11)) 'late grant: a GRANT with no TOK out is an orphan and is not held'
        }
    }
    finally { [Console]::SetOut($oldOut) }
    return @($failed)
}

function Edit-Mutant([string]$text, [string]$from, [string]$to) {
    if ($text.IndexOf($from) -lt 0) { throw ('the mutant does not apply, the text is not there: ' + $from) }
    return $text.Replace($from, $to)
}

try {
    $stopTxt = Get-FnText 'Invoke-Stop'
    $revTxt = Get-FnText 'Revoke-GantryTokenOnStop'
    $readTxt = Get-FnText 'Read-GantryTokAnswer'
    $base = @(Invoke-RevokeProbe $stopTxt $revTxt $readTxt)
    Check ($base.Count -eq 0) ('(C) the server''s Invoke-Stop, Revoke-GantryTokenOnStop and Read-GantryTokAnswer pass every revoke case' + $(if ($base.Count -gt 0) { ' [failed: ' + ($base -join '; ') + ']' } else { '' }))

    $callLine = 'if ($null -ne ${function:Revoke-GantryTokenOnStop}) { try { Revoke-GantryTokenOnStop } catch { } }'
    $stopParse = {
        param([string]$t)
        $tk2 = $null
        $er2 = $null
        $a2 = [System.Management.Automation.Language.Parser]::ParseInput($t, [ref]$tk2, [ref]$er2)
        return @($a2.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))[0]
    }
    $mutants = @(
        @{ name = 'the call in Invoke-Stop made dead (if ($false))'; stop = (Edit-Mutant $stopTxt $callLine 'if ($false) { try { Revoke-GantryTokenOnStop } catch { } }'); static = $true },
        @{ name = 'the call in Invoke-Stop removed'; stop = (Edit-Mutant $stopTxt $callLine ''); static = $true },
        @{ name = 'the call in Invoke-Stop moved into the catch clause'; stop = (Edit-Mutant $stopTxt $callLine 'try { } catch { Revoke-GantryTokenOnStop }'); static = $true },
        @{ name = 'the call in Invoke-Stop moved after the stop leg fires'; stop = (Edit-Mutant (Edit-Mutant $stopTxt $callLine '') "Invoke-StopHeadPlcFire `$rec 'main'" ("Invoke-StopHeadPlcFire `$rec 'main'`n    " + $callLine)); static = $true; staticOnly = $true },
        @{ name = 'held = $false removed from the revoke'; rev = (Edit-Mutant $revTxt '$gt.held = $false' ''); static = $false },
        @{ name = 'stops++ removed from the revoke'; rev = (Edit-Mutant $revTxt '$gt.stops = [long]$gt.stops + 1' ''); static = $false },
        @{ name = 'lastDenyWhy not set by the revoke'; rev = (Edit-Mutant $revTxt "`$gt.lastDenyWhy = 'a stop was carried out'" ''); static = $false },
        @{ name = 'the revoke applied under every backend'; rev = (Edit-Mutant $revTxt "if ((`$hbRev -cne 'plc-sim') -and (`$hbRev -cne 'plc-bench')) { return }" ''); static = $false },
        @{ name = 'plc-bench dropped from the revoke'; rev = (Edit-Mutant $revTxt "(`$hbRev -cne 'plc-bench')" '$true'); static = $false },
        @{ name = 'the refused backend no longer read as the mode it replaced'; rev = (Edit-Mutant $revTxt "if (`$hbRev -ceq 'refused') { `$hbRev = [string]`$script:headBackendPre }" ''); static = $false },
        @{ name = 'the orphan comparison removed from Read-GantryTokAnswer'; read = (Edit-Mutant $readTxt 'if ([long]$gt.tokSentStops -ne [long]$gt.stops) {' 'if ($false) {'); static = $false },
        @{ name = 'the late-grant orphan not recorded'; read = (Edit-Mutant $readTxt '$gt.orphan = [long]$ugs; ' ''); static = $false }
    )
    foreach ($m in $mutants) {
        $st = $stopTxt
        $rv = $revTxt
        $rd = $readTxt
        if ($m.ContainsKey('stop')) { $st = [string]$m.stop }
        if ($m.ContainsKey('rev')) { $rv = [string]$m.rev }
        if ($m.ContainsKey('read')) { $rd = [string]$m.read }
        $mf = @(Invoke-RevokeProbe $st $rv $rd)
        # The order of the call against the stop leg is visible to the parse tree only: with the stop leg stubbed, the run reads the same either way.
        if ($m.ContainsKey('staticOnly')) { Check ($mf.Count -eq 0) ('(C) mutant: ' + [string]$m.name + ' changes nothing a run can see, so only the static check can refuse it') }
        else { Check ($mf.Count -ge 1) ('(C) mutant: ' + [string]$m.name + ' fails ' + $mf.Count + ' revoke case(s)') }
        if ([bool]$m.static) {
            $why = Test-RevokeCallReached (& $stopParse $st)
            Check ($why -cne '') ('(C) mutant: ' + [string]$m.name + ' is also refused by the static check (' + $why + ')')
        }
    }
    # The unmutated text passes the static check the same function makes.
    Check ((Test-RevokeCallReached (& $stopParse $stopTxt)) -ceq '') '(C) the static check passes the server''s own Invoke-Stop when parsed from its text'
}
catch {
    'FAIL  (C) the revoke checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
