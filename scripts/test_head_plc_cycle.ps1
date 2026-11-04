# Step S12 (docs/HEAD-BACKEND.md sections 8.1, 8.2 and 10): the cycle under the head PLC, the part of the row that this step writes. Not a
# safety function. It is PARTIAL: the model-clock half of the row (the fake sidecar on machine_sim's model clock, the count mirror into its
# lift model, tickets read by wait_z, and the cycle cases of section 9.3) is NOT written here, and docs/SAFETY-RESIDUALS.md (step S12) says so.
#
# WARNING: the standing residuals of docs/SAFETY-RESIDUALS.md hold. The E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit;
# racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief. The checks here are host software. They
# stop a run from starting or going on. They do not stop a device, and they are not a measurement.
#
# What it checks, with the stubs named:
#   (A) static, on the text of cycle.ps1 and headplc.ps1: Resolve-RunRefusal maps a refusal's code before the text patterns and before the
#       head_needs_reset branch; cycle.ps1 names no function that headplc.ps1 defines (the isolation rule of section 9.4); the nozzle count
#       and the parked pair of headplc.ps1 are the ones cycle.ps1 copies.
#   (B) by value, Get-RunFaultForRefusalCode: each code of section 8.1 maps to its run fault, and every name it returns is on
#       Get-RunFaultCodes' list (the list the page is checked against).
#   (C) by value, Get-HeadNozzleMax, Get-RunPlanHeadParked and Test-RunPlanUnderPlc: 12 under vendor-udp and none under no backend, 8 and 5, 7
#       under plc-sim, plc-bench and refused alike (the house test), and the parked pair is equal to headplc.ps1's $script:HeadPlcParkedNozzles.
#   (D) by value, Get-RunPlanHeadProblem with Get-HeadBoardProblem and Get-BoardPortProblem stubbed: under plc it returns the board's answer and
#       calls no port check; a failure to read it is a problem, never a pass; under refused it sends nothing and answers a refusal text.
#   (E) mutants, each in a child scope: the link line of Get-RunFaultForRefusalCode and the plc branch of Get-RunPlanHeadProblem are each
#       shown to be caught by the check that exists for them. A mutant that survives fails the test.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_cycle.ps1
# Windows PowerShell 5.1 is not checked by running here; the code is written to its rules (no ternary, no null-conditional, no pipeline chains).

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$cyclePath = Join-Path $Root 'cycle.ps1'
$headPath = Join-Path $Root 'headplc.ps1'
$cycleText = [System.IO.File]::ReadAllText($cyclePath)
$headText = [System.IO.File]::ReadAllText($headPath)

# The functions under test, taken from cycle.ps1 by the loader (the real code, not a copy).
$fnNames = @('Get-RunFaultForRefusalCode', 'Get-HeadNozzleMax', 'Get-RunPlanHeadParked', 'Test-RunPlanUnderPlc', 'Get-RunPlanHeadProblem', 'Get-RunFaultCodes', 'Get-RunPlanCodes')
$fnText = Get-ServerFunctionText $srv $fnNames
. ([scriptblock]::Create($fnText))

# The stubs. Get-HeadBoardProblem is the board's own answer under plc (webui-server.ps1), and Get-BoardPortProblem is the vendor path's port check;
# the counters show which one a call reached. Get-MonoMs is the server's clock.
$script:boardCalls = 0
$script:boardAnswer = 'head_plc_link_down: stub answer'
$script:boardThrows = $false
$script:portCalls = 0
function Get-HeadBoardProblem {
    $script:boardCalls = $script:boardCalls + 1
    if ($script:boardThrows) { throw 'stub failure' }
    return [string]$script:boardAnswer
}
function Get-BoardPortProblem([string]$ip) { $script:portCalls = $script:portCalls + 1; return '' }
function Get-MonoMs { return [double]1000 }

# ============ (A) static ============
try {
    $resolveText = Get-ServerFunctionText $srv @('Resolve-RunRefusal')
    $iCode = $resolveText.IndexOf('Get-RunFaultForRefusalCode $code')
    # The branch itself, not the word: the word also stands in the comment above the mapping.
    $iHeadNeeds = $resolveText.IndexOf('elseif ([bool]$machineState.head_needs_reset)')
    $iZmcRefused = $resolveText.IndexOf("'ZMC refused*'")
    Check (($iCode -gt 0) -and ($iCode -lt $iHeadNeeds) -and ($iCode -lt $iZmcRefused)) '(A) Resolve-RunRefusal maps the code before the text patterns and before the head_needs_reset branch'
    Check ($resolveText.IndexOf("if (`$code -ceq 'gantry_token') { `$fc = 'op_refused' }") -lt 0) '(A) the old gantry_token line that mapped to op_refused is gone'

    $names = @()
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($headPath, [ref]$tk, [ref]$er)
    foreach ($f in @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) { $names += [string]$f.Name }
    $named = @($names | Where-Object { $cycleText -match ('(?i)\b' + [regex]::Escape($_) + '\b') })
    Check ($named.Count -eq 0) ('(A) cycle.ps1 names no function headplc.ps1 defines (the isolation rule; ' + $names.Count + ' names checked; hits: ' + ($named -join ', ') + ')')

    $hpPark = [regex]::Match($headText, '\$script:HeadPlcParkedNozzles\s*=\s*@\(\s*5\s*,\s*7\s*\)')
    Check $hpPark.Success '(A) headplc.ps1 still defines the parked pair as @(5, 7), which Get-RunPlanHeadParked copies'
} catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (B) Get-RunFaultForRefusalCode ============
$codeCases = @(
    @('gantry_token', 'gantry_token'),
    @('head_plc_link_down', 'head_plc_link'),
    @('head_plc_contract', 'head_plc_link'),
    @('head_plc_stop_leg_down', 'head_plc_link'),
    @('head_plc_reconnect_busy', 'head_plc_link'),
    @('head_plc_fault', 'head_plc_fault'),
    @('head_plc_pulse_engine', 'head_plc_fault'),
    @('head_plc_watchdog', 'head_plc_fault'),
    @('head_plc_nak_busy', 'head_plc_refused'),
    @('head_plc_no_blow', 'head_plc_refused'),
    @('head_plc_hb_not_reaching', 'head_plc_refused'),
    @('head_plc_link_downx', 'head_plc_refused'),
    @('op_refused', ''),
    @('zmc_move_refused', ''),
    @('', '')
)
$faultList = @((Get-RunFaultCodes).faults)
foreach ($c in $codeCases) {
    $got = Get-RunFaultForRefusalCode ([string]$c[0])
    Check ($got -ceq [string]$c[1]) ("(B) code '" + $c[0] + "' maps to '" + $c[1] + "' (got '" + $got + "')")
}
foreach ($n in @('gantry_token', 'head_plc_link', 'head_plc_refused', 'head_plc_fault')) {
    Check ($faultList -contains $n) ("(B) the run fault '" + $n + "' is on Get-RunFaultCodes' list")
}

# ============ (C) the head's count, its parked pair and the facts' PLC flag ============
$script:headBackend = ''
Check ((Get-HeadNozzleMax) -eq 12) '(C) Get-HeadNozzleMax is 12 with no backend'
$script:headBackend = 'vendor-udp'
Check ((Get-HeadNozzleMax) -eq 12) '(C) Get-HeadNozzleMax is 12 under vendor-udp'
foreach ($b in @('plc-sim', 'plc-bench', 'plc-t13', 'refused')) {
    $script:headBackend = $b
    Check ((Get-HeadNozzleMax) -eq 8) ("(C) Get-HeadNozzleMax is 8 under " + $b)
}
$script:headBackend = ''
Check (@(Get-RunPlanHeadParked).Count -eq 0) '(C) no parked nozzles with no backend'
$script:headBackend = 'vendor-udp'
Check (@(Get-RunPlanHeadParked).Count -eq 0) '(C) no parked nozzles under vendor-udp'
$script:headBackend = 'plc-sim'
$parkedNow = @(Get-RunPlanHeadParked)
Check (($parkedNow.Count -eq 2) -and ($parkedNow[0] -eq 5) -and ($parkedNow[1] -eq 7)) '(C) the parked pair under plc-sim is 5 and 7 (decision 17, option A, pending)'
Check (-not (Test-RunPlanUnderPlc $null)) '(C) Test-RunPlanUnderPlc is false for no facts'
Check (-not (Test-RunPlanUnderPlc @{})) '(C) ... and false for facts with no head_backend (every older fixture)'
Check (-not (Test-RunPlanUnderPlc @{ head_backend = 'vendor-udp' })) '(C) ... and false under vendor-udp'
Check (-not (Test-RunPlanUnderPlc @{ head_backend = '' })) '(C) ... and false for an empty name'
Check (Test-RunPlanUnderPlc @{ head_backend = 'plc-sim' }) '(C) ... and true for plc-sim'
$script:headBackend = ''

# ============ (D) Get-RunPlanHeadProblem ============
$script:headBackend = 'plc-sim'
$script:boardCalls = 0; $script:portCalls = 0; $script:boardThrows = $false
$script:boardAnswer = 'head_plc_link_down: the head PLC link is down (no fresh status)'
$pa = [string](Get-RunPlanHeadProblem)
Check ($pa -ceq 'head_plc_link_down: the head PLC link is down (no fresh status)') '(D) under plc the head problem is the board answer, as given'
Check (($script:boardCalls -eq 1) -and ($script:portCalls -eq 0)) '(D) under plc it asks the board answer once and calls no port check (nothing is sent)'
$script:boardAnswer = ''
Check ([string](Get-RunPlanHeadProblem) -eq '') '(D) under plc an empty answer is no problem'
$script:boardThrows = $true
$pb = [string](Get-RunPlanHeadProblem)
Check ($pb.StartsWith('the head PLC link problem could not be read')) '(D) a failure to read the answer is a problem, never a pass'
$script:boardThrows = $false
$script:headBackend = 'refused'
$script:boardCalls = 0; $script:portCalls = 0
$pr = [string](Get-RunPlanHeadProblem)
Check ($pr.StartsWith('head_backend_refused:')) '(D) under refused the problem is a refusal text, not the vendor ping'
Check (($script:boardCalls -eq 0) -and ($script:portCalls -eq 0)) '(D) under refused it calls neither the board answer nor the port check'
$script:headBackend = ''

# ============ (E) mutants: each must be caught by the check that exists for it ============
$mutTotal = 0
$mutKilled = 0
# A mutant is a copy of one function with one line changed. The probe (a check of its own) must pass on the unchanged function and must fail on
# the copy; a mutant the probe still passes on survives, and a probe that fails on the unchanged function is itself a failure.
function Test-Mutant([string]$label, [string]$fnName, [string]$from, [string]$to, [scriptblock]$probe) {
    $script:mutTotal = $script:mutTotal + 1
    $orig = Get-ServerFunctionText $srv @($fnName)
    if ($orig.IndexOf($from) -lt 0) { 'FAIL  (E) mutant ' + $label + ': its source text is not in ' + $fnName; $script:fails = $script:fails + 1; return }
    $mut = $orig.Replace($from, $to)
    $origHeld = & { . ([scriptblock]::Create($orig)); [bool](& $probe) }
    if (-not $origHeld) { 'FAIL  (E) mutant ' + $label + ': the probe fails on the unchanged ' + $fnName; $script:fails = $script:fails + 1; return }
    $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $probe) }
    if (-not $mutHeld) { '  ok    (E) mutant ' + $label + ' is killed'; $script:mutKilled = $script:mutKilled + 1 }
    else { 'FAIL  (E) mutant ' + $label + ' survives: its check passed on the mutated code'; $script:fails = $script:fails + 1 }
}
Test-Mutant 'link-line' 'Get-RunFaultForRefusalCode' "return 'head_plc_link' }" "return 'head_plc_refused' }" { (Get-RunFaultForRefusalCode 'head_plc_link_down') -ceq 'head_plc_link' }
Test-Mutant 'gantry-token-line' 'Get-RunFaultForRefusalCode' "if (`$code -ceq 'gantry_token') { return 'gantry_token' }" "" { (Get-RunFaultForRefusalCode 'gantry_token') -ceq 'gantry_token' }
Test-Mutant 'plc-branch' 'Get-RunPlanHeadProblem' "if ([string]`$script:headBackend -and [string]`$script:headBackend -cne 'vendor-udp') {" "if (`$false) {" { $script:headBackend = 'plc-sim'; $script:boardAnswer = 'head_plc_link_down: stub answer'; ([string](Get-RunPlanHeadProblem)) -ceq 'head_plc_link_down: stub answer' }
Test-Mutant 'count-8' 'Get-HeadNozzleMax' "return 8 }" "return 12 }" { $script:headBackend = 'plc-sim'; (Get-HeadNozzleMax) -eq 8 }
$script:headBackend = ''
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
