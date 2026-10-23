# Offline test that the server sends the machine's stop and rest frames when it starts (production-cycle
# plan step 11, the owner's default: "RAPIDSTOP, WDOG=0 and every feeder to rest"). Until now a server that
# was killed left its drives enabled and a feeder's solenoid energised, and a fresh start showed DISARMED over both.
# The start block (Invoke-StartRestState in webui-server.ps1) reads ?WDOG as found, then sends RAPIDSTOP(2), waits
# 300 ms and sends WDOG=0 to the ZMC when it is connected, then the rest frame 01<n>k of all 80 feeders to the
# gantry board, gantry.feeder_rest_gap_ms apart (the owner's answer 2026-10-21: "with a gap"; 50 ms by default),
# whether or not the ZMC is connected. The vacuum and the head board are not touched.
#
# It parses the server and checks where the block sits (once, after the first connection attempt and before
# Sync-Hardware-State and $listener.Start()) and what its text sends. Then it RUNS the real block: the real
# Zmc-Exec on a stand-in for zmotion.dll that records every call and when it was made, the real Send-Gantry-Udp
# on a loopback socket that receives the frames as the gantry board would, the real Write-JournalServerStart, the
# real Try-ConnectZmc and Lock-Gantry, and the top-level console line, run on the block's result. The head
# board's sender is a recorder, which the block must never call.
#
#   (1) placement: one call, after the first Try-ConnectZmc and before Sync-Hardware-State and $listener.Start();
#       the attempt just before it is Try-ConnectZmc -NoRelink, and the first attempt is unchanged
#   (2) the block's text: ?WDOG, then RAPIDSTOP(2), then WDOG=0 after a 300 ms wait, all under $controllerConnected,
#       then the feeders' 01<n>k for n = 1..80, sent once more when the first send fails; no head, vacuum, pump or
#       stop frame named; no output; no return; no call to Disable-Drives, Lock-Gantry, Enable-Drives,
#       Try-ConnectZmc, Sync-Hardware-State, Invoke-Stop or Enter-SafeState
#   (3) a connected start: exactly ?WDOG, RAPIDSTOP(2), WDOG=0, then 01<n>k for n = 1..80, in that order; the
#       loopback socket receives the same 80 frames; the head sender is not called; wdog_as_found is the read;
#       wdog_cleared is true when WDOG=0 returned 0
#   (4) a start with no ZMC: no ZMC call at all and the same 80 frames; wdog_cleared is false
#   (5) a ?WDOG, RAPIDSTOP(2) or WDOG=0 that does not return 0, or a call that throws, is recorded with its code and
#       is not taken for a cleared WDOG; every command is still attempted and nothing escapes
#   (6) a feeder frame whose first send fails is sent once more; one that fails twice is counted (feeders_failed),
#       and the rest go on
#   (7) the block writes nothing to the pipeline and returns nothing, and defining it does no I/O
#   (8) Zmc-Exec answers as before and keeps its last return code, cleared on every call
#   (9) Try-ConnectZmc: by default a connection relinks Y2 (BASE(2) then CONNECT), as before; with -NoRelink it sends
#       the ZMC nothing; the ten-second throttle still applies; and after a -NoRelink connection the block sends no
#       BASE(2) or CONNECT before RAPIDSTOP(2)
#  (10) server.start carries wdog_at_start (the as-found read when the block ran, else the ZMC's ?WDOG),
#       wdog_cleared and feeders_rested, and reads false, 0 and "" when there was nothing to read; null-safe; no
#       pipeline output
#  (11) the console line, run on the block's result: the exact text when connected with each return code, and when
#       not connected; one line each
#  (12) the comments keep every standing residual and the task-0 residual, and the feeder worker's residual is kept
#       word for word, with step 11 recorded as narrowing it and not closing it
#  (13) the pause between the feeder frames: Get-FeederRestGapMs rounds and clamps to 0..100 and falls back to 50 on
#       anything that is not a finite number, whatever the culture; the frames and the pauses interleave exactly (a
#       pause between two feeders, none after the last, one per feeder and not per retry); a gap of 0 sends no
#       pause; the gap is really waited; the config default is 50 and the loader takes a number of any type only;
#       the helper, the config block and the loader are defined before the start block runs
#
# WARNING None of this is a safety function, and a green run proves only that the server's code does what it
# intends against a stand-in controller and loopback sockets. The vendor boards acknowledge nothing, so
# "feeders_rested" counts frames that LEFT this PC; a frame the board never received is not seen. Whether
# RAPIDSTOP(2) halts a move the ZMC was already running, whether it stops a program in task 0, and whether WDOG=0
# drops the drives' enable, are not measured here. The standing residuals are unchanged: a single-channel E-stop
# that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
# travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a
# belief; and no software stop is proven to reach the head board's Z lifts (the effect of 106r is unproven).
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$serverPath = (Resolve-Path $Server).Path
$src = [System.IO.File]::ReadAllText($serverPath)
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
$top = @($ast.EndBlock.Statements)
$tFunc = [System.Management.Automation.Language.FunctionDefinitionAst]
$tCmd = [System.Management.Automation.Language.CommandAst]
$tIf = [System.Management.Automation.Language.IfStatementAst]
$tStr = [System.Management.Automation.Language.StringConstantExpressionAst]
$tRet = [System.Management.Automation.Language.ReturnStatementAst]
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

# ------------------------------------------ 0. the file ------------------------------------------
$bytes = [System.IO.File]::ReadAllBytes($serverPath)
Check ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF -and $src.IndexOf("`r") -lt 0) "webui-server.ps1 keeps its UTF-8 BOM and LF line endings"
$fnAsts = @{}
foreach ($f in @($top | Where-Object { $_ -is $tFunc })) { $fnAsts[$f.Name] = $f }
$startFn = $fnAsts['Invoke-StartRestState']
$needed = 'Invoke-StartRestState', 'Get-FeederRestGapMs', 'Zmc-Exec', 'Send-Gantry-Udp', 'Write-JournalServerStart', 'Try-ConnectZmc', 'Lock-Gantry'
$missing = @($needed | Where-Object { $null -eq $fnAsts[$_] })
Check ($errs.Count -eq 0 -and $missing.Count -eq 0) "the server parses with 0 errors, and defines every function the test runs (missing: $($missing -join ', '))"
if ($fails -gt 0) { "failures: $fails"; exit 1 }

# ------------------------------------------ 1. placement ------------------------------------------
# The index, among the top-level statements, of the first one that calls the named command (function
# definitions are not statements that run, so they are passed over).
function Find-TopCall([string]$name) {
    for ($i = 0; $i -lt $top.Count; $i++) {
        if ($top[$i] -is $tFunc) { continue }
        $hits = @($top[$i].FindAll({ param($n) $n -is $tCmd -and $n.GetCommandName() -eq $name }, $true))
        if ($hits.Count -gt 0) { return $i }
    }
    return -1
}
$startCalls = @($ast.FindAll({ param($n) $n -is $tCmd -and $n.GetCommandName() -eq 'Invoke-StartRestState' }, $true))
$connectTop = Find-TopCall 'Try-ConnectZmc'
$startTop = Find-TopCall 'Invoke-StartRestState'
$syncTop = Find-TopCall 'Sync-Hardware-State'
$listenTop = -1
for ($i = 0; $i -lt $top.Count; $i++) {
    if (-not ($top[$i] -is $tFunc) -and $top[$i].Extent.Text.Contains('$listener.Start()')) { $listenTop = $i; break }
}
Check ($startCalls.Count -eq 1 -and $connectTop -ge 0 -and $connectTop -lt $startTop -and $startTop -ge 0 -and $startTop -lt $syncTop -and $syncTop -lt $listenTop) "one call to Invoke-StartRestState, after the first Try-ConnectZmc and before Sync-Hardware-State and `$listener.Start()"
$prevText = ""
if ($startTop -ge 1) { $prevText = $top[$startTop - 1].Extent.Text }
Check ($prevText -eq 'if (-not $controllerConnected) { [void](Try-ConnectZmc -NoRelink) }' -and $top[$startTop].Extent.Text -eq 'Invoke-StartRestState') "the call comes right after the one connection attempt Sync-Hardware-State would make, which is -NoRelink and guarded by `$controllerConnected"
Check ($connectTop -ge 0 -and $top[$connectTop].Extent.Text -eq '[void](Try-ConnectZmc)') "the first connection attempt is unchanged: [void](Try-ConnectZmc)"
Check ($startCalls.Count -eq 1 -and $startFn.Extent.StartOffset -lt $startCalls[0].Extent.StartOffset) "the function is defined before its call"
# The start block reads gantry.feeder_rest_gap_ms, so it must run after the config block that holds the default and
# after the loader that reads machine-state.json, and the helper the loader calls must already be defined by then.
$cfgTop = -1; $loaderTop = -1
for ($i = 0; $i -lt $top.Count; $i++) {
    if ($cfgTop -lt 0 -and $top[$i] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $top[$i].Left.Extent.Text -eq '$gantryCfg') { $cfgTop = $i }
    if ($loaderTop -lt 0 -and $top[$i] -is $tIf -and $top[$i].Clauses[0].Item1.Extent.Text -eq 'Test-Path $stateFile') { $loaderTop = $i }
}
Check ($cfgTop -ge 0 -and $loaderTop -ge 0 -and $cfgTop -lt $startTop -and $loaderTop -lt $startTop) "the start block runs after the gantry config block and after the machine-state.json loader, so it reads the gap the file set"
$gapFnAst = $fnAsts['Get-FeederRestGapMs']
Check ($null -ne $gapFnAst -and $loaderTop -ge 0 -and $gapFnAst.Extent.StartOffset -lt $top[$loaderTop].Extent.StartOffset -and $gapFnAst.Extent.StartOffset -lt $top[$cfgTop].Extent.StartOffset) "Get-FeederRestGapMs is defined before the loader that calls it runs: a call to a function not yet defined would throw inside the loader's try block and skip the rest of the gantry section"

# ------------------------------------------ 2. the block's text ------------------------------------------
$zmcCalls = @($startFn.Body.FindAll({ param($n) $n -is $tCmd -and $n.GetCommandName() -eq 'Zmc-Exec' }, $true) | Sort-Object { $_.Extent.StartOffset })
$zmcArgs = @($zmcCalls | ForEach-Object { $_.CommandElements[1].Extent.Text })
Check ($zmcCalls.Count -eq 3 -and $zmcArgs[0] -eq '"?WDOG"' -and $zmcArgs[1] -eq '"RAPIDSTOP(2)"' -and $zmcArgs[2] -eq '"WDOG=0"') "the block makes exactly three ZMC calls, in order: ?WDOG (a read, as found), RAPIDSTOP(2), then WDOG=0"
$guardOk = $zmcCalls.Count -eq 3
foreach ($zc in $zmcCalls) {
    $ifs = @($startFn.Body.FindAll({ param($n) $n -is $tIf -and $n.Extent.StartOffset -le $zc.Extent.StartOffset -and $n.Extent.EndOffset -ge $zc.Extent.EndOffset }, $true))
    if (@($ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$controllerConnected' }).Count -eq 0) { $guardOk = $false }
}
Check $guardOk "all three ZMC calls sit under a condition on `$controllerConnected"
$sleeps = @($startFn.Body.FindAll({ param($n) $n -is $tCmd -and $n.GetCommandName() -eq 'Start-Sleep' }, $true))
$waitOk = $zmcCalls.Count -eq 3 -and @($sleeps | Where-Object { $_.Extent.Text -match '-Milliseconds 300$' -and $_.Extent.StartOffset -gt $zmcCalls[1].Extent.StartOffset -and $_.Extent.EndOffset -lt $zmcCalls[2].Extent.StartOffset }).Count -eq 1
Check $waitOk "a 300 ms wait between RAPIDSTOP(2) and WDOG=0, as the stop core waits"
$gantry = @($startFn.Body.FindAll({ param($n) $n -is $tCmd -and $n.GetCommandName() -eq 'Send-Gantry-Udp' }, $true))
$retryOk = @($gantry | Where-Object { $_.Extent.Text -eq 'Send-Gantry-Udp $frame' }).Count -eq 2
Check ($gantry.Count -eq 2 -and $retryOk -and $zmcCalls.Count -eq 3 -and $gantry[0].Extent.StartOffset -gt $zmcCalls[2].Extent.EndOffset) "the feeders' rest frame is the block's only gantry send, made twice at most per feeder (the retry), and comes after the ZMC's"
Check ($startFn.Body.Extent.Text.Contains('for ($n = 1; $n -le 80; $n++)') -and $startFn.Body.Extent.Text.Contains('$frame = "01" + $n + "k"')) "the frame is 01<n>k for n = 1..80"
$strings = @($startFn.Body.FindAll({ param($n) $n -is $tStr }, $true) | ForEach-Object { [string]$_.Value })
$badFrames = @($strings | Where-Object { $_ -match '^(00|10|101|102|106)' -or $_ -eq 'q' })
$forbidden = 'Send-Head-Udp', 'Write-Output', 'Write-Host', 'Out-Host', 'Write-Journal', 'Disable-Drives', 'Lock-Gantry', 'Enable-Drives', 'Try-ConnectZmc', 'Sync-Hardware-State', 'Invoke-Stop', 'Enter-SafeState'
$others = @($startFn.Body.FindAll({ param($n) $n -is $tCmd -and ($n.GetCommandName() -in $forbidden) }, $true))
$returns = @($startFn.Body.FindAll({ param($n) $n -is $tRet }, $true))
Check ($badFrames.Count -eq 0 -and $others.Count -eq 0 -and $returns.Count -eq 0) "no head, vacuum, pump or stop frame is named, the block never calls the head sender, a relink, a stop or a connection, writes no output, and has no return"

# The comment block above the function keeps every standing residual, and the task-0 residual.
$fnPos = $src.IndexOf("`nfunction Invoke-StartRestState")
$blockStart = $src.LastIndexOf("`n`n", [Math]::Max(0, $fnPos)) + 2
$comment = ($src.Substring($blockStart, [Math]::Max(0, $fnPos - $blockStart)) -replace "\r?\n#\s*", " ")
$residuals = @("Server start sends the stop and rest frames", "NOT sent, on purpose", "vacuum", "106r", "NOT done, on purpose", "task 0", "not a safety function", "single-channel and needs a person", "(EDM)", "guard interlock", "travel limit", "racking (Y1 against Y2) is undetected", "acknowledge nothing", "Z height is a belief", "unproven", "stroke video", "ASSUMED to be the rest state")
$gone = @($residuals | Where-Object { $comment.IndexOf($_, [System.StringComparison]::Ordinal) -lt 0 })
Check ($fnPos -gt 0 -and $gone.Count -eq 0) "the block's comment says what it sends and does not send, and keeps every standing residual and the task-0 residual"
if ($gone.Count) { "      missing: " + ($gone -join "; ") }

# ------------------------------------------ 3. the text of Zmc-Exec and Try-ConnectZmc ------------------------------------------
$zText = $fnAsts['Zmc-Exec'].Extent.Text
$clearAt = $zText.IndexOf('$script:zmcLastRc = $null')
$earlyAt = $zText.IndexOf('return ""')
$setAt = $zText.IndexOf('$script:zmcLastRc = [int]$r')
$zmcJournal = @([regex]::Matches($zText, '[^\r\n]*Journal[^\r\n]*') | ForEach-Object { $_.Value.Trim() })
Check ($clearAt -ge 0 -and $clearAt -lt $earlyAt -and $setAt -gt $zText.IndexOf('ZMC_Execute') -and $zText -match '\s+return \$sb\.ToString\(\)\.Trim\(\)' -and $zmcJournal.Count -eq 2) "Zmc-Exec clears its return code before anything else, sets it from ZMC_Execute, and keeps its answer and its journal lines"
$tcz = $fnAsts['Try-ConnectZmc'].Extent.Text
Check ($tcz.StartsWith('function Try-ConnectZmc([switch]$NoRelink) {') -and $tcz.Contains('if (-not $NoRelink -and (Get-Command Lock-Gantry -ErrorAction SilentlyContinue)) { [void](Lock-Gantry) }') -and $tcz.Contains('return $true') -and $tcz.Contains('return $false')) "Try-ConnectZmc takes -NoRelink, and only the relink depends on it"

# ------------------------------------------ 4. the real block, run ------------------------------------------
# A stand-in for zmotion.dll, written here because the test has no controller: ZMC_Execute records each command,
# when it was made (ms on a stopwatch), and answers with the reply for that command (ReplyFor, else Reply) and
# the return code for it (RcFor, else ExecRc), or throws. ZMC_OpenEth answers OpenRc. StubPing stands in for the
# ping that Try-ConnectZmc makes first; the test replaces that one expression in Try-ConnectZmc's text.
if (-not ('ZmcHardware' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
public class StubPing {
    public string Status = "Success";
    public static StubPing Reply() { return new StubPing(); }
}
public class ZmcHardware {
    public static int ExecRc = 0;
    public static Dictionary<string, int> RcFor = new Dictionary<string, int>();
    public static Dictionary<string, string> ReplyFor = new Dictionary<string, string>();
    public static bool ExecThrows = false;
    public static string Reply = "";
    public static int ExecCalls = 0;
    public static int OpenRc = 0;
    public static int OpenCalls = 0;
    public static List<string> Seq = new List<string>();
    public static List<long> Stamps = new List<long>();
    public static Stopwatch Clock = Stopwatch.StartNew();
    public static int ZMC_OpenEth(string ip, out IntPtr handle) { OpenCalls++; handle = new IntPtr(1); return OpenRc; }
    public static int ZMC_Execute(IntPtr handle, string cmd, uint timeoutMs, StringBuilder resp, uint len) {
        ExecCalls++;
        Seq.Add("ZMC:" + cmd);
        Stamps.Add(Clock.ElapsedMilliseconds);
        if (ExecThrows) { throw new InvalidOperationException("stand-in controller: no answer"); }
        string r;
        resp.Append(ReplyFor.TryGetValue(cmd, out r) ? r : Reply);
        int rc;
        return RcFor.TryGetValue(cmd, out rc) ? rc : ExecRc;
    }
}
"@
}
$script:controllerConnected = $true
$zmcHandle = [IntPtr]1
$GantryIp = "127.0.0.1"; $HeadIp = "127.0.0.1"; $ZmcIp = "127.0.0.1"; $Port = 8080
$machineStateLoad = "ok"
$machineState = @{ lock_note = ""; datum_set = $true }
$gantryCfg = @{ y2_direction_verified = $true; y2_connect_ratio = -1; feeder_rest_gap_ms = 0 }
$script:zmcCallTimeoutMs = $null
$script:zmcLastRc = $null
$script:lastConnectTry = [DateTime]::MinValue
$script:journal = New-Object System.Collections.ArrayList
$script:zmcErrors = New-Object System.Collections.ArrayList
$script:connectLog = New-Object System.Collections.ArrayList
$script:headCalls = 0
$script:gantryFail = @()
$script:gantryFailOnce = @()
$script:gantryStamps = New-Object System.Collections.ArrayList
$script:gapOrder = New-Object System.Collections.ArrayList
$script:sleepLog = New-Object System.Collections.ArrayList
$script:skipSleep = $false
$script:journalSync = $null
$script:startRest = $null

# The real definitions, as the server has them. Send-Gantry-Udp is defined under another name, so that the
# wrapper below can record each frame the block asks for before the real sender sends it.
. ([scriptblock]::Create($fnAsts['Zmc-Exec'].Extent.Text))
. ([scriptblock]::Create($startFn.Extent.Text))
. ([scriptblock]::Create($fnAsts['Get-FeederRestGapMs'].Extent.Text))
. ([scriptblock]::Create($fnAsts['Write-JournalServerStart'].Extent.Text))
. ([scriptblock]::Create(($fnAsts['Send-Gantry-Udp'].Extent.Text -replace '^function Send-Gantry-Udp', 'function Invoke-RealSendGantry')))
$pingExpr = '(New-Object System.Net.NetworkInformation.Ping).Send($ZmcIp, 300)'
Check ([regex]::Matches($tcz, [regex]::Escape($pingExpr)).Count -eq 1) "Try-ConnectZmc's ping is the one expression the test replaces with its stand-in"
. ([scriptblock]::Create($tcz.Replace($pingExpr, '[StubPing]::Reply()')))
. ([scriptblock]::Create($fnAsts['Lock-Gantry'].Extent.Text))

# Recorders for what the real functions call. Write-Journal and Write-JournalZmcError are the journal's; the head
# sender is the one the block must never call; Write-JournalZmcConnect is the connect record's.
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data })
}
function Write-JournalZmcError([string]$cmd, $rc, [string]$why) {
    [void]$script:zmcErrors.Add([pscustomobject]@{ cmd = $cmd; rc = $rc; why = $why })
}
function Write-JournalZmcConnect([bool]$ok, $rc, [string]$ping) {
    [void]$script:connectLog.Add([pscustomobject]@{ ok = $ok; rc = $rc; ping = $ping })
}
function Send-Head-Udp([string]$cmd) { $script:headCalls++; return $true }
# Start-Sleep, as the block calls it: every wait is recorded (the order of frames and pauses, and the pauses alone),
# and is really taken unless $script:skipSleep says the run is about the order and not the time.
# It binds as the real cmdlet does (the first positional argument is SECONDS), so a call that passes a bare number
# where milliseconds were meant records 1000 times too much and the test fails.
function Start-Sleep {
    param([Parameter(Position = 0)][double]$Seconds = 0, [int]$Milliseconds = 0)
    $total = [int][Math]::Round($Seconds * 1000) + $Milliseconds
    [void]$script:sleepLog.Add($total)
    [void]$script:gapOrder.Add("SLEEP:" + $total)
    # The block waits 300 ms once and at most 100 ms between frames. A longer wait is a unit slip: stop it here
    # rather than let the test sit through it.
    if ($total -gt 1000) { throw "Start-Sleep asked for $total ms, which is not a wait this block makes" }
    if (-not $script:skipSleep) { Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $total }
}
function Send-Gantry-Udp([string]$cmd) {
    [void]([ZmcHardware]::Seq.Add("GANTRY:" + $cmd))
    [void]$script:gapOrder.Add("GANTRY:" + $cmd)
    [void]$script:gantryStamps.Add([ZmcHardware]::Clock.ElapsedMilliseconds)
    if ($script:gantryFail -contains $cmd) { return $false }
    if ($script:gantryFailOnce -contains $cmd) {
        $script:gantryFailOnce = @($script:gantryFailOnce | Where-Object { $_ -ne $cmd })
        return $false
    }
    return (Invoke-RealSendGantry $cmd)
}

# The gantry board, as a loopback socket of this test's own. The real sender uses $feederSync.gantryPort.
$rx = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, 0)))
$rx.Client.ReceiveTimeout = 300
$feederSync = @{ gantryPort = ([System.Net.IPEndPoint]$rx.Client.LocalEndPoint).Port }
function Read-GantryFrames {
    $got = New-Object System.Collections.ArrayList
    $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
    while ($true) {
        try { $b = $rx.Receive([ref]$from) } catch { break }
        [void]$got.Add([System.Text.Encoding]::ASCII.GetString($b))
    }
    return @($got.ToArray())
}
function Get-Index($arr, $item) {
    for ($i = 0; $i -lt @($arr).Count; $i++) { if ($arr[$i] -eq $item) { return $i } }
    return -1
}

# Puts the stand-in, the recorders and the state into a known start. Reads and drops anything the socket holds.
function Reset-Stand([bool]$connected, [hashtable]$rc = @{}, [bool]$throws = $false, [string[]]$fail = @(), [string[]]$failOnce = @(), [hashtable]$replies = @{}) {
    $zh = [ZmcHardware]
    $zh::Seq.Clear(); $zh::Stamps.Clear(); $zh::ExecCalls = 0; $zh::OpenCalls = 0
    $codes = $zh::RcFor; $codes.Clear(); foreach ($k in $rc.Keys) { $codes[$k] = [int]$rc[$k] }
    $texts = $zh::ReplyFor; $texts.Clear(); foreach ($k in $replies.Keys) { $texts[$k] = [string]$replies[$k] }
    $zh::ExecThrows = $throws
    $zh::Reply = " 12 "
    $zh::ExecRc = 0
    $script:journal.Clear(); $script:zmcErrors.Clear(); $script:connectLog.Clear(); $script:headCalls = 0
    $script:gantryFail = $fail; $script:gantryFailOnce = $failOnce
    $script:gantryStamps.Clear(); $script:gapOrder.Clear(); $script:sleepLog.Clear()
    $script:startRest = $null
    $script:controllerConnected = $connected
    $null = Read-GantryFrames
}

# One start of the block, as the top level makes it: the call, and what was recorded.
function Invoke-OneStart([bool]$connected, [hashtable]$rc = @{}, [bool]$throws = $false, [string[]]$fail = @(), [string[]]$failOnce = @(), [hashtable]$replies = @{}) {
    Reset-Stand $connected $rc $throws $fail $failOnce $replies
    $out = @(); $threw = $null
    try { $out = @(Invoke-StartRestState) } catch { $threw = $_ }
    $seq = @([ZmcHardware]::Seq.ToArray())
    return [pscustomobject]@{
        out = $out; threw = $threw; seq = $seq
        zmc = @($seq | Where-Object { $_.StartsWith("ZMC:") })
        gantry = @($seq | Where-Object { $_.StartsWith("GANTRY:") })
        frames = @(Read-GantryFrames); stamps = @([ZmcHardware]::Stamps.ToArray()); execCalls = [ZmcHardware]::ExecCalls
        head = $script:headCalls; errors = @($script:zmcErrors.ToArray()); rest = $script:startRest
        order = @($script:gapOrder.ToArray()); sleeps = @($script:sleepLog.ToArray()); gstamps = @($script:gantryStamps.ToArray())
    }
}

# Defining the block and the functions it calls sent nothing and called nothing.
Check ([ZmcHardware]::Seq.Count -eq 0 -and [ZmcHardware]::ExecCalls -eq 0 -and $script:headCalls -eq 0 -and $null -eq $script:startRest -and $rx.Available -eq 0) "defining the block sends nothing, calls nothing and sets no state"

# The 80 rest frames, as the block must send them.
$feeders = @(1..80 | ForEach-Object { "01" + $_ + "k" })
$feederSeq = @($feeders | ForEach-Object { "GANTRY:" + $_ })

# (3) connected: ?WDOG, RAPIDSTOP(2), WDOG=0, then the 80 frames
$r1 = Invoke-OneStart $true
$expSeq = @("ZMC:?WDOG", "ZMC:RAPIDSTOP(2)", "ZMC:WDOG=0") + $feederSeq
Check ($r1.out.Count -eq 0 -and $null -eq $r1.threw) "a connected start writes nothing to the pipeline and throws nothing"
Check (($r1.seq -join "|") -eq ($expSeq -join "|")) "connected: ?WDOG, RAPIDSTOP(2), WDOG=0, then 01<n>k for n = 1..80, in that order, and no other command or frame"
Check (($r1.frames -join "|") -eq ($feeders -join "|")) "connected: the loopback socket receives the same 80 rest frames, in order, from this PC"
Check ($r1.stamps.Count -eq 3 -and ($r1.stamps[2] - $r1.stamps[1]) -ge 300) "connected: WDOG=0 is sent at least 300 ms after RAPIDSTOP(2)"
Check ($r1.rest.connected -eq $true -and $r1.rest.wdog_as_found -eq "12" -and [int]$r1.rest.rapidstop_rc -eq 0 -and [int]$r1.rest.wdog_rc -eq 0 -and $r1.rest.wdog_cleared -eq $true -and [int]$r1.rest.feeders_rested -eq 80 -and [int]$r1.rest.feeders_failed -eq 0) "connected: wdog_as_found is the read, both return codes are 0, wdog_cleared is true, and all 80 feeders are counted as sent"
Check ($r1.head -eq 0 -and $r1.errors.Count -eq 0 -and $r1.execCalls -eq 3) "connected: the head board's sender is never called, no ZMC error is recorded, and the ZMC is called three times"

# (4) not connected: no ZMC call, the same 80 frames
$r2 = Invoke-OneStart $false
Check ($r2.out.Count -eq 0 -and $null -eq $r2.threw -and $r2.zmc.Count -eq 0 -and $r2.execCalls -eq 0) "not connected: no ZMC call is made, and nothing is written to the pipeline"
Check (($r2.frames -join "|") -eq ($feeders -join "|") -and (($r2.seq -join "|") -eq ($feederSeq -join "|"))) "not connected: the same 80 rest frames still go to the gantry board, and nothing else"
Check ($r2.rest.connected -eq $false -and $r2.rest.wdog_cleared -eq $false -and $r2.rest.wdog_as_found -eq "" -and $null -eq $r2.rest.rapidstop_rc -and $null -eq $r2.rest.wdog_rc -and [int]$r2.rest.feeders_rested -eq 80) "not connected: wdog_cleared is false, no return code is recorded, and all 80 feeders are counted as sent"

# (5) a RAPIDSTOP(2) that does not return 0
$r3 = Invoke-OneStart $true @{ 'RAPIDSTOP(2)' = 3 }
Check (($r3.zmc -join "|") -eq "ZMC:?WDOG|ZMC:RAPIDSTOP(2)|ZMC:WDOG=0" -and [int]$r3.rest.rapidstop_rc -eq 3 -and [int]$r3.rest.wdog_rc -eq 0 -and $r3.rest.wdog_cleared -eq $true) "RAPIDSTOP(2) answered 3: WDOG=0 is still sent, its own code (0) is what wdog_cleared reports, and RAPIDSTOP(2)'s 3 is kept"
Check ($r3.errors.Count -eq 1 -and $r3.errors[0].cmd -eq "RAPIDSTOP(2)" -and [int]$r3.errors[0].rc -eq 3 -and (($r3.frames -join "|") -eq ($feeders -join "|"))) "RAPIDSTOP(2) answered 3 is recorded once as a ZMC error with its code, and the 80 rest frames still go"

# (5) a WDOG=0 that does not return 0
$r4 = Invoke-OneStart $true @{ 'WDOG=0' = 3 }
Check ($r4.rest.wdog_cleared -eq $false -and [int]$r4.rest.wdog_rc -eq 3 -and (($r4.zmc -join "|") -eq "ZMC:?WDOG|ZMC:RAPIDSTOP(2)|ZMC:WDOG=0") -and $r4.errors.Count -eq 1 -and $r4.errors[0].cmd -eq "WDOG=0" -and [int]$r4.errors[0].rc -eq 3) "WDOG=0 answered 3: wdog_cleared is false, the code is recorded, and all three commands were sent"
Check (($r4.frames -join "|") -eq ($feeders -join "|")) "WDOG=0 answered 3: the 80 rest frames still go"

# (5) a ?WDOG that does not return 0 is recorded; it does not stop the block
$r4b = Invoke-OneStart $true @{ '?WDOG' = 3 }
Check ($r4b.errors.Count -eq 1 -and $r4b.errors[0].cmd -eq "?WDOG" -and [int]$r4b.errors[0].rc -eq 3 -and $r4b.rest.wdog_cleared -eq $true -and (($r4b.frames -join "|") -eq ($feeders -join "|"))) "?WDOG answered 3: it is recorded as a ZMC error, the block still stops and clears, and the 80 rest frames still go"

# (5) a ZMC that throws on every call
$r5 = Invoke-OneStart $true @{} $true
Check ($null -eq $r5.threw -and $r5.out.Count -eq 0 -and $r5.rest.wdog_cleared -eq $false -and $r5.execCalls -eq 3) "a ZMC that throws on every call: nothing escapes, all three commands are still attempted, and wdog_cleared is false"
Check ($r5.errors.Count -eq 3 -and @($r5.errors | Where-Object { $null -eq $_.rc -and $_.why -like "*no answer*" }).Count -eq 3 -and $r5.rest.wdog_as_found -eq "" -and $null -eq $r5.rest.rapidstop_rc -and $null -eq $r5.rest.wdog_rc -and (($r5.frames -join "|") -eq ($feeders -join "|"))) "each throw is recorded with no code and its reason, no return code is taken from a call that threw, and the 80 rest frames still go"

# (6) a feeder frame whose send fails twice is counted, and each failing frame is attempted twice
$fail2 = @("015k", "016k")
$r6 = Invoke-OneStart $true @{} $false $fail2 @()
$expG6 = @(); foreach ($f in $feeders) { $expG6 += ("GANTRY:" + $f); if ($fail2 -contains $f) { $expG6 += ("GANTRY:" + $f) } }
$gotFrames6 = @($feeders | Where-Object { $fail2 -notcontains $_ })
Check ([int]$r6.rest.feeders_rested -eq 78 -and [int]$r6.rest.feeders_failed -eq 2 -and $r6.rest.wdog_cleared -eq $true) "a feeder frame that fails twice is counted (78 sent, 2 failed), and the block carries on"
Check (($r6.gantry -join "|") -eq ($expG6 -join "|") -and (($r6.frames -join "|") -eq ($gotFrames6 -join "|"))) "a frame that fails is sent once more, in place; the two that fail twice are attempted twice; the board receives the 78 that left"

# (6) a feeder frame whose first send fails and whose retry succeeds
$once7 = @("0120k")
$r7 = Invoke-OneStart $true @{} $false @() $once7
$expG7 = @(); foreach ($f in $feeders) { $expG7 += ("GANTRY:" + $f); if ($once7 -contains $f) { $expG7 += ("GANTRY:" + $f) } }
Check ([int]$r7.rest.feeders_rested -eq 80 -and [int]$r7.rest.feeders_failed -eq 0) "a frame whose first send fails and whose retry succeeds is counted as sent (80 sent, 0 failed)"
Check (($r7.gantry -join "|") -eq ($expG7 -join "|") -and (($r7.frames -join "|") -eq ($feeders -join "|"))) "that frame is sent twice, in place, and the board receives all 80 in order"

# (8) Zmc-Exec answers as before, and keeps its return code
Reset-Stand $true
[ZmcHardware]::Reply = " 12 "
$errorsBefore = $script:zmcErrors.Count
$a0 = Zmc-Exec "?X"
$rc0 = $script:zmcLastRc
[ZmcHardware]::ExecRc = 3
$a3 = Zmc-Exec "?X"
$rc3 = $script:zmcLastRc
$errorsAfter3 = $script:zmcErrors.Count
[ZmcHardware]::ExecThrows = $true
$at = Zmc-Exec "?X"
$rcThrow = $script:zmcLastRc
[ZmcHardware]::ExecThrows = $false
$script:controllerConnected = $false
$callsBefore = [ZmcHardware]::ExecCalls
$an = Zmc-Exec "?X"
$rcNot = $script:zmcLastRc
$script:controllerConnected = $true
Check ($a0 -eq "12" -and $rc0 -eq 0 -and $a3 -eq "12" -and $rc3 -eq 3 -and $errorsAfter3 -eq ($errorsBefore + 1) -and $at -eq "" -and $null -eq $rcThrow -and $an -eq "" -and $null -eq $rcNot -and [ZmcHardware]::ExecCalls -eq $callsBefore) "Zmc-Exec answers as before (trimmed; '' when it throws or is not connected) and keeps its last return code (0, 3, none, none)"

# (9) Try-ConnectZmc: the default relinks Y2 after a connection, as it always did
Reset-Stand $false
[ZmcHardware]::Reply = "-1"
$script:lastConnectTry = [DateTime]::MinValue
$cA = Try-ConnectZmc
$seqA = @([ZmcHardware]::Seq.ToArray())
Check ($cA -eq $true -and $script:controllerConnected -and (Get-Index $seqA "ZMC:BASE(2)") -ge 0 -and (Get-Index $seqA "ZMC:CONNECT(-1, 1)") -gt (Get-Index $seqA "ZMC:BASE(2)")) "Try-ConnectZmc with no -NoRelink connects, and Lock-Gantry relinks Y2 (BASE(2), then CONNECT), as before"

# (9) Try-ConnectZmc -NoRelink: the same connection, and the ZMC is sent nothing
Reset-Stand $false
[ZmcHardware]::Reply = "-1"
$script:lastConnectTry = [DateTime]::MinValue
$cB = Try-ConnectZmc -NoRelink
$seqB = @([ZmcHardware]::Seq.ToArray())
Check ($cB -eq $true -and $script:controllerConnected -and $seqB.Count -eq 0 -and [ZmcHardware]::OpenCalls -eq 1) "Try-ConnectZmc -NoRelink connects and sends the ZMC nothing: no relink"

# (9) the ten-second throttle still applies with -NoRelink
$openBefore = [ZmcHardware]::OpenCalls
$cC = Try-ConnectZmc -NoRelink
Check ($cC -eq $false -and [ZmcHardware]::OpenCalls -eq $openBefore) "-NoRelink keeps the ten-second throttle: an attempt straight after one makes no call"

# (9) the start's order: a -NoRelink connection, then the block: no BASE(2) or CONNECT before RAPIDSTOP(2)
Reset-Stand $false
[ZmcHardware]::Reply = "-1"
$script:lastConnectTry = [DateTime]::MinValue
$cD = Try-ConnectZmc -NoRelink
$script:startRest = $null
$outD = @(Invoke-StartRestState)
$seqD = @([ZmcHardware]::Seq.ToArray())
$zmcD = @($seqD | Where-Object { $_.StartsWith("ZMC:") })
$relinkD = @($zmcD | Where-Object { $_ -like "ZMC:BASE*" -or $_ -like "ZMC:CONNECT*" -or $_ -like "ZMC:AXIS_MODE*" -or $_ -like "ZMC:CLUTCH*" -or $_ -like "ZMC:?LINK*" })
Check ($cD -eq $true -and $outD.Count -eq 0 -and (($zmcD -join "|") -eq "ZMC:?WDOG|ZMC:RAPIDSTOP(2)|ZMC:WDOG=0") -and $relinkD.Count -eq 0) "a start whose ZMC connected on the second attempt sends ?WDOG, RAPIDSTOP(2), WDOG=0 and no relink command at all"
Check (($seqD -join "|") -eq ((@("ZMC:?WDOG", "ZMC:RAPIDSTOP(2)", "ZMC:WDOG=0") + $feederSeq) -join "|")) "... and then the 80 rest frames, in order"

# (10) server.start
$script:journalSync = @{ script = $serverPath; dataRoot = "root"; path = "spool" }
$machineStateLoad = "ok"
# (10a) the block ran: wdog_at_start is the ?WDOG the block read before its stop, and the journal makes no ZMC call
$null = Invoke-OneStart $true @{} $false @() @() @{ '?WDOG' = '1' }
$script:journal.Clear()
$jo = @(Write-JournalServerStart)
$ssA = @($script:journal | Where-Object { $_.kind -eq 'server.start' })
Check ($ssA.Count -eq 1 -and $ssA[0].data.wdog_at_start -eq "1" -and $ssA[0].data.wdog_cleared -eq $true -and [int]$ssA[0].data.feeders_rested -eq 80 -and $jo.Count -eq 0 -and [ZmcHardware]::ExecCalls -eq 3) "server.start after a connected block: wdog_at_start is the ?WDOG read before the stop (1), not a cleared value; wdog_cleared true; feeders_rested 80; no ZMC call of its own; no pipeline output"
# (10b) no ZMC
$null = Invoke-OneStart $false
$script:journal.Clear()
$jb = @(Write-JournalServerStart)
$ssB = @($script:journal | Where-Object { $_.kind -eq 'server.start' })
Check ($ssB.Count -eq 1 -and $ssB[0].data.wdog_at_start -eq "" -and $ssB[0].data.wdog_cleared -eq $false -and [int]$ssB[0].data.feeders_rested -eq 80 -and $ssB[0].data.zmc_connected -eq $false -and $jb.Count -eq 0) "server.start with no ZMC: wdog_at_start is empty, wdog_cleared false, feeders_rested 80"
# (10c) no start block ran: the ZMC's ?WDOG is read now, as before
Reset-Stand $true @{} $false @() @() @{ '?WDOG' = '7' }
$script:journal.Clear()
$jc = @(Write-JournalServerStart)
$ssC = @($script:journal | Where-Object { $_.kind -eq 'server.start' })
Check ($ssC.Count -eq 1 -and $ssC[0].data.wdog_at_start -eq "7" -and $ssC[0].data.wdog_cleared -eq $false -and [int]$ssC[0].data.feeders_rested -eq 0 -and [ZmcHardware]::ExecCalls -eq 1 -and $jc.Count -eq 0) "server.start when no start block ran: wdog_at_start is read now (7), wdog_cleared false, feeders_rested 0, and that read is the only ZMC call"
# (10d) a start record with none of its fields
$script:startRest = @{}
$script:journal.Clear()
$threwD = $null
try { $null = @(Write-JournalServerStart) } catch { $threwD = $_ }
$ssD = @($script:journal | Where-Object { $_.kind -eq 'server.start' })
Check ($null -eq $threwD -and $ssD.Count -eq 1 -and $ssD[0].data.wdog_cleared -eq $false -and [int]$ssD[0].data.feeders_rested -eq 0 -and $ssD[0].data.wdog_at_start -eq "") "a start record missing its fields writes server.start with false, 0 and an empty WDOG, and raises nothing"
# (10e) no journal
$script:journalSync = $null
$script:journal.Clear()
$null = @(Write-JournalServerStart)
Check ($script:journal.Count -eq 0) "with no journal, server.start is not written"

# (11) the console line: the statement straight after the block, run on the block's result
$consoleIf = $top[$startTop + 1]
Check ($consoleIf -is $tIf -and $consoleIf.Clauses[0].Item1.Extent.Text -eq '$script:startRest.connected') "the console line is the if statement straight after the block, on the block's result"
$consoleText = $consoleIf.Extent.Text
Check ($consoleText.Contains('Write-Output') -and -not ($consoleText -match 'Write-Host|Write-Journal|Out-Host|Send-|Zmc-Exec')) "the console statement writes only the Start line"
$script:startRest = @{ connected = $true; rapidstop_rc = 0; wdog_rc = 0; feeders_rested = 80 }
$cl1 = @(& ([scriptblock]::Create($consoleText)))
$exp1 = "  Start: ZMC commands attempted: RAPIDSTOP(2) returned 0; WDOG=0 returned 0. Rest frames to the feeders: 80 of 80 left this PC; the boards acknowledge nothing."
Check ($cl1.Count -eq 1 -and [string]$cl1[0] -ceq $exp1) "connected, RAPIDSTOP(2) and WDOG=0 both returned 0: one line, exactly as written"
$script:startRest = @{ connected = $true; rapidstop_rc = $null; wdog_rc = 3; feeders_rested = 78 }
$cl2 = @(& ([scriptblock]::Create($consoleText)))
$exp2 = "  Start: ZMC commands attempted: RAPIDSTOP(2) gave no return code (its call threw; see zmc.execute_error); WDOG=0 returned 3. Rest frames to the feeders: 78 of 80 left this PC; the boards acknowledge nothing."
Check ($cl2.Count -eq 1 -and [string]$cl2[0] -ceq $exp2) "connected, RAPIDSTOP(2) threw and WDOG=0 returned 3: one line, saying which returned nothing, and 78 of 80"
$script:startRest = @{ connected = $false; rapidstop_rc = $null; wdog_rc = $null; feeders_rested = 80 }
$cl3 = @(& ([scriptblock]::Create($consoleText)))
$exp3 = "  Start: the ZMC is not connected, so no command was sent to it. Rest frames to the feeders: 80 of 80 left this PC; the boards acknowledge nothing."
Check ($cl3.Count -eq 1 -and [string]$cl3[0] -ceq $exp3) "not connected: one line, saying no command was sent to the ZMC"

# (12) the comments: the feeder worker's residual, kept word for word, and step 11's narrowing of it
$flat = $src -replace "\r?\n# ", " "
$feederOk = $flat.IndexOf('WARNING Residual, not closed here: a server process killed or frozen between a stroke''s "q" and its last "k" still leaves that solenoid energised. Nothing on the gantry board turns it off (production-cycle plan step 11).', [System.StringComparison]::Ordinal) -ge 0
$narrowOk = $flat.IndexOf('Step 11 (Invoke-StartRestState) narrows this, and does not close it: at each server start "01<n>k" goes to all 80 feeders', [System.StringComparison]::Ordinal) -ge 0 -and $flat.IndexOf('until the next start, and only if those frames arrive.', [System.StringComparison]::Ordinal) -ge 0
$caveatOk = $flat.IndexOf('If the owner''s stroke video shows otherwise, every rest', [System.StringComparison]::Ordinal) -ge 0
Check ($feederOk -and $narrowOk -and $caveatOk) "the feeder worker's residual and its stroke-video caveat are kept word for word, and step 11 is recorded as narrowing it, not closing it, with the k assumption"

# (13) the pause between the feeder frames (gantry.feeder_rest_gap_ms; the owner, 2026-10-21: "with a gap")
# (13a) Get-FeederRestGapMs: a number is rounded and clamped to 0..100; anything else is the default, 50.
$gapCases = @(
    @{ v = $null; e = 50 }, @{ v = $true; e = 50 }, @{ v = $false; e = 50 }, @{ v = ""; e = 50 }, @{ v = "x"; e = 50 },
    @{ v = [double]::NaN; e = 50 }, @{ v = [double]::PositiveInfinity; e = 50 }, @{ v = [double]::NegativeInfinity; e = 50 },
    @{ v = [datetime]'2026-10-21'; e = 50 }, @{ v = [timespan]::FromSeconds(3); e = 50 },
    @{ v = 0; e = 0 }, @{ v = -5; e = 0 }, @{ v = -1e300; e = 0 }, @{ v = 1; e = 1 }, @{ v = 5; e = 5 }, @{ v = 7.4; e = 7 },
    @{ v = 12.6; e = 13 }, @{ v = 20; e = 20 }, @{ v = [long]50; e = 50 }, @{ v = [decimal]35.2; e = 35 }, @{ v = "35"; e = 35 },
    @{ v = 100; e = 100 }, @{ v = 101; e = 100 }, @{ v = 250; e = 100 }, @{ v = 1e300; e = 100 }
)
$gapBad = @()
foreach ($c in $gapCases) {
    $g = Get-FeederRestGapMs $c.v
    if (-not ($g -is [int] -and $g -eq $c.e)) { $gapBad += ("[" + $c.v + "] gave [" + $g + "], wanted " + $c.e) }
}
Check ($gapBad.Count -eq 0) "Get-FeederRestGapMs: 0..100 kept (rounded), below 0 is 0, above 100 is 100, and a null, a bool, a non-number, NaN, an infinity or a date is the default 50 ($($gapCases.Count) cases)"
if ($gapBad.Count) { "      " + ($gapBad -join "; ") }
Check (@(Get-FeederRestGapMs 5).Count -eq 1) "Get-FeederRestGapMs returns exactly one value and writes nothing else"
# The same answers in a culture whose decimal separator is a comma: 12.6 must still be read as 12.6.
$origCultureGap = [System.Threading.Thread]::CurrentThread.CurrentCulture
$deBad = @()
try {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
    foreach ($c in $gapCases) {
        $g = Get-FeederRestGapMs $c.v
        if (-not ($g -is [int] -and $g -eq $c.e)) { $deBad += ("[" + $c.v + "] gave [" + $g + "], wanted " + $c.e) }
    }
} finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $origCultureGap }
Check ($deBad.Count -eq 0) "Get-FeederRestGapMs gives the same answers in a comma-decimal culture (de-DE): a fraction is read with a point"
if ($deBad.Count) { "      " + ($deBad -join "; ") }

# (13b) the frames and the pauses interleave: a pause after each feeder but the last, never after a retry, and the
# 300 ms wait of the ZMC part comes once, before any frame. The order is what is asked; the time is not taken.
$script:skipSleep = $true
function New-GapOrder([int]$gap, [string[]]$dup = @()) {
    $o = @()
    for ($i = 1; $i -le 80; $i++) {
        $o += ("GANTRY:01" + $i + "k")
        if ($dup -contains ("01" + $i + "k")) { $o += ("GANTRY:01" + $i + "k") }
        if ($gap -gt 0 -and $i -lt 80) { $o += ("SLEEP:" + $gap) }
    }
    return $o
}
$gantryCfg.feeder_rest_gap_ms = 20
$g1 = Invoke-OneStart $false
Check (($g1.order -join "|") -eq ((New-GapOrder 20) -join "|") -and @($g1.sleeps).Count -eq 79) "gap 20, ZMC not connected: 01<n>k, a 20 ms pause, 01<n+1>k ... 79 pauses, and none after the 80th frame"
Check ([int]$g1.rest.feeder_gap_ms -eq 20 -and [int]$g1.rest.feeders_rested -eq 80) "the gap used is kept in the start record, `$script:startRest (20; it is not journaled), and all 80 frames are counted"
$g2 = Invoke-OneStart $true
$expOrder2 = @("SLEEP:300") + (New-GapOrder 20)
Check (($g2.order -join "|") -eq ($expOrder2 -join "|") -and $g2.seq[0] -eq "ZMC:?WDOG" -and (($g2.zmc -join "|") -eq "ZMC:?WDOG|ZMC:RAPIDSTOP(2)|ZMC:WDOG=0")) "gap 20, ZMC connected: the 300 ms wait comes once and first, then the 80 frames with 79 pauses of 20 ms; the ZMC part is unchanged"
$g3 = Invoke-OneStart $true @{} $false @("015k", "016k") @("0120k")
Check (($g3.order -join "|") -eq ((@("SLEEP:300") + (New-GapOrder 20 @("015k", "016k", "0120k"))) -join "|") -and @($g3.sleeps | Where-Object { $_ -eq 20 }).Count -eq 79) "a frame sent again (two that fail twice, one that fails once) is followed by one pause, not one per attempt: still 79 pauses of 20 ms"
$g4 = Invoke-OneStart $true @{} $true
Check (($g4.order -join "|") -eq ((@("SLEEP:300") + (New-GapOrder 20)) -join "|") -and $null -eq $g4.threw) "a ZMC that throws on every call changes neither the frames nor the pauses"

$gantryCfg.feeder_rest_gap_ms = 0
$g5 = Invoke-OneStart $true
Check (($g5.order -join "|") -eq ((@("SLEEP:300") + (New-GapOrder 0)) -join "|") -and @($g5.sleeps).Count -eq 1) "gap 0: the old back-to-back burst, with no pause between the frames (the 300 ms wait is the only one)"
$g5b = Invoke-OneStart $false
Check (@($g5b.sleeps).Count -eq 0 -and [int]$g5b.rest.feeder_gap_ms -eq 0 -and $g5b.frames.Count -eq 80) "gap 0, ZMC not connected: no wait at all, all 80 frames, feeder_gap_ms recorded as 0"

foreach ($case in @(@{ cfg = 1; e = 1 }, @{ cfg = 100; e = 100 }, @{ cfg = 250; e = 100 }, @{ cfg = -4; e = 0 }, @{ cfg = $null; e = 50 }, @{ cfg = "x"; e = 50 })) {
    $gantryCfg.feeder_rest_gap_ms = $case.cfg
    $gx = Invoke-OneStart $false
    $nz = @($gx.sleeps | Where-Object { $_ -ne 0 })
    $okx = ($gx.frames.Count -eq 80) -and ([int]$gx.rest.feeder_gap_ms -eq $case.e)
    if ($case.e -gt 0) { $okx = $okx -and ($nz.Count -eq 79) -and (@($nz | Where-Object { $_ -ne $case.e }).Count -eq 0) } else { $okx = $okx -and ($gx.sleeps.Count -eq 0) }
    Check $okx "the start block clamps what it reads, so even an unclamped setting [$($case.cfg)] waits $($case.e) ms between frames"
}
$gantryCfg.Remove('feeder_rest_gap_ms')
$g6 = Invoke-OneStart $false
Check ([int]$g6.rest.feeder_gap_ms -eq 50 -and @($g6.sleeps | Where-Object { $_ -eq 50 }).Count -eq 79) "a setting that is absent from the config is the default: 50 ms"
$gantryCfg.feeder_rest_gap_ms = 0
$script:skipSleep = $false

# (13c) the pause is really waited: 25 ms between the frames, measured on the loopback sender's stopwatch. Windows'
# timer ticks about every 15.6 ms and a Sleep may return up to a tick early, so each interval need only reach gap - 16
# and the mean must reach 80 % of the gap: enough to tell a wait from none, and not a measurement of the board's timing.
$gantryCfg.feeder_rest_gap_ms = 25
$tm = Invoke-OneStart $false
$gaps = @(); for ($i = 1; $i -lt $tm.gstamps.Count; $i++) { $gaps += ($tm.gstamps[$i] - $tm.gstamps[$i - 1]) }
$shortGaps = @($gaps | Where-Object { $_ -lt 9 })
$gapStats = $gaps | Measure-Object -Minimum -Maximum -Average
"INFO gap 25 ms asked, measured between frames: min $($gapStats.Minimum) ms, mean $([Math]::Round($gapStats.Average, 1)) ms, max $($gapStats.Maximum) ms"
Check ($tm.gstamps.Count -eq 80 -and $gaps.Count -eq 79 -and $shortGaps.Count -eq 0 -and $gapStats.Average -ge 20) "gap 25: 79 intervals between consecutive frames, every one at least 9 ms and the mean at least 20 ms (a wait, with a tolerance for Windows' timer tick), 80 frames in all"
Check (($tm.frames -join "|") -eq ($feeders -join "|")) "gap 25: the board still receives the same 80 rest frames, in order"
$gantryCfg.feeder_rest_gap_ms = 0

# (13d) the configuration: the default in the server's own gantry block is 50, and the loader takes a number only.
$cfgAssign = @($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$gantryCfg' })
$loaderIfs = @($ast.FindAll({ param($n) $n -is $tIf -and $n.Clauses[0].Item1.Extent.Text -eq '$loaded.gantry' }, $true))
Check ($cfgAssign.Count -eq 1 -and $loaderIfs.Count -eq 1) "the server has one gantry default block and one loader for the gantry section of machine-state.json"
if ($cfgAssign.Count -eq 1 -and $loaderIfs.Count -eq 1) {
    $cfgText = $cfgAssign[0].Right.Extent.Text
    $loaderText = $loaderIfs[0].Extent.Text
    function Get-LoadedGapFrom($loaded) {
        $gantryCfg = & ([scriptblock]::Create($cfgText))
        & ([scriptblock]::Create($loaderText))
        return $gantryCfg.feeder_rest_gap_ms
    }
    function Get-LoadedGap([string]$json) { return (Get-LoadedGapFrom (ConvertFrom-Json $json)) }
    $loadCases = @(
        @{ j = '{"gantry":{"y2_connect_ratio":-1}}'; e = 50; w = "absent" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":0}}'; e = 0; w = "0" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":5}}'; e = 5; w = "5" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":12.6}}'; e = 13; w = "12.6" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":100}}'; e = 100; w = "100" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":250}}'; e = 100; w = "250" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":-3}}'; e = 0; w = "-3" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":1e300}}'; e = 100; w = "1e300" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":null}}'; e = 50; w = "null" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":true}}'; e = 50; w = "true" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":"35"}}'; e = 50; w = "a string" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":[5]}}'; e = 50; w = "an array" },
        @{ j = '{"gantry":{"feeder_rest_gap_ms":12345678901234567890}}'; e = 100; w = "an integer past a long" }, @{ j = '{"gantry":{"feeder_rest_gap_ms":-12345678901234567890}}'; e = 0; w = "a negative integer past a long" }
    )
    $loadBad = @()
    foreach ($lc in $loadCases) {
        $got = Get-LoadedGap $lc.j
        if (-not ($got -is [int] -and $got -eq $lc.e)) { $loadBad += ($lc.w + " gave [" + $got + "], wanted " + $lc.e) }
    }
    # Windows PowerShell 5.1's ConvertFrom-Json hands a fractional number back as a [decimal], and pwsh 7's as a
    # [double]; an integer is an [int] or a [long]. The loader takes all four, so a JSON file gives the same gap on both.
    $typed = @(
        @{ v = [decimal]12.6; e = 13; w = "a decimal" }, @{ v = [decimal]250.5; e = 100; w = "a large decimal" }, @{ v = [decimal]-2.5; e = 0; w = "a negative decimal" },
        @{ v = [int]7; e = 7; w = "an int" }, @{ v = [long]60; e = 60; w = "a long" }, @{ v = [long]9000000000; e = 100; w = "a long past int" }, @{ v = [double]33.4; e = 33; w = "a double" },
        @{ v = [datetime]'2026-10-21'; e = 50; w = "a date" }
    )
    # pwsh 7 returns a JSON integer past a long as a System.Numerics.BigInteger.
    $bigType = 'System.Numerics.BigInteger' -as [type]
    if ($null -ne $bigType) {
        $typed += @{ v = $bigType::Parse("12345678901234567890"); e = 100; w = "a big integer" }
        $typed += @{ v = $bigType::Parse("-12345678901234567890"); e = 0; w = "a negative big integer" }
        $typed += @{ v = $bigType::Parse("42"); e = 42; w = "a small big integer" }
    }
    $origCultureLoad = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        foreach ($cultureName in 'en-US', 'de-DE') {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($cultureName)
            foreach ($tc in $typed) {
                $got = Get-LoadedGapFrom ([pscustomobject]@{ gantry = [pscustomobject]@{ feeder_rest_gap_ms = $tc.v } })
                if (-not ($got -is [int] -and $got -eq $tc.e)) { $loadBad += ($tc.w + " (" + $cultureName + ") gave [" + $got + "], wanted " + $tc.e) }
            }
        }
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $origCultureLoad }
    Check ($loadBad.Count -eq 0) "the loader: absent, null, true, a string or an array keep the default 50; a number of any type (int, long, double, decimal, big integer) is rounded and clamped to 0..100 ($($loadCases.Count + $typed.Count) cases)"
    if ($loadBad.Count) { "      " + ($loadBad -join "; ") }
    $defCfg = & ([scriptblock]::Create($cfgText))
    Check ($defCfg.feeder_rest_gap_ms -is [int] -and $defCfg.feeder_rest_gap_ms -eq 50 -and $defCfg.zmc_lost_stops -eq $true) "the gantry default block carries feeder_rest_gap_ms = 50, and its other defaults are untouched (zmc_lost_stops stays true)"
}

Check ($comment.Contains('gantry.feeder_rest_gap_ms apart') -and $comment.Contains('0 is the old back-to-back burst') -and $comment.Contains('79 pauses between the feeder frames')) "the block's comment says the frames go gantry.feeder_rest_gap_ms apart, that 0 is the old burst, and what the pauses add to the start-up delay"

$rx.Close()
"failures: $fails"
exit [int]($fails -ne 0)
