# Offline test of the vendor-board report listener on UDP 6666 (production-cycle plan step 8).
#
# It parses webui-server.ps1 and takes every REAL top-level function, the listener's state
# ($boardRx and the request thread's own), its worker ($boardRxWorker), and the top-level
# statements that start it and stop it, and runs them for real on loopback: the listener binds a
# free port this test picks, and the senders are UdpClients bound to 127.0.0.2 (the head board's
# address here) and 127.0.0.3 (the gantry board's), which Linux and Windows loopback keep apart as
# source addresses, plus 127.0.0.9 (neither board). No address of the machine is used. The board
# send functions (Send-Head-Udp, Send-Gantry-Udp) and the ZMC call (Zmc-Exec) are recorders that
# send nothing; the journal is a real Write-Journal into a queue in memory.
#
#   pwsh -NoProfile -File scripts/test_board_reports.ps1
#
#   (1)  Parser table: every inbound word in docs/commands.md, as each sender, decodes to the kind
#        the plan names (and the doc naming a word this table lacks is a failure); the numbers in
#        z<n>, z,<pulses>,s, x,<X>,<Y>,s and x+ are kept; near-misses are words; the decoder is pure
#        and the listener's runspace runs the same text.
#   (2)  The listener binds its port at start, with no address reuse.
#   (3)  Sender attribution on loopback: head, gantry and foreign; each record is
#        {seq, mono_ms, utc, ip, port, text}; foreign senders are counted and never queued.
#   (4)  The gantry's position stream and the heartbeats are counted and the latest kept, never queued.
#   (5)  The real Invoke-HeadInit, with Send-Head-Udp stubbed to fire z1..z8 then P from the head's
#        address, homes 8 nozzles, and its result says which token ended it and what it heard, in order;
#        a P received before the reset began does not complete it.
#   (6)  A 'p' (or 'P') from the gantry's address is NOT completion; a 'p' from the head's is.
#   (7)  KK, by and bc cause zero outbound frames, are counted, and are recorded (board.motion_token
#        for KK and by, board.report for bc); no code that names them can send.
#   (8)  A 3000-datagram flood counts its drops at the cap and does not evict the head's reports.
#   (9)  A bind conflict gives bound=false with the reason and the page's code (port_held); the head
#        reset refuses at once, before any frame, and the head reset's button answers head_reset_unbound;
#        the port, once freed, is taken within about a second, and that is recorded even when the bind
#        follows the failure's record within the journal's one-second gate.
#   (10) Update-BoardReports fills $machineState.boards, measures the rate, records restarts
#        (link-up words), rate-limits board.report per sender and kind, and records no stream.
#   (11) The Z log: Move-NozzleZ's frames, and the head's z,<pulses>,s and D reports paired with the
#        newest command before them - by when each report ARRIVED (the listener's time stamp), not by
#        when the request thread took it in; a stop's head 106r is logged, stamped just before it left;
#        /api/head/z-log and /api/board-reports answer, the latter with each board's newest reports in
#        the order they arrived.
#   (12) With no listener at all, nothing throws and the head reset refuses; each other state of the
#        listener (stalled, binding, bind_failed, port_denied, not_started) has its own code, and a
#        stalled listener refuses the head reset as an unbound one does.
#   (13) Static: the runspace starts at top level, the worker sends nothing, v1's functions are gone.
#   (14) The server's own shutdown statements stop the listener and free the port.
#   (15) Each take is bounded (review of step 8): with both queues full, one Receive-BoardReports
#        takes at most 256, oldest first by seq across both boards, and the rest in order later; a
#        head reset behind a backlog still completes, and a STOP during it is served after one batch.
#   (16) The real cap, 4096 per board: 3000 gantry reports queue with no drop; a second 3000 drop exactly
#        1904, the oldest first; the head's five reports sent between the floods are kept, in order.
#   (17) The Z log is stamped BEFORE each frame is sent (plan step 8, review). A stub board answers a Z
#        move or a 101w at once, and its report must pair with that command, with the larger number. A
#        101w this PC could not send is not logged; the reset is then not ok, whatever the board is heard
#        to say, it still waits the time it always did, and the lifts' state is left as it was (17c).
#        A parameter frame that did not leave is named in the reset's message, and the reset still runs (17e).
#        A Z move whose frame did not leave is NOT checked here: it is still answered as sent, as before, and
#        scripts/test_event_log.ps1 locks that. Changing it is a decision for hamed (SAFETY-RESIDUALS.md, 2026-10-20,
#        step 8, review 3).
#   (18) A stop's head 106r is stamped before it leaves: a report it causes pairs with it.
#   (19) Static: Get-ZLogStamp only reads; each stamp is read before its frame is sent, and logged after;
#        Find-Code matches code and never a comment.
#
# WARNING A green run shows the server's code does what it intends on loopback. It does not show that
# a board sends to this PC, that the vendor's software is closed on the machine, or that a report
# means the board moved. The standing residuals are unchanged: a single-channel E-stop that needs a
# person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
# travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; and the
# effect of 106r on a Z lift is unproven.
param(
    [string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
    [string]$Commands = (Join-Path $PSScriptRoot "../docs/commands.md")
)
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
if ($errs.Count) { "FAIL webui-server.ps1 does not parse: $($errs[0].Message)"; "failures: 1"; exit 1 }
$top = $ast.EndBlock.Statements
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$TryAst = [System.Management.Automation.Language.TryStatementAst]

$script:fails = 0
function Check([bool]$ok, [string]$what, [string]$detail = "") {
    if ($ok) { "PASS $what" } else { "FAIL $what"; if ($detail) { "     $detail" }; $script:fails++ }
}

$defs = (@($top | Where-Object { $_ -is $FuncAst }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'monoClock', 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask',
    'machineState', 'nozzleLetters', 'boardRx', 'boardRx.decoder', 'boardRxWorker', 'boardHeadRing', 'boardHeadRingCap',
    'boardHeadReadSeq', 'boardGantryRing', 'boardGantryRingCap', 'boardRate', 'boardRxState', 'boardForeignSeen', 'boardRxTakeMax',
    'zLog', 'zLogMax', 'zLogUnpaired'
$stateNames += 'boardInit', 'boardInitGraceMs', 'gantrySilentMs', 'streamRecorded', 'stateSaved', 'jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$stateStmts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains ($_.Left.Extent.Text -replace '^\$(script:)?', '') })
$state = ($stateStmts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$rxStateText = (@($stateStmts | Where-Object { @('$boardRx', '$boardRx.decoder') -contains $_.Left.Extent.Text }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$startStmt = @($top | Where-Object { $_ -is $TryAst -and $_.Extent.Text -like '*AddScript($boardRxWorker)*' }) | Select-Object -First 1
$stopStmts = @($top | Where-Object { $_.Extent.Text -eq '$boardRx.run = $false' -or ($_ -is $TryAst -and ($_.Extent.Text -like '*$boardRxHandle.AsyncWaitHandle*' -or $_.Extent.Text -like '*$boardRxShell.Dispose()*' -or $_.Extent.Text -like '*$boardRxRunspace.Close()*')) })
if (-not $defs -or -not $rxStateText -or -not $startStmt -or $stopStmts.Count -lt 4) {
    "FAIL the listener's functions, state, start or stop statements were not found in $Server (stop statements: $($stopStmts.Count))"
    "failures: 1"; exit 1
}

# The two boards' addresses, on loopback; the ZMC's is never reached (Zmc-Exec is a recorder).
$HeadIp = '127.0.0.2'
$GantryIp = '127.0.0.3'
$ForeignIp = '127.0.0.9'
$ZmcIp = '127.0.0.4'
$controllerConnected = $false
$zmcHandle = [IntPtr]::Zero
$feederSync = $null

. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
$headCfg.nozzle_count = 8

# ---- stand-ins: every send to a controller is recorded and none leaves this test.
$script:frames = New-Object System.Collections.ArrayList
$script:headSendOk = $true
$script:onReset = $null
# $replyTo, when set, names a head frame that the stub board answers AT ONCE: $replyText is sent from the
# head's address, and the stub returns only once the listener has taken it in, so the report arrives after
# the frame was handed to the network and before the server's call returns (checks (17) and (18)).
$script:replyTo = $null
$script:replyText = ""
# $headFailCmds names head frames that do not leave this PC (checks (17d) and (17e)); the others go as headSendOk says.
$script:headFailCmds = @()
function Send-Head-Udp([string]$cmd) {
    [void]$script:frames.Add("HEAD:" + $cmd)
    # Check (5) only: when each head frame left, in seconds from the start of its Invoke-HeadInit, so a slow run shows the gap.
    if ($null -ne $script:headTrace) { [void]$script:headTrace.Add($cmd + "@" + [Math]::Round($sw.Elapsed.TotalSeconds, 3)) }
    if ($cmd -eq '101w' -and $null -ne $script:onReset) { & $script:onReset }
    $ok = [bool]$script:headSendOk
    if (@($script:headFailCmds) -ccontains $cmd) { $ok = $false }
    if ($ok -and $null -ne $script:replyTo -and $cmd -ceq $script:replyTo) {
        $before = [long]$boardRx.seq
        Send-From $HeadIp $script:replyText
        [void](Wait-Until { [long]$boardRx.seq -gt $before } 2000)
    }
    return $ok
}
# $gantrySlowMs > 0 holds each gantry frame that long, to tell "stamped just before the head's frame left"
# from "stamped after the gantry's" in (11).
$script:gantrySlowMs = 0
function Send-Gantry-Udp([string]$cmd) { [void]$script:frames.Add("GANTRY:" + $cmd); if ($script:gantrySlowMs -gt 0) { [System.Threading.Thread]::Sleep($script:gantrySlowMs) }; return $true }
function Zmc-Exec([string]$cmd) { [void]$script:frames.Add("ZMC:" + $cmd); return "" }
# Plan step 13: a Z DOWN is refused unless the ZMC is connected and the gantry is idle (Get-NozzleZDownRefusal). The Z-log
# checks are about what is logged, not about that gate, so their Move-NozzleZ calls go through Invoke-ZMoveIdle, which
# makes the controller connected and the gantry idle for that one call and no other. Test-AxesIdle's real answer reads
# ?IDLE through Zmc-Exec, which would add frames to $script:frames, so the stand-in answers without it. Every other check
# keeps the unconnected fixture it had. The checks themselves are unchanged.
$axesIdleReal = (Get-Item function:Test-AxesIdle).ScriptBlock
$script:idleForZ = $false
function Test-AxesIdle { if ($script:idleForZ) { return $true }; return (& $axesIdleReal) }
function Invoke-ZMoveIdle([int]$noz, [int]$steps) {
    $was = $script:controllerConnected
    $script:controllerConnected = $true; $script:idleForZ = $true
    try { return (Move-NozzleZ $noz $steps) }
    finally { $script:controllerConnected = $was; $script:idleForZ = $false }
}
function Add-FeederStroke([int]$fd, [int]$intervalMs) { [void]$script:frames.Add("FEEDER:" + $fd); return $true }
function Clear-FeederQueue($failed) { return @() }
function Get-HeadBoardProblem { return "" }
function Test-StopRequested { return $false }

# The journal: the real Write-Journal and Test-JournalRate, into a queue in memory.
$journalRoute = ""
$journalReq = [long]0
$journalSync = [hashtable]::Synchronized(@{
    queue = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue)); max = 20000; keep = @{}; keepExtra = 1000
    dropped = [long]0; droppedKinds = @{}; gap = $null; gapLock = (New-Object System.Object)
    clock = [System.Diagnostics.Stopwatch]::StartNew(); rate = @{}
})
function Get-Journal([string]$kind) { return @($journalSync.queue.ToArray() | Where-Object { $_.kind -eq $kind }) }

# Free loopback ports for the listeners: bind an ephemeral one, read its number, and let it go.
function Get-FreePort {
    $probe = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)))
    $p = $probe.Client.LocalEndPoint.Port
    $probe.Close()
    return $p
}
function Wait-Until([scriptblock]$cond, [int]$ms = 3000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) { if (& $cond) { return $true }; [System.Threading.Thread]::Sleep(5) }
    return [bool](& $cond)
}
# One sender socket per source address, kept, as a board keeps its own.
$script:senders = @{}
function Send-From([string]$ip, [string]$text) {
    if (-not $script:senders.ContainsKey($ip)) {
        $script:senders[$ip] = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($ip), 0)))
    }
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($text)
    [void]$script:senders[$ip].Send($bytes, $bytes.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, [int]$boardRx.port)))
}
function SenderPort([string]$ip) { return $script:senders[$ip].Client.LocalEndPoint.Port }
function N([string]$b) { return [long]$boardRx.stats[$b].n }
# The records waiting in a board's queue, read under the listener's lock without taking them.
function Peek([string]$b) {
    [System.Threading.Monitor]::Enter($boardRx.lock)
    # The whole array (the leading comma), so one record is still an array of one.
    try { return ,@($boardRx.queues[$b].ToArray()) } finally { [System.Threading.Monitor]::Exit($boardRx.lock) }
}
# Takes everything in: each take is bounded (256), so it goes on until both queues are empty.
function Drain {
    for ($k = 0; $k -lt 200; $k++) {
        while ($null -ne (Read-HeadReport)) { }
        [void](Receive-BoardReports)
        if ((Get-BoardRxWaiting) -eq 0) { break }
    }
    while ($null -ne (Read-HeadReport)) { }
}

# ==========================================================================================
# (1) The parser table
# ==========================================================================================
# Every inbound word docs/commands.md lists, and what it is from the head, the gantry and any other
# sender. The board-specific words: P and p complete only the head's reset; ok is the gantry's
# link-up and OK the head's.
$table = @(
    @('t', 'heartbeat', 'heartbeat', 'heartbeat'),
    @('x,1234,-56,s', 'gantry_pos', 'gantry_pos', 'gantry_pos'),
    @('z,800,s', 'z_pos', 'z_pos', 'z_pos'),
    @('z1', 'z_home', 'z_home', 'z_home'), @('z12', 'z_home', 'z_home', 'z_home'),
    @('ok', 'word', 'link_up', 'word'), @('p', 'reset_done', 'word', 'word'),
    @('OK', 'link_up', 'word', 'word'),
    @('x+', 'limit', 'limit', 'limit'), @('x-', 'limit', 'limit', 'limit'), @('y+', 'limit', 'limit', 'limit'), @('y-', 'limit', 'limit', 'limit'),
    @('jt', 'feeder_marker', 'feeder_marker', 'feeder_marker'),
    @('B', 'motion_end', 'motion_end', 'motion_end'), @('P', 'reset_done', 'word', 'word'),
    @('A', 'word', 'word', 'word'), @('Z', 'word', 'word', 'word'), @('f', 'feeder_marker', 'feeder_marker', 'feeder_marker'),
    @('by', 'widen_request', 'widen_request', 'widen_request'), @('bc', 'outputs_request', 'outputs_request', 'outputs_request'),
    @('cf1', 'word', 'word', 'word'), @('k', 'feeder_marker', 'feeder_marker', 'feeder_marker'),
    @('d', 'feeder_marker', 'feeder_marker', 'feeder_marker'), @('D', 'word', 'word', 'word'),
    @('Cb', 'word', 'word', 'word'), @('Cc', 'word', 'word', 'word'), @('Ca', 'word', 'word', 'word'), @('bk', 'word', 'word', 'word'),
    @('KK', 'start_request', 'start_request', 'start_request')
)
# The inbound words as the doc lists them (the first column of its inbound table).
$doc = [System.IO.File]::ReadAllText((Resolve-Path $Commands).Path)
$inb = $doc.IndexOf("## Inbound")
$docWords = @()
if ($inb -ge 0) {
    $end = $doc.IndexOf("`n---", $inb)
    if ($end -lt 0) { $end = $doc.Length }
    foreach ($line in $doc.Substring($inb, $end - $inb).Split("`n")) {
        if ($line -notmatch '^\|\s*`') { continue }
        $cell = $line.Split('|')[1]
        foreach ($m in [regex]::Matches($cell, '`([^`]+)`')) {
            $w = $m.Groups[1].Value -replace '<Xpulses>', '1234' -replace '<Ypulses>', '-56' -replace '<pulses>', '800'
            if ($docWords -cnotcontains $w) { $docWords += $w }
        }
    }
}
$tableWords = @($table | ForEach-Object { $_[0] })
$unlisted = @($docWords | Where-Object { $tableWords -cnotcontains $_ })
Check ($docWords.Count -ge 25 -and $unlisted.Count -eq 0) "(1) docs/commands.md lists $($docWords.Count) inbound words, and this table has an entry for every one" ("not in the table: " + ($unlisted -join ' '))
$wrong = @()
foreach ($row in $table) {
    $got = @((ConvertFrom-BoardReport $HeadIp $row[0]).kind, (ConvertFrom-BoardReport $GantryIp $row[0]).kind, (ConvertFrom-BoardReport $ForeignIp $row[0]).kind)
    for ($i = 0; $i -lt 3; $i++) { if ($got[$i] -cne $row[$i + 1]) { $wrong += ("'" + $row[0] + "' from " + @('head', 'gantry', 'foreign')[$i] + ": " + $got[$i] + ", expected " + $row[$i + 1]) } }
}
Check ($wrong.Count -eq 0) "(1) every word decodes to its kind from the head, the gantry and a foreign sender ($($table.Count) words x 3)" ($wrong -join '; ')
$boards = @((ConvertFrom-BoardReport $HeadIp 'z1').board, (ConvertFrom-BoardReport $GantryIp 'z1').board, (ConvertFrom-BoardReport $ForeignIp 'z1').board, (ConvertFrom-BoardReport '' 'z1').board)
Check (($boards -join ',') -eq 'head,gantry,foreign,foreign') "(1) the board is decided by the sender's address alone: $($boards -join ', ')"
$wrong = @()
for ($n = 2; $n -le 11; $n++) { if ((ConvertFrom-BoardReport $HeadIp "z$n").nozzle -ne $n) { $wrong += "z$n" } }
$zh = ConvertFrom-BoardReport $HeadIp 'z7'
$zp = ConvertFrom-BoardReport $HeadIp 'z,-800,s'
$gp = ConvertFrom-BoardReport $GantryIp 'x,1234,-56,s'
$lm = ConvertFrom-BoardReport $GantryIp 'y-'
Check ($wrong.Count -eq 0 -and $zh.nozzle -eq 7 -and $zp.pulses -eq -800 -and $null -eq $zp.nozzle -and $gp.x -eq 1234 -and $gp.y -eq -56 -and $lm.axis -eq 'y' -and $lm.end -eq '-') "(1) the numbers are kept: z2..z11 and z7 name their nozzle, z,-800,s its pulses (and no nozzle), x,1234,-56,s both counters, y- its axis and end"
$nonMatches = @('z0', 'z13', 'z01', 'z,abc,s', 'z,8,0,s', 'z,12345678901,s', 'x,1,s', 'x,1,2', 'x,1,2,s,', 'PP', 'pp', 'kk', 'kK', 'T', 'Ok', 'oK', 'okk', 'B1', 'KKK', 'BY', 'BC', '', 'z1 ', ' z1', "z1`n", "P`n", 'x+ ', 'xx', 'x*',
    ('x,' + [string][char]0x0661 + [string][char]0x0662 + ',3,s'), ('z' + [string][char]0x0663))
$notWord = @($nonMatches | Where-Object { (ConvertFrom-BoardReport $HeadIp $_).kind -cne 'word' -or (ConvertFrom-BoardReport $GantryIp $_).kind -cne 'word' })
Check ($notWord.Count -eq 0) "(1) $($nonMatches.Count) near-misses (z0, z13, z01, other cases, padding, a trailing newline, non-ASCII digits, an 11-digit count) are words" ("not words: " + (($notWord | ForEach-Object { "[" + $_ + "]" }) -join ' '))
$fnText = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'ConvertFrom-BoardReport' }) | Select-Object -First 1).Extent.Text
Check ($fnText -and $fnText -notmatch 'Send-|Write-Journal|\$script:|\$global:|System\.Net|Set-Content|Out-File|Add-Content|Start-Sleep|\.Enqueue|\.Add\(') "(1) ConvertFrom-BoardReport does no I/O and writes no state"
# The same text, defined in a scope of its own as the listener's runspace defines it, decodes alike.
$again = & {
    $HeadIp = '127.0.0.2'; $GantryIp = '127.0.0.3'
    . ([scriptblock]::Create([string]$boardRx.decoder))
    foreach ($row in $table) { (ConvertFrom-BoardReport $HeadIp $row[0]).kind + '/' + (ConvertFrom-BoardReport $GantryIp $row[0]).kind }
}
$here = foreach ($row in $table) { (ConvertFrom-BoardReport $HeadIp $row[0]).kind + '/' + (ConvertFrom-BoardReport $GantryIp $row[0]).kind }
Check ($boardRx.decoder -like 'function ConvertFrom-BoardReport*' -and (($again -join ',') -ceq ($here -join ','))) "(1) the listener's copy of the decoder (`$boardRx.decoder) decodes the table exactly as the function does"

# ==========================================================================================
# (2) The listener starts at top level and binds its port
# ==========================================================================================
$port = Get-FreePort
$boardRx.port = $port
$t0 = Get-MonoMs
. ([scriptblock]::Create($startStmt.Extent.Text))
$rx1 = $boardRx; $shell1 = $boardRxShell; $handle1 = $boardRxHandle; $rs1 = $boardRxRunspace
$bound = Wait-Until { $boardRx.bound } 3000
Check ($bound -and $boardRx.bindError -eq "" -and $boardRx.boundUtc -and (Get-BoardRxProblem) -eq "") "(2) the listener binds UDP $port at start (bound, no bind error, no problem)" ("bound=$($boardRx.bound) error='$($boardRx.bindError)' problem='$(Get-BoardRxProblem)'")
$second = $null; $secondErr = ""
try { $second = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, $port))) } catch { $secondErr = $_.Exception.Message }
if ($null -ne $second) { $second.Close() }
Check ($null -eq $second -and $secondErr) "(2) no address reuse: another program cannot bind UDP $port while the listener holds it"
$st0 = Get-BoardReportStatus
Check ($st0.bound -eq $true -and $st0.listening -eq $true -and $st0.port -eq $port -and $st0.problem -eq "" -and $st0.seq -eq 0) "(2) the status says bound on port $port, with nothing received yet"

# ==========================================================================================
# (3) Attribution on loopback, and the record of each datagram
# ==========================================================================================
Send-From $HeadIp 'z3'
Send-From $GantryIp 'x+'
Send-From $ForeignIp 'z4'
$arrived = Wait-Until { (N 'head') -ge 1 -and (N 'gantry') -ge 1 -and (N 'foreign') -ge 1 }
$t1 = Get-MonoMs
$hq = Peek 'head'; $gq = Peek 'gantry'
$h = $hq | Select-Object -First 1; $g = $gq | Select-Object -First 1
Check ($arrived -and $hq.Count -eq 1 -and $h.text -eq 'z3' -and $h.board -eq 'head' -and $h.kind -eq 'z_home' -and $h.nozzle -eq 3 -and $h.ip -eq $HeadIp -and $h.port -eq (SenderPort $HeadIp)) "(3) a datagram from 127.0.0.2 is the head's: z3, z_home, nozzle 3, with its source address and port" ("head queue: " + (($hq | ForEach-Object { $_.text + '@' + $_.ip }) -join ','))
Check ($gq.Count -eq 1 -and $g.text -eq 'x+' -and $g.board -eq 'gantry' -and $g.kind -eq 'limit' -and $g.ip -eq $GantryIp -and $g.port -eq (SenderPort $GantryIp)) "(3) a datagram from 127.0.0.3 is the gantry's: x+, limit"
$f = $boardRx.stats.foreign
Check ($f.n -eq 1 -and $f.lastIp -eq $ForeignIp -and $f.lastText -eq 'z4' -and @($hq + $gq | Where-Object { $_.ip -eq $ForeignIp }).Count -eq 0) "(3) a datagram from 127.0.0.9 is foreign: counted (1), kept as the last foreign text, and queued nowhere"
$utcOk = $true
foreach ($r in @($h, $g)) { try { $u = [DateTime]::ParseExact([string]$r.utc, "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture); if ([Math]::Abs(([DateTime]::UtcNow - $u).TotalSeconds) -gt 30 -and [Math]::Abs(([DateTime]::Now - $u).TotalSeconds) -gt 30) { $utcOk = $false } } catch { $utcOk = $false } }
$seqs = @($h.seq, $g.seq)
Check ($boardRx.seq -eq 3 -and ($seqs | Sort-Object -Unique).Count -eq 2 -and ($seqs | Where-Object { $_ -lt 1 -or $_ -gt 3 }).Count -eq 0 -and $h.mono_ms -ge $t0 -and $h.mono_ms -le $t1 -and $g.mono_ms -ge $t0 -and $g.mono_ms -le $t1 -and $utcOk) "(3) each record carries seq (every datagram counted: 3), mono_ms on the server's own clock, and utc" ("seq=$($boardRx.seq) seqs=$($seqs -join ',') mono=$($h.mono_ms),$($g.mono_ms) in [$t0, $t1] utc=$($h.utc)")
$taken = Receive-BoardReports
$r1 = Read-HeadReport; $r2 = Read-HeadReport
Check ($taken -eq 2 -and $r1 -eq 'z3' -and $null -eq $r2 -and (Peek 'head').Count -eq 0 -and (Peek 'gantry').Count -eq 0) "(3) the request thread takes both queues (2 records); Read-HeadReport answers the head's z3 once, then null"

# ==========================================================================================
# (4) The position stream and the heartbeats: counted, the latest kept, never queued
# ==========================================================================================
$s0 = [long]$boardRx.stats.gantry.stream; $hbG = [long]$boardRx.stats.gantry.heartbeats; $hbH = [long]$boardRx.stats.head.heartbeats
for ($i = 0; $i -lt 300; $i++) { Send-From $GantryIp ("x,$i,-$i,s"); if ($i % 50 -eq 49) { [System.Threading.Thread]::Sleep(10) } }
for ($i = 0; $i -lt 20; $i++) { Send-From $GantryIp 't'; Send-From $HeadIp 't' }
Send-From $HeadIp 'x,5,5,s'
$all = Wait-Until { ([long]$boardRx.stats.gantry.stream - $s0) -ge 300 -and ([long]$boardRx.stats.head.heartbeats - $hbH) -ge 20 -and (Peek 'head').Count -ge 1 } 5000
$gpos = $boardRx.gantryPos
$hq = Peek 'head'
Check ($all -and ([long]$boardRx.stats.gantry.stream - $s0) -eq 300 -and (Peek 'gantry').Count -eq 0 -and $gpos.text -eq 'x,299,-299,s' -and $gpos.x -eq 299 -and $gpos.y -eq -299) "(4) 300 position lines from the gantry: counted (300), the latest kept (x,299,-299,s), none queued"
Check (([long]$boardRx.stats.gantry.heartbeats - $hbG) -eq 20 -and ([long]$boardRx.stats.head.heartbeats - $hbH) -eq 20 -and @($hq | Where-Object { $_.text -eq 't' }).Count -eq 0) "(4) 20 heartbeats from each board: counted, none queued"
Check ($hq.Count -eq 1 -and $hq[0].text -eq 'x,5,5,s' -and $hq[0].kind -eq 'gantry_pos') "(4) a position line from the HEAD's address is not the gantry's stream: it is queued as the head's"
Drain

# ==========================================================================================
# (5) The real Invoke-HeadInit, the board's replies fired from the head's address
# ==========================================================================================
$script:frames.Clear()
# $script:tP is the stopwatch reading when the stub sends P (-1 when the reset never sent it): the detail of a failure
# says how much of the time came before P was sent and how much after, so a slow CI run shows which part was slow.
$script:tP = -1.0
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; $script:tP = $sw.Elapsed.TotalSeconds; Send-From $HeadIp 'P' }
$machineState.z_homed = $false; $machineState.z_unhomed = @()
for ($n = 1; $n -le 8; $n++) { $machineState.z_heights["z_$n"] = 500 }
$script:headTrace = New-Object System.Collections.ArrayList
$sw = [System.Diagnostics.Stopwatch]::StartNew()
[void]$script:headTrace.Add("start@0")
$hi = Invoke-HeadInit 10
$sw.Stop()
$headTraceText = $script:headTrace -join ' '
$script:headTrace = $null
$heads = @($script:frames | Where-Object { $_ -like 'HEAD:*' })
# The bound is the 10 s this check gives Invoke-HeadInit, not the 3 s it had before. The 3 s had no documented basis, and on CI
# the reset took 3.97 s with every nozzle homed and P read (hamed chose 10 s on 2026-10-23; the P timing in the detail is kept).
# A reset that finishes slower than its own timeout still fails here, and so does any reset that never reports P or a nozzle.
Check ($hi.ok -and $hi.reset_done -and (@($hi.homed) -join ',') -eq '1,2,3,4,5,6,7,8' -and @($hi.missing).Count -eq 0 -and $sw.Elapsed.TotalSeconds -lt 10) "(5) the real head reset, answered z1..z8 then P from 127.0.0.2, homes 8 nozzles and completes in $([Math]::Round($sw.Elapsed.TotalSeconds, 2)) s" ("ok=$($hi.ok) done=$($hi.reset_done) homed=$(@($hi.homed) -join ',') msg=$($hi.msg) P_sent_at=$([Math]::Round($script:tP, 2)) s, returned_at=$([Math]::Round($sw.Elapsed.TotalSeconds, 2)) s, frames: $headTraceText")
"     (5) timing, printed on every run: head frames as cmd@seconds from the start of Invoke-HeadInit: $headTraceText"
$zeroed = $true; for ($n = 1; $n -le 8; $n++) { if ([int]$machineState.z_heights["z_$n"] -ne 0) { $zeroed = $false } }
Check ($zeroed -and $machineState.z_homed -and @($machineState.z_unhomed).Count -eq 0 -and $heads.Count -eq 17 -and $heads[-1] -eq 'HEAD:101w' -and $script:frames.Count -eq 17) "(5) every nozzle recorded at 0; the reset sent its 17 head frames (8 parameters, 8 outputs, 101w) and nothing else"
Check ((@($zLog | Where-Object { $_.cmd -eq '101w' }).Count -ge 1)) "(5) the head reset's 101w is in the Z log"
Check ($hi.reset_token -ceq 'P' -and (@($hi.heard) -join ',') -ceq 'z1,z2,z3,z4,z5,z6,z7,z8,P' -and $hi.heard_extra -eq 0 -and $hi.since_seq -ge 0) "(5) its result says which token ended it (P) and every head report it read, in order: $(@($hi.heard) -join ',')"
$jh = @(Get-Journal 'head.reset')
Write-JournalHeadReset $hi "test"
$jh2 = @(Get-Journal 'head.reset')
$hr = $jh2 | Select-Object -Last 1
Check ($jh2.Count -eq $jh.Count + 1 -and $hr.data.reset_token -ceq 'P' -and (@($hr.data.heard) -join ',') -ceq 'z1,z2,z3,z4,z5,z6,z7,z8,P' -and $hr.data.reset_done -eq $true -and $null -ne $hr.data.since_seq) "(5) ... and the head.reset row records the token and what was heard"
# A P that arrived before the reset began, waiting unread in the queue, does not complete it.
Send-From $HeadIp 'P'
[void](Wait-Until { (Peek 'head').Count -ge 1 })
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" } }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$hi = Invoke-HeadInit 2
$sw.Stop()
Check (-not $hi.reset_done -and $hi.ok -and @($hi.homed).Count -eq 8 -and $sw.Elapsed.TotalSeconds -ge 1.9 -and $hi.msg -like "*did not report the end of its reset (P) within 2 s*") "(5) a P received before the reset began does not complete it: the reset waits its 2 s and says no P came" ("done=$($hi.reset_done) t=$([Math]::Round($sw.Elapsed.TotalSeconds, 2)) msg=$($hi.msg)")
Check ($hi.reset_token -ceq '' -and (@($hi.heard) -join ',') -ceq 'z1,z2,z3,z4,z5,z6,z7,z8') "(5) ... its result names no token, and the earlier P is not among what it heard" (@($hi.heard) -join ',')
Drain

# ==========================================================================================
# (6) Completion only from the head's address
# ==========================================================================================
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $GantryIp 'p'; Send-From $GantryIp 'P' }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$hi = Invoke-HeadInit 2
$sw.Stop()
Check (-not $hi.reset_done -and $sw.Elapsed.TotalSeconds -ge 1.9 -and @($hi.homed).Count -eq 8 -and $hi.reset_token -ceq '' -and @($hi.heard | Where-Object { $_ -ceq 'p' -or $_ -ceq 'P' }).Count -eq 0) "(6) a 'p' (and a 'P') from the gantry's address 127.0.0.3 is NOT the head's completion: the reset waits its full 2 s, and hears neither" ("done=$($hi.reset_done) t=$([Math]::Round($sw.Elapsed.TotalSeconds, 2)) heard=$(@($hi.heard) -join ',')")
Drain
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $HeadIp 'p' }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$hi = Invoke-HeadInit 5
$sw.Stop()
Check ($hi.reset_done -and $sw.Elapsed.TotalSeconds -lt 2 -and $hi.reset_token -ceq 'p') "(6) ... and the same 'p' from the head's address 127.0.0.2 is (done in $([Math]::Round($sw.Elapsed.TotalSeconds, 2)) s, token p)"
$script:onReset = $null
Drain

# ==========================================================================================
# (7) KK, by and bc: counted, recorded, never acted on
# ==========================================================================================
$script:frames.Clear()
$beforeTok = @{ KK = [long]$boardRx.tokens.KK; by = [long]$boardRx.tokens.by; bc = [long]$boardRx.tokens.bc }
$mtBefore = @(Get-Journal 'board.motion_token').Count
$nH = N 'head'; $nG = N 'gantry'; $nF = N 'foreign'
foreach ($w in 'KK', 'by', 'bc') { Send-From $HeadIp $w; Send-From $GantryIp $w; Send-From $ForeignIp $w }
[void](Wait-Until { (N 'head') -ge $nH + 3 -and (N 'gantry') -ge $nG + 3 -and (N 'foreign') -ge $nF + 3 })
Update-BoardReports; Update-BoardReports; Update-BoardReports
Drain
Check ($script:frames.Count -eq 0) "(7) KK, by and bc from both boards and a foreign sender cause zero outbound frames (head, gantry, ZMC, feeders)" ($script:frames -join ' ')
Check (([long]$boardRx.tokens.KK - $beforeTok.KK) -eq 2 -and ([long]$boardRx.tokens.by - $beforeTok.by) -eq 2 -and ([long]$boardRx.tokens.bc - $beforeTok.bc) -eq 2) "(7) each is counted once per board (2 each); the foreign sender's are not"
$mt = @(Get-Journal 'board.motion_token' | Select-Object -Skip $mtBefore)
$mtKeys = @($mt | ForEach-Object { [string]$_.data.board + ':' + [string]$_.data.token } | Sort-Object)
Check ($mt.Count -eq 4 -and ($mtKeys -join ',') -eq 'gantry:by,gantry:KK,head:by,head:KK' -and @($mt | Where-Object { $_.data.acted_on -ne $false }).Count -eq 0 -and @($mt | Where-Object { $_.msg -notlike '*never acts on it*' }).Count -eq 0) "(7) KK and by are recorded as board.motion_token, one per board and token, acted_on false" ($mtKeys -join ',')
$bcRec = @(Get-Journal 'board.report' | Where-Object { $_.data.kind -eq 'outputs_request' })
Check ($bcRec.Count -eq 2 -and @($bcRec | Where-Object { $_.msg -notlike '*never acts on it*' }).Count -eq 0) "(7) bc is recorded as board.report (outputs_request), once per board, and says it is never acted on"
$mtSt = $machineState.boards.motion_tokens
Check ($null -ne $mtSt -and $mtSt.count -eq 6 -and $mtSt.KK -eq 2 -and $mtSt.acted_on -eq $false -and $mtSt.last.token -eq 'bc') "(7) the status counts them (6) and says acted_on false"
$senders2 = 'Send-Head-Udp|Send-Gantry-Udp|Zmc-Exec|Add-FeederStroke|Invoke-Arm|\.Send\('
$tokenFns = @($top | Where-Object { $_ -is $FuncAst -and $_.Extent.Text -match 'start_request|widen_request|outputs_request' })
$sending = @($tokenFns | Where-Object { $_.Extent.Text -match $senders2 } | ForEach-Object { $_.Name })
$workerText = (@($stateStmts | Where-Object { $_.Left.Extent.Text -eq '$boardRxWorker' }) | Select-Object -First 1).Extent.Text
Check ($tokenFns.Count -ge 2 -and $sending.Count -eq 0 -and $workerText -match 'outputs_request' -and $workerText -notmatch $senders2) "(7) no function that names these kinds ($(@($tokenFns | ForEach-Object { $_.Name }) -join ', ')), and not the listener's worker, can send a frame" ($sending -join ', ')

# ==========================================================================================
# (8) A flood: drops counted at the cap, the head's reports kept
# ==========================================================================================
Drain
$boardRx.cap = 1000
$dG = [long]$boardRx.stats.gantry.dropped; $dH = [long]$boardRx.stats.head.dropped; $nG = N 'gantry'; $nH = N 'head'
for ($i = 0; $i -lt 3000; $i++) {
    Send-From $GantryIp ("w$i")
    if ($i -eq 1500) { for ($k = 1; $k -le 5; $k++) { Send-From $HeadIp ("h$k") } }
    if ($i % 50 -eq 49) { [System.Threading.Thread]::Sleep(10) }
}
[void](Wait-Until { (N 'gantry') -ge $nG + 3000 -and (N 'head') -ge $nH + 5 } 20000)
$gotG = (N 'gantry') - $nG
$gq = Peek 'gantry'
$droppedG = [long]$boardRx.stats.gantry.dropped - $dG
Check ($gotG -eq 3000 -and $gq.Count -eq 1000 -and $droppedG -eq 2000 -and $gq[-1].text -eq 'w2999' -and $gq[0].text -eq 'w2000') "(8) 3000 datagrams from the gantry with a cap of 1000: 2000 dropped and counted, the newest 1000 kept (w2000..w2999)" ("received $gotG, queued $($gq.Count), dropped $droppedG, first $($gq[0].text), last $($gq[-1].text)")
$hk = @(); while ($null -ne ($m = Read-HeadReport)) { $hk += $m }
Check (([long]$boardRx.stats.head.dropped - $dH) -eq 0 -and ($hk -join ',') -eq 'h1,h2,h3,h4,h5') "(8) the head's five reports sent mid-flood are all kept and read in order: $($hk -join ',')"
$st = Get-BoardReportStatus
Check ($st.dropped -ge 2000 -and $st.gantry.dropped -ge 2000 -and $st.head.dropped -eq 0) "(8) the status counts the drops per board (gantry $($st.gantry.dropped), head $($st.head.dropped))"
$boardRx.cap = 4096
$capLit = (@($stateStmts | Where-Object { $_.Left.Extent.Text -eq '$boardRx' }) | Select-Object -First 1).Extent.Text
Check ($capLit -match '(?m)^\s*cap = 4096\s*$' -and $capLit -match '(?m)^\s*timeoutMs = 50\s*$' -and $capLit -match '(?m)^\s*clock = \$monoClock\s*$' -and $capLit -match '(?m)^\s*port = 6666\s*$') "(8) the server's own listener: port 6666, cap 4096 per board, 50 ms receive timeout, the clock Get-MonoMs reads"
Drain

# ==========================================================================================
# (9) A bind conflict: bound=false, the reason, the head reset refuses at once, the port taken later
# ==========================================================================================
$port2 = Get-FreePort
$holder = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, $port2)))
. ([scriptblock]::Create($rxStateText))
$boardRx.port = $port2
# A bind retry of 100 ms instead of 1 s, so that the bind below follows the failure's record well inside
# the journal's one-second gate for the listener's rows: the case the review found lost.
$boardRx.retryMs = 100
$boardRxState = ""
$jBefore = @(Get-Journal 'board.report').Count
. ([scriptblock]::Create($startStmt.Extent.Text))
$rx2 = $boardRx; $shell2 = $boardRxShell; $handle2 = $boardRxHandle; $rs2 = $boardRxRunspace
$failed = Wait-Until { -not $boardRx.bound -and $boardRx.bindError } 3000
$why = Get-BoardRxProblem
$stB = Get-BoardReportStatus
Check ($failed -and -not $boardRx.bound -and $why -and $stB.bound -eq $false -and $stB.listening -eq $false -and $stB.bind_error -and $stB.problem -eq $why) "(9) with UDP $port2 held by another program: bound=false, and the reason is kept: '$why'"
Check ($stB.problem_code -ceq 'port_held' -and (Get-BoardRxProblemCode) -ceq 'port_held') "(9) ... and the page's code for it is port_held (the socket's AddressAlreadyInUse)" $stB.problem_code
$script:frames.Clear()
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$hi = Invoke-HeadInit 5
$sw.Stop()
Check ($hi.ok -eq $false -and $hi.code -eq 'board_reports_unbound' -and $script:frames.Count -eq 0 -and $sw.Elapsed.TotalSeconds -lt 1 -and $hi.msg -like "The head reset cannot hear the boards' reports: UDP $port2 is not bound on this PC (*). Nothing was sent to the head board. Close the vendor's software*Then try again.") "(9) the head reset refuses at once ($([Math]::Round($sw.Elapsed.TotalSeconds, 2)) s), before any frame, with code board_reports_unbound and the port named" $hi.msg
# The head reset's own button (/api/head/z-home), run from the server's handler body: its code names
# that button's Persian, not Reset's (review of step 8).
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq "`$urlPath -eq `"$path`"" }, $true) | Select-Object -First 1
    if (-not $if) { return "" }
    $t = $if.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
function Send-Json($o) { $script:answer = $o }
function Send-Refusal([string]$msg, [string]$code = "") { $script:refused = @{ msg = $msg; code = $code } }
function Test-Armed { return $true }
$zhBody = Get-Body "/api/head/z-home"
$script:refused = $null; $script:frames.Clear()
if ($zhBody) { foreach ($once in 1) { . ([scriptblock]::Create($zhBody)) } }
Check ($null -ne $script:refused -and $script:refused.code -ceq 'head_reset_unbound' -and $script:refused.msg -like "The head reset cannot hear the boards' reports: UDP $port2 is not bound*" -and $script:frames.Count -eq 0) "(9) the head reset's own button refuses with code head_reset_unbound, before any frame" ("code=" + $script:refused.code)
Update-BoardReports
$tUnb = Get-MonoMs
$jUnb = @(Get-Journal 'board.report' | Select-Object -Skip $jBefore | Where-Object { $_.data.kind -eq 'listener_unbound' })
Check ($jUnb.Count -eq 1 -and $jUnb[0].data.bind_code -ceq 'port_held' -and $machineState.boards.bound -eq $false -and $machineState.boards.problem_code -ceq 'port_held') "(9) Update-BoardReports records the listener without its port (board.report, listener_unbound, bind_code port_held) and the status says bound=false"
$holder.Close()
$taken2 = Wait-Until { $boardRx.bound } 3000
$tBound = Get-MonoMs
# The main loop's ticks, every 50 ms, until the bind's row is written or 2 s pass. The bind comes well
# inside the second after the failure's row, so the first ticks meet the journal's gate: the change must
# be kept and written once the gate opens, not dropped (review of step 8).
$ticksInGate = 0
$jB = @()
$swB = [System.Diagnostics.Stopwatch]::StartNew()
while ($swB.ElapsedMilliseconds -lt 2000) {
    if ($boardRx.bound -and ((Get-MonoMs) - $tUnb) -lt 900) { $ticksInGate++ }
    Update-BoardReports
    $jB = @(Get-Journal 'board.report' | Select-Object -Skip $jBefore | Where-Object { $_.data.kind -eq 'listener_bound' })
    if ($jB.Count -ge 1) { break }
    [System.Threading.Thread]::Sleep(50)
}
$tRow = Get-MonoMs
Check ($taken2 -and ($tBound - $tUnb) -lt 900 -and $ticksInGate -ge 1) "(9) the port, freed, is bound $([int]($tBound - $tUnb)) ms after the failure's row, and $ticksInGate tick(s) ran inside the journal's 1 s gate" ("bound=$taken2 ticksInGate=$ticksInGate")
Check ($jB.Count -eq 1 -and ($tRow - $tUnb) -lt 2000 -and [long]$jB[0].data.suppressed -eq 0 -and [long]$jB[0].data.bind_tries -ge 2) "(9) ... and its row (listener_bound) is still written, $([int]($tRow - $tUnb)) ms after the failure's, with the postponement not counted as suppressed" ("rows=$($jB.Count) suppressed=$(if ($jB.Count) { $jB[0].data.suppressed })")
for ($i = 0; $i -lt 5; $i++) { Update-BoardReports }
$jB2 = @(Get-Journal 'board.report' | Select-Object -Skip $jBefore | Where-Object { $_.data.kind -like 'listener_*' })
Check ($taken2 -and (Get-BoardRxProblem) -eq "" -and (Get-BoardRxProblemCode) -ceq "" -and $machineState.boards.problem_code -ceq "" -and $jB2.Count -eq 2 -and [long]$boardRx.bindTries -ge 2) "(9) once the other program lets go, the listener takes UDP $port2 by itself (after $($boardRx.bindTries) tries), the problem and its code clear, and the journal holds one row for each change and no more"
$boardRx.run = $false
$stopped2 = Wait-Until { -not $boardRx.bound -and $handle2.IsCompleted } 3000
$free = $null
try { $free = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, $port2))) } catch { }
Check ($stopped2 -and $null -ne $free) "(9) the listener, told to stop, ends its loop and frees the port"
if ($null -ne $free) { $free.Close() }
try { $shell2.Dispose(); $rs2.Close() } catch { }
$boardRx = $rx1; $boardRxShell = $shell1; $boardRxHandle = $handle1; $boardRxRunspace = $rs1

# ==========================================================================================
# (10) Update-BoardReports and $machineState.boards
# ==========================================================================================
Drain
Send-From $GantryIp 'ok'
Send-From $HeadIp 'OK'
[void](Wait-Until { $boardRx.stats.gantry.linkUpUtc -and $boardRx.stats.head.linkUpUtc })
Update-BoardReports
[System.Threading.Thread]::Sleep(1050)
Update-BoardReports
$g0 = N 'gantry'
for ($i = 0; $i -lt 30; $i++) { Send-From $GantryIp ("x,$i,7,s") }
[void](Wait-Until { (N 'gantry') -ge $g0 + 30 })
[System.Threading.Thread]::Sleep(1100)
Update-BoardReports
$b = $machineState.boards
$hz = $b.gantry.rate_hz
Check ($null -ne $b -and $b.bound -eq $true -and $null -ne $b.head -and $null -ne $b.gantry -and $null -ne $b.foreign -and $null -ne $b.motion_tokens -and $b.dropped -ge 2000) "(10) `$machineState.boards carries head, gantry, foreign, dropped, bound and motion_tokens"
Check ($b.gantry.count -eq (N 'gantry') -and $b.head.count -eq (N 'head') -and $b.gantry.age_ms -ge 0 -and $b.gantry.age_ms -lt 5000 -and $b.head.age_ms -ge 0 -and $b.foreign.count -eq (N 'foreign') -and $b.foreign.last_ip -eq $ForeignIp) "(10) each board's count and age_ms, and the foreign senders' count and last address"
Check ($null -ne $hz -and $hz -gt 15 -and $hz -lt 31) "(10) the gantry's rate over the last window: $hz Hz for 30 datagrams in about 1.1 s"
Check ($b.gantry.last_word -eq 'ok' -and $b.head.last_word -eq 'OK' -and $b.gantry.restarted_at -and $b.head.restarted_at -and $b.gantry.link_ups -ge 1 -and $b.head.link_ups -ge 1) "(10) last_word is the newest non-stream report (gantry ok, head OK), and each link-up word sets restarted_at"
Check ($b.gantry.position.x -eq 29 -and $b.gantry.position.y -eq 7 -and $b.gantry.position.note -like "*not the gantry's position*") "(10) the vendor board's own counters are shown as such, never as the gantry's position"
$json = $null; try { $json = $machineState.boards | ConvertTo-Json -Depth 5 -Compress } catch { }
Check ($json -and $json -like '*"count":*' -and $json -like '*"restarted_at":*' -and $json -like '*"rate_hz":*' -and $json -like '*"last_word":*' -and $json -like '*"acted_on":false*') "(10) it serialises for /api/status (depth 5)"
# board.report: at most one per sender and kind every 10 s, the rest counted; no stream recorded.
$jb = @(Get-Journal 'board.report').Count
$e0 = N 'gantry'
for ($i = 0; $i -lt 5; $i++) { Send-From $GantryIp 'B' }
[void](Wait-Until { (N 'gantry') -ge $e0 + 5 })
Update-BoardReports
$mEnd = @(Get-Journal 'board.report' | Select-Object -Skip $jb | Where-Object { $_.data.kind -eq 'motion_end' })
$gate = $journalSync.rate['board.report:gantry:motion_end']
Check ($mEnd.Count -eq 1 -and $mEnd[0].data.board -eq 'gantry' -and $mEnd[0].data.text -eq 'B' -and $null -ne $gate -and [long]$gate.held -eq 4) "(10) five B from the gantry in a row: one board.report (motion_end), four held back and counted"
$streamRec = @(Get-Journal 'board.report' | Where-Object { $_.data.kind -eq 'heartbeat' -or ($_.data.kind -eq 'gantry_pos' -and $_.data.board -eq 'gantry') })
Check ($streamRec.Count -eq 0) "(10) the position stream and the heartbeats are never recorded"
$fRec = @(Get-Journal 'board.report' | Where-Object { $_.data.board -eq 'foreign' })
Check ($fRec.Count -ge 1 -and $fRec[0].data.ip -eq $ForeignIp) "(10) a foreign sender is recorded as such (board.report, board foreign), and its reports are not"
$subjBad = @(@(Get-Journal 'board.report') + @(Get-Journal 'board.motion_token') | Where-Object { $_.subj -cnotmatch '^board:(head|gantry|foreign|listener)$' -or $null -eq $_.data -or ($_.data.board -and $_.subj -ne ('board:' + $_.data.board)) })
Check ($subjBad.Count -eq 0) "(10) every record names its board as subject (board:head, board:gantry, board:foreign, board:listener) and carries its data" (($subjBad | ForEach-Object { $_.subj }) -join ',')

# ==========================================================================================
# (11) The Z log
# ==========================================================================================
# Section (10)'s simulated head 'OK' is a restart when it arrives more than 5 s after the head's init window
# (Register-BoardLinkUp, boardInitGraceMs). Whether it does depends on how long the sections before it took: this
# section passed on a quick run and failed under CPU starvation (2026-10-23: its checks were refused with "The head
# board restarted"). This section tests the Z log, not the restart rule (test_supervision.ps1 tests that), so it starts
# from a cured head: a real head reset answered as in (5). The frames and log entries that reset writes are cleared below.
$script:frames.Clear()
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $HeadIp 'P' }
$hiCure = Invoke-HeadInit 10
Check ($hiCure.ok -and $hiCure.reset_done -and -not $machineState.head_needs_reset) "(11) the head is cured by a real head reset before the Z moves: ok, reset_done, restart flag clear" ("ok=$($hiCure.ok) done=$($hiCure.reset_done) restart=$($machineState.head_needs_reset) msg=$($hiCure.msg)")
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$machineState.z_homed = $true; $machineState.z_unhomed = @(); $machineState.z_heights["z_3"] = 0
$script:frames.Clear()
Send-From $HeadIp 'z,700,s'
[void](Wait-Until { (Peek 'head').Count -ge 1 })
Update-BoardReports
Check ([long]$zLogUnpaired -eq 1 -and $zLog.Count -eq 0) "(11) a z,<pulses>,s with no Z command before it is counted as unpaired"
$mv = @(Invoke-ZMoveIdle 3 200)
$c1 = $zLog | Select-Object -Last 1
Check ($mv.Count -eq 1 -and $mv[0] -eq "" -and $zLog.Count -eq 1 -and $c1.nozzle -eq 3 -and $c1.steps -eq 200 -and $c1.target -eq 200 -and $c1.cmd -eq ($script:frames[0] -replace '^HEAD:', '') -and $c1.mono_ms -gt 0) "(11) Move-NozzleZ answers one string and logs {nozzle 3, steps 200, target 200, its frame, mono_ms}" ("cmd=$($c1.cmd) frames=$($script:frames -join ' ')")
$h0 = N 'head'
Send-From $HeadIp 'z,800,s'; Send-From $HeadIp 'D'; Send-From $GantryIp 'z,900,s'
[void](Wait-Until { (N 'head') -ge $h0 + 2 -and (Peek 'gantry').Count -ge 1 })
Update-BoardReports
$zl = Get-ZLog
$cmd0 = $zl.commands[0]
Check ($zl.commands.Count -eq 1 -and $cmd0.reports.Count -eq 2 -and $cmd0.reports[0].kind -eq 'z_pos' -and $cmd0.reports[0].pulses -eq 800 -and $cmd0.reports[0].after_ms -ge 0 -and $cmd0.reports[1].text -eq 'D') "(11) the head's z,800,s and D are paired with that command; the gantry's z,900,s is not" ("reports: " + (($cmd0.reports | ForEach-Object { $_.text }) -join ','))
$mv2 = @(Invoke-ZMoveIdle 3 -100)
$h0 = N 'head'
Send-From $HeadIp 'z,100,s'
[void](Wait-Until { (N 'head') -ge $h0 + 1 })
Update-BoardReports
$zl = Get-ZLog
Check ($mv2.Count -eq 1 -and $zl.commands.Count -eq 2 -and $zl.commands[0].steps -eq -100 -and $zl.commands[0].reports.Count -eq 1 -and $zl.commands[0].reports[0].pulses -eq 100 -and $zl.commands[1].reports.Count -eq 2) "(11) a later report pairs with the newest command before it, not an older one"
$script:headSendOk = $false
$mv3 = @(Invoke-ZMoveIdle 3 50)
$script:headSendOk = $true
Check ($mv3.Count -eq 1 -and $zLog.Count -eq 2) "(11) a Z frame that did not leave this PC is not logged"
Check ($zl.note -like "*by time only*nothing is decided from it*" -and $zl.unpaired -eq 1) "(11) the log says the pairing is by time only and nothing is decided from it"
# The two GET routes, run from the server's own handler bodies (Get-Body and Send-Json are (9)'s).
$zBody = Get-Body "/api/head/z-log"
$rBody = Get-Body "/api/board-reports"
$script:answer = $null
if ($zBody) { foreach ($once in 1) { . ([scriptblock]::Create($zBody)) } }
$za = $script:answer
$script:answer = $null
if ($rBody) { foreach ($once in 1) { . ([scriptblock]::Create($rBody)) } }
$ra = $script:answer
Check ($null -ne $za -and @($za.commands).Count -eq 2 -and $za.note) "(11) GET /api/head/z-log answers the log"
Check ($null -ne $ra -and $ra.bound -eq $true -and $ra.port -eq $port -and $ra.last.head.text -and $ra.last.gantry.text -and $ra.last.foreign.from -eq $ForeignIp -and $ra.received -eq $boardRx.seq) "(11) GET /api/board-reports answers the listener's state, its counts and the newest report per sender"
# ... and each board's newest reports, oldest first, with their numbers, so that what arrived after a 101w
# and from which address can be read off the PC (review of step 8).
$rh = @($ra.recent.head); $rg = @($ra.recent.gantry)
$hSeqs = @($rh | ForEach-Object { [long]$_.seq })
$ordered = $true; for ($i = 1; $i -lt $hSeqs.Count; $i++) { if ($hSeqs[$i] -le $hSeqs[$i - 1]) { $ordered = $false } }
$rhLast = $rh | Select-Object -Last 1
Check ($rh.Count -ge 2 -and $rh.Count -le 64 -and $ordered -and @($rh | Where-Object { $_.ip -ne $HeadIp }).Count -eq 0 -and $rhLast.text -eq 'z,100,s' -and $rhLast.kind -eq 'z_pos' -and $rhLast.utc -and $null -ne $rhLast.mono_ms -and $null -ne $rhLast.port -and @($rh | Where-Object { $_.text -ceq 'D' }).Count -ge 1) "(11) ... recent.head: the head's newest $($rh.Count) reports, oldest first by seq, each with seq, mono_ms, utc, ip, port, kind and text" (($rh | Select-Object -Last 4 | ForEach-Object { [string]$_.seq + ':' + $_.text }) -join ' ')
Check ($rg.Count -ge 1 -and $rg.Count -le 64 -and @($rg | Where-Object { $_.ip -ne $GantryIp }).Count -eq 0 -and ($rg | Select-Object -Last 1).text -eq 'z,900,s' -and @($rg | Where-Object { $_.kind -eq 'gantry_pos' -or $_.kind -eq 'heartbeat' }).Count -eq 0) "(11) ... recent.gantry: the gantry's newest (at most 64), never its position stream or heartbeats"
$raJson = $null; try { $raJson = $ra | ConvertTo-Json -Depth 5 -Compress } catch { }
Check ($raJson -and $raJson -like '*"recent":*' -and $raJson -like '*"text":"z,100,s"*' -and $raJson -like '*"text":"z,900,s"*') "(11) ... and it serialises with them (depth 5, as Send-Json does)"

# Pairing by when a report ARRIVED, not by when the request thread took it in (review of step 8): a
# z,<pulses>,s that arrives after one Z command, and is still queued when a second command goes out,
# belongs to the first. Pairing by drain order, or a time stamp taken at the drain, would give it to the
# second, with a negative after_ms.
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$machineState.z_heights["z_3"] = 0
$mvA = @(Invoke-ZMoveIdle 3 100)
$h0 = N 'head'
Send-From $HeadIp 'z,111,s'
$queued = Wait-Until { @(Peek 'head' | Where-Object { $_.text -eq 'z,111,s' }).Count -ge 1 }
[System.Threading.Thread]::Sleep(200)
$mvB = @(Invoke-ZMoveIdle 3 -50)
$stillQueued = @(Peek 'head' | Where-Object { $_.text -eq 'z,111,s' }).Count -eq 1
Update-BoardReports
$zt = Get-ZLog
$cB = $zt.commands[0]; $cA = $zt.commands[1]
$repA = @($cA.reports | Where-Object { $_.text -eq 'z,111,s' }) | Select-Object -First 1
Check ($queued -and $stillQueued -and $mvA[0] -eq "" -and $mvB[0] -eq "" -and $zt.commands.Count -eq 2 -and $cA.steps -eq 100 -and $cB.steps -eq -50 -and $null -ne $repA -and @($cB.reports).Count -eq 0) "(11) a z,<pulses>,s that arrived after the +100 command and was still queued when the -50 command went out is paired with the +100, and the -50 has none" ("A: " + (($cA.reports | ForEach-Object { $_.text }) -join ',') + "; B: " + (($cB.reports | ForEach-Object { $_.text }) -join ','))
Check ($null -ne $repA -and [double]$repA.after_ms -ge 0 -and [double]$repA.after_ms -lt 200 -and ([double]$cB.mono_ms - [double]$cA.mono_ms) -ge 200) "(11) ... its after_ms ($(if ($repA) { $repA.after_ms }) ms) is measured from the +100 command and is under the 200 ms before the -50 one"

# A stop's 106r to the head board is in the Z log, stamped just before it left and written after every board
# frame, so a lift's report after a STOP is paired with it, not with the Z move before it (review of step 8).
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$machineState.z_heights["z_3"] = 0
[void](Invoke-ZMoveIdle 3 100)
$script:frames.Clear()
$script:gantrySlowMs = 30
$tS0 = Get-MonoMs
$srec = New-StopRecord
Send-StopBoardFrames $srec
$tS1 = Get-MonoMs
$script:gantrySlowMs = 0
$stopZ = @($zLog | Where-Object { $_.cmd -eq '106r' })
$frameOrder = ($script:frames | Where-Object { $_ -match '106r|101n|102n' }) -join ','
Check ($stopZ.Count -eq 1 -and $null -eq $stopZ[0].nozzle -and [double]$stopZ[0].mono_ms -ge $tS0 - 1 -and [double]$stopZ[0].mono_ms -le $tS1 - 75 -and $frameOrder -eq 'HEAD:106r,GANTRY:101n,GANTRY:102n,GANTRY:106r') "(11) the stop's head 106r is logged once, stamped just before it left ($([Math]::Round([double]$stopZ[0].mono_ms - $tS0, 1)) ms into the stop), before the three slowed gantry frames ($([Math]::Round($tS1 - $tS0, 1)) ms), whose order is unchanged" $frameOrder
$h0 = N 'head'
Send-From $HeadIp 'z,333,s'
[void](Wait-Until { (N 'head') -ge $h0 + 1 })
Update-BoardReports
$zs = Get-ZLog
Check ($zs.commands.Count -eq 2 -and $zs.commands[0].cmd -eq '106r' -and @($zs.commands[0].reports | Where-Object { $_.text -eq 'z,333,s' -and [double]$_.after_ms -ge 0 }).Count -eq 1 -and @($zs.commands[1].reports).Count -eq 0) "(11) ... and a z,<pulses>,s after the STOP is paired with the 106r, not with the Z move before it"
$script:headSendOk = $false
Send-StopBoardFrames (New-StopRecord)
$script:headSendOk = $true
Check (@($zLog | Where-Object { $_.cmd -eq '106r' }).Count -eq 1) "(11) a 106r that did not leave this PC (both tries failed) is not logged"
$stopAst = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Send-StopBoardFrames' }) | Select-Object -First 1
$stopCallNames = @($stopAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and @('Add-ZLogCommand', 'Send-StopFrame', 'Clear-FeederQueue') -contains $n.GetCommandName() }, $true) | Sort-Object { $_.Extent.StartOffset } | ForEach-Object { $_.GetCommandName() })
Check (@($stopCallNames | Where-Object { $_ -eq 'Add-ZLogCommand' }).Count -eq 1 -and $stopCallNames[-1] -eq 'Add-ZLogCommand') "(11) the stop writes its Z log entry once, after its last board frame" ($stopCallNames -join ', ')

# ==========================================================================================
# (12) No listener at all
# ==========================================================================================
# As a test that loads the functions without the listener's state has it: no $boardRx, no ring.
$saved = $boardRx; $savedRing = $boardHeadRing
$boardRx = $null; $boardHeadRing = $null
$threw = ""
try {
    $nr = Read-HeadReport 5
    $pr = Get-BoardRxProblem
    $sq = Get-BoardRxSeq
    Update-BoardReports
    $stN = Get-BoardReportStatus
    $script:frames.Clear()
    $hiN = Invoke-HeadInit 5
} catch { $threw = $_.Exception.Message }
$boardRx = $saved; $boardHeadRing = $savedRing
Check (-not $threw -and $null -eq $nr -and $pr -like '*not set up*' -and $sq -eq -1 -and $stN.bound -eq $false -and $stN.problem_code -ceq 'not_set_up' -and $hiN.code -eq 'board_reports_unbound' -and $script:frames.Count -eq 0) "(12) with no listener, nothing throws, the status says unbound (not_set_up), and the head reset refuses before any frame" $threw

# The listener's other states, each with its code for the page: a listener that has not looped for
# 2 s (stalled) refuses the head reset as an unbound one does; one that has not tried its bind yet is
# binding; a bind error with no code is bind_failed; a code the listener set is passed on as it is.
$saved = $boardRx
$fakeClock = [pscustomobject]@{ Elapsed = [TimeSpan]::FromSeconds(10) }
$states = @(
    @{ st = @{ bound = $true; bindError = ""; bindCode = ""; beat = [double]0; clock = $fakeClock; port = 6666 }; code = 'stalled'; why = 'the listener has not run for 10 s' }
    @{ st = @{ bound = $true; bindError = ""; bindCode = ""; beat = [double]9500; clock = $fakeClock; port = 6666 }; code = ''; why = '' }
    @{ st = @{ bound = $false; bindError = ""; bindCode = ""; beat = $null; clock = $fakeClock; port = 6666 }; code = 'binding'; why = "the listener has not bound the port yet" }
    @{ st = @{ bound = $false; bindError = "Something odd"; bindCode = ""; beat = $null; clock = $fakeClock; port = 6666 }; code = 'bind_failed'; why = "Something odd" }
    @{ st = @{ bound = $false; bindError = "Permission denied"; bindCode = "port_denied"; beat = $null; clock = $fakeClock; port = 6666 }; code = 'port_denied'; why = "Permission denied" }
    @{ st = @{ bound = $false; bindError = "the listener did not start: x"; bindCode = "not_started"; beat = $null; clock = $fakeClock; port = 6666 }; code = 'not_started'; why = "the listener did not start: x" }
)
$wrong = @()
foreach ($c in $states) {
    $boardRx = $c.st
    $gc = Get-BoardRxProblemCode
    $gp = Get-BoardRxProblem
    if ($gc -cne $c.code -or $gp -cne $c.why) { $wrong += ("expected " + $c.code + " / " + $c.why + ", got " + $gc + " / " + $gp) }
}
$boardRx = $states[0].st
$script:frames.Clear()
$hiS = Invoke-HeadInit 5
$boardRx = $saved
Check ($wrong.Count -eq 0) "(12) each state of the listener has its own code for the page: stalled, binding, bind_failed, port_denied, not_started, and none while it is heard" ($wrong -join '; ')
Check ($hiS.ok -eq $false -and $hiS.code -eq 'board_reports_unbound' -and $script:frames.Count -eq 0 -and $hiS.msg -like '*(the listener has not run for 10 s)*') "(12) a listener that has stopped looping refuses the head reset before any frame, as an unbound one does" $hiS.msg
Check ($hiS.msg -like "*UDP 6666 is bound on this PC, but its listener has stopped reading it (the listener has not run for 10 s)*" -and $hiS.msg -notlike '*is not bound*' -and $hiS.msg -notlike "*Close the vendor's software*" -and $hiS.msg -like '*restart this server*') "(12) ... and says the port is bound but not being read, not that it is not bound (review of step 8)" $hiS.msg

# ==========================================================================================
# (13) Static
# ==========================================================================================
$fnNames = @($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Name })
Check (($fnNames -notcontains 'Get-HeadRx') -and ($fnNames -notcontains 'Start-ReportListener') -and ($fnNames -notcontains 'Get-BoardReportKind') -and ($ast.Extent.Text -notmatch 'Get-HeadRx|Start-ReportListener|Get-BoardReportKind')) "(13) Get-HeadRx and v1's Start-ReportListener and Get-BoardReportKind are gone"
$inFn = @($ast.FindAll({ param($n) $n -is $FuncAst }, $true) | Where-Object { $_.Extent.Text -match 'runspacefactory|BeginInvoke|UdpClient\(\s*6666|Bind\(' })
Check ($inFn.Count -eq 0 -and $startStmt.Extent.Text -match '\[runspacefactory\]::CreateRunspace\(\)' -and $startStmt.Extent.Text -match 'BeginInvoke\(\)') "(13) the listener's runspace is started by top-level statements, and no function starts a runspace or binds a socket" (($inFn | ForEach-Object { $_.Name }) -join ', ')
Check ($workerText -match 'ExclusiveAddressUse = \$true' -and $workerText -match 'ReceiveTimeout = \[int\]\$s\.timeoutMs' -and $workerText -notmatch 'ReuseAddress') "(13) the worker binds with ExclusiveAddressUse, the receive timeout, and no address reuse"
$tick = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Invoke-MachineTick' }) | Select-Object -First 1).Extent.Text
$init = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Invoke-HeadInit' }) | Select-Object -First 1).Extent.Text
Check ($tick -match '(?m)^\s*Update-BoardReports\s*$' -and $init -match '\$since = Get-BoardRxSeq' -and $init -notmatch '-lt 200' -and $init.IndexOf('Get-BoardRxRefusalParts') -gt 0 -and $init.IndexOf('Get-BoardRxRefusalParts') -lt $init.IndexOf('Send-Head-Udp')) "(13) the tick calls Update-BoardReports; the head reset checks the listener before its first frame and takes the seq instead of draining 200"
$homeB = Get-Body "/api/datum/home"
$resetB = Get-Body "/api/datum/reset"
Check ($homeB.IndexOf('Get-BoardRxRefusalParts') -gt 0 -and $homeB.IndexOf('Get-BoardRxRefusalParts') -lt $homeB.IndexOf('$machineState.datum_set = $false') -and $resetB.IndexOf('Get-BoardRxRefusalParts') -gt 0 -and $resetB.IndexOf('Get-BoardRxRefusalParts') -lt $resetB.IndexOf('Invoke-Arm')) "(13) Reset checks the listener before the arm, and homing before the datum is cleared"
$loopText = (@($top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] }) | Select-Object -Last 1).Extent.Text
Check ($resetB.IndexOf('$resetArmedHere = $true') -gt 0 -and $resetB.IndexOf('$resetArmedHere = $true') -lt $resetB.IndexOf('Invoke-Arm') -and $homeB -match 'if \(\$resetArmedHere\)' -and $loopText -match '(?m)^\s*\$resetArmedHere = \$false\s*$') "(13) Reset marks an arm it made in this request, every request starts unmarked, and homing reads the mark for its refusal (board_reports_unbound_armed)"

# ==========================================================================================
# (15) Each take is bounded (review of step 8)
# ==========================================================================================
# Reports queued as the listener queues them, numbered after everything received so far, $perBoard to
# each board named, alternating, so that the two queues interleave by seq.
function Add-Backlog([int]$perBoard, [string]$tag, [string[]]$boardsTo = @('gantry', 'head')) {
    [System.Threading.Monitor]::Enter($boardRx.lock)
    try {
        for ($i = 0; $i -lt $perBoard; $i++) {
            foreach ($b in $boardsTo) {
                $seq = [long]$boardRx.seq + 1
                $boardRx.seq = $seq
                $ip = $GantryIp
                if ($b -eq 'head') { $ip = $HeadIp }
                $boardRx.queues[$b].Enqueue(@{ board = $b; kind = 'word'; text = ($tag + $b.Substring(0, 1) + $i); seq = $seq; mono_ms = (Get-MonoMs); utc = '2026-10-20T00:00:00.000Z'; ip = $ip; port = 1; len = 4 })
            }
        }
    } finally { [System.Threading.Monitor]::Exit($boardRx.lock) }
}
Drain
Check ([int]$boardRxTakeMax -eq 256 -and (@($stateStmts | Where-Object { $_.Left.Extent.Text -eq '$boardRxTakeMax' }) | Select-Object -First 1).Extent.Text -match '=\s*256\s*$') "(15) the server's bound on one take is 256 reports"
Add-Backlog 4096 'b'
$w0 = Get-BoardRxWaiting
$swT = [System.Diagnostics.Stopwatch]::StartNew()
$n1 = Receive-BoardReports
$ms1 = [Math]::Round($swT.Elapsed.TotalMilliseconds, 1)
$w1 = Get-BoardRxWaiting
$hq0 = (Peek 'head')[0]; $gq0 = (Peek 'gantry')[0]
$hTail = @($boardHeadRing | Select-Object -Last 128 | ForEach-Object { $_.text })
$gTail = @($boardGantryRing | ForEach-Object { $_.text })
Check ($w0 -eq 8192 -and $n1 -eq 256 -and $w1 -eq 7936) "(15) with both queues full (2 x 4096), one take hands on 256 reports and leaves 7936 queued (that take: $ms1 ms on this machine)" "waiting $w0 -> $w1, taken $n1"
Check ($hTail[0] -eq 'bh0' -and $hTail[127] -eq 'bh127' -and $gTail.Count -eq 64 -and $gTail[0] -eq 'bg64' -and $gTail[63] -eq 'bg127' -and $hq0.text -eq 'bh128' -and $gq0.text -eq 'bg128') "(15) ... the oldest 256 by seq across both boards (head bh0..bh127, gantry bg0..bg127), and the queues go on from bh128 and bg128; the gantry's ring keeps its newest 64"
$calls = 1; $total = $n1; $over = 0; $maxMs = $ms1
while ($calls -lt 100) {
    $swT.Restart()
    $k = Receive-BoardReports
    $ms = $swT.Elapsed.TotalMilliseconds
    if ($k -eq 0) { break }
    $calls++; $total += $k
    if ($k -gt 256) { $over++ }
    if ($ms -gt $maxMs) { $maxMs = [Math]::Round($ms, 1) }
}
$ringSeqs = @($boardHeadRing | ForEach-Object { [long]$_.seq })
$asc = $true; for ($i = 1; $i -lt $ringSeqs.Count; $i++) { if ($ringSeqs[$i] -le $ringSeqs[$i - 1]) { $asc = $false } }
Check ($total -eq 8192 -and $calls -eq 32 -and $over -eq 0 -and (Get-BoardRxWaiting) -eq 0 -and $asc -and ($boardHeadRing | Select-Object -Last 1).text -eq 'bh4095') "(15) the backlog is taken in 32 calls of at most 256 each, every report once and in order (the slowest call: $maxMs ms)" "calls $calls, total $total, over $over"

# A STOP during a head reset with a full backlog is served after one batch, not after the whole backlog.
Drain
Add-Backlog 4096 's'
$script:stopCalls = 0
function Test-StopRequested { $script:stopCalls++; return ($script:stopCalls -ge 2) }
$script:onReset = $null
$wB = Get-BoardRxWaiting
$hiB = Invoke-HeadInit 5
$takenB = $wB - (Get-BoardRxWaiting)
function Test-StopRequested { return $false }
Check ($hiB.msg -like 'Stopped by the operator*' -and $script:stopCalls -eq 2 -and $takenB -ge 1 -and $takenB -le 256) "(15) a STOP during a head reset with 8192 reports queued is served after one take: $takenB taken before it" "msg=$($hiB.msg) stopCalls=$($script:stopCalls)"

# The head's z1..z8 and P, behind 4096 of the gantry's reports, still complete the reset.
Drain
$script:onReset = { Add-Backlog 4096 'r' @('gantry'); for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $HeadIp 'P' }
$swB = [System.Diagnostics.Stopwatch]::StartNew()
$hiC = Invoke-HeadInit 10
$swB.Stop()
$script:onReset = $null
Check ($hiC.ok -and $hiC.reset_done -and $hiC.reset_token -ceq 'P' -and @($hiC.homed).Count -eq 8 -and (@($hiC.heard) -join ',') -ceq 'z1,z2,z3,z4,z5,z6,z7,z8,P' -and $swB.Elapsed.TotalSeconds -lt 8) "(15) a head reset whose z1..z8 and P arrive behind 4096 of the gantry's reports still completes ($([Math]::Round($swB.Elapsed.TotalSeconds, 2)) s)" "done=$($hiC.reset_done) homed=$(@($hiC.homed) -join ',') heard=$(@($hiC.heard) -join ',')"
Drain

# ==========================================================================================
# (16) The real cap: 4096 per board, and a flood past it
# ==========================================================================================
# The defaults, not test caps: 3000 gantry reports queue without a drop; 3000 more drop exactly the 1904 that
# pass the cap, the oldest first, and the head's five reports sent between the two floods are kept in order.
Drain
$boardRx.cap = 4096
$dG0 = [long]$boardRx.stats.gantry.dropped; $dH0 = [long]$boardRx.stats.head.dropped; $nG0 = N 'gantry'; $nH0 = N 'head'
for ($i = 0; $i -lt 3000; $i++) { Send-From $GantryIp ("g$i"); if ($i % 50 -eq 49) { [System.Threading.Thread]::Sleep(10) } }
[void](Wait-Until { (N 'gantry') -ge $nG0 + 3000 } 20000)
$firstQ = (Peek 'gantry').Count
$firstDrop = [long]$boardRx.stats.gantry.dropped - $dG0
for ($k = 1; $k -le 5; $k++) { Send-From $HeadIp ("H$k") }
[void](Wait-Until { (N 'head') -ge $nH0 + 5 } 5000)
for ($i = 0; $i -lt 3000; $i++) { Send-From $GantryIp ("G$i"); if ($i % 50 -eq 49) { [System.Threading.Thread]::Sleep(10) } }
[void](Wait-Until { (N 'gantry') -ge $nG0 + 6000 } 20000)
$gq16 = Peek 'gantry'
$hq16 = Peek 'head'
$dropped16 = [long]$boardRx.stats.gantry.dropped - $dG0
Check ($firstQ -eq 3000 -and $firstDrop -eq 0) "(16) at the real cap of 4096, 3000 gantry reports queue with none dropped (queued $firstQ, dropped $firstDrop)"
Check ($gq16.Count -eq 4096 -and $dropped16 -eq 1904 -and $gq16[0].text -ceq 'g1904' -and $gq16[-1].text -ceq 'G2999') "(16) a second 3000 push the queue past 4096: 1904 dropped and counted, the newest 4096 kept, the oldest g1904" ("queued $($gq16.Count), dropped $dropped16, first $($gq16[0].text), last $($gq16[-1].text)")
Check (([long]$boardRx.stats.head.dropped - $dH0) -eq 0 -and (@($hq16 | ForEach-Object { $_.text }) -join ',') -ceq 'H1,H2,H3,H4,H5') "(16) the head's five reports sent between the floods are kept, in order, and none is dropped: $(@($hq16 | ForEach-Object { $_.text }) -join ',')"
Drain
$boardRx.cap = 4096

# ==========================================================================================
# (17) The Z log is stamped before the frame is sent (plan step 8, review)
# ==========================================================================================
# A stub board answers the Z move at once ($script:replyTo): the report reaches the listener before Move-NozzleZ
# returns. Stamped after the send, the command would be later than its own report and the report would pair
# with the Z move before it, which is what check (17a) would catch.
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$machineState.z_homed = $true; $machineState.z_unhomed = @()
$machineState.z_heights["z_3"] = 500
[void](Invoke-ZMoveIdle 3 -100)
$zFrame100 = { param([int]$steps) return ("00" + ($steps * $headCfg.z_down_sign) + $nozzleLetters[3].ToUpper()) }
$script:replyTo = (& $zFrame100 100)
$script:replyText = 'z,444,s'
$mvR = @(Invoke-ZMoveIdle 3 100)
$script:replyTo = $null
Update-BoardReports
$zr = Get-ZLog
$cR = $zr.commands[0]; $cPrev = $zr.commands[1]
$rr = @($cR.reports | Where-Object { $_.text -eq 'z,444,s' })
Check ($mvR[0] -eq "" -and $zr.commands.Count -eq 2 -and $cR.steps -eq 100 -and $rr.Count -eq 1 -and @($cPrev.reports).Count -eq 0 -and $zr.unpaired -eq 0) "(17a) a report the Z move causes, taken in before Move-NozzleZ returns, pairs with that move, not with the one before it" ("commands=$($zr.commands.Count) newest=$($cR.steps) newest reports=$(@($cR.reports | ForEach-Object { $_.text }) -join ',') previous reports=$(@($cPrev.reports).Count) unpaired=$($zr.unpaired)")
Check ($rr.Count -eq 1 -and [long]$rr[0].seq -gt [long]$cR.seq -and [double]$rr[0].after_ms -ge 0) "(17a) ... the report's number is above the move's, so it arrived after the frame was sent, and its after_ms is not negative" ("report seq $(if ($rr.Count) { $rr[0].seq }), move seq $($cR.seq), after_ms $(if ($rr.Count) { $rr[0].after_ms })")

# The head reset's 101w: logged once it was handed to the network, stamped before it, so a report it causes pairs with it.
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$script:replyTo = '101w'
$script:replyText = 'z,777,s'
$hiR = Invoke-HeadInit 0.3
$script:replyTo = $null
Update-BoardReports
$zw = Get-ZLog
$c101 = @($zw.commands | Where-Object { $_.cmd -eq '101w' }) | Select-Object -First 1
$rep101 = @($c101.reports | Where-Object { $_.text -eq 'z,777,s' }) | Select-Object -First 1
Check ($null -ne $c101 -and $null -ne $rep101 -and [long]$rep101.seq -gt [long]$c101.seq -and [double]$rep101.after_ms -ge 0) "(17b) a report the 101w causes pairs with the 101w, with a larger number: the reset's 101w is stamped before it leaves" ("101w seq $(if ($c101) { $c101.seq }), report seq $(if ($rep101) { $rep101.seq })")

# The lifts' state as one line, for the checks that a refused command leaves it as it was (review 3).
function Get-ZState {
    $zh = @(); foreach ($k in @($machineState.z_heights.Keys | Sort-Object)) { $zh += ("$k=" + $machineState.z_heights[$k]) }
    return ("homed=" + $machineState.z_homed + " unhomed=" + (@($machineState.z_unhomed) -join ",") + " heights=" + ($zh -join ";"))
}
# A 101w this PC could not send: not logged, the wait is kept, and the reset is not ok (however the board is heard).
# Nothing about the lifts is written by it either (review 3): the state is set before each call and checked after.
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$script:frames.Clear()
$machineState.z_homed = $true; $machineState.z_unhomed = @(); $machineState.z_heights["z_1"] = 300
$zs17n = Get-ZState
$script:headSendOk = $false
$sw17 = [System.Diagnostics.Stopwatch]::StartNew()
$hiN = Invoke-HeadInit 0.4
$sw17.Stop()
$script:headSendOk = $true
$n101 = @($zLog | Where-Object { $_.cmd -eq '101w' }).Count
Check ($hiN.ok -eq $false -and $hiN.code -eq 'head_reset_not_sent' -and $hiN.msg -like "*The reset command 101w did not leave this PC (no reason was given), so the head board was not asked to reset.*" -and $n101 -eq 0 -and ($script:frames -contains 'HEAD:101w') -and $sw17.Elapsed.TotalSeconds -ge 0.35) "(17c) a 101w this PC could not send is not logged, the reset is not ok, carries its code and says why, and it waits its time as before ($([Math]::Round($sw17.Elapsed.TotalSeconds, 2)) s)" ("ok=$($hiN.ok) code=$($hiN.code) logged=$n101 msg=$($hiN.msg)")
Check ((Get-ZState) -eq $zs17n) "(17c) ... and with nothing heard, the lifts' state is left as it was (homed, unhomed and heights)" ("before: $zs17n | after: $(Get-ZState)")
$machineState.z_homed = $false; $machineState.z_unhomed = @(1..8); $machineState.z_heights["z_1"] = 300
$zs17u = Get-ZState
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $HeadIp 'P' }
$script:headSendOk = $false
$hiU = Invoke-HeadInit 3
$script:headSendOk = $true
$script:onReset = $null
Check ($hiU.ok -eq $false -and $hiU.code -eq 'head_reset_not_sent' -and $hiU.reset_done -and @($hiU.homed).Count -eq 8 -and $hiU.msg -like "Head reset NOT done.*did not leave this PC*") "(17c) ... and even when the head's own z1..z8 and P are heard in that wait, the reset is not ok: it was not run" ("ok=$($hiU.ok) done=$($hiU.reset_done) homed=$(@($hiU.homed).Count) msg=$($hiU.msg)")
Check ((Get-ZState) -eq $zs17u) "(17c) ... and when they are heard, the lifts' state is still as it was: nothing homed, nozzle 1 at 300 steps (a late z1..z8 is no answer to a reset that did not run)" ("before: $zs17u | after: $(Get-ZState)")

# (17e) A parameter frame this PC could not send is named in the reset's message, and the reset still runs as before.
# (The refusal decision is a behaviour decision not taken here: SAFETY-RESIDUALS.md, 2026-10-20, Deviations.)
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$script:frames.Clear()
$script:headFailCmds = @('61100p')
$script:onReset = { for ($n = 1; $n -le 8; $n++) { Send-From $HeadIp "z$n" }; Send-From $HeadIp 'P' }
$hiP = Invoke-HeadInit 3
$script:onReset = $null
$script:headFailCmds = @()
Check ($hiP.ok -eq $true -and $hiP.msg -like "*Frames of the parameter set that did NOT leave this PC: 61100p.*" -and ($script:frames -contains 'HEAD:101w') -and ($script:frames -contains 'HEAD:61100p')) "(17e) a parameter frame this PC could not send is named in the reset's message, and the reset still runs (ok, its 101w sent)" ("ok=$($hiP.ok) msg=$($hiP.msg)")
Drain

# ==========================================================================================
# (18) A stop's 106r is stamped before it leaves (plan step 8, review)
# ==========================================================================================
Drain
$zLog.Clear(); $zLogUnpaired = [long]0
$machineState.z_homed = $true; $machineState.z_unhomed = @()
$machineState.z_heights["z_3"] = 300
[void](Invoke-ZMoveIdle 3 50)
$script:replyTo = '106r'
$script:replyText = 'z,888,s'
Send-StopBoardFrames (New-StopRecord)
$script:replyTo = $null
Update-BoardReports
$zs18 = Get-ZLog
$cS = $zs18.commands[0]
$repS = @($cS.reports | Where-Object { $_.text -eq 'z,888,s' })
Check ($cS.cmd -eq '106r' -and $repS.Count -eq 1 -and [long]$repS[0].seq -gt [long]$cS.seq -and $zs18.commands[1].cmd -ne '106r' -and @($zs18.commands[1].reports).Count -eq 0) "(18) a head report the stop's 106r causes, taken in before the stop returns, pairs with the 106r, and its number is above the 106r's, not with the Z move before it" ("newest=$($cS.cmd) reports=$(@($cS.reports | ForEach-Object { $_.text }) -join ',') seq 106r $($cS.seq)")
Drain

# ==========================================================================================
# (19) Static: each stamp is read before its frame is sent, and the stamp reads nothing else
# ==========================================================================================
$zsFn = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Get-ZLogStamp' }) | Select-Object -First 1).Extent.Text
$mvFn = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Move-NozzleZ' }) | Select-Object -First 1).Extent.Text
$initFn = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Invoke-HeadInit' }) | Select-Object -First 1).Extent.Text
$stopFn = (@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Send-StopBoardFrames' }) | Select-Object -First 1).Extent.Text
# The function's text with every comment blanked, character for character, so that positions still line up
# with the text and a comment that names a pattern cannot match it (review 3). Parsed, not guessed at.
function Get-CodeText([string]$text) {
    $errs = $null; $toks = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$toks, [ref]$errs)
    $chars = $text.ToCharArray()
    foreach ($t in $toks) {
        if ($t.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment) {
            for ($i = $t.Extent.StartOffset; $i -lt $t.Extent.EndOffset; $i++) { $chars[$i] = [char]' ' }
        }
    }
    return -join $chars
}
# Positions of CODE, not comments: the first match of each pattern in a function's text, or -1.
function Find-Code([string]$text, [string]$pattern) {
    $m = [regex]::Match((Get-CodeText $text), $pattern)
    if ($m.Success) { return $m.Index }
    return -1
}
Check ($zsFn -and (Get-CodeText $zsFn) -notmatch 'Send-|Write-Journal|Add-ZLogCommand|\.Add\(|Set-|Out-|Write-') "(19) Get-ZLogStamp only reads the listener's clock and number; it sends, journals and writes nothing"
$fcSelf1 = Find-Code '# $zStamp = Get-ZLogStamp' '\$zStamp = Get-ZLogStamp'
$fcSelf2 = Find-Code '$zStamp = Get-ZLogStamp' '\$zStamp = Get-ZLogStamp'
Check ($fcSelf1 -eq -1 -and $fcSelf2 -eq 0) "(19) Find-Code finds a pattern in code and never in a comment that names it" "comment=$fcSelf1 code=$fcSelf2"
$a = Find-Code $mvFn '\$zStamp = Get-ZLogStamp'; $b = Find-Code $mvFn 'Send-Head-Udp \$zFrame'; $c = Find-Code $mvFn 'Add-ZLogCommand \$noz \$steps'
Check ($a -ge 0 -and $b -gt $a -and $c -gt $b) "(19) Move-NozzleZ reads its stamp before the Z frame is sent, and logs the command after it" "stamp at $a, send at $b, log at $c"
$a = Find-Code $initFn '\$zStamp101 = Get-ZLogStamp'; $b = Find-Code $initFn '\$sent101w = \[bool\]\(Send-Head-Udp "101w"\)'; $c = Find-Code $initFn 'Add-ZLogCommand \$null \$null \$null "101w" \$zStamp101'
Check ($a -ge 0 -and $b -gt $a -and $c -gt $b) "(19) Invoke-HeadInit reads the 101w's stamp before the 101w is sent, and logs it only after" "stamp at $a, send at $b, log at $c"
$a = Find-Code $stopFn '\$headStopAt = Get-ZLogStamp'; $b = Find-Code $stopFn '\$headStop = \[bool\]\(Send-StopFrame \$rec "head" "106r"\)'
$c = Find-Code $stopFn '(?m)^\s*if \(-not \$headStop\) \{ \$headStopAt = \$null \}'; $d = Find-Code $stopFn 'Add-ZLogCommand \$null \$null \$null "106r" \$headStopAt'
Check ($a -ge 0 -and $b -gt $a -and $c -gt $b -and $d -gt $c) "(19) the stop reads the 106r's stamp before its head frame is sent, clears it when that frame did not leave, and logs it after the last frame" "stamp at $a, send at $b, clear at $c, log at $d"

# ==========================================================================================
# (14) The server's own shutdown statements
# ==========================================================================================
foreach ($stmt in $stopStmts) { . ([scriptblock]::Create($stmt.Extent.Text)) }
$down = Wait-Until { -not $rx1.bound } 2000
$free = $null
try { $free = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, $port))) } catch { }
Check ($down -and $handle1.IsCompleted -and $null -ne $free) "(14) the server's shutdown statements stop the listener within 1 s and free UDP $port"
if ($null -ne $free) { $free.Close() }
foreach ($c in $script:senders.Values) { try { $c.Close() } catch { } }

"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
