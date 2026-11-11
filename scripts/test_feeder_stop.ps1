# Offline test that a stop can no longer leave a feeder solenoid on (production-cycle plan step 3):
# the feeder worker in webui-server.ps1 against Clear-FeederQueue, the halt a stop sets until the
# next arm, the "at rest" time the cycle will read, and the /api/feeder/advance refusals.
#
# It parses the server and takes its REAL feeder block (the $feederSync assignments and the
# $feederWorker scriptblock, run in a runspace of its own as the server runs it), the REAL
# Send-Gantry-Udp, Add-FeederStroke, Clear-FeederQueue, Test-FeederAtRest and Invoke-Arm, and the
# REAL /api/feeder/advance handler body. The gantry board is a UDP socket on 127.0.0.1 at a port
# the system picks: the only frames sent go to it, and no address of the machine is ever used.
#
#   pwsh -NoProfile -File scripts/test_feeder_stop.ps1
#
#   (1) 400 stops issued around the moment a stroke's "q" falls due: no trial may end with "q" as
#       the feeder's last frame. On the code before this step 5 to 30 of 400 did, here.
#   (2) An undisturbed stroke is exactly k, q, k, each gap at least the interval, and the feeder
#       counts as at rest only once the final k has gone. A q sent late by a late pass is still
#       followed by its last k no sooner than the interval. The worker's frames all leave through
#       one kept socket, and under its lock it runs no Sort-Object and makes a socket only after
#       a send that failed, since every stop waits for that lock.
#   (3) After a stop, Add-FeederStroke returns $false and sends nothing until the next arm, and
#       the worker sends nothing while the halt is set.
#   (4) The handler refuses feeder 99, interval 5000 and the other out-of-range values, sending
#       nothing, and refuses a stroke while the feeders are halted.
#
# The gaps are checked on the UTC clock the server's queue runs on, against readings taken in an
# order that makes each one a bound: an arrival is read after its frame was sent, so a slow
# receiving thread can only make a gap look longer, never fail it. Windows may advance that clock
# in steps of up to 15.6 ms, so in real time a gap there can be short by one step (printed).
#
# WARNING None of this is a safety function, and a green run proves only that the server's code
# does what it intends on loopback. The gantry board acknowledges nothing, so "the frame left" is
# all any of it knows; a server killed between a stroke's q and k still leaves that solenoid on.
# The standing residuals are unchanged: a single-channel E-stop that needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
# soft limits live only in the server); racking (Y1 against Y2) undetected; a Z height is a
# belief, because the vendor boards acknowledge nothing; and no software stop is proven to reach
# the head board's Z lifts (106r's effect is unproven).
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"), [int]$Trials = 400)
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$A = [System.Management.Automation.Language.AssignmentStatementAst]
$F = [System.Management.Automation.Language.FunctionDefinitionAst]
$I = [System.Management.Automation.Language.IfStatementAst]
# Plan step 13: the advance handler now refuses while a nozzle is believed down (Get-NozzleDownBoardRefusal), and that gate reads these.
$want = 'Send-Gantry-Udp', 'Add-FeederStroke', 'Clear-FeederQueue', 'Test-FeederAtRest', 'Invoke-Arm', 'Write-Journal', 'Add-JournalCount', 'Get-NozzleDownBoardRefusal', 'Get-BelievedDownNozzles', 'Test-NozzleBelievedDown', 'Get-MonoMs',
    # step S10b (section 5.1): Test-NozzleBelievedDown asks Test-GantryTokenMode first (webui-server.ps1), so the test loads it too
    'Test-GantryTokenMode'
$fnAsts = @($top | Where-Object { $_ -is $F -and $want -contains $_.Name })
$defs = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
# The feeder block's own assignments: those before the journal is handed its state.
$feederLink = $top | Where-Object { $_ -is $I -and $_.Clauses[0].Item2.Extent.Text -match '\$journalSync\.feeder = \$feederSync' } | Select-Object -First 1
$feederAsts = @($top | Where-Object { $_ -is $A -and $_.Extent.Text -match '^\$feeder(Sync|Worker)\b' -and $null -ne $feederLink -and $_.Extent.EndOffset -lt $feederLink.Extent.StartOffset })
$advanceIf = $ast.FindAll({ param($n) $n -is $I -and $n.Clauses[0].Item1.Extent.Text -eq '$urlPath -eq "/api/feeder/advance"' }, $true) | Select-Object -First 1

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $fnAsts.Count -eq $want.Count -and $feederAsts.Count -ge 2 -and $null -ne $advanceIf) "found the feeder block, its functions, Invoke-Arm and the advance handler ($($feederAsts.Count) assignments, $($fnAsts.Count) functions)"
if ($fails -gt 0) { exit 1 }
$advanceBody = $advanceIf.Clauses[0].Item2.Extent.Text
$advanceBody = $advanceBody.Substring(1, $advanceBody.Length - 2)

# ------------------------------- the gantry board, on loopback -------------------------------
# A socket of its own on 127.0.0.1, read by a runspace that stamps each datagram the moment it
# arrives, on the high-resolution clock and on the UTC clock the server's queue runs on.
$rxSync = [hashtable]::Synchronized(@{ run = $true })
$rxSync.frames = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$rxSync.client = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, 0)))
# Long enough that a frame never lands while the reader is busy with a timeout (an exception,
# which costs PowerShell milliseconds and would stamp the frame late); closing the socket at the
# end ends the wait at once.
$rxSync.client.Client.ReceiveTimeout = 1000
$boardPort = ([System.Net.IPEndPoint]$rxSync.client.Client.LocalEndPoint).Port
$rxWorker = {
    param($s)
    while ($s.run) {
        try {
            $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            $b = $s.client.Receive([ref]$from)
            $sw = [System.Diagnostics.Stopwatch]::GetTimestamp()
            $utc = [datetime]::UtcNow.Ticks
            [void]$s.frames.Add([pscustomobject]@{ text = [System.Text.Encoding]::ASCII.GetString($b); sw = $sw; utc = $utc; src = $from.Port })
        } catch { }
    }
}
$rxShell = [powershell]::Create()
[void]$rxShell.AddScript($rxWorker).AddArgument($rxSync)
$rxHandle = $rxShell.BeginInvoke()

$GantryIp = "127.0.0.1"
$controllerConnected = $false; $zmcHandle = [IntPtr]::Zero
$machineState = @{ armed = $false; armed_by = ""; gantry_enabled = $false; last = ""; z_heights = @{} }
$gantryCfg = @{ y2_direction_verified = $false }
# Plan step 13: the nozzle gate's configuration. No nozzle is commanded below clear here, so the gate lets every feed through.
$headCfg = @{ nozzle_count = 8; z_pulses_per_mm = 100 }
$motionCfg = @{ z_travel_clear_mm = 10; travel_jog_mm = 2 }
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create((($feederAsts | ForEach-Object { $_.Extent.Text }) -join "`n")))
$feederSync.gantryIp = $GantryIp
$feederSync.gantryPort = $boardPort
$fwShell = [powershell]::Create()
[void]$fwShell.AddScript($feederWorker).AddArgument($feederSync)
$fwHandle = $fwShell.BeginInvoke()

function Get-Frames { return @($rxSync.frames.ToArray()) }
function Clear-Frames { $rxSync.frames.Clear() }
function Get-FeederFrames($frames, [int]$fd) { return @($frames | Where-Object { $_.text -match ("^01" + $fd + "[kq]$") }) }
function Wait-Frames([int]$n, [int]$ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($rxSync.frames.Count -lt $n -and $sw.ElapsedMilliseconds -lt $ms) { [System.Threading.Thread]::Sleep(2) }
}
function Wait-Ms([double]$ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $ms) { }
}
function Get-GapMs($a, $b) { return ($b.sw - $a.sw) * 1000.0 / [System.Diagnostics.Stopwatch]::Frequency }

# One step of the UTC clock on this PC, in ms (about 0.001 on Linux, up to 15.6 on Windows).
$utcStep = [double]::MaxValue
$swStep = [System.Diagnostics.Stopwatch]::StartNew()
$prev = [datetime]::UtcNow.Ticks
while ($swStep.ElapsedMilliseconds -lt 100) {
    $nowTicks = [datetime]::UtcNow.Ticks
    if ($nowTicks -ne $prev) { $step = ($nowTicks - $prev) / 10000.0; if ($step -lt $utcStep) { $utcStep = $step }; $prev = $nowTicks }
}
if ($utcStep -eq [double]::MaxValue) { $utcStep = 16.0 }
"UTC clock step here: " + [Math]::Round($utcStep, 4) + " ms (the server's feeder gaps are exact on that clock, and short of the interval in real time by at most one step)"

try {
    Check ($null -eq (Test-FeederAtRest 55) -and $feederSync.halt -eq $false) "before any stroke no feeder is known to be at rest (`$null), and the feeders are not halted"

    # --- (1) a stop around the moment "q" falls due never leaves a feeder on "q" --------------
    $rnd = New-Object System.Random 7
    $leftOn = 0; $qBefore = 0; $qNever = 0; $examples = @()
    for ($i = 0; $i -lt $Trials; $i++) {
        $fd = ($i % 80) + 1
        Invoke-Arm
        Clear-Frames
        $swTrial = [System.Diagnostics.Stopwatch]::StartNew()
        [void](Add-FeederStroke $fd 10)
        # The stop lands 9 to 15 ms after the stroke began: "q" is due at 10 ms and goes out at
        # the worker's first pass after that, which is where the race was.
        $at = 9.0 + 6.0 * $rnd.NextDouble()
        while ($swTrial.Elapsed.TotalMilliseconds -lt $at) { }
        [void](Clear-FeederQueue)
        [System.Threading.Thread]::Sleep(30)
        $mine = @(Get-FeederFrames (Get-Frames) $fd | ForEach-Object { $_.text })
        if ($mine -contains ("01" + $fd + "q")) { $qBefore++ } else { $qNever++ }
        if ($mine.Count -gt 0 -and $mine[-1] -eq ("01" + $fd + "q")) {
            $leftOn++
            if ($examples.Count -lt 5) { $examples += ("feeder " + $fd + ": " + ($mine -join ",")) }
        }
    }
    foreach ($x in $examples) { "  left on: $x" }
    "  q had gone out before the stop in $qBefore trials, and not in $qNever"
    Check ($leftOn -eq 0) "(1) $Trials stops around the moment q falls due: $leftOn left the feeder's last frame q"
    Check ($qBefore -gt 0 -and $qNever -gt 0) "(1) ... and the stops landed on both sides of the q, so the race was there to lose"

    # --- (2) an undisturbed stroke: k, q, k, gaps of at least the interval, at rest after ------
    # Timed on the UTC clock the server's queue runs on, by readings whose order is fixed: each
    # arrival is read after its frame was sent, so no check here can fail for the receiving
    # thread being slow (in this sandbox it sometimes takes 10 ms and more to wake). The gaps
    # between arrivals are printed for information only.
    Invoke-Arm
    $iv = 40
    $ivTicks = [long]$iv * 10000
    $strokeOk = $true; $gapOk = $true; $restOk = $true; $notes = @(); $atRestBefore = @(); $workerPorts = @()
    foreach ($fd in 3, 3, 17) {
        Clear-Frames
        $atRestBefore += ,(Test-FeederAtRest $fd)
        $t0 = [datetime]::UtcNow.Ticks
        $queued = Add-FeederStroke $fd $iv
        $atRestQueued = Test-FeederAtRest $fd
        $st = @($feederSync.queue.ToArray() | Where-Object { $_.feeder -eq $fd -and -not $_.last } | ForEach-Object { $_.stroke })[0]
        Wait-Frames 3 2000
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $atRestAfter = $null
        while ($null -eq $atRestAfter -and $sw.ElapsedMilliseconds -lt 500) { $atRestAfter = Test-FeederAtRest $fd; [System.Threading.Thread]::Sleep(1) }
        [System.Threading.Thread]::Sleep(3 * $iv)
        $fr = @(Get-Frames)
        $texts = @($fr | ForEach-Object { $_.text })
        $want3 = @(("01" + $fd + "k"), ("01" + $fd + "q"), ("01" + $fd + "k"))
        if ($queued -ne $true -or $texts.Count -ne 3 -or (Compare-Object $texts $want3 -SyncWindow 0)) { $strokeOk = $false; $notes += ("feeder " + $fd + ": " + ($texts -join ",")) }
        # The q and the last k are the worker's.
        if ($fr.Count -eq 3) { $workerPorts += $fr[1].src, $fr[2].src }
        if ($fr.Count -eq 3 -and $null -ne $st -and $null -ne $st.qAt) {
            $notes += ("feeder " + $fd + ": arrivals " + [Math]::Round((Get-GapMs $fr[0] $fr[1]), 2) + " and " + [Math]::Round((Get-GapMs $fr[1] $fr[2]), 2) + " ms apart")
            $qLeft = [long]$st.qAt.Ticks
            # The q no sooner than the interval after the call that sent the first k; the last k
            # no sooner than the interval after the worker recorded the q as gone.
            if ($fr[1].utc - $t0 -lt $ivTicks -or $fr[2].utc - $qLeft -lt $ivTicks -or $fr[2].utc - $t0 -lt 2 * $ivTicks) { $gapOk = $false }
            # Unfinished from the moment the stroke is queued; at rest once the final k has gone,
            # stamped no sooner than that k could leave.
            $restAt = [long]$feederSync.restAt[$fd]
            if ($null -ne $atRestQueued -or $null -eq $atRestAfter -or $atRestAfter -lt 0 -or $restAt - $qLeft -lt $ivTicks -or $restAt - $t0 -lt 2 * $ivTicks) { $restOk = $false }
        } else { $gapOk = $false; $restOk = $false }
    }
    foreach ($x in $notes) { "  $x" }
    Check $strokeOk "(2) an undisturbed stroke is exactly k, q, k, and Add-FeederStroke returns `$true"
    Check $gapOk "(2) ... each gap at least the interval ($iv ms)"
    Check ($restOk -and $null -ne $atRestBefore[1]) "(2) ... Test-FeederAtRest is `$null from the queueing to the final k, and a time once it has gone; a new stroke clears the old one's"

    # A pass that comes late (the lock held here past both frames' times, as a garbage collection
    # or a busy PC would hold the worker) sends the q late, and the last k still waits the
    # interval after it instead of following at once.
    Clear-Frames
    [void](Add-FeederStroke 26 $iv)
    [System.Threading.Monitor]::Enter($feederSync.queue.SyncRoot)
    try { Wait-Ms (2.5 * $iv); $tRelease = [datetime]::UtcNow.Ticks } finally { [System.Threading.Monitor]::Exit($feederSync.queue.SyncRoot) }
    Wait-Frames 3 2000
    [System.Threading.Thread]::Sleep(20)
    $fr = @(Get-Frames)
    $texts = @($fr | ForEach-Object { $_.text })
    $lateOk = (($texts -join ",") -eq "0126k,0126q,0126k" -and $fr[2].utc - $tRelease -ge $ivTicks)
    if ($fr.Count -eq 3) { $workerPorts += $fr[1].src, $fr[2].src }
    if ($fr.Count -eq 3) { "  late q: the last k arrived " + [Math]::Round(($fr[2].utc - $tRelease) / 10000.0, 2) + " ms after the worker could send again" }
    Check $lateOk "(2) a q sent late is still followed by its last k no sooner than the interval ($iv ms)"
    Check ($null -ne (Test-FeederAtRest 26)) "(2) ... and that stroke counts as finished"
    # The worker keeps one socket, made outside the queue lock (review of step 3): every frame it
    # sent above left from the same source port.
    $workerSrc = @($workerPorts | Sort-Object -Unique)
    Check ($workerPorts.Count -eq 8 -and $workerSrc.Count -eq 1) "(2) the worker's eight frames above all left from one source port: one socket, kept ($($workerSrc -join ', '))"

    # A stroke whose frame could not be sent never counts as finished, and its last k still goes.
    $savedIp = $feederSync.gantryIp
    $feederSync.gantryIp = "not-an-address"
    Clear-Frames
    $queued = Add-FeederStroke 21 10
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($feederSync.queue.Count -gt 0 -and $sw.ElapsedMilliseconds -lt 2000) { [System.Threading.Thread]::Sleep(2) }
    $feederSync.gantryIp = $savedIp
    [System.Threading.Thread]::Sleep(20)
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check ($queued -eq $true -and $feederSync.queue.Count -eq 0 -and ($texts -join ",") -eq "0121k" -and $null -eq (Test-FeederAtRest 21) -and [long]$feederSync.sendErrors[21] -eq 2) "(2) a stroke whose q and k could not be sent is not at rest (`$null), and the worker drains and counts it"

    # --- (3) halted after a stop, until the next arm ---------------------------------------------
    Invoke-Arm
    Clear-Frames
    [void](Add-FeederStroke 9 100)
    [System.Threading.Thread]::Sleep(5)
    $cancelled = @(Clear-FeederQueue)
    $r1 = Add-FeederStroke 9 10
    $r2 = Add-FeederStroke 12 10
    [System.Threading.Thread]::Sleep(80)
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check (($cancelled -join ",") -eq "9" -and $feederSync.halt -eq $true -and $r1 -eq $false -and $r2 -eq $false -and ($texts -join ",") -eq "019k,019k" -and $feederSync.queue.Count -eq 0) "(3) after a stop Add-FeederStroke returns `$false and sends nothing; the stop's k was the feeder's last frame"

    # The worker's own check: a frame due while the halt is set does not go, and goes after it.
    Clear-Frames
    $stroke = [pscustomobject]@{ gap = 0; qAt = $null; failed = $false }
    [void]$feederSync.queue.Add([pscustomobject]@{ due = [datetime]::UtcNow.AddMilliseconds(-1); cmd = "0133k"; feeder = 33; stroke = $stroke; last = $false })
    [System.Threading.Thread]::Sleep(60)
    $heldBack = ($rxSync.frames.Count -eq 0 -and $feederSync.queue.Count -eq 1)
    Invoke-Arm
    Wait-Frames 1 2000
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check ($heldBack -and $feederSync.halt -eq $false -and ($texts -join ",") -eq "0133k") "(3) the worker sends nothing while the halt is set, and Invoke-Arm releases it"
    Clear-Frames
    $r3 = Add-FeederStroke 12 10
    Wait-Frames 3 2000
    [System.Threading.Thread]::Sleep(30)
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check ($r3 -eq $true -and ($texts -join ",") -eq "0112k,0112q,0112k") "(3) ... after the arm a stroke is queued and sent again"

    # --- (4) the advance handler body ----------------------------------------------------------
    $script:answer = $null
    function Test-Armed { return $true }
    # The gantry board's port check (production-cycle plan step 4) is scripts/test_board_send.ps1's.
    function Test-GantryBoardReachable { return $true }
    # The gantry board's restart gate (plan step 9) is scripts/test_supervision.ps1's.
    function Test-GantryBoardLive { return $true }
    function Send-Json($o) { $script:answer = @{ json = $o } }
    function Send-Refusal([string]$m) { $script:answer = @{ error = $m } }
    function Invoke-Advance([hashtable]$advanceQuery) {
        $script:request = [pscustomobject]@{ QueryString = $advanceQuery }
        $script:answer = $null
        $null = @(foreach ($advanceOnce in 1) { . ([scriptblock]::Create($advanceBody)) })
        return $script:answer
    }
    $bad = @(
        @{ id = "99"; interval = "20" }, @{ id = "0" }, @{ id = "81" }, @{ id = "-3" }, @{ id = "abc" }, @{ id = "4.5" }, @{},
        @{ id = "5"; interval = "5000" }, @{ id = "5"; interval = "5" }, @{ id = "5"; interval = "9" }, @{ id = "5"; interval = "501" },
        @{ id = "5"; interval = "fast" }, @{ id = "5"; interval = "80.5" }
    )
    $wrong = @()
    Clear-Frames
    foreach ($q in $bad) {
        $ans = Invoke-Advance $q
        if ($null -eq $ans -or -not ([string]$ans.error).StartsWith("Feeder stroke refused: ") -or ([string]$ans.error) -notmatch 'Nothing was sent$') { $wrong += (($q.Keys | ForEach-Object { "$_=" + $q[$_] }) -join "&") }
    }
    [System.Threading.Thread]::Sleep(30)
    Check ($wrong.Count -eq 0 -and $rxSync.frames.Count -eq 0 -and $feederSync.queue.Count -eq 0) "(4) the handler refuses feeder 99, interval 5000 and every other value out of range or not a whole number, and sends nothing$(if ($wrong.Count) { ': not refused: ' + ($wrong -join ' ') })"
    $ans = Invoke-Advance @{ id = "99" }
    "  e.g. " + $ans.error
    $ans = Invoke-Advance @{ id = "5"; interval = "5000" }
    "  e.g. " + $ans.error

    Clear-Frames
    $ans = Invoke-Advance @{ id = "5"; interval = "10" }
    Wait-Frames 3 2000
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check ($null -ne $ans.json -and $machineState.last -like "Feeder 5 advancing (interval 10 ms*" -and ($texts -join ",") -eq "015k,015q,015k") "(4) feeder 5 at 10 ms, the shortest interval taken, is answered and stroked as before"
    Clear-Frames
    $ans = Invoke-Advance @{ id = "80" }
    Wait-Frames 3 2000
    $texts = @(Get-Frames | ForEach-Object { $_.text })
    Check ($null -ne $ans.json -and $machineState.last -like "Feeder 80 advancing (interval 80 ms*" -and ($texts -join ",") -eq "0180k,0180q,0180k") "(4) feeder 80 with no interval given takes 80 ms, as before"

    [void](Clear-FeederQueue)
    Clear-Frames
    $ans = Invoke-Advance @{ id = "5"; interval = "20" }
    [System.Threading.Thread]::Sleep(50)
    Check (([string]$ans.error) -like "Feeder stroke refused: the feeders are halted since the last stop*" -and $rxSync.frames.Count -eq 0) "(4) while the feeders are halted the handler refuses, and sends nothing"
    Invoke-Arm

    # --- the structure the race fix rests on ---------------------------------------------------
    $fw = $top | Where-Object { $_ -is $A -and $_.Left.VariablePath.UserPath -eq 'feederWorker' }
    $lockTry = $fw.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -like '*$udp.Send(*' -and $null -ne $n.Finally -and $n.Finally.Extent.Text -like '*Monitor]::Exit($sync.queue.SyncRoot)*' }, $true) | Select-Object -First 1
    Check ($null -ne $lockTry -and $lockTry.Body.Extent.Text -like '*$sync.halt*') "the worker sends inside the queue lock's try, after reading the halt under that lock"
    # Under the lock only the take, the order and the sends: no Sort-Object pipeline, and a socket
    # made there only after a send that failed (every stop waits for this lock).
    $lockBody = $(if ($null -ne $lockTry) { $lockTry.Body } else { $null })
    $sorts = @(); $made = @()
    if ($null -ne $lockBody) {
        $sorts = @($lockBody.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Sort-Object' }, $true))
        $made = @($lockBody.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'New-Object' -and $n.Extent.Text -like '*UdpClient*' }, $true))
    }
    $madeAfterFail = @($made | Where-Object { $p = $_.Parent; while ($null -ne $p -and -not ($p -is [System.Management.Automation.Language.IfStatementAst] -and $p.Clauses[0].Item1.Extent.Text -eq '-not $sent')) { $p = $p.Parent }; $null -ne $p })
    Check ($null -ne $lockBody -and $sorts.Count -eq 0 -and $made.Count -eq 1 -and $madeAfterFail.Count -eq 1) "under the queue lock the worker runs no Sort-Object and makes a socket only after a send that failed"
    $addFn = ($fnAsts | Where-Object { $_.Name -eq 'Add-FeederStroke' }).Extent.Text
    $iEnter = $addFn.IndexOf('Monitor]::Enter('); $iHalt = $addFn.IndexOf('$feederSync.halt'); $iSend = $addFn.IndexOf('Send-Gantry-Udp'); $iExit = $addFn.IndexOf('Monitor]::Exit(')
    Check ($iEnter -ge 0 -and $iHalt -gt $iEnter -and $iSend -gt $iHalt -and $iExit -gt $iSend) "Add-FeederStroke reads the halt and sends its first frame inside the queue lock"
} finally {
    $feederSync.run = $false
    $rxSync.run = $false
    try { $rxSync.client.Close() } catch { }
    $swEnd = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not $fwHandle.IsCompleted -or -not $rxHandle.IsCompleted) -and $swEnd.ElapsedMilliseconds -lt 3000) { [System.Threading.Thread]::Sleep(10) }
    try { $fwShell.Dispose() } catch { }
    try { $rxShell.Dispose() } catch { }
}
"failures: $fails"
exit [int]($fails -ne 0)
