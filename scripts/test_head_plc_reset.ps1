# Step S11 (docs/HEAD-BACKEND.md sections 4.2, 4.7, 9 and 10): the datum and arm refusals under the head PLC that this step writes. Not a safety function.
# WARNING: the standing residuals of docs/SAFETY-RESIDUALS.md hold. The E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit;
# racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief. The refusals checked here are host
# software, and they stop a host route from writing a belief or from running a check. They do not stop a device.
#
# What it checks:
#   (A) static, on the text of webui-server.ps1 and on the parse tree of headplc.ps1: the Reset route clears $script:armRefusal, calls Invoke-Arm,
#       answers a refusal before the drive-state sync, and keeps the rx check before the arm; the ARM route does the same and answers the refusal's
#       own code (step S11c: head_plc_not_armed when it carries none); the Reset route hands its dialog answers over in $script:headPlcArmCall and the ARM
#       route clears it; z-zero-here and z-timing call Get-HeadPlcDatumRouteRefusal before anything else in their block, and z-zero-here keeps
#       its pending-decision-20 label; Get-NozzleWorkGate runs its plc block after the head_needs_reset check and before the vendor z_state read.
#   (B) by value, with the head link, the machine state and the clock stubbed: Test-HeadPlcBackendActive is false with no backend and under
#       vendor-udp, and true under plc-sim and plc-bench; Get-HeadPlcDatumRouteRefusal answers the two codes under plc and nothing under vendor-udp
#       or for another route; Get-NozzleWorkGate under plc refuses nozzle_unconfirmed with no PLC status, with no link, and with COUNT_VALID clear,
#       refuses nozzle_moving with a pending move on the nozzle's axis in SUBMITTED, QUEUED, WRITING or ACKED, and passes a DONE move, a move on
#       another axis and a valve ticket; under vendor-udp the same nozzles pass, as before. Step S11e: a nozzle marked suspect (by the host's mark or by the
#       sidecar's suspect= word) with a valid count is refused nozzle_unconfirmed, its text says suspect and the Reset dialog, and the next nozzle is unaffected.
#   (C) mutants: the plc block of Get-NozzleWorkGate, its COUNT_VALID test, its pending-move test, the z-timing refusal and the backend test are each
#       taken out of the function text in turn. Each mutant must fail (B). The unmutated code must pass (B) first, or the mutants prove nothing.
#   (D) step S14 (docs/HEAD-BACKEND.md section 6.6, docs/SAFETY-RESIDUALS.md step S14), the vacuum-on-stop policy: by value, Get-HeadPlcResolvedValvePolicy
#       (the name and the CFG word under plc-sim and plc-bench; nothing under vendor-udp, no backend, a latched refused, plc-t13, or an unresolved or
#       invalid name) and Test-HeadPlcValvePolicyReadback (ok only on a fresh ST that is ARMED with valve_policy equal to the configured code; every other
#       case, a missing, stale, not ARMED or unreadable status included, answers valve_policy_mismatch); a static check that the three policy functions
#       send nothing and read no clock; a mutant for each check, each of which must fail the by-value checks; and a pin on the arm sequence, live since
#       step S11c: the text of step 1 (Get-HeadPlcArmPreconditions, which reads the policy) and of Invoke-HeadPlcArm must read the policy, then send ARM,
#       then call the readback, and the parse tree must show the call to step 1 first, the ARM submit as a command, then the readback with a stop and
#       valve_policy_mismatch after it. The pin is run on synthetic texts to show that it can fail.
#       Step S14b (docs/SAFETY-RESIDUALS.md, 2026-11-04, step S14b) adds two pure functions to the same by-value checks and mutants: Test-HeadPlcValveDrop (true only under
#       plc-sim and plc-bench with the resolved policy drop) and Get-HeadPlcValvePolicyStatus (the valve_policy object of /api/status.head_plc: readback, mismatch or unread,
#       from the same check as step 9, with the weak flag for hold and a throw answered as unread). The weakness of the readback for hold (a 0 reads the same after a hold ARM,
#       at the ladder default and when the config write never landed) is recorded and the check is not strengthened: the weak flag is the proof that the status says so.
#
# What it does NOT prove: that the arm sequence (Invoke-HeadPlcArm) is right (test_head_plc_arm.ps1 runs it on the fake sidecar); the Reset dialog; that a refusal is shown on the
# page; the Persian texts of the new codes (step S13); that the suspect state of residual 10 is marked and cleared (test_head_plc_suspect.ps1 does that; step S11e
# adds only the gate's refusal of a suspect nozzle here, by value, with M3 and M3b); or anything on a live machine. A green run says that the server refuses what it should refuse, with the stubs. It moves nothing, opens no socket and sends nothing.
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
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Get-NozzleWorkGate', 'New-CycleProblem', 'New-CycleFailure', 'Format-CycleNum', 'Get-MonoMs', 'Test-HeadArmRefusalAlready', 'Get-HeadArmSentRefusalText'))))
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
# Regression review fix (new-gates-02, English half): a sequence that failed AFTER ARM was written is answered by its own text, ahead of the already-ARMED text and the general one
# (which both say nothing was armed), and the flag it reads is cleared before Invoke-Arm in both routes, so one press's flag is never read for the next. Over a text, so that the
# server's text can be mutated and the check shown to fail (section C2 below).
function Test-SentRoutes([string]$wt) {
    $res = @{ arm = $false; reset = $false }
    $clr = '$script:armRefusalSent = $false'
    $rb = Get-Between $wt 'if ($urlPath -eq "/api/datum/reset") {' 'if ($urlPath -eq "/api/datum/home") {'
    $rbClear = $rb.IndexOf($clearLine, [System.StringComparison]::Ordinal)
    $rbCall = Find-LineIndex $rb '^\s*Invoke-Arm\s*$' 0
    $rbRefuse = $rb.IndexOf('if ([string]$script:armRefusal -cne', [System.StringComparison]::Ordinal)
    $rbSentClear = $rb.IndexOf($clr, [System.StringComparison]::Ordinal)
    $rbSent = $rb.IndexOf('if ([bool]$script:armRefusalSent) {', [System.StringComparison]::Ordinal)
    $rbSentText = $rb.IndexOf('Get-HeadArmSentRefusalText ([string]$script:armRefusal) $true', [System.StringComparison]::Ordinal)
    $rbAlready = $rb.IndexOf('if (Test-HeadArmRefusalAlready ([string]$script:armRefusal)) {', [System.StringComparison]::Ordinal)
    $rbCont = $rb.IndexOf('continue', [Math]::Max($rbSentText, 0), [System.StringComparison]::Ordinal)
    $res.reset = (($rbSentClear -gt $rbClear) -and ($rbClear -gt 0) -and ($rbSentClear -lt $rbCall) -and ($rbSent -gt $rbRefuse) -and ($rbSentText -gt $rbSent) -and ($rbSent -lt $rbAlready) -and ($rbCont -gt $rbSentText) -and ($rbCont -lt $rbAlready) -and (([regex]::Matches($rb, [regex]::Escape($clr))).Count -eq 1))
    $ab = Get-Between $wt 'if ($urlPath -eq "/api/arm") {' '# 4. API: Jog'
    $abClear = $ab.IndexOf($clearLine, [System.StringComparison]::Ordinal)
    $abCall = Find-LineIndex $ab '^\s*Invoke-Arm\s*$' 0
    $abFallback = $ab.IndexOf('$armRefCode = "head_plc_not_armed"', [System.StringComparison]::Ordinal)
    $abSentClear = $ab.IndexOf($clr, [System.StringComparison]::Ordinal)
    $abSent = $ab.IndexOf('if ([bool]$script:armRefusalSent) {', [System.StringComparison]::Ordinal)
    $abSentText = $ab.IndexOf('Get-HeadArmSentRefusalText ([string]$script:armRefusal) $false) $armRefCode', [System.StringComparison]::Ordinal)
    $abAlready = $ab.IndexOf('if (Test-HeadArmRefusalAlready ([string]$script:armRefusal)) {', [System.StringComparison]::Ordinal)
    $abCont = $ab.IndexOf('continue', [Math]::Max($abSentText, 0), [System.StringComparison]::Ordinal)
    $res.arm = (($abSentClear -gt $abClear) -and ($abClear -gt 0) -and ($abSentClear -lt $abCall) -and ($abSent -gt $abFallback) -and ($abFallback -gt 0) -and ($abSentText -gt $abSent) -and ($abSent -lt $abAlready) -and ($abCont -gt $abSentText) -and ($abCont -lt $abAlready) -and (([regex]::Matches($ab, [regex]::Escape($clr))).Count -eq 1))
    return $res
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
    $rbAlready = $rb.IndexOf('if (Test-HeadArmRefusalAlready ([string]$script:armRefusal)) {', [System.StringComparison]::Ordinal)
    $rbAlreadyText = $rb.IndexOf('the head PLC already reports ARMED, so this press did not arm it again: ', [System.StringComparison]::Ordinal)
    $rbWasNot = $rb.IndexOf('the head PLC was not armed: ', [System.StringComparison]::Ordinal)
    Check (($rbAlready -gt $rbRefuse) -and ($rbAlreadyText -gt $rbAlready) -and ($rbWasNot -gt $rbAlreadyText)) '(A) Reset: the already-ARMED refusal has its own text, ahead of the general one (r1-29)'
    $armAl = $webText.IndexOf('Send-Refusal ("Arm did not take. The head PLC already reports ARMED, so this press did not arm it again: "', [System.StringComparison]::Ordinal)
    $armWas = $webText.IndexOf('Send-Refusal ("Nothing was armed. The head PLC was not armed: "', [System.StringComparison]::Ordinal)
    Check (($armAl -gt 400) -and ($armWas -gt $armAl) -and $webText.Substring($armAl - 300, 300).Contains('Test-HeadArmRefusalAlready')) '(A) ARM: the already-ARMED refusal has its own text, behind its test and ahead of the general one (r1-29)'
    Check (([regex]::Matches($rb, [regex]::Escape($clearLine))).Count -eq 1) '(A) Reset: the refusal is cleared exactly once in the route'
    # Regression review fix (new-gates-02, English half): see Test-SentRoutes above. The same checks run again below on mutated copies of the server text.
    $sentRoutes = Test-SentRoutes $webText
    Check $sentRoutes.reset '(A) Reset: the flag that ARM was sent is cleared with the refusal before Invoke-Arm, and the sent text is chosen ahead of the already-ARMED and the not-armed texts, and the route stops there (continue)'
    # Step S11c (section 4.3): the dialog's answers go to the sequence in $script:headPlcArmCall, cleared first, built only under plc-sim and plc-bench, and handed
    # over between the refusal clear and Invoke-Arm.
    $rbCallClear = $rb.IndexOf('$script:headPlcArmCall = $null', [System.StringComparison]::Ordinal)
    $rbCallSet = $rb.IndexOf('$script:headPlcArmCall = @{ source = ''reset''', [System.StringComparison]::Ordinal)
    $rbPlc = $rb.IndexOf('([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')', [System.StringComparison]::Ordinal)
    Check ($rbClear -gt 0 -and $rbClear -lt $rbCallClear -and $rbCallClear -lt $rbPlc -and $rbPlc -lt $rbCallSet -and $rbCallSet -lt $rbCall) '(A) Reset: headPlcArmCall is cleared, then built under plc-sim and plc-bench only, between the refusal clear and Invoke-Arm'
    Check ($rb.IndexOf('fault_seen = [string]$request.QueryString["fault_seen"]', [System.StringComparison]::Ordinal) -gt $rbCallSet -and $rb.IndexOf('restart_ack = [string]$request.QueryString["restart_ack"]', [System.StringComparison]::Ordinal) -gt $rbCallSet -and $rb.IndexOf('stale_ack = [string]$request.QueryString["stale_ack"]', [System.StringComparison]::Ordinal) -gt $rbCallSet) '(A) Reset: the call carries the three dialog answers from the query string'

    $ab = Get-Between $webText 'if ($urlPath -eq "/api/arm") {' '# 4. API: Jog'
    $abClear = $ab.IndexOf($clearLine, [System.StringComparison]::Ordinal)
    $abCall = Find-LineIndex $ab '^\s*Invoke-Arm\s*$' 0
    # Step S11c: the answer carries the refusal's own code ($armRefCode, the part of the refusal before the colon) and head_plc_not_armed only as the fallback.
    $abCode = $ab.IndexOf('$armRefCode = ([string]$script:armRefusal).Split('':'')[0]', [System.StringComparison]::Ordinal)
    $abFallback = $ab.IndexOf('$armRefCode = "head_plc_not_armed"', [System.StringComparison]::Ordinal)
    $abRefuse = $ab.IndexOf(') $armRefCode', [System.StringComparison]::Ordinal)
    $abSync = Find-LineIndex $ab '^\s*Sync-Hardware-State\s*$' $abCall
    Check $sentRoutes.arm '(A) ARM: the flag that ARM was sent is cleared with the refusal before Invoke-Arm, and the sent text answers with the refusal''s own code, ahead of the already-ARMED and the not-armed texts, and the route stops there (continue)'
    $abCallClear = $ab.IndexOf('$script:headPlcArmCall = $null', [System.StringComparison]::Ordinal)
    Check ($abClear -gt 0 -and $abClear -lt $abCallClear -and $abCallClear -lt $abCall -and $ab.IndexOf('source = ''reset''', [System.StringComparison]::Ordinal) -lt 0) '(A) ARM: the Reset call is cleared before Invoke-Arm, and the ARM route builds no call of its own'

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

    # Step S11e (docs/HEAD-BACKEND.md section 4.1): a suspect nozzle keeps COUNT_VALID on the PLC and is still not known. The gate counts it as unconfirmed, by the
    # host's mark and by the sidecar's suspect= word, and a nozzle that is not suspect is unaffected.
    Reset-HeadPlcSuspectState
    $script:headPlcSuspect = @{ '0' = @{ cause = 'abort'; detail = ''; n = [long]1 } }
    Set-DatumCase 'plc-sim' (New-PlcLink '3' $null)
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: a nozzle marked suspect, with a valid count, is nozzle_unconfirmed'
    Expect ((Get-GateCode 2) -ceq '') 'gate, plc-sim: the mark on axis 0 does not touch nozzle 2'
    Reset-HeadPlcSuspectState
    $script:headPlcSuspect = @{ '1' = @{ cause = 'lost_command'; detail = 'x'; n = [long]1 } }
    Expect ((Get-GateCode 1) -ceq '') 'gate, plc-sim: the mark on axis 1 does not touch nozzle 1'
    Expect ((Get-GateCode 2) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: a nozzle marked suspect is nozzle_unconfirmed whichever axis it is'
    Reset-HeadPlcSuspectState
    $stLink = New-PlcLink '3' $null
    $stLink.st.fields.suspect = '1'
    Set-DatumCase 'plc-sim' $stLink
    Expect ((Get-GateCode 1) -ceq 'nozzle_unconfirmed') 'gate, plc-sim: the sidecar''s suspect= bit alone makes nozzle 1 nozzle_unconfirmed'
    Expect ((Get-GateCode 2) -ceq '') 'gate, plc-sim: the sidecar''s suspect= bit on axis 0 does not touch nozzle 2'
    Reset-HeadPlcSuspectState
    $script:headPlcSuspect = @{ '0' = @{ cause = 'abort'; detail = ''; n = [long]1 } }
    Set-DatumCase 'plc-sim' (New-PlcLink '3' $null)
    $sg = Get-NozzleWorkGate 1
    Expect (($null -ne $sg) -and ([string]$sg.text).Contains('suspect') -and ([string]$sg.text).Contains('Reset dialog')) 'gate, plc-sim: the refusal of a suspect nozzle says it is suspect and points at the Reset dialog'
    Reset-HeadPlcSuspectState
    Set-DatumCase 'vendor-udp' (New-PlcLink '3' $null)
    $script:headPlcSuspect = @{ '0' = @{ cause = 'abort'; detail = ''; n = [long]1 } }
    Expect ((Get-GateCode 1) -ceq '') 'gate, vendor-udp: a suspect mark does not refuse a nozzle (the plc block does nothing under vendor-udp)'
    Reset-HeadPlcSuspectState

    # Combined review r1-29: only the PLC's own already-ARMED refusal is told apart from the others; the routes keep their old text for every other refusal.
    Expect (Test-HeadArmRefusalAlready 'head_plc_not_armed: the head PLC already reports ARMED, so ARM would be refused ALREADY_ARMED: press Disarm, then arm again') 'already-ARMED test: the PLC''s already-ARMED refusal is told apart'
    Expect (-not (Test-HeadArmRefusalAlready 'valve_policy_mismatch: ACTIVE_VALVE_POLICY reads 1 but plc.valve_policy_on_stop is hold (0)')) 'already-ARMED test: another refusal is not'
    Expect (-not (Test-HeadArmRefusalAlready 'head_plc_not_armed: the head PLC arm sequence threw: x')) 'already-ARMED test: another head_plc_not_armed refusal (a throw) is not'
    Expect (-not (Test-HeadArmRefusalAlready 'head_plc_not_armed: THE HEAD PLC ALREADY REPORTS ARMED')) 'already-ARMED test: the comparison is ordinal and case-sensitive'
    Expect (-not (Test-HeadArmRefusalAlready '')) 'already-ARMED test: an empty refusal is not'
    Expect (-not (Test-HeadArmRefusalAlready 'a note: head_plc_not_armed: the head PLC already reports ARMED')) 'already-ARMED test: the text is matched at its start, not anywhere in the refusal'

    # Regression review fix (new-gates-02, English half): the answer for a sequence that failed after ARM was written. It begins "Arm did not take" (the journal's arm_not_taken literal,
    # test_journal_store.py), says ARM was sent and the PLC may be ARMED, carries the refusal, says the host enabled nothing, and tells the operator to keep a hand on the E-stop, the
    # only stop known to reach all three controllers. It never says that nothing was armed or that the PLC was not armed.
    $sentRef = 'head_plc_arm_unconfirmed: ARM was written but the status does not show ARMED. The PLC was sent a stop'
    $sentA = Get-HeadArmSentRefusalText $sentRef $false
    $sentR = Get-HeadArmSentRefusalText $sentRef $true
    Expect ($sentA.StartsWith('Arm did not take. ARM was sent to the head PLC and the PLC may be ARMED: ' + $sentRef + '. ', [System.StringComparison]::Ordinal)) 'sent text, ARM route: begins "Arm did not take", says ARM was sent and the PLC may be ARMED, then the refusal'
    Expect ($sentR.StartsWith('Arm did not take. Reset stopped before anything moved: ARM was sent to the head PLC and the PLC may be ARMED: ' + $sentRef + '. ', [System.StringComparison]::Ordinal)) 'sent text, Reset route: begins "Arm did not take. Reset stopped before anything moved", says ARM was sent and the PLC may be ARMED, then the refusal'
    Expect ($sentA.Contains('Nothing was enabled on the host side.') -and $sentR.Contains('Nothing was enabled on the host side.')) 'sent text: says that the host enabled nothing'
    Expect ($sentA.EndsWith('Keep a hand on the E-stop: it is the only stop known to reach all three controllers.', [System.StringComparison]::Ordinal) -and $sentR.EndsWith('Keep a hand on the E-stop: it is the only stop known to reach all three controllers.', [System.StringComparison]::Ordinal)) 'sent text: ends with the E-stop line (the only stop known to reach all three controllers)'
    Expect ((-not $sentA.Contains('Nothing was armed')) -and (-not $sentR.Contains('Nothing was armed')) -and (-not $sentA.Contains('was not armed')) -and (-not $sentR.Contains('was not armed')) -and (-not $sentA.Contains('already reports ARMED'))) 'sent text: never says that nothing was armed, that the PLC was not armed, or that it already reports ARMED'
    Expect (($sentA -cne $sentR) -and ($sentA.Length -lt $sentR.Length)) 'sent text: the Reset route''s answer is the ARM route''s with its own lead'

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
    @{ id = 'M2'; fn = 'Get-NozzleWorkGate'; from = 'if (Test-HeadPlcAxisPending $plcTickets ($n - 1) $plcFresh) {'; to = 'if ($false) {'; what = 'the pending-move test of the gate' },
    @{ id = 'M3'; fn = 'Get-NozzleWorkGate'; from = '(-not (Test-HeadPlcCountValid $plcFields ($n - 1) $true))'; to = '$false'; what = 'the COUNT_VALID test of the gate' },
    @{ id = 'M3b'; fn = 'Get-NozzleWorkGate'; from = 'Test-HeadPlcCountValid $plcFields ($n - 1) $true'; to = 'Test-HeadPlcCountValid $plcFields ($n - 1)'; what = 'the suspect half of the gate (step S11e: a suspect nozzle is unconfirmed)' },
    @{ id = 'M4'; fn = 'Get-HeadPlcDatumRouteRefusal'; from = "'/api/head/z-timing') {"; to = "'/api/head/z-timing-off') {"; what = 'the z-timing refusal' },
    @{ id = 'M5'; fn = 'Test-HeadPlcBackendActive'; from = '$b -cne ''vendor-udp'''; to = '$true'; what = 'the vendor-udp exclusion of the backend test' },
    @{ id = 'M6'; fn = 'Test-HeadArmRefusalAlready'; from = 'return ([string]$refusal).StartsWith(''head_plc_not_armed: the head PLC already reports ARMED'', [System.StringComparison]::Ordinal)'; to = 'return $false'; what = 'the already-ARMED test (the false clause comes back)' },
    @{ id = 'M7'; fn = 'Test-HeadArmRefusalAlready'; from = 'return ([string]$refusal).StartsWith(''head_plc_not_armed: the head PLC already reports ARMED'', [System.StringComparison]::Ordinal)'; to = 'return $true'; what = 'the already-ARMED test (every refusal would get the new text)' },
    @{ id = 'M8'; fn = 'Test-HeadArmRefusalAlready'; from = '[System.StringComparison]::Ordinal)'; to = '[System.StringComparison]::OrdinalIgnoreCase)'; what = 'the ordinal compare of the already-ARMED test' },
    @{ id = 'M9'; fn = 'Get-HeadArmSentRefusalText'; from = 'ARM was sent to the head PLC and the PLC may be ARMED: '; to = 'ARM was not sent to the head PLC and the PLC is not ARMED: '; what = 'the sent text saying that ARM was not sent (the false "nothing armed" claim)' },
    @{ id = 'M10'; fn = 'Get-HeadArmSentRefusalText'; from = '$lead = ''Arm did not take. Reset stopped before anything moved: '''; to = '$lead = $lead'; what = 'the Reset lead of the sent text' },
    @{ id = 'M11'; fn = 'Get-HeadArmSentRefusalText'; from = '$lead = ''Arm did not take. '''; to = '$lead = '''''; what = 'the journal literal "Arm did not take" at the start of the sent text' },
    @{ id = 'M12'; fn = 'Get-HeadArmSentRefusalText'; from = ' Keep a hand on the E-stop: it is the only stop known to reach all three controllers.'; to = ''; what = 'the E-stop line of the sent text' },
    @{ id = 'M13'; fn = 'Get-HeadArmSentRefusalText'; from = ' Nothing was enabled on the host side.'; to = ''; what = 'the host-side line of the sent text' }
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

# ============ (C2) mutants of the server's text: each is taken out of the routes' text and must fail Test-SentRoutes ============
# The routes are not functions, so the mutants are text replacements of the first (the ARM route's) or the last (the Reset route's) occurrence in the server file.
function Replace-Occurrence([string]$text, [string]$from, [string]$to, [bool]$last) {
    $i = $text.IndexOf($from, [System.StringComparison]::Ordinal)
    if ($last) { $i = $text.LastIndexOf($from, [System.StringComparison]::Ordinal) }
    if ($i -lt 0) { return $null }
    return ($text.Substring(0, $i) + $to + $text.Substring($i + $from.Length))
}
$sentBase = Test-SentRoutes $webText
if ($sentBase.arm -and $sentBase.reset) { '  ok    (C2) the sent-route checks hold on the unmutated server text' } else { 'FAIL  (C2) the sent-route checks fail on the unmutated server text, so their mutants prove nothing'; $fails = $fails + 1 }
# count: how often the text occurs in the server file (the indent of the Reset route's lines contains the ARM route's, so a shorter indent occurs in both).
$sp16 = ' ' * 16
$sp20 = ' ' * 20
$sp24 = ' ' * 24
$sp28 = ' ' * 28
$routeMutants = @(
    @{ id = 'R1'; route = 'arm'; last = $false; count = 2; from = 'if ([bool]$script:armRefusalSent) {'; to = 'if ($false) {'; what = 'the ARM route never answers with the sent text' },
    @{ id = 'R2'; route = 'reset'; last = $true; count = 2; from = 'if ([bool]$script:armRefusalSent) {'; to = 'if ($false) {'; what = 'the Reset route never answers with the sent text' },
    @{ id = 'R3'; route = 'arm'; last = $false; count = 2; from = $sp16 + '$script:armRefusalSent = $false' + "`n"; to = ''; what = 'the ARM route does not clear the flag before Invoke-Arm' },
    @{ id = 'R4'; route = 'reset'; last = $true; count = 1; from = $sp20 + '$script:armRefusalSent = $false' + "`n"; to = ''; what = 'the Reset route does not clear the flag before Invoke-Arm' },
    @{ id = 'R5'; route = 'arm'; last = $false; count = 1; from = '$false) $armRefCode' + "`n" + $sp24 + 'continue'; to = '$false) $armRefCode'; what = 'the ARM route falls through from the sent text to the other texts' },
    @{ id = 'R6'; route = 'reset'; last = $true; count = 1; from = '$true) $armRefCode' + "`n" + $sp28 + 'continue'; to = '$true) $armRefCode'; what = 'the Reset route falls through from the sent text to the other texts' }
)
$routeKilled = 0
foreach ($m in $routeMutants) {
    $n = ([regex]::Matches($webText, [regex]::Escape($m.from))).Count
    if ($n -ne [int]$m.count) {
        'FAIL      invalid ' + $m.id + ': its text occurs ' + $n + ' times in the server file (' + $m.count + ' expected)'
        $fails = $fails + 1
        continue
    }
    $mt = Replace-Occurrence $webText $m.from $m.to ([bool]$m.last)
    $r = Test-SentRoutes $mt
    $other = 'arm'
    if ([string]$m.route -ceq 'arm') { $other = 'reset' }
    if ((-not [bool]$r[[string]$m.route]) -and [bool]$r[$other]) { '  killed    ' + $m.id + '  ' + $m.what; $routeKilled = $routeKilled + 1 }
    else { 'FAIL      survived ' + $m.id + '  ' + $m.what; $fails = $fails + 1 }
}
'route mutants: ' + $routeKilled + ' killed of ' + $routeMutants.Count

# ============ (D) step S14: the vacuum-on-stop policy, the readback after ARM and the pin on the arm sequence ============
# WARNING: host software, not a safety function. A readback of ACTIVE_VALVE_POLICY is the PLC's word about a configuration word, not the state of a
# valve, a held part or the air, and HOLD holds only while the ladder scans (gate G3 is open). The residuals of docs/SAFETY-RESIDUALS.md hold.
$script:vfails = 0
$script:vverbose = $true
function ExpectV([bool]$ok, [string]$what) {
    if ($ok) {
        if ($script:vverbose) { Write-Host ('  ok    ' + $what) }
    } else {
        $script:vfails = $script:vfails + 1
        if ($script:vverbose) { Write-Host ('FAIL  ' + $what) }
    }
}
# A link whose newest ST line carries a state and, unless $null, a valve_policy field. ageMs is the line's own age, recvMs when it arrived.
function New-VpLink([string]$state, $valvePolicy, [double]$ageMs, [double]$recvMs) {
    $vf = @{ state = $state }
    if ($null -ne $valvePolicy) { $vf['valve_policy'] = [string]$valvePolicy }
    $vl = New-HeadLinkState
    $vl.st = @{ fields = $vf; ageMs = $ageMs; recvMs = $recvMs }
    return $vl
}
function Set-VpCase([string]$backend, [string]$policy) {
    $script:headBackend = $backend
    $script:headPlcValvePolicy = $policy
}
function Test-ValveBehaviour {
    $script:vfails = 0
    # The accessor: the name and the CFG word, only while a link-building PLC backend is selected.
    Set-VpCase 'plc-sim' 'hold'
    $a = Get-HeadPlcResolvedValvePolicy
    ExpectV ($a.ok -and $a.name -ceq 'hold' -and $a.code -eq 0) 'accessor: plc-sim with hold gives hold and CFG word 0'
    Set-VpCase 'plc-bench' 'drop'
    $a = Get-HeadPlcResolvedValvePolicy
    ExpectV ($a.ok -and $a.name -ceq 'drop' -and $a.code -eq 1) 'accessor: plc-bench with drop gives drop and CFG word 1'
    foreach ($nb in @('vendor-udp', '', 'refused', 'plc-t13', 'plc-machine')) {
        Set-VpCase $nb 'hold'
        $a = Get-HeadPlcResolvedValvePolicy
        ExpectV ((-not $a.ok) -and $a.code -eq -1 -and ([string]$a.why).Length -gt 0) ('accessor: backend ' + $(if ($nb -eq '') { '(none)' } else { $nb }) + ' yields no policy word, even with hold kept')
    }
    foreach ($bn in @('', 'Hold', 'DROP', 'keep', 'hold ')) {
        Set-VpCase 'plc-sim' $bn
        $a = Get-HeadPlcResolvedValvePolicy
        ExpectV ((-not $a.ok) -and $a.code -eq -1) ('accessor: plc-sim with the kept name ''' + $bn + ''' is not a policy')
    }

    # The readback: fresh, ARMED, a number, and the configured code.
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 0.0 1000.0) 'hold' 1000.0
    ExpectV ($r.ok -and $r.read -eq 0 -and ([string]$r.code) -ceq '') 'readback: ARMED, fresh, valve_policy 0 against hold is ok'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 1 0.0 1000.0) 'drop' 1000.0
    ExpectV ($r.ok -and $r.read -eq 1) 'readback: ARMED, fresh, valve_policy 1 against drop is ok'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 1 0.0 1000.0) 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and $r.read -eq 1 -and ([string]$r.why).Contains('reads 1')) 'readback: the PLC reads drop but hold is configured: valve_policy_mismatch, naming the value read'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 0.0 1000.0) 'drop' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and $r.read -eq 0 -and ([string]$r.why).Contains('reads 0')) 'readback: the PLC reads hold but drop is configured: valve_policy_mismatch'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 7 0.0 1000.0) 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch') 'readback: a value that is no policy (7) is a mismatch against hold'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 7 0.0 1000.0) 'drop' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch') 'readback: a value that is no policy (7) is a mismatch against drop'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' $null 0.0 1000.0) 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and $r.read -eq -1 -and ([string]$r.why).Contains('no readable valve_policy field')) 'readback: no valve_policy field is a mismatch that says so'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 'x' 0.0 1000.0) 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('no readable valve_policy field')) 'readback: a valve_policy field that is not digits is a mismatch that says so'
    foreach ($sn in @('IDLE', 'STOP_LATCHED', 'WDOG_TRIPPED', 'FAULT', 'armed', '')) {
        $r = Test-HeadPlcValvePolicyReadback (New-VpLink $sn 0 0.0 1000.0) 'hold' 1000.0
        ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('not ARMED')) ('readback: state ''' + $sn + ''' is not ARMED, so a matching value is not accepted')
    }
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 0.0 1000.0) 'hold' 1400.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('stale')) 'readback: an ST line that arrived 400 ms ago is stale, so a matching value is not accepted'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 400.0 1000.0) 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('stale')) 'readback: an ST line that was 400 ms old when written is stale'
    $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 0.0 1000.0) 'hold' 1250.0
    ExpectV ($r.ok) 'readback: an ST line 250 ms old is fresh'
    $noSt = New-HeadLinkState
    $r = Test-HeadPlcValvePolicyReadback $noSt 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('no status line has been read')) 'readback: a link that has read no ST is a mismatch that says so'
    $r = Test-HeadPlcValvePolicyReadback $null 'hold' 1000.0
    ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('no status line has been read')) 'readback: no link at all is a mismatch that says so'
    foreach ($pn in @('', 'Hold', 'DROP', 'keep')) {
        $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 0 0.0 1000.0) $pn 1000.0
        ExpectV ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and ([string]$r.why).Contains('no valid configured policy')) ('readback: the configured name ''' + $pn + ''' is not a policy, so even a valve_policy of 0 is not accepted')
    }

    # Step S14b: Test-HeadPlcValveDrop. True only when a link-building PLC backend is selected and the resolved policy is the string drop.
    foreach ($dc in @(@('plc-sim', 'drop', $true), @('plc-bench', 'drop', $true), @('plc-sim', 'hold', $false), @('plc-bench', 'hold', $false), @('plc-sim', '', $false), @('plc-sim', 'DROP', $false),
            @('vendor-udp', 'drop', $false), @('', 'drop', $false), @('refused', 'drop', $false), @('plc-t13', 'drop', $false), @('plc-machine', 'drop', $false))) {
        Set-VpCase ([string]$dc[0]) ([string]$dc[1])
        ExpectV (([bool](Test-HeadPlcValveDrop)) -eq [bool]$dc[2]) ('drop test: backend ''' + [string]$dc[0] + ''' with the kept name ''' + [string]$dc[1] + ''' is ' + [string]$dc[2])
    }

    # Step S14b: Get-HeadPlcValvePolicyStatus, the valve_policy object of the status block. It uses the same check as step 9, so the cases mirror the readback's.
    Set-VpCase 'plc-sim' 'hold'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1000.0
    ExpectV (($s.configured -ceq 'hold') -and ($s.state -ceq 'readback') -and ($s.read -eq 0) -and ($s.read_name -ceq 'hold') -and ($s.weak -eq $true) -and ([string]$s.why -ceq '')) 'status: hold configured, ARMED, fresh, a 0 read: readback of hold, marked weak, no reason'
    Set-VpCase 'plc-bench' 'drop'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 1 0.0 1000.0) 1000.0
    ExpectV (($s.configured -ceq 'drop') -and ($s.state -ceq 'readback') -and ($s.read -eq 1) -and ($s.read_name -ceq 'drop') -and ($s.weak -eq $false)) 'status: drop configured, ARMED, fresh, a 1 read: readback of drop, not marked weak'
    Set-VpCase 'plc-sim' 'hold'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 1 0.0 1000.0) 1000.0
    ExpectV (($s.configured -ceq 'hold') -and ($s.state -ceq 'mismatch') -and ($s.read -eq 1) -and ($s.read_name -ceq 'drop') -and ($s.weak -eq $false) -and ([string]$s.why).Contains('reads 1')) 'status: hold configured and the PLC reads drop: mismatch, naming drop and the value'
    Set-VpCase 'plc-sim' 'drop'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1000.0
    ExpectV (($s.configured -ceq 'drop') -and ($s.state -ceq 'mismatch') -and ($s.read -eq 0) -and ($s.read_name -ceq 'hold') -and ([string]$s.why).Contains('reads 0')) 'status: drop configured and the PLC reads 0: mismatch, naming hold'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 7 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'mismatch') -and ($s.read -eq 7) -and ($s.read_name -ceq '')) 'status: a value that is no policy (7) is a mismatch with no name'
    Set-VpCase 'plc-sim' 'hold'
    foreach ($sn in @('IDLE', 'STOP_LATCHED', 'WDOG_TRIPPED', '')) {
        $s = Get-HeadPlcValvePolicyStatus (New-VpLink $sn 0 0.0 1000.0) 1000.0
        ExpectV (($s.configured -ceq 'hold') -and ($s.state -ceq 'unread') -and ($s.read -eq -1) -and ($s.read_name -ceq '') -and ($s.weak -eq $false) -and ([string]$s.why).Contains('not ARMED')) ('status: state ''' + $sn + ''' is not ARMED, so a 0 is unread (it is the ladder''s default), with no value and no weak flag')
    }
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1400.0
    ExpectV (($s.state -ceq 'unread') -and ($s.read -eq -1) -and ([string]$s.why).Contains('stale')) 'status: a stale ST line is unread'
    # Combined review g1-28: outside ARMED the status says what a stop applies (the value latched at the last ARM, HOLD only if never armed), not that HOLD is the default,
    # and it names the code this host last read back after an ARM of its own when it has one.
    $lastArmedSaved = $script:headPlcLastArmedPolicy
    $script:headPlcLastArmedPolicy = [long]-1
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'IDLE' 0 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'unread') -and ([string]$s.why).Contains('After a stop the PLC applies the value latched at the last ARM (HOLD only if it was never armed)') -and ([string]$s.why).Contains('has not been measured') -and ([string]$s.why).Contains('no ARM since it started') -and ($s.last_armed -eq -1) -and ($s.last_armed_name -ceq '')) 'status: unread outside ARMED says that a stop applies the value latched at the last ARM, by the design and unmeasured, and that this host has read back none (g1-28)'
    $script:headPlcLastArmedPolicy = [long]1
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'STOP_LATCHED' 0 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'unread') -and ($s.configured -ceq 'hold') -and ($s.last_armed -eq 1) -and ($s.last_armed_name -ceq 'drop') -and ([string]$s.why).Contains('last read back drop (code 1) after an ARM of its own') -and ([string]$s.why).Contains('latched at the last ARM')) 'status: after a drop ARM the host read back, a DISARM or stop-latched status names drop (code 1), not HOLD, as what a stop applies (g1-28)'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1400.0
    ExpectV (($s.state -ceq 'unread') -and ([string]$s.why).Contains('stale') -and ([string]$s.why).Contains('last read back drop (code 1)')) 'status: a stale ARMED status carries the same note (g1-28)'
    $script:headPlcLastArmedPolicy = [long]7
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'IDLE' 0 0.0 1000.0) 1000.0
    ExpectV (([string]$s.why).Contains('last read back the code 7 after') -and ($s.last_armed_name -ceq '')) 'status: a code that is no policy is named as a code, with no policy name (g1-28)'
    $script:headPlcLastArmedPolicy = [long]1
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'readback') -and ([string]$s.why -ceq '') -and ($s.last_armed -eq 1)) 'status: a readback carries no note, and still shows the last-armed code (g1-28)'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 1 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'mismatch') -and (-not ([string]$s.why).Contains('After a stop'))) 'status: a mismatch keeps its own reason and adds no note (g1-28)'
    $script:headPlcLastArmedPolicy = $lastArmedSaved
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' $null 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'unread') -and ($s.read -eq -1) -and ([string]$s.why).Contains('no readable valve_policy field')) 'status: an ARMED status with no valve_policy field is unread'
    $s = Get-HeadPlcValvePolicyStatus $null 0.0
    ExpectV (($s.configured -ceq 'hold') -and ($s.state -ceq 'unread') -and ($s.read -eq -1) -and ([string]$s.why).Contains('no status line has been read')) 'status: no link at all is unread, with the configured policy still named'
    $s = Get-HeadPlcValvePolicyStatus (New-HeadLinkState) 1000.0
    ExpectV (($s.state -ceq 'unread') -and ([string]$s.why).Contains('no status line has been read')) 'status: a link that has read no ST is unread'
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 99999999999 0.0 1000.0) 1000.0
    ExpectV (($s.state -ceq 'mismatch') -and ($s.read -eq 99999999999) -and ($s.read_name -ceq '') -and ($s.weak -eq $false)) 'status: a valve_policy larger than a 32-bit integer is a mismatch with that value, and nothing throws'
    $bigOk = $false
    try {
        $r = Test-HeadPlcValvePolicyReadback (New-VpLink 'ARMED' 99999999999 0.0 1000.0) 'hold' 1000.0
        $bigOk = ((-not $r.ok) -and $r.code -ceq 'valve_policy_mismatch' -and $r.read -eq 99999999999)
    } catch { $bigOk = $false }
    ExpectV $bigOk 'readback: a valve_policy larger than a 32-bit integer is a mismatch and does not throw (it threw out of step 9 of the arm before step S14b)'
    $brokenLink = New-HeadLinkState
    $brokenLink.st = @{ fields = @{ state = 'ARMED'; valve_policy = '0' }; ageMs = 'not a number'; recvMs = 0.0 }
    $s = Get-HeadPlcValvePolicyStatus $brokenLink 1000.0
    ExpectV (($s.state -ceq 'unread') -and ($s.read -eq -1) -and ($s.read_name -ceq '') -and ($s.weak -eq $false) -and ([string]$s.why).Contains('could not be built')) 'status: a link whose status age is not a number makes the check throw, and the status says unread'
    foreach ($nb in @('vendor-udp', '', 'refused', 'plc-t13')) {
        Set-VpCase $nb 'hold'
        $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1000.0
        ExpectV (($s.configured -ceq '') -and ($s.state -ceq 'unread') -and ($s.read -eq -1) -and ($s.weak -eq $false) -and ([string]$s.why).Contains('no vacuum-on-stop policy is in force')) ('status: backend ''' + $nb + ''' has no configured policy, so the status is unread however the ST reads')
    }
    Set-VpCase 'plc-sim' ''
    $s = Get-HeadPlcValvePolicyStatus (New-VpLink 'ARMED' 0 0.0 1000.0) 1000.0
    ExpectV (($s.configured -ceq '') -and ($s.state -ceq 'unread') -and ([string]$s.why).Contains('no vacuum-on-stop policy was resolved')) 'status: no policy resolved is unread'
}
try {
    $script:vverbose = $true
    [void](Test-ValveBehaviour)
    $fails = $fails + $script:vfails
    if ($script:vfails -eq 0) { '  ok    (D) every by-value check of the policy holds on the unmutated code' }
    else { 'FAIL  (D) ' + $script:vfails + ' by-value check(s) of the policy fail on the unmutated code, so the mutants prove nothing' }
}
catch {
    'FAIL  (D) the by-value policy checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# The three policy functions send nothing and read no clock: no call that sends, submits, sleeps or reads a time appears in their text.
try {
    $vpBad = @()
    foreach ($vn in @('Get-HeadPlcValvePolicy', 'Get-HeadPlcResolvedValvePolicy', 'Test-HeadPlcValvePolicyReadback')) {
        $vt = Get-FnTextAny $vn
        if ($vt.Length -lt 50) { $vpBad += ($vn + ' text not found') }
        foreach ($forbidden in @('Send-Head', 'Submit-Head', 'Start-Sleep', 'Get-MonoMs', 'Get-Date', '[DateTime]', 'Socket', 'WriteAllText', 'Set-Content', 'Out-File')) {
            if ($vt.Contains($forbidden)) { $vpBad += ($vn + ' contains ' + $forbidden) }
        }
    }
    if ($vpBad.Count -eq 0) { '  ok    (D) the three policy functions send nothing, write nothing and read no clock' }
    else { 'FAIL  (D) ' + ($vpBad -join '; '); $fails = $fails + 1 }
} catch { 'FAIL  (D) the static check of the policy functions threw: ' + $_.Exception.Message; $fails = $fails + 1 }

# Step S14b: the two functions it adds send nothing, write nothing and read no clock either (Get-HeadPlcValvePolicyStatus is handed the time).
try {
    $vpBad2 = @()
    foreach ($vn in @('Test-HeadPlcValveDrop', 'Get-HeadPlcValvePolicyStatus')) {
        $vt = Get-FnTextAny $vn
        if ($vt.Length -lt 50) { $vpBad2 += ($vn + ' text not found') }
        foreach ($forbidden in @('Send-Head', 'Submit-Head', 'Start-Sleep', 'Get-MonoMs', 'Get-Date', '[DateTime]', 'Socket', 'WriteAllText', 'Set-Content', 'Out-File', 'Invoke-HeadPlcStopFire', 'Write-Journal')) {
            if ($vt.Contains($forbidden)) { $vpBad2 += ($vn + ' contains ' + $forbidden) }
        }
    }
    if ($vpBad2.Count -eq 0) { '  ok    (D) Test-HeadPlcValveDrop and Get-HeadPlcValvePolicyStatus send nothing, write nothing and read no clock' }
    else { 'FAIL  (D) ' + ($vpBad2 -join '; '); $fails = $fails + 1 }
} catch { 'FAIL  (D) the static check of the S14b functions threw: ' + $_.Exception.Message; $fails = $fails + 1 }

# The mutants: each check taken out of the function text in turn must fail the by-value checks.
$vMutants = @(
    @{ id = 'V1'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if ($state -cne ''ARMED'') {'; to = 'if ($false) {'; what = 'the ARMED test of the readback (D118 is the default before an ARM)' },
    @{ id = 'V2'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if (Test-HeadPlcStStale $hl $nowMs) {'; to = 'if ($false) {'; what = 'the staleness test of the readback' },
    @{ id = 'V3'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if ($read -ne [long]$want) {'; to = 'if ($false) {'; what = 'the comparison of the value read with the configured code' },
    @{ id = 'V4'; fn = 'Test-HeadPlcValvePolicyReadback'; from = '$want = Get-HeadPlcValvePolicyCode (Get-HeadOrdinalMember $policyName @(''hold'', ''drop''))'; to = '$want = 1 - (Get-HeadPlcValvePolicyCode (Get-HeadOrdinalMember $policyName @(''hold'', ''drop'')))'; what = 'the configured code (hold and drop swapped)' },
    @{ id = 'V5'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if ($read -lt 0) {'; to = 'if ($false) {'; what = 'the unreadable-field answer (its reason)' },
    @{ id = 'V6'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if (($null -eq $hl) -or ($null -eq $hl.st)) {'; to = 'if ($false) {'; what = 'the missing-status answer (its reason)' },
    @{ id = 'V7'; fn = 'Test-HeadPlcValvePolicyReadback'; from = '$code = ''valve_policy_mismatch'''; to = '$code = ''head_plc_config_mismatch'''; what = 'the code of a mismatch' },
    @{ id = 'V8'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'if ($want -lt 0) {'; to = 'if ($false) {'; what = 'the check that the configured name is a policy' },
    @{ id = 'V9'; fn = 'Get-HeadPlcResolvedValvePolicy'; from = 'if (($kind -cne ''plc-sim'') -and ($kind -cne ''plc-bench'')) {'; to = 'if ($false) {'; what = 'the backend test of the accessor (a latched refused still gives a word)' },
    @{ id = 'V10'; fn = 'Get-HeadPlcResolvedValvePolicy'; from = 'if ($null -eq $name) {'; to = 'if ($false) {'; what = 'the name test of the accessor' },
    @{ id = 'V11'; fn = 'Get-HeadPlcResolvedValvePolicy'; from = 'return @{ ok = $true; name = $name; code = $code; why = '''' }'; to = 'return @{ ok = $true; name = $name; code = 1 - $code; why = '''' }'; what = 'the CFG word of the accessor (hold and drop swapped)' },
    @{ id = 'V12'; fn = 'Test-HeadPlcValveDrop'; from = 'return ([string]$vp.name -ceq ''drop'')'; to = 'return $true'; what = 'the name test of the drop check (hold would count as drop)' },
    @{ id = 'V13'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ([bool]$rb.ok) {'; to = 'if ($true) {'; what = 'the ok test of the status (every answer would be a readback)' },
    @{ id = 'V14'; fn = 'Get-HeadPlcValvePolicyStatus'; from = '$out.weak = ([string]$vp.name -ceq ''hold'')'; to = '$out.weak = $false'; what = 'the weak flag of a hold readback (the recorded weakness)' },
    @{ id = 'V15'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ($rd -ge 0) { $out.state = ''mismatch'' }'; to = '$null = 0'; what = 'the mismatch state (a disagreement would read as unread)' },
    @{ id = 'V16'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ($rd -eq 1) { $out.read_name = ''drop'' }'; to = '$null = 0'; what = 'the name of a 1 read' },
    @{ id = 'V17'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ($rd -eq 0) { $out.read_name = ''hold'' }'; to = '$null = 0'; what = 'the name of a 0 read' },
    @{ id = 'V18'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if (-not [bool]$vp.ok) { $out.why = [string]$vp.why; return $out }'; to = '$null = 0'; what = 'the answer for no configured policy (its reason)' },
    @{ id = 'V20'; fn = 'Test-HeadPlcValvePolicyReadback'; from = 'read = [long]$read }
    }
    return @{ ok = $true'; to = 'read = [int]$read }
    }
    return @{ ok = $true'; what = 'the 32-bit cast of the value read (a value above 2^31 throws out of step 9)' },
    @{ id = 'V19'; fn = 'Get-HeadPlcValvePolicyStatus'; from = '$out.configured = [string]$vp.name'; to = '$out.configured = ''hold'''; what = 'the configured name of the status (drop would read as hold)' },
    @{ id = 'V21'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ([string]$out.state -ceq ''unread'') {'; to = 'if ($false) {'; what = 'the unread note (what a stop applies outside ARMED, g1-28)' },
    @{ id = 'V22'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'if ([long]$out.last_armed -eq 1) { $out.last_armed_name = ''drop'' }'; to = '$null = 0'; what = 'the name of a drop last-armed code (g1-28)' },
    @{ id = 'V23'; fn = 'Get-HeadPlcValvePolicyStatus'; from = 'last_armed = [long]$script:headPlcLastArmedPolicy;'; to = 'last_armed = [long]-1;'; what = 'the last-armed code of the status (the host record, g1-28)' }
)
$vKilled = 0
$vTotal = 0
foreach ($m in $vMutants) {
    $orig = Get-FnTextAny $m.fn
    $cnt = ([regex]::Matches($orig, [regex]::Escape($m.from))).Count
    if ($cnt -ne 1) {
        'FAIL      invalid ' + $m.id + ': its text occurs ' + $cnt + ' times in ' + $m.fn
        $fails = $fails + 1
        continue
    }
    $vTotal = $vTotal + 1
    $mut = $orig.Replace($m.from, $m.to)
    $status = 'survived'
    try {
        . ([scriptblock]::Create($mut))
        $script:vverbose = $false
        [void](Test-ValveBehaviour)
        $script:vverbose = $true
        if ($script:vfails -gt 0) { $status = 'killed' }
    }
    catch {
        $script:vverbose = $true
        $status = 'error'
    }
    . ([scriptblock]::Create($orig))
    if ($status -ceq 'killed') {
        $vKilled = $vKilled + 1
        '  killed    ' + $m.id + '  ' + $m.what
    } else {
        'FAIL      ' + $status + ' ' + $m.id + '  ' + $m.what
        $fails = $fails + 1
    }
}
$script:vverbose = $false
[void](Test-ValveBehaviour)
$vRestore = $script:vfails
$script:vverbose = $true
if ($vRestore -ne 0) { 'FAIL  (D) after the policy mutants the originals do not hold (' + $vRestore + ' fail)'; $fails = $fails + 1 }
else { '  ok    (D) the originals are restored after the policy mutants' }
'policy mutants: ' + $vKilled + ' killed of ' + $vTotal
$script:headBackend = ''
$script:headPlcValvePolicy = ''

# The pin on the arm sequence (docs/HEAD-BACKEND.md section 4.2, steps 7 and 9; docs/SAFETY-RESIDUALS.md steps S14 and S11c): the text of the sequence must
# read the resolved policy, then send ARM, then call the readback. The function returns the problems it finds in a text. Since step S11c Invoke-HeadPlcArm is
# written, so the pin is live: the policy is read in step 1 (Get-HeadPlcArmPreconditions), so the text it is run on is that function's, then the sequence's.
function Get-ArmValvePinProblems([string]$armText) {
    $problems = @()
    $iPol = $armText.IndexOf('Get-HeadPlcResolvedValvePolicy', [System.StringComparison]::Ordinal)
    $iRead = $armText.IndexOf('Test-HeadPlcValvePolicyReadback', [System.StringComparison]::Ordinal)
    if ($iPol -lt 0) { $problems += 'Invoke-HeadPlcArm never reads the resolved policy (Get-HeadPlcResolvedValvePolicy), so no CFG word comes from the config' }
    if ($iRead -lt 0) { $problems += 'Invoke-HeadPlcArm never calls Test-HeadPlcValvePolicyReadback, so no policy is read back after ARM' }
    if (($iPol -ge 0) -and ($iRead -ge 0)) {
        $mid = ''
        if ($iRead -gt $iPol) { $mid = $armText.Substring($iPol, $iRead - $iPol) }
        if (($iRead -lt $iPol) -or (-not [regex]::IsMatch($mid, '\bARM\b'))) { $problems += 'the policy must be read, then ARM sent, then the readback called, in that order' }
    }
    return $problems
}
# The stronger half of the live pin, on the parse tree of Invoke-HeadPlcArm itself: the plain-text pin above is satisfied by the word ARM in a comment, and
# by a name in a comment, so this one looks at commands only. Step 1 is called first; ARM is submitted as a command (op = 'ARM'); the readback is called
# after it; and after the readback a failure fires the stop leg and refuses with valve_policy_mismatch.
function Get-ArmLivePinProblems([string]$armText) {
    $problems = @()
    $tk = $null
    $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($armText, [ref]$tk, [ref]$er)
    $cmds = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))
    $iPre = -1
    $iArm = -1
    $iRead = -1
    $iFire = -1
    $iMis = -1
    foreach ($c in $cmds) {
        $n = [string]$c.GetCommandName()
        $o = [int]$c.Extent.StartOffset
        if (($n -ceq 'Get-HeadPlcArmPreconditions') -and ($iPre -lt 0)) { $iPre = $o }
        if (($n -ceq 'Submit-HeadPlcArmOp') -and ($c.Extent.Text -match "op = 'ARM'") -and ($iArm -lt 0)) { $iArm = $o }
        if (($n -ceq 'Test-HeadPlcValvePolicyReadback') -and ($iRead -lt 0)) { $iRead = $o }
        # Combined review fix (r1 item 8): the stop for a failed read-back is fired by Complete-HeadPlcArmFailure, which keeps the fire's result for the sentence.
        if (($n -ceq 'Complete-HeadPlcArmFailure') -and ($c.Extent.Text -match 'arm_readback') -and ($c.Extent.Text -match 'valve_policy_mismatch')) { $iFire = $o }
        if (($n -ceq 'New-HeadPlcArmResult') -and ($c.Extent.Text -match 'valve_policy_mismatch')) { $iMis = $o }
    }
    if ($iPre -lt 0) { $problems += 'Invoke-HeadPlcArm never calls Get-HeadPlcArmPreconditions, which reads the resolved valve policy' }
    if ($iArm -lt 0) { $problems += 'Invoke-HeadPlcArm never submits ARM as a command' }
    if ($iRead -lt 0) { $problems += 'Invoke-HeadPlcArm never calls Test-HeadPlcValvePolicyReadback as a command' }
    if (($iPre -ge 0) -and ($iArm -ge 0) -and ($iRead -ge 0) -and (($iPre -gt $iArm) -or ($iArm -gt $iRead))) { $problems += 'the order must be step 1, then the ARM submit, then the readback' }
    if (($iRead -ge 0) -and (($iFire -lt $iRead) -or ($iMis -lt $iRead))) { $problems += 'a readback that fails must fire the stop leg and refuse valve_policy_mismatch, after the readback call' }
    return $problems
}
try {
    $goodArm = "function Invoke-HeadPlcArm {`n  `$vp = Get-HeadPlcResolvedValvePolicy`n  # send the config, then ARM`n  Submit-HeadPlcLine 'REQ op=ARM'`n  `$rb = Test-HeadPlcValvePolicyReadback `$hl 'hold' 0`n}"
    $noRead = "function Invoke-HeadPlcArm {`n  `$vp = Get-HeadPlcResolvedValvePolicy`n  Submit-HeadPlcLine 'REQ op=ARM'`n}"
    $noPol = "function Invoke-HeadPlcArm {`n  Submit-HeadPlcLine 'REQ op=ARM'`n  `$rb = Test-HeadPlcValvePolicyReadback `$hl 'hold' 0`n}"
    $readFirst = "function Invoke-HeadPlcArm {`n  `$vp = Get-HeadPlcResolvedValvePolicy`n  `$rb = Test-HeadPlcValvePolicyReadback `$hl 'hold' 0`n  Submit-HeadPlcLine 'REQ op=ARM'`n}"
    $polAfter = "function Invoke-HeadPlcArm {`n  Submit-HeadPlcLine 'REQ op=ARM'`n  `$rb = Test-HeadPlcValvePolicyReadback `$hl 'hold' 0`n  `$vp = Get-HeadPlcResolvedValvePolicy`n}"
    $noArm = "function Invoke-HeadPlcArm {`n  `$vp = Get-HeadPlcResolvedValvePolicy`n  `$rb = Test-HeadPlcValvePolicyReadback `$hl 'hold' 0`n}"
    Check (@(Get-ArmValvePinProblems $goodArm).Count -eq 0) '(D) pin: a sequence that reads the policy, sends ARM, then calls the readback passes the pin'
    Check (@(Get-ArmValvePinProblems $noRead).Count -ge 1) '(D) pin: a sequence with no readback call is caught'
    Check (@(Get-ArmValvePinProblems $noPol).Count -ge 1) '(D) pin: a sequence that never reads the resolved policy is caught'
    Check (@(Get-ArmValvePinProblems $readFirst).Count -ge 1) '(D) pin: a readback before ARM is caught'
    Check (@(Get-ArmValvePinProblems $polAfter).Count -ge 1) '(D) pin: a policy read after the readback is caught'
    Check (@(Get-ArmValvePinProblems $noArm).Count -ge 1) '(D) pin: a sequence with no ARM between the policy and the readback is caught'
    $armText = ''
    $preText = ''
    try { $armText = Get-FnTextAny 'Invoke-HeadPlcArm' } catch { $armText = '' }
    try { $preText = Get-FnTextAny 'Get-HeadPlcArmPreconditions' } catch { $preText = '' }
    # Step S11c: the pin is live. A missing Invoke-HeadPlcArm or step 1 is a failure, not a note.
    Check (($armText.Length -gt 0) -and ($preText.Length -gt 0)) '(D) Invoke-HeadPlcArm and Get-HeadPlcArmPreconditions are written, so the pin on the arm sequence is live'
    if (($armText.Length -gt 0) -and ($preText.Length -gt 0)) {
        $armProblems = @(Get-ArmValvePinProblems ($preText + "`n" + $armText))
        Check ($armProblems.Count -eq 0) ('(D) the arm sequence reads the policy (step 1), sends ARM and calls the readback, in that order' + $(if ($armProblems.Count -gt 0) { ': ' + ($armProblems -join '; ') } else { '' }))
        $liveProblems = @(Get-ArmLivePinProblems $armText)
        Check ($liveProblems.Count -eq 0) ('(D) Invoke-HeadPlcArm, by its commands: step 1, the ARM submit, the readback, then a stop and valve_policy_mismatch on a failure' + $(if ($liveProblems.Count -gt 0) { ': ' + ($liveProblems -join '; ') } else { '' }))
        # The pin can fail on the real text: each of these is the real text with one piece taken out.
        $mutPin = @(
            @('step 1 is not called', "`$pre = Get-HeadPlcArmPreconditions", "`$pre = `$null"),
            @('ARM is not submitted', "Submit-HeadPlcArmOp @{ op = 'ARM' } `$gen", "`$null"),
            @('the readback is not called', "`$rb = Test-HeadPlcValvePolicyReadback `$hl", "`$rb = Test-HeadPlcValvePolicyReadbackNot `$hl"),
            @('the mismatch does not fire the stop', "return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult `$false 'valve_policy_mismatch' ([string]`$rb.why)) 'arm_readback')", "return (New-HeadPlcArmResult `$false 'valve_policy_mismatch' ([string]`$rb.why))"),
            @('the mismatch does not refuse', "(New-HeadPlcArmResult `$false 'valve_policy_mismatch'", "(New-HeadPlcArmResult `$false 'head_plc_not_armed'")
        )
        foreach ($mp in $mutPin) {
            $occ = ([regex]::Matches($armText, [regex]::Escape([string]$mp[1]))).Count
            if ($occ -ne 1) { 'FAIL  (D) live pin mutant "' + $mp[0] + '": the anchor occurs ' + $occ + ' times'; $fails = $fails + 1; continue }
            $mt = $armText.Replace([string]$mp[1], [string]$mp[2])
            $mpProblems = @(Get-ArmLivePinProblems $mt)
            Check ($mpProblems.Count -ge 1) ('(D) live pin: the real text with "' + $mp[0] + '" is caught')
        }
    }
} catch { 'FAIL  (D) the pin checks threw: ' + $_.Exception.Message; $fails = $fails + 1 }

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
