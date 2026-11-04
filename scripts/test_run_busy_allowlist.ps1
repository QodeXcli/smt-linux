# Offline test of the busy allowlist and of the way the server recognises an API request (production-cycle plan step 19, review round,
# 2026-10-22). Pure: it loads the server's own functions and reads the server's own text; it starts no listener, sends nothing, writes
# nothing outside its own memory, and contacts nothing.
#
# The allowlist (Get-RunBusyRefusal) is a DEFAULT-DENY list by path: while a run is running or pausing, every /api route that is not on
# it answers run_busy and does nothing. That is only as good as the list's agreement with the routes the server really has, and with
# the way the server spells a path. This test holds those two things to the code, not to a description of it:
#
#   (0)  the routes: every  $urlPath -eq "/api/..."  comparison in webui-server.ps1 is found by the PARSER (not by a pattern over
#        text), so a route added later is in the set the matrix below runs over; and every OTHER use of $urlPath is on a short list of
#        uses this test has read (an assignment, a call that takes the path whole, the static-file branch after every route), so a
#        later  switch ($urlPath)  or  -like  or  .Replace(...)  that could reach a route by another spelling fails here until
#        somebody decides what it means for the busy gate;
#   (1)  no prefix test of an /api path is case-sensitive: every StartsWith of "/api..." names a comparison, and the server's own
#        helper names OrdinalIgnoreCase. A  -ceq / -clike / -cmatch  against an /api path is refused;
#   (2)  the gate's place in the loop: Get-RunBusyRefusal is called once, before the first route, directly in the request's try block
#        (no condition around it), after the cross-origin check, and a refusal sends run_busy and CONTINUES (the route never runs);
#   (3)  the matrix: for every parsed route, in the states running and pausing, with both verbs, in the spelling the server has and in
#        upper case and in alternating case: the answer is $null exactly for the pinned allowed set and run_busy for everything else;
#        /api/arm is let through unless it arms (on=1); a path under /api on no list, and a path that only starts like one, is refused;
#        the reads are exactly the gate's own read list, parsed from Get-RunBusyRefusal (the startup checklist /api/setup/status is one of them;
#        N13: no literal count); a paused run, an idle one and no run at all are never refused;
#   (4)  Test-IsApiPath, which the origin check, the queue's read-only test and the busy gate rely on: any spelling the routes'
#        -eq would treat as an /api route is an /api path, in every culture that matters (invariant, fa-IR, tr-TR);
#   (5)  the queue: an upper-case /API/... request from another origin is refused as forbidden, the same request from this origin is not,
#        an upper-case status poll counts as the console being there, and a refused one does not.
#
# WARNING None of this is a safety function. A green run says the allowlist and the helpers agree with the routes THIS FILE of the
# server has; it says nothing about a route the server does not yet have, and nothing about the machine. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z lifts (the
# effect of 106r is unproven). Not verified here: Windows PowerShell 5.1, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_run_busy_allowlist.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_run_busy_allowlist.ps1)
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Test-RunBusy', 'Get-RunBusyRefusal', 'Test-IsApiPath', 'Test-IsStopRequest', 'Test-IsReadOnlyRequest', 'Test-IsConsolePoll', 'Test-IsForbiddenRequest', 'Add-WaitingRequest'))))

$Tk = [System.Management.Automation.Language.TokenKind]
$serverText = [string]$srv.server.text
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($serverText, [ref]$tokens, [ref]$errs)
Check (@($errs).Count -eq 0) "(0) webui-server.ps1 parses clean (the rest of this file reads its syntax tree)"

# ---- (0) the routes, found by the parser --------------------------------------------------------------------------------------------
function Test-IsUrlPathVar($n) {
    return ($n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'urlPath')
}
$uses = @($ast.FindAll({ param($n) Test-IsUrlPathVar $n }, $true))
$routes = New-Object System.Collections.ArrayList
$staticPaths = New-Object System.Collections.ArrayList
$routeOffsets = New-Object System.Collections.ArrayList
$unknown = New-Object System.Collections.ArrayList
# Step S11: Get-HeadPlcDatumRouteRefusal takes the path whole, inside the z-zero-here and z-timing routes that have already matched it. It can
# only refuse a route (it returns a refusal or $null, and admits nothing), and it is called after the busy gate, so the gate is unchanged.
$knownCommands = @('Test-IsApiPath', 'Get-RunBusyRefusal', 'Write-JournalForbidden', 'Get-HeadPlcDatumRouteRefusal')
$knownAssign = @('$urlPath = $request.Url.AbsolutePath', '$urlPath = "/api/datum/home"', '$script:journalRoute = $urlPath')
$memberOffsets = New-Object System.Collections.ArrayList
foreach ($u in $uses) {
    $p = $u.Parent
    # The right-hand side of an assignment is a statement that wraps the expression; the use is classified by the assignment.
    if ($p -is [System.Management.Automation.Language.CommandExpressionAst] -and $p.Parent -is [System.Management.Automation.Language.AssignmentStatementAst]) { $p = $p.Parent }
    $text = ([string]$p.Extent.Text -replace '\s+', ' ').Trim()
    if ($p -is [System.Management.Automation.Language.BinaryExpressionAst]) {
        $other = $(if ([object]::ReferenceEquals($p.Left, $u)) { $p.Right } else { $p.Left })
        if ($p.Operator -eq $Tk::Ieq -and $other -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $v = [string]$other.Value
            if ($v.StartsWith('/api', [System.StringComparison]::OrdinalIgnoreCase)) { [void]$routes.Add($v); [void]$routeOffsets.Add([int]$p.Extent.StartOffset) }
            else { [void]$staticPaths.Add($v) }
            continue
        }
        [void]$unknown.Add($text); continue
    }
    if ($p -is [System.Management.Automation.Language.AssignmentStatementAst]) {
        if ($knownAssign -contains $text) { continue }
        [void]$unknown.Add($text); continue
    }
    if ($p -is [System.Management.Automation.Language.CommandAst]) {
        if ($knownCommands -contains $p.GetCommandName()) { continue }
        [void]$unknown.Add($text); continue
    }
    if ($p -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -or $p -is [System.Management.Automation.Language.MemberExpressionAst]) {
        if ($text -eq '$urlPath.TrimStart("/")') { [void]$memberOffsets.Add([int]$p.Extent.StartOffset); continue }
        [void]$unknown.Add($text); continue
    }
    if ($p -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        if ($text -eq '"Not Found: $urlPath"') { continue }
        [void]$unknown.Add($text); continue
    }
    # A parenthesised use ($urlPath) or a cast that wraps a use is looked at through its own parent on the next pass of the loop only if it is
    # one of the shapes above; anything else is a shape this test has not read.
    [void]$unknown.Add($p.GetType().Name + ": " + $text)
}
$routeSet = @($routes | Sort-Object -Unique)
Check ($routeSet.Count -ge 60) ("(0) the parser finds the server's /api routes: " + $routeSet.Count + " distinct paths in " + $routes.Count + " comparisons")
Check ($routes.Count -eq $routeSet.Count) "(0) every route is compared in one place only (a path compared twice would be two handlers)"
foreach ($must in @('/api/stop', '/api/status', '/api/arm', '/api/jog', '/api/moveto', '/api/run/start', '/api/run/check', '/api/run/pause', '/api/run/resume', '/api/run/abandon', '/api/run/nozzles-empty', '/api/run/status', '/api/job/load', '/api/production/stats', '/api/calibration/get', '/api/feeders', '/api/cycle/data', '/api/head/z-log', '/api/machine', '/api/head/valve', '/api/pump', '/api/feeder/advance', '/api/feeder/window', '/api/gauges/record', '/api/head-plc/reconnect')) {
    Check ($routeSet -contains $must) ("(0) the parser found the route " + $must)
}
Check ($unknown.Count -eq 0) ("(0) every use of the request path other than a route comparison is one this test has read: an assignment, a call that takes it whole (Test-IsApiPath, Get-RunBusyRefusal, Write-JournalForbidden, Get-HeadPlcDatumRouteRefusal), the static-file branch, the not-found text" + $(if ($unknown.Count -gt 0) { " - NOT READ: " + (($unknown | Select-Object -Unique) -join " | ") } else { "" }))
$lastRoute = ($routeOffsets | Measure-Object -Maximum).Maximum
$firstRoute = ($routeOffsets | Measure-Object -Minimum).Minimum
Check ($memberOffsets.Count -eq 1 -and [int]$memberOffsets[0] -gt [int]$lastRoute) "(0) the one use of the path as a file name ( `$urlPath.TrimStart ) comes after every /api route, so no /api path is served as a file"
Check (@($staticPaths | Sort-Object -Unique).Count -ge 3 -and @($staticPaths | Where-Object { ([string]$_).StartsWith('/api', [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) "(0) the other path comparisons are the page's own (/, /studio, /index.html, /console, /legacy), none under /api"

# ---- (1) no case-sensitive test of an /api path ---------------------------------------------------------------------------------------
$allAsts = @($srv.server, $srv.cycle)
$badStarts = New-Object System.Collections.ArrayList
$goodStarts = 0
$badOps = New-Object System.Collections.ArrayList
$cOps = @('Ceq', 'Cne', 'Clike', 'Cnotlike', 'Cmatch', 'Cnotmatch', 'Ccontains', 'Cnotcontains', 'Cin', 'Cnotin', 'Creplace', 'Csplit')
foreach ($f in $allAsts) {
    $t2 = $null; $e2 = $null
    $a2 = [System.Management.Automation.Language.Parser]::ParseInput([string]$f.text, [ref]$t2, [ref]$e2)
    foreach ($m in @($a2.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))) {
        $name = ""
        try { $name = [string]$m.Member.Value } catch { }
        if (@('StartsWith', 'EndsWith', 'Contains', 'IndexOf', 'Equals') -notcontains $name) { continue }
        $first = $null
        if (@($m.Arguments).Count -ge 1) { $first = $m.Arguments[0] }
        $hasApi = $false
        if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $hasApi = ([string]$first.Value).StartsWith('/api', [System.StringComparison]::OrdinalIgnoreCase) }
        if (-not $hasApi) { continue }
        $text = ([string]$m.Extent.Text -replace '\s+', ' ')
        # The comparison is named: either OrdinalIgnoreCase written out, or a variable that the same function set to it.
        if (@($m.Arguments).Count -lt 2) { [void]$badStarts.Add($text); continue }
        $cmpText = [string]$m.Arguments[1].Extent.Text
        if ($cmpText -match 'OrdinalIgnoreCase') { $goodStarts++; continue }
        if ($cmpText -eq '$cmp') {
            $fn = $m.Parent
            while ($null -ne $fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
            if ($null -ne $fn -and ([string]$fn.Extent.Text) -match '\$cmp\s*=\s*\[System\.StringComparison\]::OrdinalIgnoreCase') { $goodStarts++; continue }
        }
        [void]$badStarts.Add($text)
    }
    foreach ($b in @($a2.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true))) {
        if ($cOps -notcontains [string]$b.Operator) { continue }
        $t = [string]$b.Extent.Text
        if ($t -match '/api' -or $t -match 'urlPath') { [void]$badOps.Add(($t -replace '\s+', ' ')) }
    }
}
Check ($goodStarts -ge 3) ("(1) the prefix tests of /api paths that name their comparison: " + $goodStarts + " (Test-IsApiPath's, and the busy gate's two)")
Check ($badStarts.Count -eq 0) ("(1) no StartsWith / EndsWith / Contains / IndexOf of an /api path leaves the comparison to the default (which is case-sensitive)" + $(if ($badStarts.Count -gt 0) { " - " + ($badStarts -join " | ") } else { "" }))
Check ($badOps.Count -eq 0) ("(1) no case-sensitive operator (-ceq, -clike, -cmatch ...) is used on an /api path" + $(if ($badOps.Count -gt 0) { " - " + ($badOps -join " | ") } else { "" }))

# ---- (2) the gate's place in the loop -------------------------------------------------------------------------------------------------
$gateCalls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-RunBusyRefusal' }, $true))
Check ($gateCalls.Count -eq 1) "(2) Get-RunBusyRefusal is called once in webui-server.ps1 (the main loop's gate)"
if ($gateCalls.Count -eq 1) {
    $g = $gateCalls[0]
    Check ([int]$g.Extent.StartOffset -lt [int]$firstRoute) "(2) the gate comes before the first route comparison"
    $apiCheck = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-IsApiPath' -and ($n.Extent.Text -match 'urlPath') }, $true))
    $apiCheck = @($apiCheck | Sort-Object { [int]$_.Extent.StartOffset })
    Check ($apiCheck.Count -ge 1 -and [int]$apiCheck[0].Extent.StartOffset -lt [int]$g.Extent.StartOffset) "(2) the cross-origin check (which recognises an /api path by Test-IsApiPath) comes before the gate"
    # Directly in the request's try block: walking up from the call, no if, switch, loop or function is crossed before the try.
    $n = $g.Parent; $crossed = New-Object System.Collections.ArrayList
    while ($null -ne $n -and $n -isnot [System.Management.Automation.Language.TryStatementAst]) {
        if ($n -is [System.Management.Automation.Language.IfStatementAst] -or $n -is [System.Management.Automation.Language.SwitchStatementAst] -or $n -is [System.Management.Automation.Language.LoopStatementAst] -or $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -or $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { [void]$crossed.Add($n.GetType().Name) }
        $n = $n.Parent
    }
    Check ($null -ne $n -and $crossed.Count -eq 0) ("(2) nothing conditional stands between the request's try block and the gate" + $(if ($crossed.Count -gt 0) { " - crossed " + ($crossed -join ", ") } else { "" }))
    # The statement after the gate's assignment is the refusal, and it continues.
    $after = $serverText.Substring([int]$g.Extent.EndOffset, [Math]::Min(260, $serverText.Length - [int]$g.Extent.EndOffset))
    Check ($after -match '^\s*if \(\$null -ne \$busyRefusal\) \{\s*Send-Refusal \$busyRefusal\.text \$busyRefusal\.code\s*continue\s*\}') "(2) a refusal is sent with its text and its code, and the loop CONTINUES (the route is never reached)"
    # And the gate reads the query's on= the way the arm route does.
    Check ($g.Extent.Text -match '\[string\]\$request\.QueryString\["on"\]') "(2) the gate is given the request's on= parameter, as the arm route reads it"
}

# ---- (3) the matrix -------------------------------------------------------------------------------------------------------------------
# Plan step 21 added /api/run/nozzles-empty: it is under /api/run/, so the gate lets it through like the other run routes, and the DECISION recorded here is that
# this is right: Set-RunNozzlesEmpty refuses a running, pausing or paused run itself (run_not_resumable, nothing settled, nothing sent; scripts/test_cycle_place.ps1
# section 9b), and for a stopped or interrupted run (no gate then) it only records the operator's word. A refusal by the gate would have said "Busy", which is no
# truer than the handler's own refusal.
$allowed = @('/api/stop', '/api/status', '/api/run/check', '/api/run/start', '/api/run/pause', '/api/run/resume', '/api/run/abandon', '/api/run/nozzles-empty', '/api/run/status',
    '/api/job/load', '/api/production/stats', '/api/calibration/get', '/api/feeders', '/api/cycle/data', '/api/head/z-log', '/api/machine', '/api/setup/status')
$reads = @('/api/job/load', '/api/production/stats', '/api/calibration/get', '/api/feeders', '/api/cycle/data', '/api/head/z-log', '/api/machine', '/api/setup/status')
# The gate's own read list ($readOnly in Get-RunBusyRefusal), taken from the server's syntax tree and not typed here: the reads this test
# expects must be exactly the gate's, in count and in names (N13). The startup checklist (/api/setup/status) reads files and memory only.
$gateFn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-RunBusyRefusal' }, $true))
$gateReads = @()
if ($gateFn.Count -eq 1) {
    $gateAsg = @($gateFn[0].Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$readOnly' }, $true))
    if ($gateAsg.Count -eq 1) { $gateReads = @($gateAsg[0].Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { [string]$_.Value }) }
}
Check ($gateReads.Count -gt 0) "(3) the gate's read list is found in Get-RunBusyRefusal's text ($($gateReads.Count) entries)"
Check ($gateReads.Count -eq $reads.Count) "(3) the gate lets through as many reads as this test expects (the gate $($gateReads.Count), this test $($reads.Count))"
Check ((@($gateReads | Sort-Object) -join ',') -ceq (@($reads | Sort-Object) -join ',')) "(3) the gate's read list and this test's read list name the same routes: the job, the production statistics, the nozzle calibration, the feeders, the cycle data, the Z log, the machine, the startup checklist (/api/setup/status, a read of files and memory)"
foreach ($a in $allowed) { Check ($routeSet -contains $a) ("(3) the allowed path " + $a + " is a route the server has (a typo or a removed route would let nothing through and say nothing)") }
function Set-RunState([string]$state) {
    if ($state -eq 'none') { $script:run = $null } else { $script:run = @{ state = $state } }
}
function Get-Alternating([string]$s) {
    $o = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $s.Length; $i++) { if (($i % 2) -eq 0) { [void]$o.Append([char]::ToUpperInvariant($s[$i])) } else { [void]$o.Append([char]::ToLowerInvariant($s[$i])) } }
    return $o.ToString()
}
$busyText = 'Busy: a run is in progress - pause or stop it first'
foreach ($state in @('running', 'pausing')) {
    Set-RunState $state
    $wrong = New-Object System.Collections.ArrayList
    $nAllowed = 0; $nRefused = 0
    foreach ($route in $routeSet) {
        $isAllowed = ($allowed -contains $route)
        foreach ($spelling in @($route, $route.ToUpperInvariant(), (Get-Alternating $route))) {
            $ans = Get-RunBusyRefusal $spelling ""
            if ($route -eq '/api/arm') {
                if ($null -ne $ans) { [void]$wrong.Add("$spelling (on empty) was refused") }
                $on1 = Get-RunBusyRefusal $spelling "1"
                if ($null -eq $on1 -or $on1.code -ne 'run_busy' -or $on1.text -ne $busyText) { [void]$wrong.Add("$spelling on=1 was not refused as run_busy") }
                $on0 = Get-RunBusyRefusal $spelling "0"
                if ($null -ne $on0) { [void]$wrong.Add("$spelling on=0 was refused (a disarm is a stop)") }
                continue
            }
            if ($isAllowed) {
                if ($null -ne $ans) { [void]$wrong.Add("$spelling was refused"); continue }
                $nAllowed++
            } else {
                if ($null -eq $ans -or $ans.code -ne 'run_busy' -or $ans.text -ne $busyText) { [void]$wrong.Add("$spelling was not refused as run_busy"); continue }
                $nRefused++
            }
        }
    }
    Check ($wrong.Count -eq 0) ("(3) $state : every one of the " + $routeSet.Count + " parsed routes, in three spellings each, is answered as the allowlist says" + $(if ($wrong.Count -gt 0) { " - " + (($wrong | Select-Object -First 8) -join " | ") } else { "" }))
    Check ($nAllowed -eq (3 * $allowed.Count) -and $nRefused -eq (3 * ($routeSet.Count - $allowed.Count - 1))) ("(3) $state : $nAllowed spellings let through (3 for each of the " + $allowed.Count + " allowed routes) and $nRefused refused (3 for each of the other " + ($routeSet.Count - $allowed.Count - 1) + " routes, /api/arm apart)")
    # Paths the server has no route for.
    $extra = @('/api/no-such-route', '/api/run', '/api/runx', '/api/run/', '/api/stop/', '/api/status/', '/api/', '/api', '/apix', '/api/jog/', '/api/../api/jog', '/api//jog', '/API/JOG', '/Api/Head/Valve')
    $extraWrong = New-Object System.Collections.ArrayList
    foreach ($p in $extra) {
        $ans = Get-RunBusyRefusal $p ""
        # /api/run/ and anything below it is a run route by prefix; nothing else here is let through.
        $shouldPass = ($p -eq '/api/run/')
        if ($shouldPass -and $null -ne $ans) { [void]$extraWrong.Add("$p refused") }
        if (-not $shouldPass -and ($null -eq $ans -or $ans.code -ne 'run_busy')) { [void]$extraWrong.Add("$p let through") }
    }
    Check ($extraWrong.Count -eq 0) ("(3) $state : a path under /api that is on no list (an unknown route, a trailing slash, a dot-dot, a doubled slash) is refused, and /api/run/ ... is the run routes' prefix" + $(if ($extraWrong.Count -gt 0) { " - " + ($extraWrong -join " | ") } else { "" }))
    $pagePaths = @('/', '/index.html', '/studio', '/console', '/legacy', '/favicon.ico', '/webui/app.js', '/apis', '')
    $pageWrong = @($pagePaths | Where-Object { $null -ne (Get-RunBusyRefusal ([string]$_) "") })
    # '/apis' starts like /api and is refused: nothing serves it, and a refusal is the safe side of a doubt.
    $pageWrongReal = @($pageWrong | Where-Object { $_ -ne '/apis' })
    Check ($pageWrongReal.Count -eq 0 -and $pageWrong.Count -le 1) ("(3) $state : the page and everything that is not under /api is let through" + $(if ($pageWrongReal.Count -gt 0) { " - refused: " + ($pageWrongReal -join " | ") } else { "" }))
}
foreach ($state in @('paused', 'stopped', 'completed', 'cancelled', 'interrupted', 'none')) {
    Set-RunState $state
    $refused = @($routeSet | Where-Object { $null -ne (Get-RunBusyRefusal $_ "1") -or $null -ne (Get-RunBusyRefusal $_.ToUpperInvariant() "") })
    Check ($refused.Count -eq 0) ("(3) with the run $state , no route is refused by the busy gate (only running and pausing hold the machine's commands)" + $(if ($refused.Count -gt 0) { " - " + ($refused -join " | ") } else { "" }))
}
# A state the executor does not have is not busy either: the gate is the two names and nothing wider.
Set-RunState 'Running'
Check ($null -eq (Get-RunBusyRefusal '/api/jog' "")) "(3) the state names are compared exactly: 'Running' is not a state, so it is not busy"
$script:run = @{ state = $null }
Check ($null -eq (Get-RunBusyRefusal '/api/jog' "")) "(3) a run with no state is not busy"
$script:run = $null
Check (-not (Test-RunBusy)) "(3) no run: not busy"
# The ruler window check (plan step 5) and the hand gauge reading are writes of a file that move nothing; the gate is default-deny, so
# during a run both are refused like every other write, and with no run the gate lets them through to their own checks.
Set-RunState 'running'
Check ($null -ne (Get-RunBusyRefusal '/api/feeder/window' "")) "(3) a window check is refused during a run: it is not on the read list"
Check ($null -ne (Get-RunBusyRefusal '/api/gauges/record' "")) "(3) a gauge reading is refused during a run: it is not on the read list"
Set-RunState 'none'
Check ($null -eq (Get-RunBusyRefusal '/api/feeder/window' "")) "(3) with no run a window check is not refused by the gate"
Check ($null -eq (Get-RunBusyRefusal '/api/gauges/record' "")) "(3) with no run a gauge reading is not refused by the gate"

# ---- (4) Test-IsApiPath ---------------------------------------------------------------------------------------------------------------
$cultures = @('', 'fa-IR', 'tr-TR')
foreach ($cn in $cultures) {
    $ci = [System.Globalization.CultureInfo]::GetCultureInfo($cn)
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $ci
    $label = $(if ($cn -eq '') { 'invariant' } else { $cn })
    $yes = @('/api/jog', '/API/JOG', '/Api/Run/Start', '/aPi/status', '/API/', '/api/')
    $no = @('/api', '/API', '/apix/jog', '/index.html', '/', '', '/static/api/jog', ' /api/jog', '/apı/stop', '/apİ/stop', ([string][char]0xFF41 + 'pi/stop'), '/ap')
    $bad = New-Object System.Collections.ArrayList
    foreach ($p in $yes) { if (-not (Test-IsApiPath $p)) { [void]$bad.Add("[$p] not api") } }
    foreach ($p in $no) { if (Test-IsApiPath $p) { [void]$bad.Add("[$p] api") } }
    if (Test-IsApiPath $null) { [void]$bad.Add("null api") }
    Check ($bad.Count -eq 0) ("(4) Test-IsApiPath under $label : /api/ in any case is an API path; a path that only starts like one, an empty one and a null one are not" + $(if ($bad.Count -gt 0) { " - " + ($bad -join " | ") } else { "" }))
    # The property that matters: what the routes' own -eq takes for a route is an API path. Case variants of every route, and the lookalike
    # letters, must agree.
    $disagree = New-Object System.Collections.ArrayList
    $variants = New-Object System.Collections.ArrayList
    foreach ($route in $routeSet) {
        foreach ($v in @($route, $route.ToUpperInvariant(), (Get-Alternating $route), $route.Replace('api', 'apı'), $route.Replace('api', 'apİ'), $route.Replace('i', 'İ'), $route.Replace('a', ([string][char]0xFF41)))) {
            if (($v -eq $route) -and -not (Test-IsApiPath $v)) { [void]$disagree.Add($v) }
        }
    }
    Check ($disagree.Count -eq 0) ("(4) under $label : every spelling of a route that -eq takes for the route is an API path (so no spelling gets past the origin test and into a handler)" + $(if ($disagree.Count -gt 0) { " - " + (($disagree | Select-Object -First 5) -join " | ") } else { "" }))
}
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# ---- (5) the queue ----------------------------------------------------------------------------------------------------------------------
# A request as the queue sees it: its method, its URL, its headers and its query. Nothing is sent: the answer to a forbidden one is a
# recorder.
$Port = 18999
$script:forbiddenAnswers = New-Object System.Collections.ArrayList
$script:superseded = New-Object System.Collections.ArrayList
$script:fakeMono = 1000.0
function Get-MonoMs { return [double]$script:fakeMono }
function Send-ForbiddenRequest($ctx) { [void]$script:forbiddenAnswers.Add([string]$ctx.Request.Url.AbsolutePath) }
function Send-SupersededRequest($ctx) { [void]$script:superseded.Add([string]$ctx.Request.Url.AbsolutePath) }
function New-FakeCtx([string]$method, [string]$path, [hashtable]$headers = @{}, [hashtable]$query = @{}) {
    $req = [pscustomobject]@{ HttpMethod = $method; Url = [uri]("http://localhost:$Port" + $path); Headers = $headers; QueryString = $query }
    return [pscustomobject]@{ Request = $req; Response = $null }
}
$evil = @{ 'Origin' = 'http://evil.example' }
$cross = @{ 'Sec-Fetch-Site' = 'cross-site' }
$home1 = @{ 'Origin' = "http://localhost:$Port" }
$wrong = New-Object System.Collections.ArrayList
foreach ($p in @('/api/run/start', '/API/RUN/START', '/Api/Run/Start', '/API/JOG', '/aPi/StOp', '/API/ARM', '/API/STATUS')) {
    foreach ($h in @($evil, $cross)) {
        if (-not (Test-IsForbiddenRequest (New-FakeCtx 'POST' $p $h))) { [void]$wrong.Add("$p with " + (($h.Keys) -join ',') + " not forbidden") }
    }
    if (-not (Test-IsForbiddenRequest (New-FakeCtx 'OPTIONS' $p @{}))) { [void]$wrong.Add("$p OPTIONS not forbidden") }
    if (Test-IsForbiddenRequest (New-FakeCtx 'POST' $p $home1)) { [void]$wrong.Add("$p from this origin forbidden") }
    if (Test-IsForbiddenRequest (New-FakeCtx 'POST' $p @{})) { [void]$wrong.Add("$p with no origin header forbidden") }
}
Check ($wrong.Count -eq 0) ("(5) Test-IsForbiddenRequest: an /api request in any case is forbidden from another origin, from a cross-site fetch and as an OPTIONS, and is not forbidden from this origin or with no header" + $(if ($wrong.Count -gt 0) { " - " + ($wrong -join " | ") } else { "" }))
Check (-not (Test-IsForbiddenRequest (New-FakeCtx 'GET' '/index.html' $evil)) -and -not (Test-IsForbiddenRequest (New-FakeCtx 'GET' '/' $evil))) "(5) the page itself is not an /api request, and is not forbidden from another origin (as before)"

# The queue: a forbidden upper-case request is answered at once, queued never, and a poll that is forbidden is not the console.
$script:readyRest = New-Object System.Collections.ArrayList
$script:consolePollMs = [double]-1
$script:forbiddenAnswers.Clear()
$script:fakeMono = 5000.0
Add-WaitingRequest (New-FakeCtx 'GET' '/API/STATUS' $evil)
Add-WaitingRequest (New-FakeCtx 'GET' '/API/RUN/STATUS' $cross)
Add-WaitingRequest (New-FakeCtx 'POST' '/API/RUN/START' $evil)
Add-WaitingRequest (New-FakeCtx 'POST' '/Api/Jog' $evil)
Check ($script:forbiddenAnswers.Count -eq 4 -and $script:readyRest.Count -eq 0) ("(5) four upper-case /api requests from another origin are each answered as forbidden and none is queued (" + $script:forbiddenAnswers.Count + " answered, " + $script:readyRest.Count + " queued)")
Check ($script:consolePollMs -eq -1) "(5) ... and none of them, the two status polls included, counts as the console being there"
$script:fakeMono = 6000.0
Add-WaitingRequest (New-FakeCtx 'GET' '/API/STATUS' $home1)
Check ($script:forbiddenAnswers.Count -eq 4 -and $script:readyRest.Count -eq 1 -and $script:consolePollMs -eq 6000.0) "(5) an upper-case status poll from this origin is queued and counts as the console being there (the stamp is its queue time)"
$script:fakeMono = 7000.0
Add-WaitingRequest (New-FakeCtx 'GET' '/API/Run/Status' @{})
Check ($script:readyRest.Count -eq 2 -and $script:consolePollMs -eq 7000.0) "(5) so does an upper-case run-status poll with no origin header"
$script:fakeMono = 8000.0
Add-WaitingRequest (New-FakeCtx 'GET' '/API/FEEDERS' @{})
Check ($script:consolePollMs -eq 7000.0) "(5) a read that is not a console poll (the feeders) does not move the stamp"
Check ((Test-IsStopRequest (New-FakeCtx 'POST' '/API/STOP')) -and (Test-IsStopRequest (New-FakeCtx 'POST' '/Api/Arm' @{} @{ on = '0' })) -and -not (Test-IsStopRequest (New-FakeCtx 'POST' '/API/ARM' @{} @{ on = '1' }))) "(5) STOP-class is recognised in any case too: /API/STOP and a disarm are, an arm (on=1) is not"
Check ((Test-IsReadOnlyRequest (New-FakeCtx 'GET' '/API/STATUS')) -and (Test-IsReadOnlyRequest (New-FakeCtx 'GET' '/index.html')) -and -not (Test-IsReadOnlyRequest (New-FakeCtx 'GET' '/API/JOG')) -and -not (Test-IsReadOnlyRequest (New-FakeCtx 'GET' '/api/jog')) -and -not (Test-IsReadOnlyRequest (New-FakeCtx 'POST' '/API/STATUS'))) "(5) the queue's read-only test knows /API/JOG is not a page: only a GET of a page or of a status poll is read-only, in any case"

"checks: $total"
"failures: $fails"
exit [int]($fails -ne 0)
