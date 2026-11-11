# Step S13 (docs/HEAD-BACKEND.md sections 3.5 and 3.6; docs/SAFETY-RESIDUALS.md, step S13; pending decision 14): the upper lamp and the blow
# routes under a head-PLC backend, and test-leds.ps1. Nothing here sends to any machine address: the functions are loaded from their files by
# their syntax trees, and the board sends are stubs of this test that record the frame and send nothing. test-leds.ps1 is never run as a script:
# its decision function is loaded by its syntax tree, and the script is dot-sourced only with -Target none, which sends nothing whatever the
# script's own guard does.
#
#   (1) Set-Lamp: under each of plc-sim, plc-bench, plc-t13, plc-machine and refused the head part of a target (upper, top, the head half of both)
#       is refused with the code lamp_no_driver, for an OFF as well as an ON, before the head's port is asked and with no frame to the head and no
#       change to the lamp's state. The lower part is unchanged (10190q or 10190k to the gantry, its own port check). For both the gantry half is
#       sent first and the refusal comes after it and says so. A STOP still refuses an ON first. Under vendor-udp and with no backend set the
#       function sends what it sent before: the head frame first, the gantry frame second, the same port checks, no code.
#   (2) The two blow routes (/api/head/valve with type=blow and /api/head/all-valves with action=blow_off): under a head-PLC backend they answer
#       head_plc_no_blow with the section 3.5 text and ask nothing else; under vendor-udp they answer the vendor line, with no code.
#   (3) test-leds.ps1: Get-LedHeadSkipReason answers '' for no file and for a valid vendor-udp file, the plc line for a plc backend, and the
#       fail-closed line for a file that is unreadable, not JSON, not an object, or any other shape; the script's statements run only behind the
#       dot-source guard; the head send sits behind the skip test.
#   (4) A mutant for each check that a one-line edit of the code can defeat: the text is edited and the checks must fail.
#   (5) Re-review of fix chain 2, group server (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, server", report item 5): Get-LedHeadSkipReason is the THIRD
#       reader of the shared table of sample files, scripts/fixtures/head_backend_samples.json, next to the server's Resolve-HeadBackend (scripts/test_head_backend_resolve.ps1, section
#       12) and camera_service.py (head-plc/host/test_head_camera_lamp.py). The function must answer an empty string (the vendor board) on exactly the rows that say vendor: true, so a file
#       that the server refuses never reads as vendor in the script. The script's text-level filter is a copy of the server's Test-HeadStrictObjectText, and the body of the copy is compared
#       with the body in headplc.ps1. There is no deliberate exception among the rows; the one case that is not a row (an absent file) is pinned against webui-server.ps1. The mutants of
#       this part are checked against the table alone (or, for a change of message text, against the comparison of the two bodies alone), so each shows that the new check is what kills it.
#
# WARNING A green run says that the host code does what it intends against these stubs. A lamp is not a safety device, a refusal is a host check,
# and nothing here proves a lamp, a board or a datagram. Under a head PLC the upper lamp is dark (pending decision 14, G3), and a vision
# measurement taken that way is not one taken lit. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven.
#
#   pwsh -NoProfile -File scripts/test_head_plc_lamp.ps1                                   (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_lamp.ps1   (the machine PC)
param([string]$Server = '', [string]$Leds = '')
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }
if ([string]::IsNullOrEmpty($Leds)) { $Leds = Join-Path $Root 'test-leds.ps1' }

$script:fails = 0
$script:total = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}
function Read-Tree([string]$path) {
    $tk = $null
    $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $n = 0
    if ($null -ne $er) { $n = @($er).Count }
    return [pscustomobject]@{ Tree = $tree; Errors = $n }
}
function Get-TopFnText($tree, [string]$name) {
    $hits = @($tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $name) })
    if ($hits.Count -ne 1) { return '' }
    return [string]$hits[0].Extent.Text
}
function Get-Once([string]$text, [string]$needle) {
    return (($text.Length - $text.Replace($needle, '').Length) / [Math]::Max(1, $needle.Length))
}

$srvParsed = Read-Tree $Server
$ledsParsed = Read-Tree $Leds
Check (($srvParsed.Errors -eq 0) -and ($ledsParsed.Errors -eq 0)) '(0) webui-server.ps1 and test-leds.ps1 parse with no error'
$setLampText = Get-TopFnText $srvParsed.Tree 'Set-Lamp'
$newRefText = Get-TopFnText $srvParsed.Tree 'New-ActuatorRefusal'
$blowRefText = Get-TopFnText $srvParsed.Tree 'New-HeadPlcBlowRouteRefusal'
$ledFnText = Get-TopFnText $ledsParsed.Tree 'Get-LedHeadSkipReason'
Check (($setLampText -ne '') -and ($newRefText -ne '') -and ($blowRefText -ne '') -and ($ledFnText -ne '')) '(0) Set-Lamp, New-ActuatorRefusal, New-HeadPlcBlowRouteRefusal and Get-LedHeadSkipReason are each defined once'

# ---- (1) Set-Lamp ----
$HeadIp = '192.0.2.2'
$GantryIp = '192.0.2.1'
$machineState = @{ lights = @{ upper = $false; lower = $false } }
$script:headFrames = New-Object System.Collections.ArrayList
$script:gantryFrames = New-Object System.Collections.ArrayList
$script:portAsked = New-Object System.Collections.ArrayList
$script:portProblems = @{}
$script:stopRefusal = $null
$script:headBackend = ''
function Send-Head-Udp([string]$cmd) { [void]$script:headFrames.Add($cmd); return $true }
function Send-Gantry-Udp([string]$cmd) { [void]$script:gantryFrames.Add($cmd); return $true }
function Get-BoardPortProblem([string]$ip) {
    [void]$script:portAsked.Add($ip)
    if ($script:portProblems.ContainsKey($ip)) { return [string]$script:portProblems[$ip] }
    return ''
}
function Get-StopRefusal { return $script:stopRefusal }

# One run of the lamp cases against a given text of Set-Lamp. Returns the names of the cases that failed.
function Invoke-LampCases([string]$lampText) {
    $bad = New-Object System.Collections.ArrayList
    . ([scriptblock]::Create($newRefText))
    . ([scriptblock]::Create($lampText))
    $plcKinds = @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused')
    $vendorKinds = @('', 'vendor-udp')
    $run = {
        param([string]$backend, [string]$cam, [bool]$on, [hashtable]$ports, $stop, [bool]$upperWas)
        $script:headBackend = $backend
        $script:headFrames.Clear(); $script:gantryFrames.Clear(); $script:portAsked.Clear()
        $script:portProblems = $ports
        $script:stopRefusal = $stop
        $machineState.lights.upper = $upperWas
        $machineState.lights.lower = $false
        $r = Set-Lamp $cam $on
        return [pscustomobject]@{ r = $r; head = (@($script:headFrames.ToArray()) -join ','); gantry = (@($script:gantryFrames.ToArray()) -join ','); asked = (@($script:portAsked.ToArray()) -join ','); upper = [bool]$machineState.lights.upper; lower = [bool]$machineState.lights.lower }
    }
    foreach ($b in $vendorKinds) {
        $n = 'backend [' + $b + ']'
        $o = & $run $b 'upper' $true @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.head -ceq '1025q') -and ($o.gantry -ceq '') -and ($o.asked -ceq $HeadIp) -and $o.upper)) { [void]$bad.Add($n + ': upper on sends 1025q to the head, asks the head port, no code') }
        $o = & $run $b 'top' $false @{} $null $true
        if (-not (($null -eq $o.r) -and ($o.head -ceq '1025k') -and (-not $o.upper))) { [void]$bad.Add($n + ': top off sends 1025k') }
        $o = & $run $b 'lower' $true @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.head -ceq '') -and ($o.gantry -ceq '10190q') -and ($o.asked -ceq $GantryIp) -and $o.lower)) { [void]$bad.Add($n + ': lower on sends 10190q to the gantry') }
        $o = & $run $b 'both' $true @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.head -ceq '1025q') -and ($o.gantry -ceq '10190q') -and ($o.asked -ceq ($HeadIp + ',' + $GantryIp)) -and $o.upper -and $o.lower)) { [void]$bad.Add($n + ': both on sends the head frame and the gantry frame, head port first') }
        $o = & $run $b 'upper' $true @{ $HeadIp = 'port 2000 is down' } $null $false
        if (-not (([string]$o.r.text -clike 'Camera lamp command not delivered:*') -and ([string]$o.r.code -ceq '') -and ($o.head -ceq '') -and (-not $o.upper))) { [void]$bad.Add($n + ': a head port that is down refuses with the vendor text and no code') }
        $o = & $run $b 'xyz' $true @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.head -ceq '') -and ($o.gantry -ceq ''))) { [void]$bad.Add($n + ': an unknown name sends nothing and is not refused') }
    }
    foreach ($b in $plcKinds) {
        $n = 'backend ' + $b
        foreach ($cam in @('upper', 'top')) {
            foreach ($on in @($true, $false)) {
                $o = & $run $b $cam $on @{} $null $true
                $okText = ([string]$o.r.text -clike 'Upper lamp has no driver:*') -and ([string]$o.r.text -clike '*The lamp was not switched.')
                if (-not (($null -ne $o.r) -and ([string]$o.r.code -ceq 'lamp_no_driver') -and $okText -and ($o.head -ceq '') -and ($o.gantry -ceq '') -and ($o.asked -ceq '') -and $o.upper)) {
                    [void]$bad.Add($n + ': ' + $cam + ' ' + $on + ' is refused lamp_no_driver, asks no port, sends nothing and leaves the state')
                }
            }
        }
        foreach ($cam in @('lower', 'bottom')) {
            $o = & $run $b $cam $true @{} $null $false
            if (-not (($null -eq $o.r) -and ($o.head -ceq '') -and ($o.gantry -ceq '10190q') -and ($o.asked -ceq $GantryIp) -and $o.lower)) { [void]$bad.Add($n + ': ' + $cam + ' on is unchanged: 10190q to the gantry only') }
        }
        $o = & $run $b 'bottom' $false @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.gantry -ceq '10190k'))) { [void]$bad.Add($n + ': bottom off sends 10190k') }
        $o = & $run $b 'both' $true @{} $null $false
        if (-not (($null -ne $o.r) -and ([string]$o.r.code -ceq 'lamp_no_driver') -and ([string]$o.r.text -clike '*The lower lamp''s command was sent.') -and ($o.head -ceq '') -and ($o.gantry -ceq '10190q') -and ($o.asked -ceq $GantryIp) -and $o.lower -and (-not $o.upper))) {
            [void]$bad.Add($n + ': both on sends the gantry frame only, asks only the gantry port, and answers lamp_no_driver saying the lower lamp was sent')
        }
        $o = & $run $b 'both' $false @{} $null $true
        if (-not (($null -ne $o.r) -and ([string]$o.r.code -ceq 'lamp_no_driver') -and ($o.head -ceq '') -and ($o.gantry -ceq '10190k') -and $o.upper)) { [void]$bad.Add($n + ': both off sends 10190k only and answers lamp_no_driver') }
        $o = & $run $b 'both' $true @{ $GantryIp = 'port 1000 is down' } $null $false
        if (-not (($null -ne $o.r) -and ([string]$o.r.text -clike 'Camera lamp command not delivered:*') -and ([string]$o.r.code -ceq '') -and ($o.head -ceq '') -and ($o.gantry -ceq ''))) { [void]$bad.Add($n + ': both with the gantry port down is refused for the port, and nothing is sent') }
        $o = & $run $b 'upper' $true @{ $HeadIp = 'port 2000 is down' } $null $false
        if (-not (([string]$o.r.code -ceq 'lamp_no_driver') -and ($o.asked -ceq ''))) { [void]$bad.Add($n + ': the head port is never asked, so a down port does not change the answer') }
        $o = & $run $b 'xyz' $true @{} $null $false
        if (-not (($null -eq $o.r) -and ($o.head -ceq '') -and ($o.gantry -ceq ''))) { [void]$bad.Add($n + ': an unknown name sends nothing and is not refused') }
        $stop = @{ text = 'A STOP halted the machine until ARM'; code = 'stop_halted' }
        $o = & $run $b 'upper' $true @{} $stop $false
        if (-not (([string]$o.r.code -ceq 'stop_halted') -and ($o.head -ceq '') -and ($o.gantry -ceq ''))) { [void]$bad.Add($n + ': a STOP still refuses an ON first, with its own code') }
        $o = & $run $b 'upper' $false @{} $stop $true
        if (-not ([string]$o.r.code -ceq 'lamp_no_driver')) { [void]$bad.Add($n + ': an OFF is not refused by a STOP, so it reaches the no-driver refusal') }
    }
    return @($bad.ToArray())
}

$bad = @(Invoke-LampCases $setLampText)
Check ($bad.Count -eq 0) '(1) Set-Lamp: the lamp cases hold under every backend' ($bad -join '; ')
$iNo = $setLampText.IndexOf('lamp_no_driver')
$iPort = $setLampText.IndexOf('Get-BoardPortProblem $HeadIp')
Check (($iNo -ge 0) -and ($iPort -gt $iNo)) '(1) the no-driver refusal comes before the head port is asked, in the text of Set-Lamp'
Check ((Get-Once $setLampText '$cmd = $(if ($on) { "1025q" } else { "1025k" })') -eq 1 -and (Get-Once $setLampText 'if (-not (Send-Head-Udp $cmd))') -eq 1) '(1) the vendor head lines of Set-Lamp are in the text once, unedited'
Check (($setLampText.Contains("-cne 'vendor-udp'")) -and ($setLampText.Contains('[string]$script:headBackend'))) '(1) the test is the house test: a non-empty backend that is not vendor-udp, case-sensitive'

# ---- (2) the two blow routes ----
function Get-RouteBody([string]$path) {
    $n = $srvParsed.Tree.FindAll({ param($x) ($x -is [System.Management.Automation.Language.IfStatementAst]) -and ($x.Clauses[0].Item1.Extent.Text -ceq ('$urlPath -eq "' + $path + '"')) }, $true) | Select-Object -First 1
    if ($null -eq $n) { return '' }
    $t = [string]$n.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
$valveBody = Get-RouteBody '/api/head/valve'
$allBody = Get-RouteBody '/api/head/all-valves'
Check (($valveBody -ne '') -and ($allBody -ne '')) '(2) the two routes are found in webui-server.ps1'
$script:refusals = New-Object System.Collections.ArrayList
$script:otherCalls = New-Object System.Collections.ArrayList
function Send-Refusal([string]$msg, [string]$code = '', $extra = $null) { [void]$script:refusals.Add(@{ text = $msg; code = $code }) }
function Send-Json($o, $depth = 0) { [void]$script:otherCalls.Add('Send-Json') }
function Set-NozzleVacuum([int]$n, [bool]$on) { [void]$script:otherCalls.Add('Set-NozzleVacuum'); return $null }
function Get-HeadOutputGate { [void]$script:otherCalls.Add('Get-HeadOutputGate'); return $null }
function Invoke-BlowRoute([string]$body, [string]$newRefFnText, [string]$backend, [hashtable]$query) {
    $script:headBackend = $backend
    $script:refusals.Clear()
    $script:otherCalls.Clear()
    . ([scriptblock]::Create($newRefText))
    . ([scriptblock]::Create($newRefFnText))
    $request = [pscustomobject]@{ QueryString = $query }
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($body)) })
    return [pscustomobject]@{ refusals = @($script:refusals.ToArray()); other = @($script:otherCalls.ToArray()) }
}
function Invoke-BlowCases([string]$vBody, [string]$aBody, [string]$refFn) {
    $bad = New-Object System.Collections.ArrayList
    foreach ($b in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused')) {
        $o = Invoke-BlowRoute $vBody $refFn $b @{ nozzle = '1'; type = 'blow'; state = '1' }
        if (-not ((@($o.refusals).Count -eq 1) -and ($o.refusals[0].code -ceq 'head_plc_no_blow') -and ($o.refusals[0].text -clike 'Head PLC: no blow-off valve is fitted;*') -and (@($o.other).Count -eq 0))) { [void]$bad.Add($b + ': /api/head/valve type=blow answers head_plc_no_blow and asks nothing else') }
        $o = Invoke-BlowRoute $aBody $refFn $b @{ action = 'blow_off' }
        if (-not ((@($o.refusals).Count -eq 1) -and ($o.refusals[0].code -ceq 'head_plc_no_blow') -and (@($o.other).Count -eq 0))) { [void]$bad.Add($b + ': /api/head/all-valves blow_off answers head_plc_no_blow and asks nothing else') }
    }
    foreach ($b in @('', 'vendor-udp')) {
        $o = Invoke-BlowRoute $vBody $refFn $b @{ nozzle = '1'; type = 'blow'; state = '1' }
        if (-not ((@($o.refusals).Count -eq 1) -and ($o.refusals[0].code -ceq '') -and ($o.refusals[0].text -ceq 'Blow valve on/off is not offered (polarity unproven) - use Purge'))) { [void]$bad.Add('[' + $b + ']: the vendor valve route answers the vendor line, with no code') }
        $o = Invoke-BlowRoute $aBody $refFn $b @{ action = 'blow_off' }
        if (-not ((@($o.refusals).Count -eq 1) -and ($o.refusals[0].code -ceq '') -and ($o.refusals[0].text -ceq 'Blow valve on/off is not offered (polarity unproven) - use Purge'))) { [void]$bad.Add('[' + $b + ']: the vendor all-valves route answers the vendor line, with no code') }
    }
    return @($bad.ToArray())
}
$bad = @(Invoke-BlowCases $valveBody $allBody $blowRefText)
Check ($bad.Count -eq 0) '(2) the blow routes: head_plc_no_blow under a PLC backend, the vendor line otherwise' ($bad -join '; ')
Check ($blowRefText.Contains('Head PLC: no blow-off valve is fitted; the blow was not sent. Turn off "blow" for this run.') -and $blowRefText.Contains('"head_plc_no_blow"')) '(2) the refusal text is the section 3.5 English, with the code'
Check ((Get-Once $valveBody 'Blow valve on/off is not offered (polarity unproven) - use Purge') -eq 1 -and (Get-Once $allBody 'Blow valve on/off is not offered (polarity unproven) - use Purge') -eq 1) '(2) the vendor line is in each route once, unedited'

# ---- (3) test-leds.ps1 ----
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('s13lamp_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
function Write-Hb([string]$name, [string]$text) {
    $p = Join-Path $tmp $name
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}
function Invoke-LedCases([string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    . ([scriptblock]::Create($fnText))
    $plcLine = 'head backend is plc: upper lamp skipped'
    $badLine = 'head-backend.json is present but is not a valid vendor-udp file: upper lamp skipped'
    $cases = @(
        @{ n = 'no file'; path = (Join-Path $tmp 'absent.json'); want = '' },
        @{ n = 'vendor-udp'; path = (Write-Hb 'v.json' '{"schema":1,"head":{"backend":"vendor-udp"}}'); want = '' },
        @{ n = 'vendor-udp with a BOM'; path = (Write-Hb 'vb.json' ([string][char]0xFEFF + '{"schema":1,"head":{"backend":"vendor-udp"},"plc":{},"link":{}}')); want = '' },
        @{ n = 'plc-sim'; path = (Write-Hb 'p1.json' '{"schema":1,"head":{"backend":"plc-sim"},"plc":{"host":"127.0.0.1"}}'); want = $plcLine },
        @{ n = 'plc-bench'; path = (Write-Hb 'p2.json' '{"schema":1,"head":{"backend":"plc-bench"}}'); want = $plcLine },
        @{ n = 'plc-t13'; path = (Write-Hb 'p3.json' '{"schema":1,"head":{"backend":"plc-t13"}}'); want = $plcLine },
        @{ n = 'plc-machine'; path = (Write-Hb 'p4.json' '{"schema":1,"head":{"backend":"plc-machine"}}'); want = $plcLine },
        @{ n = 'not JSON'; path = (Write-Hb 'bad1.json' '{not json'); want = $badLine },
        @{ n = 'empty file'; path = (Write-Hb 'bad2.json' ''); want = $badLine },
        @{ n = 'a JSON array'; path = (Write-Hb 'bad3.json' '[1,2]'); want = $badLine },
        @{ n = 'a JSON string'; path = (Write-Hb 'bad4.json' '"vendor-udp"'); want = $badLine },
        @{ n = 'an unknown key'; path = (Write-Hb 'bad5.json' '{"schema":1,"head":{"backend":"vendor-udp"},"extra":1}'); want = $badLine },
        @{ n = 'schema 2'; path = (Write-Hb 'bad6.json' '{"schema":2,"head":{"backend":"vendor-udp"}}'); want = $badLine },
        @{ n = 'schema a string'; path = (Write-Hb 'bad7.json' '{"schema":"1","head":{"backend":"vendor-udp"}}'); want = $badLine },
        @{ n = 'no head'; path = (Write-Hb 'bad8.json' '{"schema":1}'); want = $badLine },
        @{ n = 'head not an object'; path = (Write-Hb 'bad9.json' '{"schema":1,"head":"vendor-udp"}'); want = $badLine },
        @{ n = 'backend not a string'; path = (Write-Hb 'bad10.json' '{"schema":1,"head":{"backend":1}}'); want = $badLine },
        @{ n = 'an unknown backend name'; path = (Write-Hb 'bad11.json' '{"schema":1,"head":{"backend":"serial"}}'); want = $badLine },
        @{ n = 'a different case of vendor-udp'; path = (Write-Hb 'bad12.json' '{"schema":1,"head":{"backend":"Vendor-UDP"}}'); want = $badLine },
        @{ n = 'a directory where a file is expected'; path = $tmp; want = $badLine },
        # Combined review fix, group server (report item g1-25): the name is looked up with its exact case, as the server does. The two rows with two names that differ only in
        # case are GUARDS: ConvertFrom-Json throws on such a document (PowerShell 7 and 5.1), so they were refused before the fix and stay refused.
        @{ n = 'the backend key in another case'; path = (Write-Hb 'bad13.json' '{"schema":1,"head":{"Backend":"vendor-udp"}}'); want = $badLine },
        @{ n = 'two backend keys that differ in case'; path = (Write-Hb 'bad14.json' '{"schema":1,"head":{"backend":"vendor-udp","Backend":"plc-sim"}}'); want = $badLine },
        @{ n = 'two backend keys that differ in case, the plc one first'; path = (Write-Hb 'bad15.json' '{"schema":1,"head":{"Backend":"plc-sim","backend":"vendor-udp"}}'); want = $badLine }
    )
    foreach ($c in $cases) {
        $got = ''
        try { $got = [string](Get-LedHeadSkipReason $c.path) } catch { $got = 'threw: ' + $_.Exception.Message }
        if ($got -cne [string]$c.want) { [void]$bad.Add($c.n + ': got [' + $got + ']') }
    }
    return @($bad.ToArray())
}
# ---- (5) the shared table: functions ----
$SamplesFile = Join-Path $Root 'scripts/fixtures/head_backend_samples.json'
$HeadplcFile = Join-Path $Root 'headplc.ps1'
$smRows = @()
$smLoaded = $false
try {
    $smDoc = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($SamplesFile, (New-Object System.Text.UTF8Encoding($false, $true))))
    $smRows = @($smDoc.samples)
    $smLoaded = (($smDoc.schema -eq 1) -and ($smRows.Count -gt 0))
} catch { $smLoaded = $false }
$script:smFiles = @()
function Get-SampleBytes($row) {
    $hexProp = $row.PSObject.Properties['hex']
    if ($null -ne $hexProp) {
        $h = [string]$hexProp.Value
        $b = New-Object byte[] ([int]($h.Length / 2))
        for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring(2 * $i, 2), 16) }
        return ,$b
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    return ,$enc.GetBytes([string]$row.PSObject.Properties['text'].Value)
}
# The names of the rows the third reader must keep: the rows that read as vendor in the function before the fix although the server refuses them (23), the five rows of the
# soft-hyphen and zero-width class that the fix added, and a few rows that are vendor. Each must be in the table once, with the flag below, so that the table cannot lose the
# rows that matter to this reader and leave the check green.
$smMustBeRefused = @('NaN as a value in link', 'Infinity as a value in link', '-Infinity as a value in link', 'NaN in an array', '-Infinity in an array', 'a raw tab in a string',
    'a raw line feed in a string', 'a raw carriage return in a string', 'a raw 0x1f in a string', 'a raw tab in a key', 'a null character after the object', 'a leading zero',
    'a hexadecimal number', 'a bare fraction', 'a trailing dot', 'a block comment', 'a line comment', 'a trailing comma in an object', 'a trailing comma in an array',
    'a single-quoted string', 'a form feed after the object', 'a vertical tab after the object', 'a no-break space after the object',
    'a soft hyphen inside the backend value', 'a zero-width space inside the backend value', 'a soft hyphen inside an unknown top-level key', 'a soft hyphen inside the key head',
    'a soft hyphen inside the key backend')
$smMustBeVendor = @('vendor-udp', 'vendor-udp with plc and link keys', 'UTF-16 LE with a byte order mark', 'a no-break space in a string', 'a tab, line feeds and a carriage return between tokens')
# The rows, decided by the function (given as text, so a mutant can be run). Returns the rows on which it and the table disagree. It reads vendor when it answers ''.
function Invoke-LedTableCases([string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    . ([scriptblock]::Create($fnText))
    for ($i = 0; $i -lt $smRows.Count; $i++) {
        $got = ''
        try { $got = [string](Get-LedHeadSkipReason $script:smFiles[$i]) } catch { $got = 'threw: ' + $_.Exception.Message }
        $readsVendor = ($got -ceq '')
        if ($readsVendor -ne [bool]$smRows[$i].vendor) { [void]$bad.Add([string]$smRows[$i].name + ' [table vendor=' + [string]$smRows[$i].vendor + ', the script reads vendor=' + [string]$readsVendor + ']') }
    }
    return @($bad.ToArray())
}
# The answer of a function text for one file.
function Get-LedAnswer([string]$fnText, [string]$path) {
    . ([scriptblock]::Create($fnText))
    return [string](Get-LedHeadSkipReason $path)
}
# The body of a function by its name in a syntax tree, as text, or $null when the tree holds it not exactly once.
function Get-FnBodyByName($tree, [string]$name) {
    $hits = @($tree.FindAll({ param($x) ($x -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($x.Name -ceq $name) }, $true))
    if ($hits.Count -ne 1) { return $null }
    return [string]$hits[0].Body.Extent.Text
}
# A body with each line trimmed, so that the indentation of a nested copy does not count.
function Get-NormalBody([string]$bodyText) {
    $lines = @(@($bodyText -split "`r?`n") | ForEach-Object { $_.Trim() })
    return ($lines -join "`n")
}
$headplcParsed = Read-Tree $HeadplcFile
$serverFilterBody = Get-FnBodyByName $headplcParsed.Tree 'Test-HeadStrictObjectText'
# Whether the nested copy of the filter in the function text is the same text as the server's filter. Returns the problems.
function Invoke-LedIdentityCases([string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    $tk = $null
    $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($fnText, [ref]$tk, [ref]$er)
    $mine = Get-FnBodyByName $tree 'Test-LedStrictObjectText'
    if ($null -eq $mine) { [void]$bad.Add('the function holds no single nested Test-LedStrictObjectText'); return @($bad.ToArray()) }
    if ($null -eq $serverFilterBody) { [void]$bad.Add('headplc.ps1 holds no single Test-HeadStrictObjectText'); return @($bad.ToArray()) }
    if (-not [string]::Equals((Get-NormalBody $mine), (Get-NormalBody $serverFilterBody), [System.StringComparison]::Ordinal)) { [void]$bad.Add('the nested filter is not the text of the server''s Test-HeadStrictObjectText') }
    return @($bad.ToArray())
}

try {
    $bad = @(Invoke-LedCases $ledFnText)
    Check ($bad.Count -eq 0) '(3) Get-LedHeadSkipReason answers each head-backend.json as the lamp rule says' ($bad -join '; ')

    # The script's statements run only behind the dot-source guard, and the head send sits behind the skip test.
    $ledSrc = [System.IO.File]::ReadAllText($Leds)
    $topNonFn = @($ledsParsed.Tree.EndBlock.Statements | Where-Object { -not ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) })
    $guarded = @($topNonFn | Where-Object { ($_ -is [System.Management.Automation.Language.IfStatementAst]) -and $_.Clauses[0].Item1.Extent.Text.Contains("`$MyInvocation.InvocationName -ne '.'") })
    Check (($topNonFn.Count -eq 1) -and ($guarded.Count -eq 1)) '(3) every top-level statement of test-leds.ps1 except its functions is the one dot-source guard' ('statements: ' + $topNonFn.Count)
    $guardText = ''
    if ($guarded.Count -eq 1) { $guardText = [string]$guarded[0].Extent.Text }
    $iSkip = $guardText.IndexOf('$headSkip -ne')
    $iHead = $guardText.IndexOf('Send-Udp "192.168.2.116"')
    Check (($iSkip -ge 0) -and ($iHead -gt $iSkip) -and ((Get-Once $guardText 'Send-Udp "192.168.2.116"') -eq 1)) '(3) the head send is behind the skip test, and there is one of it'
    Check (($guardText.Contains('Send-Udp "192.168.1.116" 1000 $cmd')) -and ($guardText.Contains('"10190q"')) -and ($guardText.Contains('"10190k"'))) '(3) the gantry 10190 part is in the script, unchanged'
    Check ($ledSrc.Contains('$env:SMT_HEAD_BACKEND_FILE') -and $ledSrc.Contains("'head-backend.json'")) '(3) the path is the environment variable, else head-backend.json beside the script'
    # Dot-sourced with -Target none: nothing can be sent whatever the guard does. The function must exist afterwards, and nothing must be printed.
    # The dot-source and the call sit in one function so the function the script defines is in a scope the call can see.
    function Invoke-LedDotSource([string]$scriptPath, [string]$hbPath) {
        $out = @(. $scriptPath -Target 'none')
        $isDefined = $null -ne (Get-Command -Name 'Get-LedHeadSkipReason' -CommandType Function -ErrorAction SilentlyContinue)
        $answer = ''
        if ($isDefined) { $answer = [string](Get-LedHeadSkipReason $hbPath) }
        return [pscustomobject]@{ Printed = $out; Defined = $isDefined; Answer = $answer }
    }
    $dot = Invoke-LedDotSource $Leds (Join-Path $tmp 'p1.json')
    Check (@($dot.Printed).Count -eq 0) '(3) dot-sourcing test-leds.ps1 prints and sends nothing' (@($dot.Printed) -join ' | ')
    # The real function, from the dot-source, answers the plc file as the extracted one does.
    Check ($dot.Defined -and ($dot.Answer -ceq 'head backend is plc: upper lamp skipped')) '(3) the dot-sourced function answers the plc line'

    # ---- (5) the shared table of sample files: the function is its third reader ----
    Check $smLoaded '(5) scripts/fixtures/head_backend_samples.json is read: schema 1 and a list of samples'
    Check ($null -ne $serverFilterBody) '(5) headplc.ps1 holds Test-HeadStrictObjectText once, so its body can be compared'
    if ($smLoaded) {
        $smDir = Join-Path $tmp 'samples'
        New-Item -ItemType Directory -Path $smDir | Out-Null
        $smFileList = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $smRows.Count; $i++) {
            $f = Join-Path $smDir ('s' + $i + '.json')
            [System.IO.File]::WriteAllBytes($f, [byte[]](Get-SampleBytes $smRows[$i]))
            [void]$smFileList.Add($f)
        }
        $script:smFiles = @($smFileList.ToArray())
        $smShape = $true
        foreach ($row in $smRows) {
            $hasText = ($null -ne $row.PSObject.Properties['text'])
            $hasHex = ($null -ne $row.PSObject.Properties['hex'])
            $vp = $row.PSObject.Properties['vendor']
            if (($hasText -eq $hasHex) -or ($null -eq $vp) -or (-not ($vp.Value -is [bool])) -or ($null -eq $row.PSObject.Properties['name'])) { $smShape = $false }
        }
        Check $smShape '(5) every sample has a name, a boolean vendor and exactly one of text and hex'
        $smNames = @($smRows | ForEach-Object { [string]$_.name })
        Check (@($smNames | Sort-Object -Unique).Count -eq $smNames.Count) '(5) the names of the samples are unique'
        $smFloorBad = @()
        foreach ($n in $smMustBeRefused) {
            $hit = @($smRows | Where-Object { [string]$_.name -ceq $n })
            if (($hit.Count -ne 1) -or ([bool]$hit[0].vendor)) { $smFloorBad += $n }
        }
        foreach ($n in $smMustBeVendor) {
            $hit = @($smRows | Where-Object { [string]$_.name -ceq $n })
            if (($hit.Count -ne 1) -or (-not [bool]$hit[0].vendor)) { $smFloorBad += $n }
        }
        Check ($smFloorBad.Count -eq 0) ('(5) the rows this reader depends on are in the table once, with their flag (' + $smMustBeRefused.Count + ' refused, ' + $smMustBeVendor.Count + ' vendor)') ($smFloorBad -join '; ')

        $bad = @(Invoke-LedTableCases $ledFnText)
        Check ($bad.Count -eq 0) ('(5) the function reads vendor on exactly the rows of the table that say vendor, with no exception (' + $smRows.Count + ' rows)') ($bad -join '; ')

        # The report's file (rank 23 of the second chain and item 5 of the re-review), and the nesting rows, which are not in the table: the server's ConvertFrom-Json depth is 1024
        # under pwsh 7 (1024 levels resolve, 1025 are refused); the function calls the same cmdlet with the same default, and Windows PowerShell 5.1's limit is not verified.
        $rf = Join-Path $tmp 'report-file.json'
        [System.IO.File]::WriteAllText($rf, '{"schema":1,"head":{"backend":"vendor-udp"},"plc":{"x":NaN}}', (New-Object System.Text.UTF8Encoding($false)))
        Check ((Get-LedAnswer $ledFnText $rf) -cne '') '(5) the report''s file {"schema":1,"head":{"backend":"vendor-udp"},"plc":{"x":NaN}} does not read as vendor'
        if ($PSVersionTable.PSVersion.Major -ge 7) {
            foreach ($lv in @(@(20, $true), @(1024, $true), @(1025, $false), @(2000, $false))) {
                $df = Join-Path $tmp ('depth' + $lv[0] + '.json')
                [System.IO.File]::WriteAllText($df, ('{"schema":1,"head":{"backend":"vendor-udp"},"link":' + ('[' * ($lv[0] - 1)) + (']' * ($lv[0] - 1)) + '}'), (New-Object System.Text.UTF8Encoding($false)))
                Check (((Get-LedAnswer $ledFnText $df) -ceq '') -eq $lv[1]) ('(5) a file nested ' + $lv[0] + ' levels deep reads vendor: ' + $lv[1] + ' (the server''s depth limit is 1024)')
            }
        } else { '  (5) the nesting rows are not run under Windows PowerShell 5.1: its depth limit is not verified' }

        # The one case that is not a row: no file at all. The server resolves only a file that exists (an absent head-backend.json is vendor-udp, as before), and the function
        # answers an empty string for an absent file, so the two agree. Pinned against the text of webui-server.ps1.
        $srvSrc = [System.IO.File]::ReadAllText($Server)
        $absentIf = @($srvParsed.Tree.FindAll({ param($x) ($x -is [System.Management.Automation.Language.IfStatementAst]) -and ($x.Clauses[0].Item1.Extent.Text -ceq 'Test-Path -LiteralPath $hbFile') }, $true))
        $absentOk = (($absentIf.Count -eq 1) -and ((Get-Once ([string]$absentIf[0].Clauses[0].Item2.Extent.Text) 'Resolve-HeadBackend $hbFile ') -eq 1) -and ((Get-Once $srvSrc 'Resolve-HeadBackend $hbFile ') -eq 1))
        Check ($absentOk -and ((Get-LedAnswer $ledFnText (Join-Path $tmp 'no-such-file.json')) -ceq '')) '(5) an absent head-backend.json is vendor-udp in the server (it resolves only an existing file) and reads vendor in the function'
    }

    # The two filters are the same text, and a change of the server's filter fails this test until the script's copy is brought along.
    $bad = @(Invoke-LedIdentityCases $ledFnText)
    Check ($bad.Count -eq 0) '(5) the nested filter of Get-LedHeadSkipReason is the text of the server''s Test-HeadStrictObjectText (lines trimmed)' ($bad -join '; ')

    # The three readers name the one table.
    $smResolveSrc = [System.IO.File]::ReadAllText((Join-Path $Root 'scripts/test_head_backend_resolve.ps1'))
    $smPySrc = [System.IO.File]::ReadAllText((Join-Path $Root 'head-plc/host/test_head_camera_lamp.py'))
    Check ($smResolveSrc.Contains('head_backend_samples.json') -and $smPySrc.Contains('head_backend_samples.json')) '(5) the server''s test and the camera_service test read the same table'

    # ---- (4) mutants ----
    $mutants = @(
        @{ n = 'Set-Lamp: the house test only names plc-sim'; kind = 'lamp'; from = "[string]`$script:headBackend -cne 'vendor-udp')"; to = "[string]`$script:headBackend -ceq 'plc-sim')" },
        @{ n = 'Set-Lamp: an OFF is not refused'; kind = 'lamp'; from = '$headNoDriver = ($wantHead -and ['; to = '$headNoDriver = ($wantHead -and $on -and [' },
        @{ n = 'Set-Lamp: the head half of both is still sent'; kind = 'lamp'; from = '        $wantHead = $false' + "`n" + '    }'; to = '    }' },
        @{ n = 'Set-Lamp: the lower lamp is refused too'; kind = 'lamp'; from = '$headNoDriver = ($wantHead -and'; to = '$headNoDriver = ($true -and' },
        @{ n = 'Set-Lamp: the both refusal after the gantry half is dropped'; kind = 'lamp'; from = '    if ($headNoDriver) { return (New-ActuatorRefusal "Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. The lamp was not switched. The lower lamp''s command was sent." "lamp_no_driver") }'; to = '' },
        @{ n = 'Set-Lamp: the first refusal carries no code'; kind = 'lamp'; from = 'The lamp was not switched." "lamp_no_driver") }' + "`n" + '        $wantHead = $false'; to = 'The lamp was not switched.") }' + "`n" + '        $wantHead = $false' },
        @{ n = 'Set-Lamp: the refusal comes after the head port check'; kind = 'lamp'; from = '    $portProblem = ""' + "`n" + '    if ($wantHead) { $portProblem = Get-BoardPortProblem $HeadIp }'; to = '    $portProblem = ""' + "`n" + '    if ($wantHead -or $headNoDriver) { $portProblem = Get-BoardPortProblem $HeadIp }' },
        @{ n = 'blow valve route: the PLC refusal is dropped'; kind = 'valve'; from = 'if ($type -eq "blow" -and [string]$script:headBackend -and [string]$script:headBackend -cne ''vendor-udp'') { $noBlow = New-HeadPlcBlowRouteRefusal; Send-Refusal $noBlow.text $noBlow.code; continue }'; to = '' },
        @{ n = 'blow valve route: the PLC refusal carries no code'; kind = 'valve'; from = 'Send-Refusal $noBlow.text $noBlow.code; continue }'; to = 'Send-Refusal $noBlow.text; continue }' },
        @{ n = 'all-valves route: the PLC refusal is dropped'; kind = 'all'; from = 'if ($act -eq "blow_off" -and [string]$script:headBackend -and [string]$script:headBackend -cne ''vendor-udp'') { $noBlow = New-HeadPlcBlowRouteRefusal; Send-Refusal $noBlow.text $noBlow.code; continue }'; to = '' },
        @{ n = 'blow refusal: the code is wrong'; kind = 'blowfn'; from = '"head_plc_no_blow"'; to = '"head_plc_no_purge"' },
        @{ n = 'test-leds: a plc file is treated as vendor'; kind = 'led'; from = "if (`$backend.StartsWith('plc-', [System.StringComparison]::Ordinal)) { return 'head backend is plc: upper lamp skipped' }"; to = "if (`$backend.StartsWith('plc-', [System.StringComparison]::Ordinal)) { return '' }" },
        @{ n = 'test-leds: an unreadable file fails open'; kind = 'led'; from = '    } catch {' + "`n" + '        return $bad'; to = '    } catch {' + "`n" + '        return '''''  },
        @{ n = 'test-leds: an unknown backend name fails open'; kind = 'led'; from = '    return $bad' + "`n" + '}'; to = '    return ''''' + "`n" + '}' },
        @{ n = 'test-leds: the key check is dropped'; kind = 'led'; from = 'if (-not $isKnownKey) { return $bad }'; to = '' },
        @{ n = 'test-leds: the vendor-udp comparison is case-insensitive'; kind = 'led'; from = "[string]::Equals(`$backend, 'vendor-udp', [System.StringComparison]::Ordinal)"; to = "[string]::Equals(`$backend, 'vendor-udp', [System.StringComparison]::OrdinalIgnoreCase)" },
        @{ n = 'test-leds: the backend key is found whatever its case'; kind = 'led'; from = "[string]::Equals([string]`$hp.Name, 'backend', [System.StringComparison]::Ordinal)"; to = "[string]::Equals([string]`$hp.Name, 'backend', [System.StringComparison]::OrdinalIgnoreCase)" },
        # Re-review of fix chain 2, item 5: each of these is run against the table alone (ledtable) and must be killed by a row of it.
        @{ n = 'test-leds (table): the strict filter is not called'; kind = 'ledtable'; from = "if ((Test-LedStrictObjectText `$hbText) -ne '') { return `$bad }"; to = '$null = 0' },
        @{ n = 'test-leds (table): the filter lets a bare word through'; kind = 'ledtable'; from = "{ return 'it holds a bare word that is not true, false or null' }"; to = '{ }' },
        @{ n = 'test-leds (table): the filter lets a raw control character through'; kind = 'ledtable'; from = "if (`$code -lt 32) { return 'a string holds a raw control character (JSON requires it escaped)' }"; to = '$null = 0' },
        @{ n = 'test-leds (table): the filter drops the number grammar'; kind = 'ledtable'; from = "return 'it holds a number that is not in the JSON number grammar'"; to = '$null = 0' },
        @{ n = 'test-leds (table): the filter allows a leading zero'; kind = 'ledtable'; from = "'\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z'"; to = "'\A-?(0|[0-9]+)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z'" },
        @{ n = 'test-leds (table): the filter allows a trailing comma'; kind = 'ledtable'; from = "if (`$last -ceq ',') { return 'a comma stands before a closing bracket' }"; to = '$null = 0' },
        @{ n = 'test-leds (table): a form feed counts as white space'; kind = 'ledtable'; from = '-or ($code -eq 10) -or ($code -eq 13)) { $i++; continue }'; to = '-or ($code -eq 10) -or ($code -eq 13) -or ($code -eq 12)) { $i++; continue }' },
        @{ n = 'test-leds (table): a no-break space counts as white space'; kind = 'ledtable'; from = '-or ($code -eq 10) -or ($code -eq 13)) { $i++; continue }'; to = '-or ($code -eq 10) -or ($code -eq 13) -or ($code -eq 160)) { $i++; continue }' },
        @{ n = 'test-leds (table): the key names are compared culture-sensitively'; kind = 'ledtable'; from = "if ([string]::Equals([string]`$p.Name, `$knownKey, [System.StringComparison]::Ordinal)) { `$isKnownKey = `$true }"; to = 'if ([string]$p.Name -ceq $knownKey) { $isKnownKey = $true }' },
        @{ n = 'test-leds (table): vendor-udp is compared culture-sensitively'; kind = 'ledtable'; from = "if ([string]::Equals(`$backend, 'vendor-udp', [System.StringComparison]::Ordinal)) { return '' }"; to = "if (`$backend -ceq 'vendor-udp') { return '' }" },
        @{ n = 'test-leds (table): a plc name is read as vendor'; kind = 'ledtable'; from = "return 'head backend is plc: upper lamp skipped'"; to = "return ''" },
        # A change that only rewords a refusal cannot change an answer, so no row sees it; the comparison of the two bodies must.
        @{ n = 'test-leds (identity): a refusal of the nested filter is reworded'; kind = 'ledident'; from = "return 'it holds a comment'"; to = "return 'it holds a remark'" },
        @{ n = 'test-leds (identity): a rule of the nested filter is dropped that no row can see'; kind = 'ledident'; from = "if (`$code -eq 39) { return 'it holds a single-quoted string' }"; to = '' }
    )
    foreach ($m in $mutants) {
        $src = ''
        if ($m.kind -eq 'lamp') { $src = $setLampText } elseif ($m.kind -eq 'valve') { $src = $valveBody } elseif ($m.kind -eq 'all') { $src = $allBody } elseif ($m.kind -eq 'blowfn') { $src = $blowRefText } else { $src = $ledFnText }
        $nHit = Get-Once $src $m.from
        Check ($nHit -eq 1) ('(4) mutant "' + $m.n + '" applies to exactly one place') ('found ' + $nHit)
        if ($nHit -ne 1) { continue }
        $mut = $src.Replace($m.from, $m.to)
        $caught = @()
        try {
            if ($m.kind -eq 'lamp') { $caught = @(Invoke-LampCases $mut) }
            elseif ($m.kind -eq 'valve') { $caught = @(Invoke-BlowCases $mut $allBody $blowRefText) }
            elseif ($m.kind -eq 'all') { $caught = @(Invoke-BlowCases $valveBody $mut $blowRefText) }
            elseif ($m.kind -eq 'blowfn') { $caught = @(Invoke-BlowCases $valveBody $allBody $mut) }
            elseif ($m.kind -eq 'ledtable') { $caught = @(Invoke-LedTableCases $mut) }
            elseif ($m.kind -eq 'ledident') { $caught = @(Invoke-LedIdentityCases $mut) }
            else { $caught = @(Invoke-LedCases $mut) }
        } catch { $caught = @('threw: ' + $_.Exception.Message) }
        Check ($caught.Count -gt 0) ('(4) mutant "' + $m.n + '" is caught') 'every case still passed'
    }
} finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch { }
}

'checks: ' + $script:total + ', failures: ' + $script:fails
if ($script:fails -gt 0) { exit 1 }
exit 0
