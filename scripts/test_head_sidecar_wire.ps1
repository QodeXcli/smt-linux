# Offline cross-layer test: what the real Python sidecar writes, read by the server's real ticket logic (combined review, group sidecar,
# items 6, 11, 12, 36 and 75; docs/HEAD-BACKEND.md sections 2.3 and 2.4).
#
#   pwsh -NoProfile -File scripts/test_head_sidecar_wire.ps1                                    (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_sidecar_wire.ps1  (the machine PC, 5.1)
#
# WHY. The server's tests feed it HL1 lines that its author wrote, and the fake sidecar (scripts/sim/head_plc_sim.ps1) speaks in its author's words
# too. Before this test nothing compared those words with the lines head_link_service.py writes. Item 6 of the review is the example: the real
# sidecar never wrote RES st=WRITING, so the server's WRITING rules (the restart plan's written_not_consumed take, and Get-HeadPlcZInFlightAxes'
# reading of a Z ticket at WRITING) were exercised only by lines the fake wrote.
#
# WHAT IT DOES. head-plc/host/sidecar_wire_vectors.txt holds the HL1 lines that head_link_service.py writes for fixed scenarios. The Python test
# test_head_link_review.py generates the file from the real sidecar against the mock PLC on loopback and checks that the file equals what the
# sidecar writes now (so the file cannot go stale). This test reads the file and
#   (1) checks the source: this file is ASCII and uses nothing Windows PowerShell 5.1 lacks;
#   (2) checks the file: ASCII, the scenarios and key lists it must hold, and every line is a line the server's reader accepts;
#   (3) feeds each scenario to Set-HeadPlcLinkLine, the server's ticket machine, and checks the state each ticket reaches: a Z move reaches WRITING
#       and then ACKED, and at WRITING Get-HeadPlcZInFlightAxes sees its axis; the restart plan takes the WRITING ticket at a written_not_consumed
#       RESTART; a RES st=LOST why=restart reads as lost: unknown; a queued REQ refused at link down ends REFUSED;
#   (4) compares the ST field list of the real sidecar with the fake's (same fields, same order), and feeds the busy form (no axis fields) to the
#       server: it is an ST line, it carries a real age_ms that the staleness rule counts, and with no done and aborted masks no move ticket is DONE;
#   (5) feeds the LINK forms to the server, and lists the one known difference from the fake (the fake's up line carries ack_seq and mb_seq);
#   (6) runs the same replays on the stream the sidecar wrote BEFORE item 6 (no WRITING line), to show that the checks above can fail: there a Z
#       ticket is never seen in flight before its ACKED, and the restart plan takes nothing.
#
# Nothing reaches a machine. No socket is opened, no process is started, nothing is written to disk. The vectors were produced on loopback against
# the mock PLC only.
#
# What it does NOT prove: that the lines a Windows PowerShell 5.1 host reads are the lines a Python 3.8 sidecar writes on the machine PC (this file
# has not been run under 5.1 for this step), or anything about the PLC, the machine or any gate.
#
# WARNING Not a safety function. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop
# known to reach all three controllers; nothing stops this machine automatically except software that may itself have failed; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven; the head leg of a software stop reaches no device today; residual 8 of
# docs/HEAD-BACKEND.md (a stop accepted by two of three controllers) is open.

param([string]$Vectors = '', [string]$Sim = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Vectors)) { $Vectors = Join-Path (Join-Path (Join-Path $Root 'head-plc') 'host') 'sidecar_wire_vectors.txt' }
if ([string]::IsNullOrEmpty($Sim)) { $Sim = Join-Path (Join-Path (Join-Path $Root 'scripts') 'sim') 'head_plc_sim.ps1' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}
function Check-Eq($got, $want, [string]$name) {
    Check (([string]$got) -ceq ([string]$want)) $name ('got [' + [string]$got + '], want [' + [string]$want + ']')
}
function Test-Ascii([string]$text) { return (-not [regex]::IsMatch($text, '[^\x00-\x7F]')) }

# ---- (1) source: this file ----
$selfTk = $null
$selfEr = $null
$selfTree = [System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$selfTk, [ref]$selfEr)
Check (($null -eq $selfEr) -or (@($selfEr).Count -eq 0)) '(1) this test parses with no error'
Check (Test-Ascii ([System.IO.File]::ReadAllText($PSCommandPath))) '(1) this test holds no character above 127'
$bad51 = @()
foreach ($n in @($selfTree.FindAll({ param($x) $true }, $true))) {
    $tn = $n.GetType().Name
    if (($tn -ceq 'TernaryExpressionAst') -or ($tn -ceq 'PipelineChainAst')) { $bad51 += $tn }
    if ($n -is [System.Management.Automation.Language.CommandParameterAst]) {
        if (@('Parallel', 'AsHashtable', 'AsArray') -contains [string]$n.ParameterName) { $bad51 += ('-' + [string]$n.ParameterName) }
    }
}
foreach ($t in @($selfTk)) {
    if (@('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr') -contains [string]$t.Kind) { $bad51 += [string]$t.Kind }
}
Check ($bad51.Count -eq 0) ('(1) this test uses nothing Windows PowerShell 5.1 lacks' + $(if ($bad51.Count -gt 0) { ' (' + ($bad51 -join ', ') + ')' } else { '' }))

# ---- the functions the replay runs ----
. (Join-Path $Root 'headplc.ps1')
$script:fakeNowMs = 0.0
function Get-MonoMs { return [double]$script:fakeNowMs }
function Write-TickFault($err, [string]$where) { return }

# ---- (2) the vector file ----
Check (Test-Path -LiteralPath $Vectors) '(2) the vector file exists'
$raw = ''
if (Test-Path -LiteralPath $Vectors) { $raw = [System.IO.File]::ReadAllText($Vectors) }
Check (Test-Ascii $raw) '(2) the vector file holds no character above 127'
$scn = @{}
$keys = @{}
$linkForms = @{}
$cur = ''
foreach ($ln in @($raw -split "`n")) {
    $l = $ln.TrimEnd("`r")
    if ($l -eq '') { continue }
    if ($l.StartsWith('#')) { continue }
    if ($l.StartsWith('scenario ')) { $cur = $l.Substring(9).Trim(); $scn[$cur] = @(); continue }
    if ($l -ceq 'end') { $cur = ''; continue }
    if ($l.StartsWith('> ')) {
        if ($cur -ne '') { $scn[$cur] = @($scn[$cur]) + @($l.Substring(2)) }
        continue
    }
    if ($l.StartsWith('keys ')) {
        $parts = @($l.Substring(5) -split ' ' | Where-Object { $_ -ne '' })
        $keys[[string]$parts[0]] = @($parts | Select-Object -Skip 1)
        continue
    }
    if ($l.StartsWith('link ')) {
        $rest = $l.Substring(5)
        $sp = $rest.IndexOf(' ')
        if ($sp -gt 0) { $linkForms[$rest.Substring(0, $sp)] = $rest.Substring($sp + 1) }
        continue
    }
}
$wantScn = @('z_move_acked', 'z_move_lost_unconfirmed', 'restart_consumed', 'restart_written_not_consumed', 'command_lost_at_a_plc_restart', 'queued_request_refused_at_link_down', 'stop_after_writing', 'tok_grant_and_regrant', 'tok_deny', 'tok_held_deny')
foreach ($nm in $wantScn) {
    Check (($scn.ContainsKey($nm)) -and (@($scn[$nm]).Count -ge 1)) ('(2) the vector file holds scenario ' + $nm)
}
Check ($keys.ContainsKey('st_full') -and ($keys.ContainsKey('st_busy')) -and (@($keys['st_full']).Count -gt 20) -and (@($keys['st_busy']).Count -gt 10)) '(2) the vector file holds the ST field lists st_full and st_busy'
Check (($linkForms.ContainsKey('up')) -and ($linkForms.ContainsKey('down')) -and ($linkForms.ContainsKey('contract_mismatch'))) '(2) the vector file holds the LINK forms up, down and contract_mismatch'
$allLines = @()
foreach ($k in @($scn.Keys)) { $allLines += @($scn[$k]) }
foreach ($k in @($linkForms.Keys)) { $allLines += @($linkForms[$k]) }
$unread = @()
foreach ($l in $allLines) { if (-not (Read-HeadPlcLine ([string]$l)).ok) { $unread += $l } }
Check (($allLines.Count -ge 15) -and ($unread.Count -eq 0)) ('(2) every vector line is a line the server reads by the HL1 grammar (' + $allLines.Count + ' lines)') ($unread -join ' | ')

# ---- helpers for the replay ----
function New-MoveLink([long]$id, [int]$axis) {
    $hx = New-HeadLinkState
    $t = New-HeadPlcTicket $id 'SUBMITTED' '' 'MOVE_REL'
    $t.kind = 'move'
    $t.axes = @($axis)
    $hx.tickets[[string]$id] = $t
    return $hx
}
function Send-Lines($hl, $lines, [double]$at) {
    $verbs = @()
    foreach ($l in @($lines)) { $verbs += (Set-HeadPlcLinkLine $hl ([string]$l) $at) }
    return $verbs
}
function Get-Without([string[]]$lines, [string]$needle) {
    $out = @()
    foreach ($l in @($lines)) { if (-not ([string]$l).Contains($needle)) { $out += $l } }
    return $out
}

# ---- (3) the scenarios through the server's ticket machine ----
$zm = @($scn['z_move_acked'])
$prefixWriting = @($zm | Where-Object { -not ([string]$_).Contains('st=ACKED') })
$h1 = New-MoveLink 9 2
$v1 = Send-Lines $h1 $prefixWriting 0.0
Check (($v1.Count -eq 3) -and (@($v1 | Where-Object { ($_ -ceq 'SUBMITTED') -or ($_ -ceq 'RES') }).Count -eq 3)) '(3) z_move_acked: SUBMITTED, QUEUED and WRITING are read as the SUBMITTED and RES lines they are' ($v1 -join ',')
Check-Eq $h1.tickets['9'].state 'WRITING' '(3) z_move_acked: the Z ticket reaches WRITING from the sidecar line'
Check-Eq (@(Get-HeadPlcZInFlightAxes $h1.tickets $null) -join ',') '2' '(3) z_move_acked: at WRITING the ticket makes axis 2 a Z axis in flight (the reading that the review found untested against the real sidecar)'
$h1a = New-MoveLink 9 2
[void](Send-Lines $h1a $zm 0.0)
Check (([string]$h1a.tickets['9'].state -ceq 'ACKED') -and ([long]$h1a.tickets['9'].seq -eq 1)) '(3) z_move_acked: the whole stream ends ACKED with seq 1'
Check-Eq (@(Get-HeadPlcZInFlightAxes $h1a.tickets $null) -join ',') '2' '(3) z_move_acked: an ACKED move with no ST yet is still in flight'
Check ((@($h1a.journal).Count -eq 0)) '(3) z_move_acked: a move queues no row at ACKED (only the DONE sweep ends it)'

$zl = @($scn['z_move_lost_unconfirmed'])
$h2 = New-MoveLink 9 2
[void](Send-Lines $h2 $zl 0.0)
Check (([string]$h2.tickets['9'].state -ceq 'LOST') -and ([string]$h2.tickets['9'].why -ceq 'unconfirmed') -and ([string]$h2.tickets['9'].outcome -ceq 'lost: unknown')) '(3) z_move_lost_unconfirmed: the ticket ends LOST why unconfirmed, outcome lost: unknown'
Check ((@($h2.journal).Count -eq 1) -and ([string]$h2.journal[0].state -ceq 'LOST')) '(3) z_move_lost_unconfirmed: one LOST row is queued'
Check ((@(Get-HeadPlcZInFlightAxes $h2.tickets $null).Count -eq 0)) '(3) z_move_lost_unconfirmed: a LOST ticket is not in flight (the suspect state, not the in-flight list, carries it on)'

# The first-link RESTART of a written-not-consumed command: the WRITING ticket is the one taken.
$rw = @($scn['restart_written_not_consumed'])
$restartLine = ''
foreach ($l in $rw) { if (([string]$l).StartsWith('RESTART ')) { $restartLine = [string]$l } }
Check ($restartLine -ne '') '(3) restart_written_not_consumed: the scenario holds a RESTART line'
$h3 = New-MoveLink 9 2
[void](Send-Lines $h3 $prefixWriting 0.0)
$v3 = Send-Lines $h3 $rw 1.0
Check (@($v3 | Where-Object { $_ -ceq 'RESTART' }).Count -eq 1) '(3) restart_written_not_consumed: the server reads the RESTART line' ($v3 -join ',')
Check (@($v3 | Where-Object { $_ -ceq 'UNRESOLVED' }).Count -eq 1) '(3) restart_written_not_consumed: the server reads the UNRESOLVED line'
$plan3 = Get-HeadPlcRestartPlan $h3.restart.fields $h3.tickets
Check (([string]$plan3.kind -ceq 'written_not_consumed') -and (@($plan3.takes).Count -eq 1) -and ([long]$plan3.takes[0].id -eq 9) -and ([string]$plan3.takes[0].outcome -ceq 'lost: written_not_consumed')) '(3) restart_written_not_consumed: the plan takes the one WRITING ticket' ([string]$plan3.why)
$rows3 = Set-HeadPlcRestartLoss $h3.restart $h3.tickets
Check ((@($rows3).Count -eq 1) -and ([string]$h3.tickets['9'].state -ceq 'LOST') -and ([string]$h3.tickets['9'].why -ceq 'sidecar_restart')) '(3) restart_written_not_consumed: the ticket ends LOST why sidecar_restart'

$rc = @($scn['restart_consumed'])
$h4 = New-MoveLink 9 2
$ackedPrefix = @($zm)
[void](Send-Lines $h4 $ackedPrefix 0.0)
[void](Send-Lines $h4 $rc 1.0)
$plan4 = Get-HeadPlcRestartPlan $h4.restart.fields $h4.tickets
Check-Eq $plan4.kind 'consumed' '(3) restart_consumed: the server classifies the RESTART as consumed'
Check (((@($plan4.takes).Count) -eq 1) -and ([long]$plan4.takes[0].id -eq 9) -and ([string]$plan4.takes[0].outcome -ceq 'lost: consumed') -and ([string]$plan4.takes[0].result -ceq 'unknown')) '(3) restart_consumed: the ACKED ticket with SEQ 1 is at or below the lost SEQ 7, so it is taken as lost: consumed with its result unknown' ('takes ' + @($plan4.takes).Count)

# A Z command lost at a PLC restart while the link stays up: RES st=LOST why=restart (item 36). Since regression review rank 43 the vector is the sidecar's own
# stream from a real restart of the mock PLC under the command, so it starts at SUBMITTED, goes through QUEUED and WRITING, and only then is the command lost.
$cl = @($scn['command_lost_at_a_plc_restart'])
$clPrefix = @($cl | Where-Object { -not ([string]$_).Contains('st=LOST') })
Check ((@($cl).Count -eq 4) -and (@($clPrefix).Count -eq 3) -and ([string]$cl[2] -ceq 'RES id=4 st=WRITING')) '(3) command_lost_at_a_plc_restart: the stream is SUBMITTED, QUEUED, WRITING and then LOST (a real restart, not a hand-built line)'
$h5a = New-MoveLink 4 2
[void](Send-Lines $h5a $clPrefix 0.0)
Check-Eq $h5a.tickets['4'].state 'WRITING' '(3) command_lost_at_a_plc_restart: before the restart the ticket is WRITING and its Z axis is in flight'
$h5 = New-MoveLink 4 2
$v5 = Send-Lines $h5 $cl 0.0
Check-Eq ($v5 -join ',') 'SUBMITTED,RES,RES,RES' '(3) command_lost_at_a_plc_restart: the server reads the stream as SUBMITTED and three RES lines'
Check (([string]$h5.tickets['4'].state -ceq 'LOST') -and ([string]$h5.tickets['4'].why -ceq 'restart') -and ([string]$h5.tickets['4'].outcome -ceq 'lost: unknown')) '(3) command_lost_at_a_plc_restart: the ticket ends LOST why restart, outcome lost: unknown (before item 36 the sidecar wrote REFUSED why=restart)'
Check ((@($h5.journal).Count -eq 1) -and ([string]$h5.journal[0].state -ceq 'LOST') -and ([string]$h5.journal[0].outcome -ceq 'lost: unknown')) '(3) command_lost_at_a_plc_restart: one LOST row says the outcome is unknown'
Check ((@(Get-HeadPlcZInFlightAxes $h5.tickets $null).Count -eq 0)) '(3) command_lost_at_a_plc_restart: a LOST ticket is not in flight (the suspect state carries it on)'

# A stop that arrives after WRITING (regression review ranks 17 and 43): the written command ends ACKED, the one still queued ends DROPPED why stop. The server's ticket machine reads
# both, and the ACKED move keeps its axis in flight; the DROPPED one does not.
$sw = @($scn['stop_after_writing'])
$h10 = New-MoveLink 9 2
$t10 = New-HeadPlcTicket 10 'SUBMITTED' '' 'MOVE_REL'
$t10.kind = 'move'
$t10.axes = @(3)
$h10.tickets['10'] = $t10
[void](Send-Lines $h10 $sw 0.0)
Check (([string]$h10.tickets['9'].state -ceq 'ACKED') -and ([long]$h10.tickets['9'].seq -eq 1)) '(3) stop_after_writing: the command that was WRITING when the stop arrived ends ACKED with its SEQ'
Check (([string]$h10.tickets['10'].state -ceq 'DROPPED') -and ([string]$h10.tickets['10'].why -ceq 'stop')) '(3) stop_after_writing: the command still queued ends DROPPED why stop'
Check-Eq (@(Get-HeadPlcZInFlightAxes $h10.tickets $null) -join ',') '2' '(3) stop_after_writing: only the ACKED move keeps its axis in flight (a dropped command was never written)'
$swIdx9 = [array]::IndexOf($sw, 'RES id=9 st=WRITING')
$swIdx10 = [array]::IndexOf($sw, 'RES id=10 st=DROPPED why=stop')
Check (($swIdx9 -ge 0) -and ($swIdx10 -gt $swIdx9) -and (@($sw | Where-Object { ([string]$_).Contains('id=9 st=DROPPED') }).Count -eq 0)) '(3) stop_after_writing: the DROPPED line comes after the WRITING line, and no line drops the written command'

# The answers to TOK (regression review rank 43): the server keeps the last answer to each id, and reads the verb, the gepoch and the reason from it.
$tg = @($scn['tok_grant_and_regrant'])
$h11 = New-HeadLinkState
$v11 = Send-Lines $h11 $tg 0.0
Check-Eq ($v11 -join ',') 'GRANT,GRANT' '(3) tok_grant_and_regrant: the server reads both answers as GRANT'
Check (([string]$h11.tokenAnswers['7'].verb -ceq 'GRANT') -and ([string]$h11.tokenAnswers['8'].verb -ceq 'GRANT') -and ([string]$h11.tokenAnswers['7'].fields['gepoch'] -ceq '1') -and ([string]$h11.tokenAnswers['8'].fields['gepoch'] -ceq '1')) '(3) tok_grant_and_regrant: the answer to a TOK while G is held (no refusal live) is a GRANT with the gepoch G already has'
$td = @($scn['tok_deny'])
$h12 = New-HeadLinkState
$v12 = Send-Lines $h12 $td 0.0
Check (($v12 -join ',') -ceq 'DENY') '(3) tok_deny: the server reads the answer as DENY'
Check (([string]$h12.tokenAnswers['7'].verb -ceq 'DENY') -and ([string]$h12.tokenAnswers['7'].fields['why'] -ceq 'r8_undeclared') -and ([string]$h12.tokenAnswers['7'].fields['ax'] -ceq '4')) '(3) tok_deny: a refused first TOK is DENY with its reason and its axis'
$th = @($scn['tok_held_deny'])
$h13 = New-HeadLinkState
$v13 = Send-Lines $h13 $th 0.0
Check (($v13 -join ',') -ceq 'GRANT,DENY') '(3) tok_held_deny: the server reads a GRANT and then a DENY'
Check (([string]$h13.tokenAnswers['7'].verb -ceq 'GRANT') -and ([string]$h13.tokenAnswers['8'].verb -ceq 'DENY') -and ([string]$h13.tokenAnswers['8'].fields['why'] -ceq 'r8_undeclared') -and (-not $h13.tokenAnswers['8'].fields.ContainsKey('gepoch'))) '(3) tok_held_deny: a TOK while G is held and a refusal live is DENY with the reason, and carries no gepoch (the sidecar kept G; this answer gives the server no token)'

# A queued REQ refused at link down.
$qr = @($scn['queued_request_refused_at_link_down'])
$h6 = New-HeadLinkState
$t6 = New-HeadPlcTicket 40 'SUBMITTED' '' 'MOVE_REL'
$t6.kind = 'move'
$t6.axes = @(3)
$h6.tickets['40'] = $t6
[void](Send-Lines $h6 $qr 0.0)
Check (([string]$h6.tickets['40'].state -ceq 'REFUSED') -and ([string]$h6.tickets['40'].why -ceq 'link_down')) '(3) queued_request_refused_at_link_down: the queued ticket ends REFUSED why link_down'
Check ((-not [bool]$h6.linkUp)) '(3) queued_request_refused_at_link_down: the LINK st=down line leaves the link down'

# ---- (4) the ST field lists ----
$stFull = @($keys['st_full'])
$stBusy = @($keys['st_busy'])
$simKeys = @()
if (Test-Path -LiteralPath $Sim) {
    $simTk = $null
    $simEr = $null
    $simTree = [System.Management.Automation.Language.Parser]::ParseFile($Sim, [ref]$simTk, [ref]$simEr)
    $fnHits = @($simTree.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($n.Name -ceq 'Get-HpStLine') }, $true))
    if ($fnHits.Count -eq 1) {
        foreach ($sc in @($fnHits[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))) {
            $txt = [string]$sc.Value
            foreach ($m in @([regex]::Matches($txt, '(?:^|\s)([a-z_]+)='))) { $simKeys += [string]$m.Groups[1].Value }
        }
    }
}
Check ($simKeys.Count -gt 20) '(4) the fake sidecar builds its ST line from a list of fields this test can read' ('found ' + $simKeys.Count)
Check-Eq ($simKeys -join ' ') ($stFull -join ' ') '(4) the real sidecar and the fake write the same ST fields in the same order (the full form)'
$inOrder = $true
$pos = -1
foreach ($k in $stBusy) {
    $at = [array]::IndexOf($stFull, $k)
    if (($at -lt 0) -or ($at -le $pos)) { $inOrder = $false }
    if ($at -ge 0) { $pos = $at }
}
Check $inOrder '(4) the busy form is the full form with its axis fields left out (a subset, in the same order)'
$missing = @($stFull | Where-Object { $stBusy -notcontains $_ })
Check-Eq ($missing -join ' ') 'done aborted cv z r' '(4) the busy form leaves out exactly the done, aborted, cv, z and r fields'
Check ($stBusy -contains 'age_ms') '(4) both forms carry age_ms'

function New-StLine([string[]]$fieldNames, [string]$age) {
    $parts = @('ST')
    foreach ($k in $fieldNames) {
        $v = '0'
        if ($k -ceq 'age_ms') { $v = $age }
        if ($k -ceq 'state') { $v = 'ARMED' }
        if ($k -ceq 'cause') { $v = 'NONE' }
        if ($k -ceq 'link') { $v = 'up' }
        if ($k -ceq 'contract') { $v = 'ok' }
        if ($k -ceq 'done_seq') { $v = '1' }
        if ($k -ceq 'done') { $v = '65535' }
        if ($k -ceq 'z') { $v = '0:0:0:0:0:0:0:0' }
        if ($k -ceq 'r') { $v = '0:0:0:0:0:0:0:0' }
        $parts += ($k + '=' + $v)
    }
    return ($parts -join ' ')
}
$fullLine = New-StLine $stFull '0'
$busyLine = New-StLine $stBusy '250'
$h7 = New-HeadLinkState
Check-Eq (Set-HeadPlcLinkLine $h7 $fullLine 100.0) 'ST' '(4) the server reads the full ST form'
Check ((Test-HeadPlcStStale $h7 350.0) -eq $false) '(4) a full form with age 0 is fresh 250 ms after it arrived'
Check-Eq (Set-HeadPlcLinkLine $h7 $busyLine 100.0) 'ST' '(4) the server reads the busy ST form as an ST line'
Check ((Test-HeadPlcStStale $h7 100.0) -eq $false) '(4) a busy form with age 250 is fresh when it arrives'
Check ((Test-HeadPlcStStale $h7 160.0) -eq $true) '(4) a busy form with age 250 is stale 60 ms later: its real age counts (item 11; before it the age was always 0)'
$h8 = New-MoveLink 9 2
[void](Send-Lines $h8 $zm 0.0)
[void](Set-HeadPlcLinkLine $h8 $busyLine 100.0)
$f8 = @{}
if ($null -ne $h8.st) { $f8 = $h8.st.fields }
Check ((Update-HeadPlcDone $h8.tickets $f8 $h8) -eq 0) '(4) a busy-form ST with done_seq reached moves no ticket to DONE (no done and aborted masks: not done)'
Check-Eq $h8.tickets['9'].state 'ACKED' '(4) the move stays ACKED under the busy form'
[void](Set-HeadPlcLinkLine $h8 $fullLine 200.0)
$f8 = @{}
if ($null -ne $h8.st) { $f8 = $h8.st.fields }
Check ((Update-HeadPlcDone $h8.tickets $f8 $h8) -eq 1) '(4) the full form with the done bit set moves the same ticket to DONE (the busy form withholds, it does not break the rule)'

# What the other consumers do with the busy form (regression review rank 43): the Z counts, the COUNT_VALID mask and the DONE report are read from fields the busy form leaves out, and
# each reads an absent field as unknown, never as a value. The same checks on the full form give the opposite answer, which shows the checks can fail.
$hBz = New-HeadLinkState
[void](Set-HeadPlcLinkLine $hBz $busyLine 100.0)
$fBz = @{}
if ($null -ne $hBz.st) { $fBz = $hBz.st.fields }
Check ($null -eq (Get-HeadPlcZCounts $fBz)) '(4) the busy form gives no Z counts (Get-HeadPlcZCounts: unknown, not eight zeros)'
Check ((-not (Test-HeadPlcCountValid $fBz 2)) -and (-not (Test-HeadPlcCountValid $fBz 2 $true))) '(4) the busy form shows no COUNT_VALID bit, so no axis reads as known'
$tAck = New-HeadPlcTicket 9 'ACKED' '' 'MOVE_REL'
$tAck.kind = 'move'
$tAck.axes = @(2)
$tAck.seq = 1
$rep = Get-HeadPlcDoneReport $tAck $fBz 2
Check ((-not [bool]$rep.done) -and ([string]$rep.why -ceq 'no_mask')) '(4) the busy form gives no DONE report for an ACKED move whose SEQ has been reached (no_mask: not done)'
$hFz = New-HeadLinkState
[void](Set-HeadPlcLinkLine $hFz $fullLine 100.0)
$fFz = @{}
if ($null -ne $hFz.st) { $fFz = $hFz.st.fields }
$fFzCv = @{}
foreach ($k in @($fFz.Keys)) { $fFzCv[$k] = $fFz[$k] }
$fFzCv['cv'] = '255'
Check (($null -ne (Get-HeadPlcZCounts $fFz)) -and (Test-HeadPlcCountValid $fFzCv 2) -and ([bool](Get-HeadPlcDoneReport $tAck $fFz 2).done)) '(4) control: the same three readers on the full form (its cv mask set) give counts, a valid axis and a DONE report, so the busy-form checks above can fail'

# ---- (5) the LINK forms ----
$h9 = New-HeadLinkState
Check-Eq (Set-HeadPlcLinkLine $h9 $linkForms['up'] 0.0) 'LINK' '(5) the server reads LINK st=up'
Check ([bool]$h9.linkUp) '(5) LINK st=up sets the link up'
Check-Eq (Set-HeadPlcLinkLine $h9 $linkForms['down'] 0.0) 'LINK' '(5) the server reads LINK st=down'
Check ((-not [bool]$h9.linkUp)) '(5) LINK st=down sets the link down'
Check-Eq (Set-HeadPlcLinkLine $h9 $linkForms['contract_mismatch'] 0.0) 'LINK' '(5) the server reads LINK st=contract_mismatch'
Check ([bool]$h9.contractBad -and (-not [bool]$h9.linkUp)) '(5) LINK st=contract_mismatch marks the contract bad and leaves the link down'
$fakeUp = 'LINK st=up ack_seq=0 mb_seq=0'
$hA = New-HeadLinkState
Check-Eq (Set-HeadPlcLinkLine $hA $fakeUp 0.0) 'LINK' '(5) the server reads the fake sidecar up line, which has two more fields'
Check ([bool]$hA.linkUp) '(5) the fake up line sets the link up as the real one does'
$simText = ''
if (Test-Path -LiteralPath $Sim) { $simText = [System.IO.File]::ReadAllText($Sim) }
Check ($simText.Contains("'" + $fakeUp + "'")) '(5) the known difference is still the one listed: the fake writes LINK st=up with ack_seq and mb_seq, the real sidecar writes LINK st=up alone'
Check ((-not $linkForms['up'].Contains('ack_seq')) -and ($linkForms['up'] -ceq 'LINK st=up')) '(5) the real sidecar writes LINK st=up with no extra field'

# ---- (6) the stream before item 6: no WRITING line ----
$oldStream = @($zm | Where-Object { -not ([string]$_).Contains('st=WRITING') })
Check ((@($oldStream).Count -eq (@($zm).Count - 1))) '(6) the stream before item 6 is the same stream without its WRITING line'
$hB = New-MoveLink 9 2
$prefixOld = @($oldStream | Where-Object { -not ([string]$_).Contains('st=ACKED') })
[void](Send-Lines $hB $prefixOld 0.0)
Check-Eq $hB.tickets['9'].state 'QUEUED' '(6) without the WRITING line the ticket is QUEUED until its ACKED'
Check ((@(Get-HeadPlcZInFlightAxes $hB.tickets $null).Count -eq 0)) '(6) without the WRITING line a Z ticket is not seen in flight before its ACKED (the gap that item 6 closes)'
[void](Send-Lines $hB $rw 1.0)
$planB = Get-HeadPlcRestartPlan $hB.restart.fields $hB.tickets
Check ((@($planB.takes).Count -eq 0) -and ([string]$planB.kind -ceq 'written_not_consumed')) '(6) without the WRITING line a written_not_consumed RESTART takes no ticket (the written command is unaccounted for)' ([string]$planB.why)
Check ((@(Get-Without $zm 'st=WRITING')).Count -eq 3) '(6) the helper that drops a line is itself checked'

"checks: $($script:total), failures: $($script:fails)"
if ($script:fails -gt 0) { exit 1 }
exit 0
