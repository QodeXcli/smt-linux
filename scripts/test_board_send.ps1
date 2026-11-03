# Offline test of the vendor-board sends (production-cycle plan step 4): one socket per board,
# and the gantry board's commands saying when they cannot be delivered.
#
# It parses webui-server.ps1 and takes the REAL Send-Head-Udp and Send-Gantry-Udp with their
# state, the REAL feeder block (its $feederSync, without starting the worker), Add-FeederStroke
# and Clear-FeederQueue, the request loop's REAL Send-Refusal and Test-GantryBoardReachable,
# and the REAL bodies of /api/gantry-board/init, /api/feeder/advance, /api/pump, /api/conveyor,
# /api/clamp, /api/rail and /api/camera/light. Both boards are UDP sockets on 127.0.0.1 at ports
# the system picks; no address of the machine is ever used, and nothing here can move it.
#
#   pwsh -NoProfile -File scripts/test_board_send.ps1
#
#   (1) 1000 frames through each board's socket arrive in order, all from the one source port,
#       and the stop's feeder frame goes out through it too.
#   (2) A send that throws (the socket closed under it, an address that does not parse) answers
#       $false, drops that socket, and the next frame goes out through a new one. A stop's own
#       frames are the exception to "never sent again": Clear-FeederQueue's rest frame and
#       Invoke-SoftwareStop's 106r, 101n, 102n and 106r, each meeting a kept socket closed under
#       it, are sent once more through a new one and arrive.
#   (3) With Get-BoardPortProblem stubbed 'down', each gantry-board route refuses with
#       "Gantry board command not delivered: ..." and the code gantry_not_delivered, sends
#       nothing, queues nothing and changes nothing it reports; the lower lamp keeps its own
#       refusal.
#   (4) With 'up' (and with the check unable to run), each route sends exactly the frames the
#       code before this step sent (a golden list) and answers as it did.
#   (5) A frame that cannot be sent is refused as not delivered, saying what did leave: nothing
#       after it is sent, a feeder stroke is not queued, the pump and clamp keep their state, and
#       a parameter push stops at the frame and leaves the board not initialised. Behind the real
#       Send-Gantry-Udp, the refusal names the socket's own reason.
#   (6) The page's REFUSAL_FA has a Persian entry for the refusal, and it is the one shown; and
#       the feeder strokes refused before anything is sent (production-cycle plan step 3) show
#       entries of their own.
#
# WARNING None of this is a safety function, and a green run proves only that the server's code
# does what it intends on loopback. The vendor boards acknowledge nothing: a frame "sent" here
# left this PC's socket, nothing more, and a live port says nothing about a live board. The
# standing residuals are unchanged: a single-channel E-stop that needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
# soft limits live only in the server); racking (Y1 against Y2) undetected; a Z height is a
# belief, because the vendor boards acknowledge nothing; and no software stop is proven to reach
# the head board's Z lifts (106r's effect is unproven).
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
      [string]$Page = (Join-Path $PSScriptRoot "../webui/index.html"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
# Not $A, $F or $I: PowerShell names ignore case, and the routes use $f.
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]

# Plan step 13: the feeders', conveyor's, clamp's and rail's gate on a nozzle believed down (Get-NozzleDownBoardRefusal), and what it reads.
# Step S10b: the gantry-board init route calls Test-GantryTokenMode, which golden check (4) runs. It reads $script:headBackend, which this test
# never sets, so the vendor path runs and the route sends its golden frames.
$wantTop = 'Send-Head-Udp', 'Send-Gantry-Udp', 'Add-FeederStroke', 'Clear-FeederQueue', 'Start-BoardInit', 'Complete-BoardInit', 'Get-MonoMs', 'Get-NozzleDownBoardRefusal', 'Get-BelievedDownNozzles', 'Test-NozzleBelievedDown', 'Test-GantryTokenMode'
$topFns = @($top | Where-Object { $_ -is $FuncAst -and $wantTop -contains $_.Name })
$realSends = (@($topFns | Where-Object { $_.Name -like 'Send-*-Udp' }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$feederFns = (@($topFns | Where-Object { $_.Name -notlike 'Send-*-Udp' }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$udpNames = '$script:headUdp', '$script:gantryUdp', '$script:headUdpError', '$script:gantryUdpError', '$headPort'
$udpAsts = @($top | Where-Object { $_ -is $AssignAst -and $udpNames -contains $_.Left.Extent.Text })
$feederLink = $top | Where-Object { $_ -is $IfAst -and $_.Clauses[0].Item2.Extent.Text -match '\$journalSync\.feeder = \$feederSync' } | Select-Object -First 1
$feederAsts = @($top | Where-Object { $_ -is $AssignAst -and $_.Extent.Text -match '^\$feeder(Sync|Worker)\b' -and $null -ne $feederLink -and $_.Extent.EndOffset -lt $feederLink.Extent.StartOffset })
# Plan step 9 adds Test-GantryBoardLive, the gantry board's restart gate, which the same route bodies call.
# Plan step 12: /api/camera/light calls Set-Lamp, and Set-Lamp's STOP gate. They are loaded as the server has them.
$lampFns = @($top | Where-Object { $_ -is $FuncAst -and ('Set-Lamp', 'New-ActuatorRefusal', 'Get-StopRefusal', 'Test-ActuatorsHalted', 'Test-StopFlag') -contains $_.Name } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loopFns = @($ast.FindAll({ param($n) $n -is $FuncAst -and ('Send-Refusal', 'Test-GantryBoardReachable', 'Test-GantryBoardLive') -contains $n.Name }, $true))
function Get-Body([string]$p) {
    $n = $ast.FindAll({ param($x) $x -is $IfAst -and $x.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $p + '"') }, $true) | Select-Object -First 1
    if ($null -eq $n) { return $null }
    $t = $n.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
$paths = '/api/gantry-board/init', '/api/feeder/advance', '/api/pump', '/api/conveyor', '/api/clamp', '/api/rail', '/api/camera/light'
$bodies = @{}
foreach ($p in $paths) { $bodies[$p] = Get-Body $p }

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $topFns.Count -eq $wantTop.Count -and $udpAsts.Count -eq $udpNames.Count -and $feederAsts.Count -ge 2 -and $loopFns.Count -eq 3 -and @($paths | Where-Object { $null -eq $bodies[$_] }).Count -eq 0) "found the two sends and their state, the feeder block and functions, Send-Refusal, Test-GantryBoardReachable and the $($paths.Count) routes"
if ($fails -gt 0) { exit 1 }

# ------------------------------- the two boards, on loopback -------------------------------
# Each a socket of its own on 127.0.0.1, read by a runspace that keeps every datagram's text and
# the port it came from.
function New-Board {
    $s = [hashtable]::Synchronized(@{ run = $true })
    $s.frames = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $s.client = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, 0)))
    $s.client.Client.ReceiveTimeout = 1000
    $s.port = ([System.Net.IPEndPoint]$s.client.Client.LocalEndPoint).Port
    $s.shell = [powershell]::Create()
    [void]$s.shell.AddScript({
        param($b)
        while ($b.run) {
            try {
                $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
                $bytes = $b.client.Receive([ref]$from)
                [void]$b.frames.Add([pscustomobject]@{ text = [System.Text.Encoding]::ASCII.GetString($bytes); from = $from.Port })
            } catch { }
        }
    }).AddArgument($s)
    $s.handle = $s.shell.BeginInvoke()
    return $s
}
function Wait-Frames($b, [int]$n, [int]$ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($b.frames.Count -lt $n -and $sw.ElapsedMilliseconds -lt $ms) { [System.Threading.Thread]::Sleep(2) }
}
function Get-Texts($b) { return @($b.frames.ToArray() | ForEach-Object { $_.text }) }
$gantryBoard = New-Board
$headBoard = New-Board
# A socket nobody reads, for the timing: what it cannot hold is dropped, silently.
$sink = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, 0)))
$sinkPort = ([System.Net.IPEndPoint]$sink.Client.LocalEndPoint).Port

$GantryIp = "127.0.0.1"
$HeadIp = "127.0.0.1"
$machineState = @{ armed = $true; pump = $false; clamp = $false; last = ""; lights = @{ upper = $false; lower = $false }; gantry_board_init = $false; z_heights = @{} }
# Plan step 13: the nozzle gate's configuration. No nozzle is commanded below clear here, so the gate lets every feed through.
$headCfg = @{ nozzle_count = 8; z_pulses_per_mm = 100 }
$motionCfg = @{ z_travel_clear_mm = 10; travel_jog_mm = 2 }
# Plan step 9: the init windows the gantry-board init route opens and closes (Start-BoardInit, Complete-BoardInit).
$script:boardInit = @{ head = @{ started = $false; startMs = $null; endMs = $null; before = $null }; gantry = @{ started = $false; startMs = $null; endMs = $null; before = $null } }
$script:journal = New-Object System.Collections.ArrayList
$script:counts = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data }) }
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:counts.Add($item + "|" + $metric) }
. ([scriptblock]::Create((($udpAsts | ForEach-Object { $_.Extent.Text }) -join "`n")))
$defaultHeadPort = $headPort
. ([scriptblock]::Create((($feederAsts | ForEach-Object { $_.Extent.Text }) -join "`n")))
$defaultGantryPort = $feederSync.gantryPort
. ([scriptblock]::Create($realSends))
. ([scriptblock]::Create($feederFns))
. ([scriptblock]::Create($lampFns))
. ([scriptblock]::Create((($loopFns | ForEach-Object { $_.Extent.Text }) -join "`n`n")))
Check ($defaultHeadPort -eq 2000 -and $defaultGantryPort -eq 1000 -and $null -eq $script:headUdp -and $null -eq $script:gantryUdp) "the boards' ports are 2000 and 1000 unless a test points them elsewhere, and no socket exists before the first frame"
$feederSync.gantryPort = $gantryBoard.port
$headPort = $headBoard.port

try {
    # --- (1) 1000 frames through each board's one socket ---------------------------------------
    # Sent in bursts of 100, each burst waited for, so a slow reader here cannot overflow its
    # socket and lose frames the server sent.
    foreach ($board in 'gantry', 'head') {
        if ($board -eq 'gantry') { $rx = $gantryBoard } else { $rx = $headBoard }
        $rx.frames.Clear()
        $want = @(); $answers = @(); $instances = @()
        for ($i = 0; $i -lt 1000; $i++) {
            $text = $board.Substring(0, 1).ToUpper() + $i.ToString("0000")
            $want += $text
            if ($board -eq 'gantry') { $answers += (Send-Gantry-Udp $text); $instances += ,$script:gantryUdp }
            else { $answers += (Send-Head-Udp $text); $instances += ,$script:headUdp }
            if (($i + 1) % 100 -eq 0) { Wait-Frames $rx ($i + 1) 5000 }
        }
        Wait-Frames $rx 1000 5000
        [System.Threading.Thread]::Sleep(20)
        $got = @($rx.frames.ToArray())
        $texts = @($got | ForEach-Object { $_.text })
        $ports = @($got | ForEach-Object { $_.from } | Sort-Object -Unique)
        $same = @($instances | Where-Object { -not [object]::ReferenceEquals($_, $instances[0]) }).Count -eq 0
        $localPort = ([System.Net.IPEndPoint]$instances[0].Client.LocalEndPoint).Port
        Check (@($answers | Where-Object { $_ -ne $true }).Count -eq 0 -and $texts.Count -eq 1000 -and ($texts -join ",") -eq ($want -join ",")) "(1) $board board: 1000 frames, each answered `$true, arrive complete and in order"
        Check ($same -and $null -ne $instances[0] -and $ports.Count -eq 1 -and $ports[0] -eq $localPort) "(1) ... through one socket: the same UdpClient for every frame, and every frame from its port ($localPort)"
    }

    # The stop's feeder frame goes out through the same socket: a stroke's first frame, then
    # Clear-FeederQueue's off frame for it (the worker is not running, so nothing else goes).
    $gantryBoard.frames.Clear()
    $gantrySocket = $script:gantryUdp
    $queued = Add-FeederStroke 17 50
    $cleared = @(Clear-FeederQueue)
    Wait-Frames $gantryBoard 2 2000
    [System.Threading.Thread]::Sleep(20)
    $got = @($gantryBoard.frames.ToArray())
    Check ($queued -eq $true -and ($cleared -join ",") -eq "17" -and ((Get-Texts $gantryBoard) -join ",") -eq "0117k,0117k" -and @($got | Where-Object { $_.from -ne ([System.Net.IPEndPoint]$gantrySocket.Client.LocalEndPoint).Port }).Count -eq 0 -and [object]::ReferenceEquals($script:gantryUdp, $gantrySocket)) "(1) a stroke's first frame and the stop's off frame for it leave through the same socket"
    # Clear-FeederQueue halts the feeders until an arm, and this test has no arm: released here.
    $feederSync.halt = $false

    # What a frame costs, cached against a socket made and closed for each (the code before this
    # step), into a socket nobody reads. Information only: timings on this PC say little about
    # the machine's.
    $feederSync.gantryPort = $sinkPort
    $n = 2000
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $n; $i++) { [void](Send-Gantry-Udp "T") }
    $cachedUs = $sw.Elapsed.TotalMilliseconds * 1000 / $n
    # The body Send-Gantry-Udp had before this step, as a function too, so both pay a call.
    function Send-FreshSocketUdp([string]$cmd) {
        try {
            $udp = New-Object System.Net.Sockets.UdpClient
            $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($GantryIp), [int]$feederSync.gantryPort)
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
            $udp.Send($bytes, $bytes.Length, $ep) | Out-Null
            $udp.Close()
            return $true
        } catch { return $false }
    }
    $sw.Restart()
    for ($i = 0; $i -lt $n; $i++) { [void](Send-FreshSocketUdp "T") }
    $freshUs = $sw.Elapsed.TotalMilliseconds * 1000 / $n
    "INFO a frame through Send-Gantry-Udp: {0:N1} us; through a socket made and closed for it: {1:N1} us ({2})" -f $cachedUs, $freshUs, $PSVersionTable.PSVersion
    $feederSync.gantryPort = $gantryBoard.port

    # --- (2) a send that throws drops its socket, and the next frame makes a new one ------------
    foreach ($board in 'gantry', 'head') {
        if ($board -eq 'gantry') { $rx = $gantryBoard } else { $rx = $headBoard }
        $rx.frames.Clear()
        if ($board -eq 'gantry') { $old = $script:gantryUdp } else { $old = $script:headUdp }
        if ($null -eq $old) { Check $false "(2) $board board: there is no kept socket to break"; continue }
        $oldPort = ([System.Net.IPEndPoint]$old.Client.LocalEndPoint).Port
        # The socket closed under the server, as a failed network stack would leave it.
        $old.Close()
        if ($board -eq 'gantry') { $r1 = Send-Gantry-Udp "X1"; $after1 = $script:gantryUdp; $why1 = $script:gantryUdpError }
        else { $r1 = Send-Head-Udp "X1"; $after1 = $script:headUdp; $why1 = $script:headUdpError }
        if ($board -eq 'gantry') { $r2 = Send-Gantry-Udp "X2"; $new = $script:gantryUdp } else { $r2 = Send-Head-Udp "X2"; $new = $script:headUdp }
        Wait-Frames $rx 1 2000
        [System.Threading.Thread]::Sleep(20)
        $got = @($rx.frames.ToArray())
        $newPort = $null
        if ($null -ne $new) { $newPort = ([System.Net.IPEndPoint]$new.Client.LocalEndPoint).Port }
        Check ($r1 -eq $false -and $null -eq $after1 -and [string]$why1 -ne "" -and $r2 -eq $true -and $null -ne $new -and -not [object]::ReferenceEquals($new, $old) -and ((Get-Texts $rx) -join ",") -eq "X2" -and $got[0].from -eq $newPort) "(2) $board board, its socket closed under it: that frame answers `$false and is not sent, the socket is dropped, and the next frame goes out through a new one (port $oldPort, then $newPort)"
        if ([string]$why1) { "  why: " + $why1 }

        # An address that does not parse: the same, and the socket it had is closed, not leaked.
        $rx.frames.Clear()
        if ($board -eq 'gantry') { $held = $script:gantryUdp; $GantryIp = "not-an-address"; $r3 = Send-Gantry-Udp "X3"; $after3 = $script:gantryUdp; $GantryIp = "127.0.0.1"; $r4 = Send-Gantry-Udp "X4"; $new4 = $script:gantryUdp }
        else { $held = $script:headUdp; $HeadIp = "not-an-address"; $r3 = Send-Head-Udp "X3"; $after3 = $script:headUdp; $HeadIp = "127.0.0.1"; $r4 = Send-Head-Udp "X4"; $new4 = $script:headUdp }
        $heldClosed = $false
        try { $bx = [System.Text.Encoding]::ASCII.GetBytes("X9"); [void]$held.Send($bx, $bx.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, $rx.port))) } catch { $heldClosed = $true }
        Wait-Frames $rx 1 2000
        [System.Threading.Thread]::Sleep(20)
        Check ($r3 -eq $false -and $null -eq $after3 -and $heldClosed -and $r4 -eq $true -and $null -ne $new4 -and -not [object]::ReferenceEquals($new4, $held) -and ((Get-Texts $rx) -join ",") -eq "X4") "(2) $board board, an address that does not parse: `$false, the socket it had is closed, and the next frame makes a new one"
    }

    # A stop's frames are sent once more when the kept socket has gone bad: they are idempotent,
    # and a socket made per frame could never cost a stop one of them. First Clear-FeederQueue's
    # rest frame, then Invoke-SoftwareStop's own, each with its board's socket closed under it.
    $gantryBoard.frames.Clear()
    $queued = Add-FeederStroke 23 50
    Wait-Frames $gantryBoard 1 2000
    $bad = $script:gantryUdp
    $bad.Close()
    $cleared = @(Clear-FeederQueue)
    $feederSync.halt = $false
    Wait-Frames $gantryBoard 2 2000
    [System.Threading.Thread]::Sleep(20)
    $got = @($gantryBoard.frames.ToArray())
    Check ($queued -eq $true -and ($cleared -join ",") -eq "23" -and ((Get-Texts $gantryBoard) -join ",") -eq "0123k,0123k" -and $null -ne $script:gantryUdp -and -not [object]::ReferenceEquals($script:gantryUdp, $bad) -and $got[1].from -eq ([System.Net.IPEndPoint]$script:gantryUdp.Client.LocalEndPoint).Port) "(2) a stop's rest frame that meets a kept socket gone bad is sent once more, through a new one, and arrives"

    # Invoke-SoftwareStop and what it calls, the server's own, in a scope of their own; the ZMC
    # not connected, so only the board frames go.
    $allFns = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
    $gantryBoard.frames.Clear(); $headBoard.frames.Clear()
    [void](Send-Head-Udp "H0"); [void](Send-Gantry-Udp "G0")
    Wait-Frames $headBoard 1 2000; Wait-Frames $gantryBoard 1 2000
    $badHead = $script:headUdp; $badGantry = $script:gantryUdp
    $badHead.Close(); $badGantry.Close()
    $machineBefore = $machineState
    $machineState = @{ armed = $true; armed_by = "test"; gantry_enabled = $false; datum_set = $false; homing_active = $false; last = "" }
    $origOut = [Console]::Out
    [Console]::SetOut((New-Object System.IO.StringWriter))
    try {
        & {
            . ([scriptblock]::Create($allFns))
            function Write-Journal { }
            function Add-JournalCount { }
            $controllerConnected = $false; $zmcHandle = [IntPtr]::Zero
            $null = Invoke-SoftwareStop "test" "/api/stop"
        }
    } finally { [Console]::SetOut($origOut) }
    $stopLast = [string]$machineState.last
    $machineState = $machineBefore
    $feederSync.halt = $false
    Wait-Frames $headBoard 2 2000; Wait-Frames $gantryBoard 4 2000
    [System.Threading.Thread]::Sleep(20)
    $hGot = @($headBoard.frames.ToArray()); $gGot = @($gantryBoard.frames.ToArray())
    Check (((Get-Texts $headBoard) -join ",") -eq "H0,106r" -and ((Get-Texts $gantryBoard) -join ",") -eq "G0,101n,102n,106r" -and $hGot[1].from -ne $hGot[0].from -and $gGot[1].from -ne $gGot[0].from -and $stopLast -like "SOFTWARE STOP*" -and $stopLast -notlike "*NOT SENT*") "(2) a software stop whose kept sockets have gone bad still delivers 106r to the head board and 101n, 102n, 106r to the gantry board, each first frame sent once more through a new socket"
    if (((Get-Texts $headBoard) -join ",") -ne "H0,106r") { "  head board got: " + ((Get-Texts $headBoard) -join ",") }
    if (((Get-Texts $gantryBoard) -join ",") -ne "G0,101n,102n,106r") { "  gantry board got: " + ((Get-Texts $gantryBoard) -join ",") }

    # --- (3)-(5) the gantry-board routes --------------------------------------------------------
    # The sends from here on are recorders. A frame "sent" is recorded by its text; one that
    # could not be is recorded as FAILED:<text>, from the attempt numbered $failAt on.
    $script:boardLog = New-Object System.Collections.ArrayList
    $script:attempts = 0
    $script:failAt = -1
    function Send-Gantry-Udp([string]$c) {
        $k = $script:attempts
        $script:attempts++
        if ($script:failAt -ge 0 -and $k -ge $script:failAt) {
            [void]$script:boardLog.Add("FAILED:" + $c)
            $script:gantryUdpError = "stand-in: the network is unreachable"
            return $false
        }
        [void]$script:boardLog.Add($c)
        return $true
    }
    function Send-Head-Udp([string]$c) { [void]$script:boardLog.Add("HEAD:" + $c); return $true }
    $script:portState = "up"
    $script:portAsked = New-Object System.Collections.ArrayList
    $portDown = "this PC has no live network port on 192.168.1.x (stand-in)"
    function Get-BoardPortProblem([string]$ip) {
        [void]$script:portAsked.Add($ip)
        if ($script:portState -eq "down") { return $portDown }
        if ($script:portState -eq "unknown") { return $null }
        return ""
    }
    function Test-Armed { return $true }
    function Send-Json($obj) { $script:answer = $obj }
    function Invoke-Route([string]$routePath, [hashtable]$routeQuery) {
        $request = [pscustomobject]@{ QueryString = $routeQuery }
        $script:answer = $null
        $script:boardLog.Clear()
        $script:attempts = 0
        $feederSync.queue.Clear()
        $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies[$routePath])) })
        return [pscustomobject]@{
            answer = $script:answer
            sent = @($script:boardLog.ToArray())
            queued = @($feederSync.queue.ToArray() | ForEach-Object { $_.cmd })
        }
    }

    # The golden list: what each route sent at 94e55fa, the code before this step, run through
    # these same recorders (the feeder's last two frames are the worker's, so they are queued).
    $golden = @(
        @{ name = "board parameters"; path = "/api/gantry-board/init"; q = @{}; sent = @("10666r", "5111333S", "5213500S", "6110S", "6210S", "7150S", "7250S", "73400S", "74800S", "815S", "825S", "91900S", "92900S", "10187k"); queued = @(); last = "Gantry board parameters sent (14 frames, vendor ok-handshake set)" },
        @{ name = "feeder 5 at 10 ms"; path = "/api/feeder/advance"; q = @{ id = "5"; interval = "10" }; sent = @("015k"); queued = @("015q", "015k"); last = "Feeder 5 advancing (interval 10 ms; stroke runs in the background, overlapping gantry travel)" },
        @{ name = "feeder 80"; path = "/api/feeder/advance"; q = @{ id = "80" }; sent = @("0180k"); queued = @("0180q", "0180k"); last = "Feeder 80 advancing (interval 80 ms; stroke runs in the background, overlapping gantry travel)" },
        @{ name = "pump on"; path = "/api/pump"; q = @{ state = "1" }; sent = @("10188k"); queued = @(); last = "Main Vacuum Pump: ON (Cmd: 10188k)" },
        @{ name = "pump off"; path = "/api/pump"; q = @{ state = "0" }; sent = @("10188q"); queued = @(); last = "Main Vacuum Pump: OFF (Cmd: 10188q)" },
        @{ name = "conveyor in"; path = "/api/conveyor"; q = @{ dir = "in" }; sent = @("102D"); queued = @(); last = "Conveyor: Manual Board IN (Cmd: 102D)" },
        @{ name = "conveyor out"; path = "/api/conveyor"; q = @{ dir = "out" }; sent = @("101D"); queued = @(); last = "Conveyor: Manual Board OUT (Cmd: 101D)" },
        @{ name = "clamp"; path = "/api/clamp"; q = @{}; sent = @("10182k", "10182q"); queued = @(); last = "PCB Clamp Cylinder toggled (Cmd: 10182k/q)" },
        @{ name = "rail +2.5 mm"; path = "/api/rail"; q = @{ delta_mm = "2.5" }; sent = @("101000B"); queued = @(); last = "Rail width adjust: 2.5 mm (1000 steps, Cmd: 101000B)" },
        @{ name = "rail -32 mm"; path = "/api/rail"; q = @{ delta_mm = "-32" }; sent = @("10-12800B"); queued = @(); last = "Rail width adjust: -32 mm (-12800 steps, Cmd: 10-12800B)" }
    )
    $refusalTexts = New-Object System.Collections.ArrayList

    # (3) the port reported down: refused, nothing sent, queued or changed.
    $script:portState = "down"
    $wrong = @()
    foreach ($g in $golden) {
        $machineState.pump = $true; $machineState.clamp = $true; $machineState.gantry_board_init = $true
        $script:journal.Clear(); $script:portAsked.Clear()
        $r = Invoke-Route $g.path $g.q
        $msg = [string]$r.answer.error
        $ok = ($msg -eq ("Gantry board command not delivered: " + $portDown + ". Nothing was sent.") -and $r.answer.code -eq "gantry_not_delivered" -and
               $r.sent.Count -eq 0 -and $r.queued.Count -eq 0 -and $machineState.pump -eq $true -and $machineState.clamp -eq $true -and
               $machineState.gantry_board_init -eq $true -and $machineState.last -eq ("REFUSED: " + $msg) -and
               ($script:portAsked -join ",") -eq $GantryIp -and @($script:journal | Where-Object { $_.kind -eq "refusal" -and $_.msg -eq $msg }).Count -eq 1 -and
               @($script:journal | Where-Object { $_.kind -ne "refusal" }).Count -eq 0)
        if (-not $ok) { $wrong += ($g.name + ": " + $msg + " / sent " + ($r.sent -join ",")) }
        [void]$refusalTexts.Add($msg)
    }
    Check ($wrong.Count -eq 0) "(3) port down: all $($golden.Count) gantry-board commands refused as not delivered (code gantry_not_delivered, recorded as a refusal), nothing sent or queued, the pump, clamp and board state left as they were$(if ($wrong.Count) { ': ' + ($wrong -join ' | ') })"
    "  e.g. " + $refusalTexts[0]
    $r = Invoke-Route "/api/camera/light" @{ cam = "lower"; state = "1" }
    Check ($r.answer.error -like "Camera lamp command not delivered: this PC has no live network port*" -and $null -eq $r.answer.code -and $r.sent.Count -eq 0) "(3) ... and the lower lamp keeps its own refusal"

    # (4) the port up, and the check unable to run: the frames of the code before this step.
    $machineState.pump = $false; $machineState.clamp = $false; $machineState.gantry_board_init = $false
    foreach ($state in "up", "unknown") {
        $script:portState = $state
        $wrong = @()
        foreach ($g in $golden) {
            $clampBefore = $machineState.clamp
            $script:journal.Clear()
            $r = Invoke-Route $g.path $g.q
            $ok = ([object]::ReferenceEquals($r.answer, $machineState) -and ($r.sent -join ",") -eq ($g.sent -join ",") -and
                   ($r.queued -join ",") -eq ($g.queued -join ",") -and $machineState.last -eq $g.last -and
                   @($script:journal | Where-Object { $_.kind -eq "refusal" }).Count -eq 0)
            if ($g.path -eq "/api/clamp") { $ok = $ok -and $machineState.clamp -ne $clampBefore }
            if ($g.path -eq "/api/gantry-board/init") { $ok = $ok -and $machineState.gantry_board_init -eq $true -and @($script:journal | Where-Object { $_.kind -eq "config.changed" }).Count -eq 1 }
            if ($g.path -eq "/api/pump") { $ok = $ok -and $machineState.pump -eq ($g.q.state -eq "1") }
            if (-not $ok) { $wrong += ($g.name + ": sent " + ($r.sent -join ",") + " queued " + ($r.queued -join ",") + " / " + $machineState.last + " / " + [string]$r.answer.error) }
        }
        Check ($wrong.Count -eq 0) "(4) port $($state): each of the $($golden.Count) commands sends exactly the golden frames and answers as before$(if ($wrong.Count) { ': ' + ($wrong -join ' | ') })"
    }
    $script:portState = "up"
    $r = Invoke-Route "/api/camera/light" @{ cam = "lower"; state = "1" }
    Check ($null -eq $r.answer.error -and ($r.sent -join ",") -eq "10190q") "(4) ... and the lower lamp sends 10190q as before"

    # (5) a frame that cannot be sent.
    $script:counts.Clear()
    $one = @(
        @{ path = "/api/pump"; q = @{ state = "1" }; frame = "10188k" },
        @{ path = "/api/pump"; q = @{ state = "0" }; frame = "10188q" },
        @{ path = "/api/conveyor"; q = @{ dir = "in" }; frame = "102D" },
        @{ path = "/api/rail"; q = @{ delta_mm = "2.5" }; frame = "101000B" },
        @{ path = "/api/clamp"; q = @{}; frame = "10182k" }
    )
    $wrong = @()
    foreach ($c in $one) {
        # The pump set against what the route asks for, so a state changed anyway shows.
        $pumpBefore = ($c.q.state -ne "1")
        $machineState.pump = $pumpBefore; $machineState.clamp = $false
        $script:failAt = 0
        $r = Invoke-Route $c.path $c.q
        $msg = [string]$r.answer.error
        if (-not ($msg -eq ("Gantry board command not delivered: this PC could not send " + $c.frame + " (stand-in: the network is unreachable). Nothing was sent.") -and
                  $r.answer.code -eq "gantry_not_delivered" -and ($r.sent -join ",") -eq ("FAILED:" + $c.frame) -and $machineState.pump -eq $pumpBefore -and $machineState.clamp -eq $false)) {
            $wrong += ($c.path + ": " + $msg + " / " + ($r.sent -join ","))
        }
        [void]$refusalTexts.Add($msg)
    }
    Check ($wrong.Count -eq 0) "(5) pump on and off, conveyor, rail and clamp: a first frame that cannot be sent is refused as not delivered with why, nothing after it is tried, and the pump and clamp keep their state$(if ($wrong.Count) { ': ' + ($wrong -join ' | ') })"

    $script:failAt = 1
    $r = Invoke-Route "/api/clamp" @{}
    $msg = [string]$r.answer.error
    [void]$refusalTexts.Add($msg)
    Check ($msg -eq "Gantry board command not delivered: 10182k left this PC but 10182q could not be sent (stand-in: the network is unreachable), so the clamp output may be left on 10182k. Press the clamp again once the link is back." -and $r.answer.code -eq "gantry_not_delivered" -and ($r.sent -join ",") -eq "10182k,FAILED:10182q" -and $machineState.clamp -eq $false) "(5) the clamp's second frame not sent: refused, saying 10182k left and how to finish the pair, the clamp's state kept"

    $script:failAt = 0
    $script:counts.Clear()
    $r = Invoke-Route "/api/feeder/advance" @{ id = "5"; interval = "10" }
    $msg = [string]$r.answer.error
    [void]$refusalTexts.Add($msg)
    Check ($msg -eq "Gantry board command not delivered: this PC could not send 015k (stand-in: the network is unreachable), so the stroke was not queued. Nothing was sent." -and $r.answer.code -eq "gantry_not_delivered" -and ($r.sent -join ",") -eq "FAILED:015k" -and $r.queued.Count -eq 0 -and $feederSync.halt -eq $false -and ($script:counts -join ",") -eq "feeder:5|send_errors") "(5) a feeder stroke whose first frame cannot be sent: refused as not delivered, its q and k never queued, counted as one send error and no stroke"

    $script:failAt = 4
    $machineState.gantry_board_init = $true
    $script:journal.Clear()
    $r = Invoke-Route "/api/gantry-board/init" @{}
    $msg = [string]$r.answer.error
    [void]$refusalTexts.Add($msg)
    Check ($msg -eq "Gantry board command not delivered: this PC could not send parameter frame 5 of 14 (6210S: stand-in: the network is unreachable). The 4 before it left this PC and the rest were not sent; send the parameters again once the link is back." -and $r.answer.code -eq "gantry_not_delivered" -and ($r.sent -join ",") -eq "10666r,5111333S,5213500S,6110S,FAILED:6210S" -and $machineState.gantry_board_init -eq $false -and @($script:journal | Where-Object { $_.kind -eq "config.changed" }).Count -eq 0) "(5) the parameter push, frame 5 not sent: it stops there, says the 4 before it left, records no change and leaves the board not initialised"
    $script:failAt = -1

    # The feeders halted by a stop still answer as they did (production-cycle plan step 3).
    [void](Clear-FeederQueue)
    $r = Invoke-Route "/api/feeder/advance" @{ id = "5" }
    Check (([string]$r.answer.error) -like "Feeder stroke refused: the feeders are halted since the last stop*" -and $null -eq $r.answer.code -and $r.sent.Count -eq 0) "(5) while the feeders are halted a stroke is refused as halted, not as not delivered, and nothing is sent"
    $feederSync.halt = $false
    # And the two refused before anything is sent, for the page below.
    $feederRefusals = New-Object System.Collections.ArrayList
    [void]$feederRefusals.Add(@([string]$r.answer.error, 'ARM'))
    $r = Invoke-Route "/api/feeder/advance" @{ id = "99" }
    [void]$feederRefusals.Add(@([string]$r.answer.error, '۸۰'))
    $r = Invoke-Route "/api/feeder/advance" @{ id = "5"; interval = "5000" }
    [void]$feederRefusals.Add(@([string]$r.answer.error, '۵۰۰'))

    # --- the real Send-Gantry-Udp behind a route ----------------------------------------------
    . ([scriptblock]::Create($realSends))
    $gantryBoard.frames.Clear()
    $r = Invoke-Route "/api/pump" @{ state = "1" }
    Wait-Frames $gantryBoard 1 2000
    $okUp = ([object]::ReferenceEquals($r.answer, $machineState) -and ((Get-Texts $gantryBoard) -join ",") -eq "10188k")
    $GantryIp = "not-an-address"
    $gantryBoard.frames.Clear()
    $machineState.pump = $true
    $r = Invoke-Route "/api/pump" @{ state = "0" }
    $GantryIp = "127.0.0.1"
    [System.Threading.Thread]::Sleep(30)
    $msg = [string]$r.answer.error
    [void]$refusalTexts.Add($msg)
    Check ($okUp -and $msg -like "Gantry board command not delivered: this PC could not send 10188q (*). Nothing was sent." -and $msg -notlike "*(). Nothing*" -and $msg -notlike "*stand-in*" -and $r.answer.code -eq "gantry_not_delivered" -and $gantryBoard.frames.Count -eq 0 -and $machineState.pump -eq $true) "the real Send-Gantry-Udp behind /api/pump: the frame arrives; a send that fails is refused with the socket's own reason, and nothing arrives"
    "  e.g. " + $msg

    # --- (6) the page ---------------------------------------------------------------------------
    # REFUSAL_FA's patterns, in the page's order, tried with .NET's regex (these patterns mean the
    # same in both): the first one each refusal above matches is the one the page shows.
    $html = [System.IO.File]::ReadAllText((Resolve-Path $Page).Path, [System.Text.Encoding]::UTF8)
    $start = $html.IndexOf("const REFUSAL_FA = [")
    $end = $html.IndexOf("`n];", $start)
    $entries = @()
    if ($start -ge 0 -and $end -gt $start) {
        foreach ($line in $html.Substring($start, $end - $start).Split("`n")) {
            $m = [regex]::Match($line, '^\s*\[/((?:\\.|[^/\\])+)/([a-z]*),\s*(.*)$')
            if ($m.Success) {
                $opt = [System.Text.RegularExpressions.RegexOptions]::None
                if ($m.Groups[2].Value -match 'i') { $opt = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase }
                $entries += ,([pscustomobject]@{ pattern = $m.Groups[1].Value; rx = (New-Object System.Text.RegularExpressions.Regex($m.Groups[1].Value, $opt)); text = $m.Groups[3].Value })
            }
        }
    }
    $mine = @($entries | Where-Object { $_.pattern -eq 'Gantry board command not delivered' })
    $persian = ($mine.Count -eq 1 -and $mine[0].text -match '[؀-ۿ]' -and $mine[0].text.Contains('پورت') -and $mine[0].text.Contains('کابل') -and $mine[0].text.Contains('برق') -and $mine[0].text.Contains('192.168.1.116'))
    Check ($entries.Count -ge 40 -and $persian) "(6) the page has one REFUSAL_FA entry for 'Gantry board command not delivered', in Persian, naming this PC's port, the cable, the board's power and 192.168.1.116 ($($entries.Count) entries read)"
    $shownWrong = @()
    foreach ($t in $refusalTexts) {
        $first = $entries | Where-Object { $_.rx.IsMatch($t) } | Select-Object -First 1
        if ($null -eq $first -or $first.pattern -ne 'Gantry board command not delivered') { $shownWrong += $t }
    }
    Check ($refusalTexts.Count -ge 18 -and $shownWrong.Count -eq 0) "(6) ... and it is the entry the page shows for each of the $($refusalTexts.Count) refusals above$(if ($shownWrong.Count) { ': not for ' + ($shownWrong -join ' | ') })"
    # The feeder strokes refused before anything is sent: halted since a stop (cleared by an
    # arm), a feeder outside 1..80, an interval outside 10..500 ms. Each its own Persian entry,
    # saying what clears it.
    $fWrong = @()
    foreach ($fr in $feederRefusals) {
        $first = $entries | Where-Object { $_.rx.IsMatch($fr[0]) } | Select-Object -First 1
        if (-not $fr[0].StartsWith("Feeder stroke refused: ") -or $null -eq $first -or $first.pattern -notlike 'Feeder stroke refused: *' -or $first.text -notmatch '[؀-ۿ]' -or -not $first.text.Contains($fr[1])) { $fWrong += $fr[0] }
    }
    $fPatterns = @($feederRefusals | ForEach-Object { $t = $_[0]; ($entries | Where-Object { $_.rx.IsMatch($t) } | Select-Object -First 1).pattern } | Sort-Object -Unique)
    Check ($feederRefusals.Count -eq 3 -and $fWrong.Count -eq 0 -and $fPatterns.Count -eq 3) "(6) the three feeder refusals (halted, feeder, interval) each show a Persian entry of their own, naming ARM, 1..80 and 10..500 ms$(if ($fWrong.Count) { ': not for ' + ($fWrong -join ' | ') })"
} finally {
    foreach ($b in $gantryBoard, $headBoard) {
        $b.run = $false
        try { $b.client.Close() } catch { }
    }
    try { $sink.Close() } catch { }
    try { if ($null -ne $script:gantryUdp) { $script:gantryUdp.Close() } } catch { }
    try { if ($null -ne $script:headUdp) { $script:headUdp.Close() } } catch { }
    $swEnd = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not $gantryBoard.handle.IsCompleted -or -not $headBoard.handle.IsCompleted) -and $swEnd.ElapsedMilliseconds -lt 3000) { [System.Threading.Thread]::Sleep(10) }
    foreach ($b in $gantryBoard, $headBoard) { try { $b.shell.Dispose() } catch { } }
}
"failures: $fails"
exit [int]($fails -ne 0)
