# Step S11 (docs/HEAD-BACKEND.md sections 4.2, 4.7, 9 and 10): the datum and arm refusals under the head PLC that this step writes. Not a safety function.
# WARNING: the standing residuals of docs/SAFETY-RESIDUALS.md hold. The E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit;
# racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief. The refusals checked here are host
# software, and they stop a host route from writing a belief or from running a check. They do not stop a device.
#
# What it checks:
#   (A) static, on the text of webui-server.ps1 and on the parse tree of headplc.ps1: the Reset route clears $script:armRefusal, calls Invoke-Arm,
#       answers a refusal before the drive-state sync, and keeps the rx check before the arm; the ARM route does the same and answers
#       head_plc_not_armed; z-zero-here and z-timing call Get-HeadPlcDatumRouteRefusal before anything else in their block, and z-zero-here keeps
#       its pending-decision-20 label; Get-NozzleWorkGate runs its plc block after the head_needs_reset check and before the vendor z_state read.
#   (B) by value, with the head link, the machine state and the clock stubbed: Test-HeadPlcBackendActive is false with no backend and under
#       vendor-udp, and true under plc-sim and plc-bench; Get-HeadPlcDatumRouteRefusal answers the two codes under plc and nothing under vendor-udp
#       or for another route; Get-NozzleWorkGate under plc refuses nozzle_unconfirmed with no PLC status, with no link, and with COUNT_VALID clear,
#       refuses nozzle_moving with a pending move on the nozzle's axis in SUBMITTED, QUEUED, WRITING or ACKED, and passes a DONE move, a move on
#       another axis and a valve ticket; under vendor-udp the same nozzles pass, as before.
#   (C) mutants: the plc block of Get-NozzleWorkGate, its COUNT_VALID test, its pending-move test, the z-timing refusal and the backend test are each
#       taken out of the function text in turn. Each mutant must fail (B). The unmutated code must pass (B) first, or the mutants prove nothing.
#
# What it does NOT prove: that the arm sequence (Invoke-HeadPlcArm) is right, which is not written; the Reset dialog; that a refusal is shown on the
# page; the Persian texts of the new codes (step S13); that the suspect state of residual 10 is refused (not in the code); or anything on a live
# machine. A green run says that the server refuses what it should refuse, with the stubs. It moves nothing, opens no socket and sends nothing.
#
#   pwsh -NoProfile -File scripts/test_head_plc_reset.ps1                                  (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_reset.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$webPath = Join-Path $Root 'webui-server.ps1'
$headPath = Join-Path $Root 'headplc.ps1'
$webText = [System.IO.File]::ReadAllText($webPath)

# The text of a top-level function: from headplc.ps1 by its parse tree, otherwise from webui-server.ps1 or cycle.ps1 by the loader.
function Get-FnTextAny([string]$name) {
    $tk = $null
    $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($headPath, [ref]$tk, [ref]$er)
    $hits = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
    if ($hits.Count -eq 1) { return $hits[0].Extent.Text }
    return (Get-ServerFunctionText $srv @($name))
}

# The server's gate and the two it calls, taken from webui-server.ps1 by the loader; the head-PLC functions come from headplc.ps1 itself.
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Get-NozzleWorkGate', 'New-CycleProblem', 'New-CycleFailure', 'Format-CycleNum'))))
. $headPath

# The stubs: the machine state the gate reads, and the text the gate's head-restart branch would use (never reached here).
$machineState = @{ head_needs_reset = $false; z_state = $null }
function Get-HeadRebootedText { return 'the head PLC restarted' }

# ============ (A) static: the routes, the gate and the helper, by their text ============
$clearLine = '$script:armRefusal = ' + [char]39 + [char]39
function Get-Between([string]$text, [string]$startMarker, [string]$endMarker) {
    $i = $text.IndexOf($startMarker, [System.StringComparison]::Ordinal)
    if ($i -lt 0) { return '' }
    $j = $text.IndexOf($endMarker, $i + $startMarker.Length, [System.StringComparison]::Ordinal)
    if ($j -lt 0) { return $text.Substring($i) }
    return $text.Substring($i, $j - $i)
}
function Find-LineIndex([string]$text, [string]$pattern, [int]$after) {
    $ms = [regex]::Matches($text, $pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline)
    foreach ($m in $ms) { if ($m.Index -ge $after) { return $m.Index } }
    return -1
}
try {
    $rb = Get-Between $webText 'if ($urlPath -eq "/api/datum/reset") {' 'if ($urlPath -eq "/api/datum/home") {'
    $rbRx = $rb.IndexOf('Get-BoardRxRefusalParts', [System.StringComparison]::Ordinal)
    $rbClear = $rb.IndexOf($clearLine, [System.StringComparison]::Ordinal)
    $rbCall = Find-LineIndex $rb '^\s*Invoke-Arm\s*$' 0
    $rbRefuse = $rb.IndexOf('if ([string]$script:armRefusal -cne', [System.StringComparison]::Ordinal)
    $rbSync = Find-LineIndex $rb '^\s*Sync-Hardware-State\s*$' $rbCall
    Check ($rbRx -gt 0 -and $rbRx -lt $rbClear -and $rbClear -gt 0 -and $rbClear -lt $rbCall -and $rbCall -gt 0 -and $rbCall -lt $rbRefuse -and $rbRefuse -lt $rbSync -and $rbSync -gt 0) '(A) Reset: the rx check, then the refusal clear, then Invoke-Arm, then the refusal answer, then the drive-state sync'
    Check ($rb.IndexOf('the head PLC was not armed: ', [System.StringComparison]::Ordinal) -gt $rbRefuse -and $rb.IndexOf('Nothing was enabled.', [System.StringComparison]::Ordinal) -gt $rbRefuse) '(A) Reset: the refusal names the head PLC and says nothing was enabled'
    Check (([regex]::Matches($rb, [regex]::Escape($clearLine))).Count -eq 1) '(A) Reset: the refusal is cleared exactly once in the route'

    $ab = Get-Between $webText 'if ($urlPath -eq "/api/arm") {' '# 4. API: Jog'
    $abClear = $ab.IndexOf($clearLine, [System.StringComparison]::Ordinal)
    $abCall = Find-LineIndex $ab '^\s*Invoke-Arm\s*$' 0
    $abRefuse = $ab.IndexOf('"head_plc_not_armed"', [System.StringComparison]::Ordinal)
    $abSync = Find-LineIndex $ab '^\s*Sync-Hardware-State\s*$' $abCall
    Check ($abClear -gt 0 -and $abClear -lt $abCall -and $abCall -gt 0 -and $abCall -lt $abRefuse -and $abRefuse -lt $abSync -and $abSync -gt 0) '(A) ARM: the refusal clear, then Invoke-Arm, then the head_plc_not_armed answer, then the sync'

    $zz = Get-Between $webText 'if ($urlPath -eq "/api/head/z-zero-here") {' 'for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {'
    $zzCall = $zz.IndexOf('$dzRefusal = Get-HeadPlcDatumRouteRefusal $urlPath', [System.StringComparison]::Ordinal)
    Check ($zzCall -gt 0 -and $zz.IndexOf('continue', $zzCall, [System.StringComparison]::Ordinal) -gt $zzCall) '(A) z-zero-here: the datum refusal is asked first, and the route stops on it'
    Check ($zz.IndexOf('pending decision 20', [System.StringComparison]::Ordinal) -gt 0) '(A) z-zero-here: the refusal is labelled pending decision 20'

    $zt = Get-Between $webText 'if ($urlPath -eq "/api/head/z-timing") {' 'if (-not (Test-Armed)) { continue }'
    $ztCall = $zt.IndexOf('$dtRefusal = Get-HeadPlcDatumRouteRefusal $urlPath', [System.StringComparison]::Ordinal)
    Check ($ztCall -gt 0 -and $zt.IndexOf('continue', $ztCall, [System.StringComparison]::Ordinal) -gt $ztCall) '(A) z-timing: the datum refusal is asked before the arm check, and the route stops on it'
    # Step S11, house pattern: each datum call sits behind the backend test, inside a try whose catch refuses with head_plc_check_failed.
    $zzTest = $zz.IndexOf('[string]$script:headBackend -cne ''vendor-udp''', [System.StringComparison]::Ordinal)
    $zzTry = $zz.IndexOf('try {', [System.StringComparison]::Ordinal)
    Check ($zzTest -gt 0 -and $zzTest -lt $zzCall -and $zzTry -gt $zzTest -and $zzTry -lt $zzCall -and $zz.IndexOf('code = ''head_plc_check_failed''', [System.StringComparison]::Ordinal) -gt $zzCall) '(A) z-zero-here: the datum call is behind the backend test, inside a try, and its catch refuses with head_plc_check_failed'
    $ztTest = $zt.IndexOf('[string]$script:headBackend -cne ''vendor-udp''', [System.StringComparison]::Ordinal)
    $ztTry = $zt.IndexOf('try {', [System.StringComparison]::Ordinal)
    Check ($ztTest -gt 0 -and $ztTest -lt $ztCall -and $ztTry -gt $ztTest -and $ztTry -lt $ztCall -and $zt.IndexOf('code = ''head_plc_check_failed''', [System.StringComparison]::Ordinal) -gt $ztCall) '(A) z-timing: the datum call is behind the backend test, inside a try, and its catch refuses with head_plc_check_failed'

    $gw = Get-FnTextAny 'Get-NozzleWorkGate'
    $gwHead = $gw.IndexOf('head_needs_reset', [System.StringComparison]::Ordinal)
    $gwPlc = $gw.IndexOf('[string]$script:headBackend -cne ''vendor-udp''', [System.StringComparison]::Ordinal)
    $gwZs = $gw.IndexOf('$zs = $null', [System.StringComparison]::Ordinal)
    Check ($gwHead -gt 0 -and $gwPlc -gt $gwHead -and $gwZs -gt $gwPlc) '(A) Get-NozzleWorkGate: the head_needs_reset check, then the plc block, then the vendor z_state read'
    Check ($gw.IndexOf('"nozzle_moving"', [System.StringComparison]::Ordinal) -gt $gwPlc -and $gw.IndexOf('"nozzle_unconfirmed"', [System.StringComparison]::Ordinal) -gt $gwPlc) '(A) Get-NozzleWorkGate: the plc block names nozzle_moving and nozzle_unconfirmed'
    $gwTry = $gw.IndexOf('try {', [System.StringComparison]::Ordinal)
    $gwCatch = $gw.IndexOf('} catch {', [System.StringComparison]::Ordinal)
    Check ($gwTry -gt $gwPlc -and $gwCatch -gt $gwTry -and $gwCatch -lt $gwZs) '(A) Get-NozzleWorkGate: the plc calls sit in a try inside the plc block, and the catch returns before the vendor read, so a failure fails closed'

    $hpDef = @((Get-FnTextAny 'Test-HeadPlcBackendActive'), (Get-FnTextAny 'Get-HeadPlcDatumRouteRefusal'))
    Check ($hpDef[0] -match 'vendor-udp' -and $hpDef[1] -match 'head_plc_z_zero_use_reset' -and $hpDef[1] -match 'head_plc_no_z_timing') '(A) headplc.ps1: the backend test names vendor-udp, and the helper answers both codes'
}
catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (B) by value: the backend test, the route helper and the gate ============
$script:verbose = $true
$script:bfails = 0
function Expect([bool]$ok, [string]$what) {
    if ($ok) {
        if ($script:verbose) { Write-Host ('  ok    ' + $what) }
    } else {
        $script:bfails = $script:bfails + 1
        if ($script:verbose) { Write-Host ('FAIL  ' + $what) }
    }
}
function New-PlcLink([string]$cv, $tickets) {
    if ($null -eq $tickets) { $tickets = @{} }
    return @{ sock = 'stub'; tickets = $tickets; st = @{ fields = @{ cv = $cv } } }
}
function New-PlcTicket([string]$state, [string]$kind, [int[]]$axes) {
    return @{ kind = $kind; state = $state; axes = @($axes) }
}
function Get-GateCode([int]$n) {
    $r = Get-NozzleWorkGate $n
    if ($null -eq $r) { return '' }
    return [string]$r.code
}
function Set-DatumCase([string]$backend, $link) {
    $script:headBackend = $backend
    $script:headLink = $link
    $machineState.head_needs_reset = $false
    $machineState.z_state = $null
}
function Test-DatumBehaviour {
    $script:bfails = 0
    # The backend test.
    Set-DatumCase '' $null
    Expect (-not (Test-HeadPlcBackendActive)) 'backend test: no backend set is not a head-PLC backend'
    Set-DatumCase 'vendor-udp' $null
    Expect (-not (Test-HeadPlcBackendActive)) 'backend test: vendor-udp is not a head-PLC backend'
    Set-DatumCase 'plc-sim' $null
    Expect (Test-HeadPlcBackendActive) 'backend test: plc-sim is a head-PLC backend'
    Set-DatumCase 'plc-bench' $null
    Expect (Test-HeadPlcBackendActive) 'backend test: plc-bench is a head-PLC backend'

    # The route helper.
    Set-DatumCase 'plc-sim' $null
    $zr = Get-HeadPlcDatumRouteRefusal '/api/head/z-zero-here'
    Expect ($null -ne $zr -and [string]$zr.code -ceq 'head_plc_z_zero_use_reset' -and ([string]$zr.why).Contains('Nothing was changed.')) 'route helper: z-zero-here is refused under plc-sim with head_plc_z_zero_use_reset'
    $tr = Get-HeadPlcDatumRouteRefusal '/api/head/z-timing'
    Expect ($null -ne $tr -and [string]$tr.code -ceq 'head_plc_no_z_timing' -and ([string]$tr.why).Contains('Nothing was moved.')) 'route helper: z-timing is refused under plc-sim with head_plc_no_z_timing'
    Expect ($null -eq (Get-HeadPlcDatumRouteRefusal '/api/head/z')) 'route helper: another route is not refused by it'
    Set-DatumCase 'plc-bench' $null
    Expect ($null -ne (Get-HeadPlcDatumRouteRefusal '/api/head/z-timing')) 'route helper: z-timing is refused under plc-bench too'
    Set-DatumCase 'vendor-udp' $null
    Expect ($null -eq (Get-HeadPlcDatumRouteRefusal '/api/head/z-zero-here')) 'route helper: z-zero-here is not refused under vendor-udp'
    Expect ($null -eq (Get-HeadPlcDatumRouteRefusal '/api/head/z-timing')) 'route helper: z-timing is not refused under vendor-udp'

    # The gate under vendor-udp: the plc block does nothing, so a nozzle with no valid count still passes the vendor checks.
    Set-DatumCase 'vendor-udp' (New-PlcLink '0' $null)
    Expect ((Get-GateCode 1) -ceq '') 'gate, vendor-udp: a nozzle with COUNT_VALID clear is not refused by the plc block'
    Set-DatumCase 'vendor-udp' $null
    Expect ((Get-GateCode 1) -ceq '') 'gate, vendor-udp: with no link at all, the gate is as before (no refusal)'

    # The gate under plc: fail closed without a status.
    Set-DatumCase 'plc-sim' $null
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: with no link at all, nozzle 1 is nozzle_unconfirmed (fail closed)'
    Set-DatumCase 'plc-sim' @{ sock = 'stub'; tickets = @{}; st = $null }
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: with a link but no PLC status, nozzle 1 is nozzle_unconfirmed'
    # COUNT_VALID clear for the nozzle's own axis.
    Set-DatumCase 'plc-sim' (New-PlcLink '0' $null)
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: COUNT_VALID clear on axis 0 gives nozzle_unconfirmed for nozzle 1'
    Set-DatumCase 'plc-sim' (New-PlcLink '2' $null)
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: a valid count on axis 1 does not make nozzle 1 valid'
    Expect ((Get-GateCode 2) -ceq '') 'gate, plc-sim: a valid count on axis 1 does make nozzle 2 pass'
    # COUNT_VALID set, nothing pending.
    Set-DatumCase 'plc-sim' (New-PlcLink '1' $null)
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-sim: a valid count, no pending move: nozzle 1 passes'
    Set-DatumCase 'plc-bench' (New-PlcLink '1' $null)
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-bench: a valid count, no pending move: nozzle 1 passes'

    # A pending Z move on the nozzle's own axis.
    foreach ($st in @('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED')) {
        $tk = @{ 7 = (New-PlcTicket $st 'move' @(0)) }
        Set-DatumCase 'plc-sim' (New-PlcLink '1' $tk)
        Expect ((Get-GateCode 1) -ceq 'nozzle_moving') ('gate, plc-sim: a move in ' + $st + ' on the nozzle''s axis gives nozzle_moving')
    }
    $tkDone = @{ 7 = (New-PlcTicket 'DONE' 'move' @(0)) }
    Set-DatumCase 'plc-sim' (New-PlcLink '1' $tkDone)
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-sim: a DONE move on the nozzle''s axis is not pending'
    $tkOther = @{ 7 = (New-PlcTicket 'QUEUED' 'move' @(1)) }
    Set-DatumCase 'plc-sim' (New-PlcLink '1' $tkOther)
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-sim: a pending move on another axis does not block nozzle 1'
    $tkValve = @{ 7 = (New-PlcTicket 'QUEUED' 'valve' @(0)) }
    Set-DatumCase 'plc-sim' (New-PlcLink '1' $tkValve)
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-sim: a pending valve ticket is not a Z move and does not block nozzle 1'

    Set-DatumCase 'vendor-udp' $null
}

# The results are left in $script:bfails, and nothing is returned, so that no check's text reaches a caller's variable.
try {
    $script:verbose = $true
    [void](Test-DatumBehaviour)
    $fails = $fails + $script:bfails
    if ($script:bfails -eq 0) { '  ok    (B) every by-value check holds on the unmutated code' }
    else { 'FAIL  (B) ' + $script:bfails + ' by-value check(s) fail on the unmutated code, so the mutants prove nothing' }
}
catch {
    'FAIL  (B) the by-value checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (C) mutants: each is taken out of the function text and must fail (B) ============
$mutants = @(
    @{ id = 'M1'; fn = 'Get-NozzleWorkGate'; from = 'if ([string]$script:headBackend -and [string]$script:headBackend -cne ''vendor-udp'') {'; to = 'if ($false) {'; what = 'the plc block of Get-NozzleWorkGate' },
    @{ id = 'M2'; fn = 'Get-NozzleWorkGate'; from = 'if (Test-HeadPlcAxisPending $plcTickets ($n - 1)) {'; to = 'if ($false) {'; what = 'the pending-move test of the gate' },
    @{ id = 'M3'; fn = 'Get-NozzleWorkGate'; from = '(-not (Test-HeadPlcCountValid $plcFields ($n - 1)))'; to = '$false'; what = 'the COUNT_VALID test of the gate' },
    @{ id = 'M4'; fn = 'Get-HeadPlcDatumRouteRefusal'; from = "'/api/head/z-timing') {"; to = "'/api/head/z-timing-off') {"; what = 'the z-timing refusal' },
    @{ id = 'M5'; fn = 'Test-HeadPlcBackendActive'; from = '$b -cne ''vendor-udp'''; to = '$true'; what = 'the vendor-udp exclusion of the backend test' }
)
$mutKilled = 0
$mutTotal = 0
foreach ($m in $mutants) {
    $orig = Get-FnTextAny $m.fn
    $cnt = ([regex]::Matches($orig, [regex]::Escape($m.from))).Count
    if ($cnt -ne 1) {
        'FAIL      invalid ' + $m.id + ': its text occurs ' + $cnt + ' times in ' + $m.fn
        $fails = $fails + 1
        continue
    }
    $mutTotal = $mutTotal + 1
    $mut = $orig.Replace($m.from, $m.to)
    $status = 'survived'
    try {
        . ([scriptblock]::Create($mut))
        $script:verbose = $false
        [void](Test-DatumBehaviour)
        $script:verbose = $true
        if ($script:bfails -gt 0) { $status = 'killed' }
    }
    catch {
        $script:verbose = $true
        $status = 'error'
    }
    . ([scriptblock]::Create($orig))
    if ($status -ceq 'killed') {
        $mutKilled = $mutKilled + 1
        '  killed    ' + $m.id + '  ' + $m.what
    } else {
        'FAIL      ' + $status + ' ' + $m.id + '  ' + $m.what
        $fails = $fails + 1
    }
}
$script:verbose = $true
# The originals are back: the baseline must hold again, or a mutant has leaked.
$script:verbose = $false
[void](Test-DatumBehaviour)
$restoreFails = $script:bfails
$script:verbose = $true
if ($restoreFails -ne 0) { 'FAIL  (C) after the mutants the originals do not hold (' + $restoreFails + ' fail)'; $fails = $fails + 1 }
else { '  ok    (C) the originals are restored after the mutants' }
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
