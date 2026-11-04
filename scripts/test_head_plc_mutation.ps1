# Step S10b (docs/HEAD-BACKEND.md section 9.5): the mutation harness for the gantry token's guards. Not a safety function.
# WARNING: the token is a host rule, enforced by the Zmc-Exec backstop in this process and by the sidecar's grant. Nothing on the ZMC, the head
# PLC or a drive enforces it. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is
# no external device monitoring and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected.
#
# Each mutant takes one guard out of the server's text (or its functions) and must fail a check. A mutant is reported:
#   killed     a check failed on the mutant, which is what must happen;
#   survived   every check still held, so the guard is not pinned: the run fails;
#   invalid    the mutant does not parse: the guard list entry is wrong, and the run fails;
#   error      a check on the mutant threw, which is not a kill: the run fails.
# A behavioural mutant runs its check in a child scope, where the mutant defines the function over the original, so nothing leaks out of it.
# A static mutant is checked on the parse tree of the text it leaves (the server's whole file, or one function's text).
# The unmutated code must pass every check first (the baseline lines), or the mutants prove nothing.
#
# Covered: the backstop (its held test, its stamp and its pattern); Request-GantryToken's pending refusal and its held return; the front check of
# Invoke-GantryMoveCommand; the twelve .refused checks; the request before each route move; the early returns of Exit-HomeSensor and
# Invoke-GantryHome; the raise request; the executor's request and the gantry_token mapping; Invoke-Stop's revoke; Test-StopRequested's
# Step-HeadPlcLink call; the bottom camera's release; the gantry-board init's request; the eight Z-down gate facts; the strict belief (unknown,
# no status, parked, pending) and the pending valve belief.
# Not covered here, and named in the S10b entry of docs/SAFETY-RESIDUALS.md as open: the Send-Head-Udp guard and the door's backend branch (test_head_plc_translate.ps1
# and test_head_plc_door.ps1 pin them); the Invoke-HeadPlcArm order and the ARM button (step S11); the na filing of Invoke-SoftwareStop (test_head_plc_door.ps1);
# the unknown-raise cap (test_head_plc_reset.ps1 when it exists).
#
#   pwsh -NoProfile -File scripts/test_head_plc_mutation.ps1                              (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_mutation.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
$mutN = 0
$killN = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}
function Report([string]$status, [string]$id, [string]$what) {
    $script:mutN = $script:mutN + 1
    if ($status -ceq 'killed') { $script:killN = $script:killN + 1; '  killed    ' + $id + '  ' + $what; return }
    $script:fails = $script:fails + 1
    'FAIL      ' + $status + ' ' + $id + '  ' + $what
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$webPath = Join-Path $Root 'webui-server.ps1'
$cyclePath = Join-Path $Root 'cycle.ps1'
$headPath = Join-Path $Root 'headplc.ps1'
$webText = [System.IO.File]::ReadAllText($webPath)
$cycleText = [System.IO.File]::ReadAllText($cyclePath)
$script:motionPat = ''
$webTk = $null
$webEr = $null
$webAstTop = [System.Management.Automation.Language.Parser]::ParseInput($webText, [ref]$webTk, [ref]$webEr)
$patAsg = @($webAstTop.FindAll({ param($a) ($a -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($a.Left.Extent.Text -ceq '$script:gantryMotionVerbPattern') }, $true))
if ($patAsg.Count -eq 1) { . ([scriptblock]::Create($patAsg[0].Extent.Text)) }
$motionPat = [string]$script:gantryMotionVerbPattern

# The original functions, taken from the server by name (webui-server.ps1 and cycle.ps1) and from headplc.ps1 by its parse tree.
function Get-Fn([string]$name) { return (Get-ServerFunctionText $srv @($name)) }
function Get-FnFromFile([string]$path, [string]$name) {
    $tk = $null
    $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $hits = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
    if ($hits.Count -ne 1) { throw ('function ' + $name + ' is defined ' + $hits.Count + ' times in ' + $path) }
    return $hits[0].Extent.Text
}
. ([scriptblock]::Create((Get-ServerFunctionText $srv @(
    'Test-ZmcMotionVerb', 'Zmc-Exec', 'New-ActuatorRefusal', 'New-GantryTokenRefusal', 'Test-ZmcRefusedByToken',
    'Test-GantryTokenMode', 'Test-GantryTokenHeld', 'Test-GantryTokenBusy', 'Get-GantryTokenLastDenyWhy',
    'Get-GantryTokenWaitMs', 'Get-GantryTokenRouteMs', 'Test-GantryPendingZ', 'Send-GantryTokRequest', 'Read-GantryTokAnswer',
    'Request-GantryToken', 'Send-GantryTokRelease', 'Release-GantryTokenIfSettled', 'Update-GantryTokenRelease',
    'Revoke-GantryTokenOnStop', 'Reset-GantryTokenState', 'Get-NozzleZDownTokenRefusal', 'Test-NozzleBelievedDownPlc',
    'Test-GantryIdleAttested', 'Test-GantrySettled', 'Get-GantrySettleMs', 'Test-GantryY2Still', 'Invoke-GantryMoveCommand'
))))
. (Join-Path $Root 'headplc.ps1')

# The stubs, as in test_head_plc_interlock.ps1: the ZMC answers nothing, the sidecar's line is recorded, the clock is a variable.
function Get-MonoMs { return [double]$script:fakeNow }
function Test-AxesIdle { return [bool]$script:axesIdle }
function Read-ZmcInteger([string]$cmd) { if ($script:zmcInts.ContainsKey($cmd)) { return $script:zmcInts[$cmd] }; return $null }
function Test-StopRequested { return [bool]$script:stopReq }
function Test-GantryArrived { return $false }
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
$fOk = @{ z = '0:0:0:0:0:0:0:0'; cv = '255' }
$fUnk = @{ z = '0:0:0:0:0:0:0:0'; cv = '253' }
$pendZ0 = @{ '3' = @{ kind = 'move'; state = 'SUBMITTED'; axes = @(0); targets = @(-500) } }
$belV = @{ '1' = @{ kind = 'valve'; state = 'SUBMITTED'; value = 1 }; '2' = @{ kind = 'valve'; state = 'ACKED'; value = 0 } }

# ---------------------------------------------------------------- the checks the mutants are run against
# Parse-tree facts of a text: the raw MOVE sites, and for each one whether a token request or hold test is in the 16 lines before it (inside its
# function when it has one), and whether a .refused check is in the two lines after it.
function Get-SiteFacts([string]$text) {
    $tk = $null
    $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tk, [ref]$er)
    $lines = $text -split "`n"
    $sites = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ([string]$a.GetCommandName() -ieq 'Zmc-Exec') -and ([regex]::IsMatch($a.Extent.Text, $script:motionPat)) }, $true))
    $unguarded = 0
    $unchecked = 0
    foreach ($s in $sites) {
        $ln = [int]$s.Extent.StartLineNumber
        $p = $s.Parent
        while (($null -ne $p) -and ($p -isnot [System.Management.Automation.Language.FunctionDefinitionAst])) { $p = $p.Parent }
        $lowK = [Math]::Max(1, $ln - 16)
        if ($null -ne $p) { $lowK = [Math]::Max([int]$p.Extent.StartLineNumber, $ln - 16) }
        $guard = $false
        for ($k = $lowK; $k -lt $ln; $k++) { if ($lines[$k - 1] -match 'Request-GantryToken|Test-GantryTokenHeld') { $guard = $true } }
        if (-not $guard) { $unguarded = $unguarded + 1 }
        $refused = $false
        for ($k = $ln + 1; $k -le [Math]::Min($lines.Count, $ln + 2); $k++) { if ($lines[$k - 1] -match 'Test-ZmcRefusedByToken') { $refused = $true } }
        if (-not $refused) { $unchecked = $unchecked + 1 }
    }
    return @{ sites = $sites.Count; unguarded = $unguarded; unchecked = $unchecked }
}
function Test-Parses([string]$text) {
    $tk = $null
    $er = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tk, [ref]$er)
    return (($null -eq $er) -or (@($er).Count -eq 0))
}
function Test-GateFact([string]$fact) {
    $allT = @{ controllerConnected = $true; gantryIdle = $true; y2Still = $true; gantryTargetClear = $true; settled = $true; tokenFree = $true; rNotBusy = $true; nozzleReady = $true }
    $okAll = [bool](Get-HeadPlcZDownGate $allT).ok
    $f = @{}
    foreach ($k in $allT.Keys) { $f[$k] = $allT[$k] }
    $f[$fact] = $false
    $g = Get-HeadPlcZDownGate $f
    return ($okAll -and (-not [bool]$g.ok) -and ([string]$g.fact -ceq $fact))
}
function Test-ExitEarly([string]$t) {
    $q = $t.IndexOf('$tkEscape = Request-GantryToken')
    $r = $t.IndexOf('return [string]$tkEscape.text')
    $w = $t.IndexOf('Wait-HomeEdge $axis')
    return (($q -gt 0) -and ($r -gt $q) -and ($w -gt $r))
}
function Test-SearchEarly([string]$t) {
    $q = $t.IndexOf('$tkSearch = Request-GantryToken')
    $r = $t.IndexOf('return @{ err = [string]$tkSearch.text }')
    $w = $t.IndexOf('Wait-HomeEdges $axes')
    return (($q -gt 0) -and ($r -gt $q) -and ($w -gt $r))
}
function Test-CreepEarly([string]$t) {
    $q = $t.IndexOf('$tkCreep = Request-GantryToken')
    $r = $t.IndexOf('return @{ err = [string]$tkCreep.text }')
    $w = $t.IndexOf('Wait-HomeEdge $a.axis', [Math]::Max(0, $q))
    return (($q -gt 0) -and ($r -gt $q) -and ($w -gt $r))
}
function Test-InitRequest([string]$t) {
    $i = $t.IndexOf('if ($urlPath -eq "/api/gantry-board/init") {')
    $e = $t.IndexOf('$frames = @("10666r"', [Math]::Max(0, $i))
    if (($i -le 0) -or ($e -le $i)) { return $false }
    $block = $t.Substring($i, $e - $i)
    return ([regex]::Matches($block, 'Request-GantryToken').Count -eq 1)
}
function Test-BottomRelease([string]$t) {
    $rq = $t.IndexOf('$tkBc = Request-GantryToken')
    $wt = $t.IndexOf('Wait-GantryServingStop 20000 "moving to the bottom camera"', [Math]::Max(0, $rq))
    $rl = $t.IndexOf('Release-GantryTokenIfSettled', [Math]::Max(0, $rq))
    $lt = $t.IndexOf('Send-Gantry-Udp "10190q"', [Math]::Max(0, $rq))
    return (($rq -gt 0) -and ($wt -gt $rq) -and ($rl -gt $wt) -and ($lt -gt $rl))
}

# ---------------------------------------------------------------- running a mutant
# The check is run on the unmutated code first: a check that fails there would make every kill meaningless, so it is an error.
function Invoke-Baseline([string]$id, [string]$checkCode) {
    $b = @(& ([scriptblock]::Create($checkCode)))
    return ($b.Count -gt 0) -and ([bool]$b[-1])
}
# A behavioural mutant: the text replaces the function's text in a child scope, and the check runs there.
function Invoke-Mutant([string]$id, [string]$what, [string]$mutText, [string]$checkCode) {
    if ($null -eq $mutText) { Report 'error' $id ([string]$script:anchorErr); return }
    if (-not (Test-Parses $mutText)) { Report 'invalid' $id $what; return }
    if (-not (Invoke-Baseline $id $checkCode)) { Report 'error' $id ($what + ' (the check fails on the unmutated code)'); return }
    $out = $null
    try {
        $out = @(& { . ([scriptblock]::Create($mutText)); . ([scriptblock]::Create($checkCode)) })
    } catch {
        Report 'error' $id ($what + ' (' + $_.Exception.Message + ')')
        return
    }
    if ($out.Count -eq 0) { Report 'error' $id ($what + ' (the check gave no answer)'); return }
    if ([bool]$out[-1]) { Report 'survived' $id $what } else { Report 'killed' $id $what }
}
# A static mutant: the check is run on the text the mutant leaves, and it is killed when the check fails.
function Invoke-StaticMutant([string]$id, [string]$what, [string]$mutText, [string]$checkCode) {
    if ($null -eq $mutText) { Report 'error' $id ([string]$script:anchorErr); return }
    if (-not (Test-Parses $mutText)) { Report 'invalid' $id $what; return }
    $out = $null
    try {
        $t = $mutText
        $out = @(& { . ([scriptblock]::Create($checkCode)) })
    } catch {
        Report 'error' $id ($what + ' (' + $_.Exception.Message + ')')
        return
    }
    if ($out.Count -eq 0) { Report 'error' $id ($what + ' (the check gave no answer)'); return }
    if ([bool]$out[-1]) { Report 'survived' $id $what } else { Report 'killed' $id $what }
}
# Replaces the one occurrence of an anchor. The anchor must occur exactly once. When it does not, the result is $null and the reason is kept
# in $script:anchorErr, and the mutant is reported as an error (the list is wrong), so the run goes on.
function Set-Anchor([string]$text, [string]$old, [string]$new, [string]$id) {
    $n = ([regex]::Matches($text, [regex]::Escape($old))).Count
    if ($n -ne 1) { $script:anchorErr = ($id + ': anchor occurs ' + $n + ' times'); return $null }
    return $text.Replace($old, $new)
}
# Removes the one line of a text that matches a pattern. The pattern must match exactly `$want lines.
function Remove-Lines([string]$text, [string]$pattern, [int]$index) {
    $lines = $text -split "`n"
    $hits = @()
    for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k] -match $pattern) { $hits += $k } }
    if (($index -lt 0) -or ($index -ge $hits.Count)) { throw ('pattern ' + $pattern + ' matches ' + $hits.Count + ' lines, not the one asked for') }
    $keep = @()
    for ($k = 0; $k -lt $lines.Count; $k++) { if ($k -ne $hits[$index]) { $keep += $lines[$k] } }
    return ($keep -join "`n")
}
function Get-LineCount([string]$text, [string]$pattern) {
    return @(($text -split "`n") | Where-Object { $_ -match $pattern }).Count
}

# ---------------------------------------------------------------- (0) the unmutated code passes every check
Check (Test-Parses $webText) '(0) webui-server.ps1 parses'
$baseFacts = Get-SiteFacts $webText
Check (($baseFacts.sites -eq 12) -and ($baseFacts.unguarded -eq 0) -and ($baseFacts.unchecked -eq 0)) ('(0) baseline: 12 raw MOVE sites, each guarded and checked (sites ' + $baseFacts.sites + ', unguarded ' + $baseFacts.unguarded + ', unchecked ' + $baseFacts.unchecked + ')')
Check ((Get-LineCount $webText 'if \(Test-ZmcRefusedByToken\)') -eq 12) '(0) baseline: 12 `if (Test-ZmcRefusedByToken)` lines in webui-server.ps1'
Check (Test-GateFact 'tokenFree') '(0) baseline: the gate refuses on tokenFree and admits when all eight facts hold'
Check ([bool](Test-HeadPlcNozzleBelievedDown 2 $fUnk @{} 100.0 100 100 $false)) '(0) baseline: an unknown count is believed down'
Check ([bool](Get-HeadPlcBelievedValveOn $belV 1 @{ valve_state = '0' })) '(0) baseline: a pending VALVE-ON counts as on'
Check ((Test-ExitEarly (Get-Fn 'Exit-HomeSensor')) -and (Test-SearchEarly (Get-Fn 'Invoke-GantryHome')) -and (Test-CreepEarly (Get-Fn 'Invoke-GantryHome'))) '(0) baseline: the home routes ask for the token before their waits, and return on a denial'
Check (Test-InitRequest $webText) '(0) baseline: the gantry-board init asks for the token once'
Check (Test-BottomRelease $webText) '(0) baseline: the bottom camera releases G after its arrival wait, before the light'
$stopOk = (Get-Fn 'Invoke-Stop').Contains('Revoke-GantryTokenOnStop') -and (-not (Get-Fn 'Invoke-Stop').Contains('Request-GantryToken'))
Check $stopOk '(0) baseline: Invoke-Stop revokes the token and asks for nothing'
# Step S12: the mapping is code first, through Get-RunFaultForRefusalCode, which names gantry_token as the run fault gantry_token.
$rrOk = ((Get-Fn 'Resolve-RunRefusal').IndexOf('$codeFc = Get-RunFaultForRefusalCode $code') -gt 0) -and ((Get-Fn 'Get-RunFaultForRefusalCode').Contains("if (`$code -ceq 'gantry_token') { return 'gantry_token' }"))
Check $rrOk '(0) baseline: Resolve-RunRefusal maps gantry_token through Get-RunFaultForRefusalCode (code first)'
$stopReqOk = (Get-Fn 'Test-StopRequested').Contains('Step-HeadPlcLink')
Check $stopReqOk '(0) baseline: Test-StopRequested calls Step-HeadPlcLink'

# ---------------------------------------------------------------- (1) the backstop in Zmc-Exec (section 5.1), behavioural
$zOrig = Get-Fn 'Zmc-Exec'
$zHeld = "        if (-not [bool]`$script:gantryToken.held) {`n            `$script:zmcLast = @{ cmd = `$cmd; rc = `$null; ms = 0.0; refused = 'gantry_token' }`n            return `$null`n        }`n"
$zChkBare = '$script:headBackend = ''plc-sim''; Set-TestTokState; $r = Zmc-Exec ''MOVE(500)''; return ($null -eq $r) -and [string]$script:zmcLast.refused -ceq ''gantry_token'''
$zChkHeld = '$script:headBackend = ''plc-sim''; Set-TestTokState; $script:gantryToken.held = $true; $script:fakeNow = [double]5000; $r = Zmc-Exec ''MOVE(500)''; return ($r -ceq '''') -and ([double]$script:gantryLastMoveMs -eq 5000.0)'
$zChkCon = '$script:headBackend = ''plc-sim''; Set-TestTokState; $r = Zmc-Exec ''CONNECT(2, 1)''; return ($r -ceq '''') -and (-not (Test-ZmcRefusedByToken))'
Check ($zOrig.Contains($zHeld)) '(1) the backstop block text is as the harness expects'
Check (Invoke-Baseline 'Z0' $zChkBare) '(1) baseline: the original Zmc-Exec refuses a bare MOVE with no token'
Check (Invoke-Baseline 'Z0' $zChkHeld) '(1) baseline: the original Zmc-Exec stamps the settle time for a MOVE with the token held'
Invoke-Mutant 'M01' 'backstop: the held test is removed, so a bare MOVE goes through' (Set-Anchor $zOrig $zHeld '' 'M01') $zChkBare
Invoke-Mutant 'M02' 'backstop: a MOVE with the token held no longer stamps the settle time' (Set-Anchor $zOrig "        `$script:gantryLastMoveMs = [double](Get-MonoMs)`n" '' 'M02') $zChkHeld
Invoke-Mutant 'M03' 'backstop: the motion-verb test is false, so no MOVE is held back' (Set-Anchor $zOrig '-and (Test-ZmcMotionVerb $cmd)) {' '-and ($false)) {' 'M03') $zChkBare
Invoke-Mutant 'M04' 'backstop: the motion-verb test is true, so CONNECT( is held back too' (Set-Anchor $zOrig '-and (Test-ZmcMotionVerb $cmd)) {' '-and ($true)) {' 'M04') $zChkCon

# ---------------------------------------------------------------- (2) the request of the route (Request-GantryToken) and the front check of Invoke-GantryMoveCommand
$rqOrig = Get-Fn 'Request-GantryToken'
$rqChkPending = '$script:headBackend = ''plc-sim''; Set-TestTokState; $script:headLink.tickets = @{ ''3'' = @{ kind = ''move''; state = ''QUEUED''; axes = @(0); targets = @(-100) } }; $r = Request-GantryToken; return (($null -ne $r) -and ($script:sentLines.Count -eq 0))'
$rqChkHeld = '$script:headBackend = ''plc-sim''; Set-TestTokState; $script:gantryToken.held = $true; $r = Request-GantryToken; return (($null -eq $r) -and ($script:sentLines.Count -eq 0))'
Invoke-Mutant 'M05' 'Request-GantryToken: a Z move pending on the server no longer refuses the route' (Set-Anchor $rqOrig "    if (Test-GantryPendingZ) { return (New-GantryTokenRefusal 'a Z move is pending on the server') }`n" '' 'M05') $rqChkPending
Invoke-Mutant 'M06' 'Request-GantryToken: a held token is no longer answered at once' (Set-Anchor $rqOrig "    if (Test-GantryTokenHeld) { return `$null }`n    if (Test-GantryPendingZ)" "    if (Test-GantryPendingZ)" 'M06') $rqChkHeld
$imcOrig = Get-Fn 'Invoke-GantryMoveCommand'
$imcChk = '$script:headBackend = ''plc-sim''; Set-TestTokState; $script:zmcLast = $null; $r = Invoke-GantryMoveCommand 0 100; return (($null -eq $script:zmcLast) -and ($null -ne $r) -and ([string]$r.code -ceq ''gantry_token''))'
Invoke-Mutant 'M07' 'Invoke-GantryMoveCommand: the front check is removed, so Zmc-Exec is called with no token (the backstop is then the only guard)' (Set-Anchor $imcOrig "    if ((Test-GantryTokenMode) -and (-not (Test-GantryTokenHeld))) { return (New-GantryTokenRefusal ('the gantry token is not held for the MOVE on axis ' + [string]`$axis)) }`n" '' 'M07') $imcChk

# ---------------------------------------------------------------- (3) the gate of section 5.2 (Get-HeadPlcZDownGate): each of the eight facts
$gateOrig = Get-FnFromFile $headPath 'Get-HeadPlcZDownGate'
foreach ($fact in @('controllerConnected', 'gantryIdle', 'y2Still', 'gantryTargetClear', 'settled', 'tokenFree', 'rNotBusy', 'nozzleReady')) {
    $fid = 'G-' + $fact
    $chk = 'Test-GateFact ''' + $fact + ''''
    Invoke-Mutant $fid ('Z-down gate: the fact ' + $fact + ' is no longer checked') (Set-Anchor $gateOrig ("@('" + $fact + "', '") ("@('__unchecked__', '") $fid) $chk
}

# ---------------------------------------------------------------- (4) the beliefs of section 5.4 (headplc.ps1)
$belOrig = Get-FnFromFile $headPath 'Test-HeadPlcNozzleBelievedDown'
$zbOrig = Get-FnFromFile $headPath 'Get-HeadPlcBelievedZCount'
$vbOrig = Get-FnFromFile $headPath 'Get-HeadPlcBelievedValveOn'
Invoke-Mutant 'B01' 'belief: an unknown count is no longer believed down' (Set-Anchor $belOrig '    if ($null -eq $believed) { return $true }' '    if ($null -eq $believed) { return $false }' 'B01') 'Test-HeadPlcNozzleBelievedDown 2 $fUnk @{} 100.0 100 100 $false'
Invoke-Mutant 'B02' 'belief: a parked nozzle is no longer believed down without the declaration' (Set-Anchor $belOrig '    if (Test-HeadPlcNozzleParked $nozzle) { return (-not $declared) }' '    if (Test-HeadPlcNozzleParked $nozzle) { return $false }' 'B02') 'Test-HeadPlcNozzleBelievedDown 5 $fOk @{} 100.0 100 100 $false'
Invoke-Mutant 'B03' 'belief: no status is no longer believed down' (Set-Anchor $belOrig '    if ($null -eq $fields) { return $true }' '    if ($null -eq $fields) { return $false }' 'B03') 'Test-HeadPlcNozzleBelievedDown 1 $null @{} 100.0 100 100 $false'
Invoke-Mutant 'B04' 'belief: a pending Z move is ignored, so it is not believed at its deeper target' (Set-Anchor $zbOrig "            if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -cnotcontains `$st) { continue }" "            if (`$true) { continue }" 'B04') 'Test-HeadPlcNozzleBelievedDown 1 $fOk $pendZ0 100.0 100 100 $false'
Invoke-Mutant 'B05' 'belief: a pending VALVE-ON does not count as on from submit' (Set-Anchor $vbOrig "            if (@('SUBMITTED', 'QUEUED', 'WRITING') -cnotcontains `$st) { continue }" "            if (`$true) { continue }" 'B05') 'Get-HeadPlcBelievedValveOn $belV 1 @{ valve_state = ''0'' }'
Invoke-Mutant 'B06' 'belief: the VALVE_STATE readback is ignored, so a valve-OFF reads off at once' (Set-Anchor $vbOrig '    if ($readback -ge 0) { $readOn = ((($readback -band $bit) -ne 0)) }' '    if ($false) { $readOn = $false }' 'B06') 'Get-HeadPlcBelievedValveOn $belV 2 @{ valve_state = ''2'' }'

# ---------------------------------------------------------------- (5) the .refused check after each raw MOVE (static, whole file)
$refusedPat = 'if \(Test-ZmcRefusedByToken\)'
$nRef = Get-LineCount $webText $refusedPat
for ($k = 0; $k -lt $nRef; $k++) {
    $rid = 'R' + ($k + 1).ToString('00')
    try {
        $mt = Remove-Lines $webText $refusedPat $k
        Invoke-StaticMutant $rid ('raw MOVE site ' + ($k + 1) + ' of ' + $nRef + ': its .refused check is removed') $mt '$f = Get-SiteFacts $t; return ($f.unchecked -eq 0)'
    } catch { Report 'error' $rid ('the line of the .refused check: ' + $_.Exception.Message) }
}

# ---------------------------------------------------------------- (6) the token request before each route move (static, whole file)
$reqPat = '\$(tkJog|tkParkX|tkParkY|tkStop|tkBc|tkEscape|tkSearch|tkCreep) = Request-GantryToken\s*$'
$nReq = Get-LineCount $webText $reqPat
Check ($nReq -eq 8) ('(6) the route requests that precede a raw MOVE: 8 lines (found ' + $nReq + ')')
for ($k = 0; $k -lt $nReq; $k++) {
    $qid = 'Q' + ($k + 1).ToString('00')
    try {
        $mt = Remove-Lines $webText $reqPat $k
        Invoke-StaticMutant $qid ('a route request before a raw MOVE (line ' + ($k + 1) + ' of ' + $nReq + ') is removed') $mt '$f = Get-SiteFacts $t; return ($f.unguarded -eq 0)'
    } catch { Report 'error' $qid ('the line of the route request: ' + $_.Exception.Message) }
}

# ---------------------------------------------------------------- (7) the other static guards
$feedOrig = Get-Fn 'Invoke-FeederVisit'
Invoke-StaticMutant 'F01' 'Invoke-FeederVisit: the token request before the gantry move is removed' (Set-Anchor $feedOrig "        `$tkFeeder = Request-GantryToken`n" '' 'F01') '$q = $t.IndexOf(''Request-GantryToken''); $s = $t.IndexOf(''Start-GantryMoveTo''); return (($q -gt 0) -and ($s -gt $q))'
$startOrig = Get-Fn 'Start-GantryMoveTo'
Invoke-StaticMutant 'F02' 'Start-GantryMoveTo: the request after the raise is removed' (Set-Anchor $startOrig "            `$tkRaise = Request-GantryToken`n" '' 'F02') 'return ($t.Contains(''$tkRaise = Request-GantryToken''))'
$exitOrig = Get-Fn 'Exit-HomeSensor'
Invoke-StaticMutant 'H01' 'Exit-HomeSensor: a denial no longer returns before the wait' (Set-Anchor $exitOrig "        if (`$null -ne `$tkEscape) { return [string]`$tkEscape.text }`n" '' 'H01') '(Test-ExitEarly $t)'
$homeOrig = Get-Fn 'Invoke-GantryHome'
Invoke-StaticMutant 'H02' 'Invoke-GantryHome, search: a denial no longer returns before the wait' (Set-Anchor $homeOrig "            if (`$null -ne `$tkSearch) { return @{ err = [string]`$tkSearch.text } }`n" '' 'H02') '(Test-SearchEarly $t)'
Invoke-StaticMutant 'H03' 'Invoke-GantryHome, creep: a denial no longer returns before the wait' (Set-Anchor $homeOrig "                if (`$null -ne `$tkCreep) { return @{ err = [string]`$tkCreep.text } }`n" '' 'H03') '(Test-CreepEarly $t)'
$runOpOrig = Get-Fn 'Invoke-RunOp'
Invoke-StaticMutant 'E01' 'executor: the move no longer asks for the token before it starts' (Set-Anchor $runOpOrig "        `$tkState = [string](Step-GantryTokenRequest `$op)`n" '' 'E01') '$q = $t.IndexOf(''Step-GantryTokenRequest $op''); $s = $t.IndexOf(''Start-GantryMoveTo ([double]$op.x)''); return (($q -gt 0) -and ($s -gt $q))'
$resOrig = Get-Fn 'Resolve-RunRefusal'
# Step S12: the code-first mapping is the call to Get-RunFaultForRefusalCode; the mutant empties the result, so no code names a run fault.
Invoke-StaticMutant 'E02' 'Resolve-RunRefusal: the refusal code is no longer mapped to a run fault first' (Set-Anchor $resOrig '    $codeFc = Get-RunFaultForRefusalCode $code' '    $codeFc = ''''' 'E02') '$i1 = $t.IndexOf(''$codeFc = Get-RunFaultForRefusalCode $code''); $i2 = $t.IndexOf("`$text -like ''ZMC refused*''"); return (($i1 -gt 0) -and ($i2 -gt $i1))'
$stopOrig = Get-Fn 'Invoke-Stop'
Invoke-StaticMutant 'S01' 'Invoke-Stop: the revoke of the token on a stop is removed' (Set-Anchor $stopOrig 'try { Revoke-GantryTokenOnStop } catch { }' 'try { } catch { }' 'S01') 'return ($t.Contains(''try { Revoke-GantryTokenOnStop }''))'
$stopReqOrig = Get-Fn 'Test-StopRequested'
Invoke-StaticMutant 'S02' 'Test-StopRequested: the drain of the head PLC link (Step-HeadPlcLink) is removed' (Set-Anchor $stopReqOrig '        if ($null -ne ${function:Step-HeadPlcLink}) { try { $hpCause = [string](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { $hpCause = '''' } }' '' 'S02') 'return ($t.Contains(''(Step-HeadPlcLink ''))'
$relPat = '^\s{20}if \(Test-GantryTokenMode\) \{ \[void\]\(Release-GantryTokenIfSettled\) \}$'
Check ((Get-LineCount $webText $relPat) -eq 1) '(7) the bottom camera release line is one line, at 20 spaces of indent'
try { $mtBc = Remove-Lines $webText $relPat 0 } catch { $mtBc = $null; Report 'error' 'C01' ('the line of the release: ' + $_.Exception.Message) }
if ($null -ne $mtBc) { Invoke-StaticMutant 'C01' 'bottom camera: the release after the arrival wait is removed, so the Z cannot be lowered after the move' $mtBc '(Test-BottomRelease $t)' }
$initPat = '\$tkInit = Request-GantryToken'
Check ((Get-LineCount $webText $initPat) -eq 1) '(7) the gantry-board init request is one line'
try { $mtInit = Remove-Lines $webText $initPat 0 } catch { $mtInit = $null; Report 'error' 'I01' ('the line of the init request: ' + $_.Exception.Message) }
if ($null -ne $mtInit) { Invoke-StaticMutant 'I01' 'gantry-board init: the token request is removed' $mtInit '(Test-InitRequest $t)' }

''
"mutants: $mutN, killed: $killN"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
