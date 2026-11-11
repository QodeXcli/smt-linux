# Offline test of the per-leg outcome of a software stop on the vendor path (docs/HEAD-BACKEND.md sections 6 and 9.3, step S4).
#
# The server's functions are taken from webui-server.ps1 by its syntax tree and defined in this process, as scripts/test_stop_core.ps1
# does, with the clock, the ZMC, the two board senders, the journal and the console stubbed here. No socket is opened, no ZMC or PLC is
# reached, and no datagram leaves this process. The page's banner is checked by scripts/test_stop_legs_page.mjs, which reads
# webui/index.html; this file checks the server, the launcher, the journal kind and the page's wiring by their text.
#
#   pwsh -NoProfile -File scripts/test_stop_legs_vendor.ps1                                  (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_stop_legs_vendor.ps1
#
# Cases. Under vendor-udp: a full stop with every answer good gives the ZMC ACKNOWLEDGED (RAPIDSTOP(2) and WDOG=0 both 0), and the
# gantry and the head SENT NOT CONFIRMED, never ACKNOWLEDGED; the record holds one ZMC answer per call and a return code on each ZMC
# frame; a WDOG=0 that returns 3 leaves the ZMC SENT NOT CONFIRMED; a call with no code does the same; a stop with no ZMC leaves it NOT
# SENT; a gantry frame that did not leave is listed in unsent and makes the gantry NOT SENT; the same for a head frame; under plc-sim the
# head leg is NOT SENT, labelled as not wired (pending decision 16), whatever the frames say. The frames sent by a full stop, and their
# order, are the same as the vendor path sent before step S4. The journal has one safe_state with data.legs and one stop.legs row after
# it; the console prints one STOP legs line; /api/status carries stop_legs from the last stop; the second stop door's 202 answer has its
# legs line, built from the door's own counts; the launcher records stop_legs after the disarm and before Stop-Ours; the journal kind is
# registered with severity info, so v_stop does not count it; and two mutants of New-StopLegs are each caught by a case above.
#
# WARNING: this is not a safety function, and a green run proves only that the server's code does what it intends against stubs. A
# ZMC acknowledgement here is a return code, and on the machine it would only say that the ZMC answered. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no
# external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a frame that left this PC is not a frame a board received; and no software stop
# is proven to reach the head board's Z lifts (the effect of 106r is unproven). Under a PLC backend the head leg is NOT SENT, because
# the head PLC stop leg is not wired yet (steps S5 and S6, pending decision 16).

param([string]$Server = '', [string]$Launcher = '', [string]$JournalStore = '', [string]$SafeStateTest = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }
if ([string]::IsNullOrEmpty($Launcher)) { $Launcher = Join-Path $Root 'Launch-SMT-Studio.ps1' }
if ([string]::IsNullOrEmpty($JournalStore)) { $JournalStore = Join-Path $Root 'journal_store.py' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}

# ---- the server's functions, from its syntax tree ----
$parseTokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$parseTokens, [ref]$parseErrors)
$parseErrCount = 0
if ($null -ne $parseErrors) { $parseErrCount = @($parseErrors).Count }
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$top = @($ast.EndBlock.Statements)
$topFns = @($top | Where-Object { $_ -is $FuncAst })
$workerStmt = @($top | Where-Object { ($_ -is $AssignAst) -and ($_.Left.Extent.Text -ceq '$stopSentinelWorker') })
$doorNames = @('Get-SentinelLegsText', 'Add-SentinelFrame')
$doorFns = @()
if ($workerStmt.Count -eq 1) {
    $doorFns = @($workerStmt[0].FindAll({ param($n) ($n -is $FuncAst) -and ($doorNames -ccontains $n.Name) }, $true))
}
$structOk = ($parseErrCount -eq 0) -and ($topFns.Count -gt 100) -and ($workerStmt.Count -eq 1) -and ($doorFns.Count -eq 2)
Check $structOk ('webui-server.ps1 parses, and the door functions Get-SentinelLegsText and Add-SentinelFrame are found in the worker (top-level functions ' + $topFns.Count + ', door functions ' + $doorFns.Count + ', parse errors ' + $parseErrCount + ')')
if (-not $structOk) {
    "$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
    'failures: ' + $script:fails
    exit 1
}
function Get-FnText([string]$name) {
    $hit = @($topFns | Where-Object { $_.Name -ceq $name })
    if ($hit.Count -ne 1) { throw ('function ' + $name + ' is defined ' + $hit.Count + ' times at the top level') }
    return $hit[0].Extent.Text
}
# Every top-level function is defined here, as the stop core's own code, and the stubs below replace the ones that touch hardware.
. ([scriptblock]::Create((@($topFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))
. ([scriptblock]::Create((@($doorFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))

# ---- state the stop core reads ----
$GantryIp = '192.0.2.1'; $HeadIp = '192.0.2.2'; $ZmcIp = '127.0.0.1'; $Port = 8080
$controllerConnected = $true
$zmcHandle = [IntPtr]1
$script:headBackend = 'vendor-udp'
$script:stopOrder = 'boards_first'
$script:journalReq = 1
$script:journalStopReq = 0
$script:journalRoute = '/api/stop'
$script:preStop = $null
$script:lastStop = $null
$script:blowOpen = $null
$script:stopSync = $null
$script:gantryTarget = $null
$gantryCfg = @{ zmc_lost_stops = $true; y2_connect_ratio = 1 }
$feederSync = @{ queue = (New-Object System.Collections.ArrayList); halt = $false }
$machineState = @{ armed = $true; armed_by = 'test'; gantry_enabled = $true; datum_set = $true; last = ''; homing_active = $false }

# ---- stubs: the clock, the ZMC, the two senders, the journal and the console ----
$script:now = 0.0
$script:log = New-Object System.Collections.ArrayList
$script:journal = New-Object System.Collections.ArrayList
$script:zmcRapidRc = 0
$script:zmcWdogRc = 0
$script:headFail = 0
$script:gantryFail = 0
$script:zmcLastRc = $null
function Get-MonoMs { return [double]$script:now }
function Start-Sleep { param([int]$Milliseconds = 0, [int]$Seconds = 0) $script:now = $script:now + $Milliseconds + 1000 * $Seconds }
function Zmc-Exec([string]$c) {
    $script:now = $script:now + 1.0
    [void]$script:log.Add('ZMC:' + $c)
    $script:zmcLastRc = 0
    if ($c -eq 'RAPIDSTOP(2)') { $script:zmcLastRc = $script:zmcRapidRc }
    if ($c -eq 'WDOG=0') { $script:zmcLastRc = $script:zmcWdogRc }
    return ''
}
function Lock-Gantry { [void]$script:log.Add('ZMC:RELINK'); return $true }
function Send-Head-Udp([string]$c) {
    $script:now = $script:now + 0.05
    if ($script:headFail -gt 0) { $script:headFail = $script:headFail - 1; [void]$script:log.Add('HEAD-FAILED:' + $c); return $false }
    [void]$script:log.Add('HEAD:' + $c)
    return $true
}
function Send-Gantry-Udp([string]$c) {
    $script:now = $script:now + 0.05
    if ($script:gantryFail -gt 0) { $script:gantryFail = $script:gantryFail - 1; [void]$script:log.Add('GANTRY-FAILED:' + $c); return $false }
    [void]$script:log.Add('GANTRY:' + $c)
    return $true
}
function Clear-FeederQueue($failed = $null) { return @() }
function Get-ZLogStamp { return $null }
function Add-ZLogCommand($nozzle, $steps, $target, [string]$cmd, $stamp = $null) { }
function Update-RunBlock { }
function Stop-ActiveRun([string]$cause = 'other') { return $null }
function Write-Journal([string]$kind, [string]$msg = '', $data = $null, [string]$subj = '') {
    [void]$script:log.Add('JOURNAL:' + $kind)
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
function Test-Nothing($o) { return (@($o).Count -eq 0) }

# One case's start: the backend, every answer good, nothing recorded yet.
function Reset-Case([string]$backend = 'vendor-udp') {
    $script:headBackend = $backend
    $script:controllerConnected = $true
    $script:log.Clear()
    $script:journal.Clear()
    $script:now = 0.0
    $script:zmcRapidRc = 0
    $script:zmcWdogRc = 0
    $script:headFail = 0
    $script:gantryFail = 0
    $script:lastStop = $null
    $script:preStop = $null
    $script:gantryTarget = $null
    $machineState.armed = $true
    $machineState.gantry_enabled = $true
    $machineState.last = ''
}
# The datagrams and ZMC commands a stop sent, in order.
function Get-SendLog() { return (@($script:log | Where-Object { ([string]$_).StartsWith('HEAD') -or ([string]$_).StartsWith('GANTRY') -or ([string]$_).StartsWith('ZMC:') }) -join ',') }
function Get-JournalRows([string]$kind) { return @($script:journal | Where-Object { $_.kind -ceq $kind }) }
# Runs a stop and returns its console text.
function Invoke-StopCaptured([string]$cause = 'software_stop') {
    $sw = New-Object System.IO.StringWriter
    $old = [Console]::Out
    [Console]::SetOut($sw)
    try { $null = Invoke-Stop 'Software STOP' $cause 'api/stop' } finally { [Console]::SetOut($old) }
    return $sw.ToString()
}

# ---- case 1: a full vendor stop, every answer good ----
Reset-Case
$null = Invoke-StopCaptured
$L = $script:lastStop.legs
Check (($null -ne $L) -and ($L.zmc.st -ceq 'ACKNOWLEDGED') -and ($L.gantry.st -ceq 'SENT NOT CONFIRMED') -and ($L.head.st -ceq 'SENT NOT CONFIRMED') -and ($L.acknowledged -eq 1) -and ($L.total -eq 3) -and ($L.backend -ceq 'vendor-udp')) ('a full vendor stop: ZMC ACKNOWLEDGED, gantry and head SENT NOT CONFIRMED, 1 of 3 (found ' + $(if ($null -ne $L) { $L.zmc.st + ' / ' + $L.gantry.st + ' / ' + $L.head.st + ' / ' + [string]$L.acknowledged } else { 'no legs' }) + ')')
Check (@(@($L.gantry.unsent)).Count -eq 0 -and @(@($L.head.unsent)).Count -eq 0) 'a full vendor stop lists no unsent frame on the gantry or the head'
Check ((Get-SendLog) -ceq 'HEAD:106r,GANTRY:101n,GANTRY:102n,GANTRY:106r,ZMC:RAPIDSTOP(2),ZMC:WDOG=0,ZMC:RELINK') ('the frames and commands of a full vendor stop, in the order the stop core sent them before step S4 (found ' + (Get-SendLog) + ')')
$rapidFrame = @($script:lastStop.frames | Where-Object { $_.f -ceq 'RAPIDSTOP(2)' })
$wdogFrame = @($script:lastStop.frames | Where-Object { $_.f -ceq 'WDOG=0' })
Check (($rapidFrame.Count -eq 1) -and ($rapidFrame[0].rc -eq 0) -and ($wdogFrame.Count -eq 1) -and ($wdogFrame[0].rc -eq 0)) 'each ZMC frame in the record carries its return code, rc 0 here'
Check (($null -ne $L.zmc.why) -and ($L.zmc.why -like '*does not show that an axis stopped*')) 'the ZMC acknowledgement says it does not show that an axis stopped'

# ---- case 2: WDOG=0 answers 3: the ZMC is not acknowledged ----
Reset-Case
$script:zmcWdogRc = 3
$null = Invoke-StopCaptured
$B = $script:lastStop.legs
Check (($B.zmc.st -ceq 'SENT NOT CONFIRMED') -and ($B.acknowledged -eq 0) -and ($B.zmc.why -like '*WDOG=0 returned 3*')) ('WDOG=0 returning 3 leaves the ZMC SENT NOT CONFIRMED, and nothing acknowledged (found ' + $B.zmc.st + ', ' + [string]$B.acknowledged + ')')
$caseB = $B

# ---- case 3: RAPIDSTOP(2) answers no code (the call threw or never answered) ----
Reset-Case
$script:zmcRapidRc = $null
$null = Invoke-StopCaptured
$C = $script:lastStop.legs
Check (($C.zmc.st -ceq 'SENT NOT CONFIRMED') -and ($C.acknowledged -eq 0) -and ($C.zmc.why -like '*RAPIDSTOP(2) returned no code*')) ('a RAPIDSTOP(2) with no code leaves the ZMC SENT NOT CONFIRMED (found ' + $C.zmc.st + ')')

# ---- case 4: no ZMC connected: nothing sent to it, so the leg is NOT SENT ----
Reset-Case
$script:controllerConnected = $false
$null = Invoke-StopCaptured
$D = $script:lastStop.legs
Check (($D.zmc.st -ceq 'NOT SENT') -and ($D.acknowledged -eq 0) -and (-not (@($script:log | Where-Object { ([string]$_).StartsWith('ZMC:') }).Count))) ('with the ZMC not connected the ZMC leg is NOT SENT, no ZMC command goes out, and nothing is acknowledged (found ' + $D.zmc.st + ')')
Check ($D.gantry.st -ceq 'SENT NOT CONFIRMED' -and $D.head.st -ceq 'SENT NOT CONFIRMED') 'with the ZMC not connected the gantry and head legs are unchanged'

# ---- case 5: a gantry frame that did not leave is listed, and the gantry leg is NOT SENT ----
Reset-Case
$script:gantryFail = 2
$null = Invoke-StopCaptured
$E = $script:lastStop.legs
Check (($E.gantry.st -ceq 'NOT SENT') -and (@(@($E.gantry.unsent)) -join ',' -ceq '101n gantry') -and ($E.head.st -ceq 'SENT NOT CONFIRMED') -and ($E.acknowledged -eq 1)) ('a gantry frame that did not leave: the gantry leg is NOT SENT and lists 101n gantry (found ' + $E.gantry.st + ', unsent ' + (@(@($E.gantry.unsent)) -join ',') + ')')

# ---- case 6: a head frame that did not leave is listed, and the head leg is NOT SENT ----
Reset-Case
$script:headFail = 2
$null = Invoke-StopCaptured
$F = $script:lastStop.legs
Check (($F.head.st -ceq 'NOT SENT') -and (@(@($F.head.unsent)) -join ',' -ceq '106r head') -and ($F.gantry.st -ceq 'SENT NOT CONFIRMED') -and ($F.acknowledged -eq 1)) ('a head frame that did not leave: the head leg is NOT SENT and lists 106r head (found ' + $F.head.st + ', unsent ' + (@(@($F.head.unsent)) -join ',') + ')')

# ---- case 7: no record at all: every leg NOT SENT, nothing thrown ----
$thrown = $null
$N = $null
try { $N = New-StopLegs $null } catch { $thrown = $_ }
Check (($null -eq $thrown) -and ($N.zmc.st -ceq 'NOT SENT') -and ($N.gantry.st -ceq 'NOT SENT') -and ($N.head.st -ceq 'NOT SENT') -and ($N.acknowledged -eq 0)) 'with no record, New-StopLegs returns NOT SENT for every leg and acknowledges nothing, without throwing'

# ---- case 8: under plc-sim the head leg is NOT SENT (not wired, pending decision 16), whatever the frames say ----
Reset-Case 'plc-sim'
$P = New-StopRecord
Set-StopZmcAnswer $P 'rapid' 0
Set-StopZmcAnswer $P 'wdog' 0
Add-StopFrame $P '101n gantry' $true
Add-StopFrame $P '106r head' $true
Add-StopFrame $P '106r head' $null
$PL = New-StopLegs $P
Check (($PL.head.st -ceq 'NOT SENT') -and ($PL.head.why -like '*not wired yet*pending decision 16*') -and ($PL.backend -ceq 'plc-sim') -and ($PL.acknowledged -eq 1)) ('under plc-sim the head leg is NOT SENT and says it is not wired, even with a head frame that left (found ' + $PL.head.st + ')')
Check ($PL.zmc.st -ceq 'ACKNOWLEDGED' -and $PL.gantry.st -ceq 'SENT NOT CONFIRMED') 'under plc-sim the ZMC and gantry legs are read the same way as under vendor-udp'
Reset-Case 'vendor-udp'

# ---- case 9: Disable-Drives and Send-StopRapid keep the return codes, and nothing without a connection ----
Reset-Case
$script:zmcRapidRc = 4
$script:zmcWdogRc = 0
$R1 = New-StopRecord
Disable-Drives $R1
$rf = @($R1.frames | Where-Object { $_.f -ceq 'RAPIDSTOP(2)' })
Check (($rf.Count -eq 1) -and ($rf[0].rc -eq 4) -and ($R1['zmc']['rapid']['rc'] -eq 4) -and ($R1['zmc']['wdog']['rc'] -eq 0)) 'Disable-Drives keeps RAPIDSTOP(2) rc 4 and WDOG=0 rc 0, in the frame entries and in the record'
Reset-Case
$script:zmcRapidRc = 5
$R2 = New-StopRecord
Send-StopRapid $R2
$sf = @($R2.frames | Where-Object { $_.f -ceq 'RAPIDSTOP(2)' })
Check (($sf.Count -eq 1) -and ($sf[0].rc -eq 5) -and ($R2['zmc']['rapid']['rc'] -eq 5) -and ($null -eq $R2['zmc']['wdog'])) 'Send-StopRapid keeps its RAPIDSTOP(2) rc 5, and leaves the WDOG answer unasked'
Reset-Case
$script:controllerConnected = $false
$R3 = New-StopRecord
Send-StopRapid $R3
Disable-Drives $R3
Check ((@($R3.frames).Count -eq 0) -and ($null -eq $R3['zmc']['rapid']) -and ($null -eq $R3['zmc']['wdog'])) 'with the ZMC not connected neither call is made, and the record holds no ZMC answer'

# ---- case 10: the journal: one safe_state with data.legs, then one stop.legs row ----
Reset-Case
$null = Invoke-StopCaptured
$safe = Get-JournalRows 'safe_state'
$legsRows = Get-JournalRows 'stop.legs'
$safeIdx = -1; $legsIdx = -1
for ($i = 0; $i -lt $script:journal.Count; $i++) {
    if ($script:journal[$i].kind -ceq 'safe_state') { $safeIdx = $i }
    if ($script:journal[$i].kind -ceq 'stop.legs') { $legsIdx = $i }
}
Check (($safe.Count -eq 1) -and ($null -ne $safe[0].data.legs) -and ($safe[0].data.legs.acknowledged -eq 1) -and ($safe[0].data.legs.zmc.st -ceq 'ACKNOWLEDGED')) 'the safe_state row carries data.legs, with the ZMC acknowledged and 1 of 3'
Check (($legsRows.Count -eq 1) -and ($legsIdx -gt $safeIdx) -and ($legsRows[0].data.cause -ceq 'software_stop') -and ($legsRows[0].data.legs.acknowledged -eq 1) -and ($legsRows[0].msg -ceq 'STOP legs: ZMC ACK, gantry SENT-NC, head SENT-NC (1/3)')) ('one stop.legs row, after its safe_state, with the cause and the legs (found ' + $legsRows.Count + ', msg ' + $(if ($legsRows.Count) { $legsRows[0].msg } else { '' }) + ')')
Check ($safe[0].data.frames.Count -eq $script:lastStop.frames.Count) 'the safe_state frames are the stop record, with their entries and return codes'

# ---- case 11: the console prints one STOP legs line ----
Reset-Case
$text = Invoke-StopCaptured
$consoleLegs = @($text -split "`r?`n" | Where-Object { $_ -ceq 'STOP legs: ZMC ACK, gantry SENT-NC, head SENT-NC (1/3)' })
Check ($consoleLegs.Count -eq 1) ('the server console prints one STOP legs line for a full vendor stop (found ' + $consoleLegs.Count + ')')
Check ($text.Contains('SAFE STATE: Software STOP')) 'the SAFE STATE line still prints, before the legs line'

# ---- case 12: the vendor machine text and the English stop text are unchanged ----
Reset-Case
$script:lastStop = $null
$null = Invoke-SoftwareStop 'api/stop' '/api/stop' 'software_stop'
$expectedLast = 'SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), then RAPIDSTOP(2) and WDOG=0 to the ZMC. WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.'
Check ($machineState.last -ceq $expectedLast) 'Invoke-SoftwareStop keeps the vendor machine text word for word'
$swStop = @(Get-JournalRows 'stop.software')
Check (($swStop.Count -eq 1) -and ($null -ne $script:lastStop.legs)) 'the software stop still writes its stop.software row, and the record carries the legs'

# ---- case 13: mutants of New-StopLegs, each killed by a case above ----
$realText = Get-FnText 'New-StopLegs'
$mutWdog = $realText.Replace('if ($rapidOk -and $wdogOk) {', 'if ($rapidOk) {')
$mutGantry = $realText.Replace("`$gst = 'SENT NOT CONFIRMED'", "`$gst = 'ACKNOWLEDGED'")
Check (($mutWdog -cne $realText) -and ($mutGantry -cne $realText)) 'each mutant changes the function text exactly where it means to (one replacement each)'
$recWdog = New-StopRecord
Set-StopZmcAnswer $recWdog 'rapid' 0
Set-StopZmcAnswer $recWdog 'wdog' 3
$recGantry = New-StopRecord
Add-StopFrame $recGantry '101n gantry' $true
$mutLegsWdog = & {
    . ([scriptblock]::Create($mutWdog))
    New-StopLegs $recWdog
}
$mutLegsGantry = & {
    . ([scriptblock]::Create($mutGantry))
    New-StopLegs $recGantry
}
$realGantry = New-StopLegs $recGantry
Check (($mutLegsWdog.zmc.st -ceq 'ACKNOWLEDGED') -and ($caseB.zmc.st -cne $mutLegsWdog.zmc.st)) 'mutant 1 (WDOG=0 not checked) acknowledges the ZMC with WDOG=0 at 3, and case 2 kills it'
Check (($mutLegsGantry.gantry.st -ceq 'ACKNOWLEDGED') -and ($realGantry.gantry.st -cne $mutLegsGantry.gantry.st)) 'mutant 2 (gantry acknowledged) gives the gantry ACKNOWLEDGED with every frame out, and the real function does not'

# ---- static: the server's wiring, the route, the door, the launcher, the journal kind ----
$srvText = [System.IO.File]::ReadAllText($Server, [System.Text.Encoding]::UTF8)
$stopText = Get-FnText 'Invoke-Stop'
# The lastStop line closes its hashtable with '}', then its try with '}', then 'catch' (webui-server.ps1, Invoke-Stop), so the text
# to find is 'legs = $legs } } catch'. The earlier 'legs = $legs } catch' matched no version of that line, so the check could not pass.
# Step S6 added head_seq = $headSeq to the same hashtable, so the substring carries it now; the check still reads the lastStop assignment.
Check ($stopText.Contains('$legs = New-StopLegs $rec') -and $stopText.Contains('legs = $legs; head_seq = $headSeq } } catch') -and $stopText.Contains('Write-Journal "stop.legs"')) 'Invoke-Stop reads the legs after the ZMC calls, keeps them in lastStop, and writes the stop.legs row'
# The name says 'after the ZMC calls', which the presence checks above do not test: the legs are read after Disable-Drives.
$iDrives = $stopText.IndexOf('Disable-Drives $rec', [System.StringComparison]::Ordinal)
$iLegs = $stopText.IndexOf('$legs = New-StopLegs $rec', [System.StringComparison]::Ordinal)
Check ($iDrives -ge 0 -and $iLegs -gt $iDrives) 'Invoke-Stop reads the legs after its Disable-Drives call (the ZMC calls)'
$routeStart = $srvText.IndexOf('if ($urlPath -eq "/api/status")', [System.StringComparison]::Ordinal)
$routeEnd = $srvText.IndexOf('# 2. API: Machine Info', [Math]::Max(0, $routeStart), [System.StringComparison]::Ordinal)
$route = ''
if (($routeStart -gt 0) -and ($routeEnd -gt $routeStart)) { $route = $srvText.Substring($routeStart, $routeEnd - $routeStart) }
Check ($route.Contains('$machineState.stop_legs = $script:lastStop.legs') -and (-not $route.Contains('Zmc-Exec'))) '/api/status carries stop_legs from the last stop, and its route does not reach the ZMC'
Check ($srvText.Contains('$answer = $answer + "`n" + (Get-SentinelLegsText)')) 'the second stop door appends its legs line to the 202 answer'
Check ($srvText.Contains('"stop.legs" = $true')) 'the journal keeps a stop.legs row past its queue limit, as it keeps safe_state and stop.software'

# The door's counters, from its own functions run against a stopwatch and a record.
$s = @{ clock = [System.Diagnostics.Stopwatch]::StartNew() }
$script:doorFrameCount = 0; $script:doorNotSentCount = 0
$script:doorHeadCount = 0; $script:doorHeadNotSent = 0; $script:doorGantryCount = 0; $script:doorGantryNotSent = 0
. ([scriptblock]::Create((@($doorFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))
$doorRec = @{ t0 = 0.0; frames = (New-Object System.Collections.ArrayList) }
Add-SentinelFrame $doorRec '101n gantry' $true
Add-SentinelFrame $doorRec '106r head' $false
Add-SentinelFrame $doorRec '102n gantry' $true
Check (($script:doorHeadCount -eq 1) -and ($script:doorHeadNotSent -eq 1) -and ($script:doorGantryCount -eq 2) -and ($script:doorGantryNotSent -eq 0)) ('the door counts its head and gantry frames apart (head ' + $script:doorHeadCount + ' of which ' + $script:doorHeadNotSent + ' not sent; gantry ' + $script:doorGantryCount + ' of which ' + $script:doorGantryNotSent + ')')
$script:headBackend = 'vendor-udp'
$doorText = Get-SentinelLegsText
Check ($doorText -ceq 'legs: head board NOT SENT (1 of 1 frames did not leave this PC); gantry board SENT NOT CONFIRMED; ZMC NOT SENT (the door cannot reach the ZMC; the server carries the stop out).') ('the door legs line, from its own counts (found ' + $doorText + ')')
$script:headBackend = 'plc-sim'
Check ((Get-SentinelLegsText).StartsWith('legs: head PLC NOT SENT (the head PLC stop leg is not wired yet')) 'the door legs line under a PLC backend says the head PLC leg is not wired yet'
$script:headBackend = 'vendor-udp'

$lSrc = [System.IO.File]::ReadAllText($Launcher, [System.Text.Encoding]::UTF8)
$ord = [System.StringComparison]::Ordinal
$iDisarm = $lSrc.IndexOf('$disarmPost = Invoke-DisarmPost', $ord)
$iLegs = $lSrc.IndexOf('stop_legs = $(if ($serverRunning) { Get-LauncherStopLegs $port } else { $null })', $ord)
$iStopOurs = $lSrc.IndexOf('$stopped = @(Stop-Ours)', [Math]::Max(0, $iDisarm), $ord)
$lFn = ''
$lfs = $lSrc.IndexOf('function Get-LauncherStopLegs', $ord)
$lfe = $lSrc.IndexOf('function Write-LauncherEvent', [Math]::Max(0, $lfs), $ord)
if (($lfs -gt 0) -and ($lfe -gt $lfs)) { $lFn = $lSrc.Substring($lfs, $lfe - $lfs) }
Check (($iDisarm -gt 0) -and ($iLegs -gt $iDisarm) -and ($iStopOurs -gt $iLegs)) 'the launcher reads stop_legs after the disarm POST and before Stop-Ours'
Check (($lFn.Contains('-Method Get')) -and (-not $lFn.Contains('-Method Post')) -and (-not $lFn.Contains('Zmc'))) 'Get-LauncherStopLegs is a read of /api/status, and names no controller'

$jSrc = [System.IO.File]::ReadAllText($JournalStore, [System.Text.Encoding]::UTF8)
Check ($jSrc.Contains('("stop.legs", "stop", "info", ')) 'the journal registers stop.legs with category stop and severity info'
Check ($jSrc.Contains("WHERE e.severity='stop' AND e.kind <> 'stop.software'")) 'the v_stop view still counts only severity-stop rows, so stop.legs is not a second stop'

# ---- static: the page's banner and its Reset line are wired to the status (webui/index.html); their words are checked by the .mjs ----
$pgSrc = [System.IO.File]::ReadAllText((Join-Path $Root 'webui/index.html'), [System.Text.Encoding]::UTF8)
Check ($pgSrc.Contains('id="stopLegsBar"') -and $pgSrc.Contains('id="stopLegsTitle"') -and $pgSrc.Contains('id="stopLegsRows"') -and $pgSrc.Contains('id="stopLegsWhy"')) 'the page has the last-stop banner, with its title, rows and summary elements'
$pgUpd = $pgSrc.IndexOf('function updateUI(s) {', [System.StringComparison]::Ordinal)
$pgPow = -1
$pgLeg = -1
if ($pgUpd -gt 0) {
    $pgPow = $pgSrc.IndexOf('renderPowerOnBar(s);', $pgUpd, [System.StringComparison]::Ordinal)
    $pgLeg = $pgSrc.IndexOf('renderStopLegsBar(s);', $pgUpd, [System.StringComparison]::Ordinal)
}
Check (($pgLeg -gt 0) -and ($pgLeg -gt $pgPow)) 'updateUI draws the banner after the power-on bar, from the status it was given'
Check ($pgSrc.Contains('try { renderStopLegsBar(s); } catch (e) {}')) 'the banner call in updateUI is guarded, so a failure there cannot stop the page'
Check ($pgSrc.Contains('confirm(stopLegsResetLineFa() + "')) 'the Reset confirmation begins with the last stop line'
$pgA = $pgSrc.IndexOf('const STOP_LEG_FA = ', [System.StringComparison]::Ordinal)
$pgB = $pgSrc.IndexOf('function renderPowerOnBar(st) {', [System.StringComparison]::Ordinal)
$pgBlock = ''
if (($pgA -gt 0) -and ($pgB -gt $pgA)) { $pgBlock = $pgSrc.Substring($pgA, $pgB - $pgA) }
Check (($pgBlock.Length -gt 0) -and $pgBlock.Contains('textContent') -and (-not $pgBlock.Contains('innerHTML'))) 'the banner functions write their text with textContent, never innerHTML'

# ---- the names the safe-state test loads exist in the server ----
foreach ($nm in 'New-StopLegs', 'Get-StopLegsSummary', 'Get-StopLegWord', 'Get-StopZmcCallText', 'Set-StopZmcAnswer') {
    Check (@($topFns | Where-Object { $_.Name -ceq $nm }).Count -eq 1) ('the server defines ' + $nm + ' once')
}

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
exit ([int]($script:fails -ne 0))
