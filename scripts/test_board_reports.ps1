# Offline test of the vendor-board report listener on UDP 6666 (production-cycle plan step 8).
#
# It parses webui-server.ps1 and takes the REAL Get-BoardReportKind, Start-ReportListener,
# Receive-BoardReports, Read-HeadReport, Get-BoardReportStatus and Invoke-HeadInit, with the
# listener's own state. The listener's port is a free loopback port the test picks; no address of
# the machine is used, and nothing here sends a frame to a board (Send-Head-Udp is replaced by one
# that fails the test if it is called).
#
#   pwsh -NoProfile -File scripts/test_board_reports.ps1
#
#   (1) Each report's text is classified: z<n> as z_home, z,<pulses>,s as z_pulses, P as
#       reset_done, p as p_small, and anything else as other.
#   (2) The listener opens on its port; a second program holding the port makes it fail with the
#       reason kept; when the port is freed, the next Start-ReportListener opens it.
#   (3) While the port is held, a head reset refuses at once, before any frame is sent, and
#       names the port and the reason.
#   (4) Datagrams from the head address arrive in order through Read-HeadReport, and the head's
#       newest report is kept with its kind and source.
#   (5) A datagram from the gantry address is kept under "gantry"; one from any other address
#       under "other". Nothing is confused with the head's last report.
#   (6) The queue is bounded: with a cap of 5 and 12 datagrams, 5 stay queued, the 7 oldest are
#       counted as dropped, and the newest 5 are the ones kept.
#   (7) With nothing listening, Read-HeadReport answers $null and Receive-BoardReports takes 0;
#       neither throws.
#   (8) Get-BoardReportStatus reports the listener, the port, the bind reason, the counts and the
#       newest report per source, as /api/board-reports serves them.
#
# WARNING A green run shows the server's code does what it intends on loopback. It does not show
# that a board sends to this PC, that the vendor's software is closed on the machine, or that a
# report means the board moved. The standing residuals are unchanged: a single-channel E-stop that
# needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
# drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge
# nothing; and the effect of 106r on a Z lift is unproven.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
if ($errs.Count) { throw "webui-server.ps1 does not parse: $($errs[0].Message)" }
$top = $ast.EndBlock.Statements
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]

$wantFns = 'Get-BoardReportKind', 'Start-ReportListener', 'Receive-BoardReports', 'Read-HeadReport', 'Get-BoardReportStatus', 'Invoke-HeadInit'
$fnText = (@($top | Where-Object { $_ -is $FuncAst -and $wantFns -contains $_.Name }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateText = (@($top | Where-Object { $_ -is $AssignAst -and $_.Left.Extent.Text -like '$script:report*' }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
if (-not $fnText -or -not $stateText) { throw "the report listener's functions or state were not found in $Server" }

$script:fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

# The head and gantry addresses for the classifier. The test sends from the loopback address, so the
# head's address is loopback; the gantry's is a second loopback address that nothing sends from.
$HeadIp = '127.0.0.1'
$GantryIp = '127.0.0.2'
# A frame to a board would be a failure here: Invoke-HeadInit must refuse before it sends anything.
# The send is counted, not sent, and the board is taken as answering, so a regression shows as a
# FAIL line rather than a crash.
$script:framesSent = 0
function Send-Head-Udp([string]$cmd) { $script:framesSent++; return $true }
function Get-HeadBoardProblem { return "" }

# The real state and functions, defined in this script's scope.
. ([scriptblock]::Create($stateText))
. ([scriptblock]::Create($fnText))

# A free loopback port for the listener: bind an ephemeral one, read its number, and let it go.
$probe = New-Object System.Net.Sockets.UdpClient(0)
$port = $probe.Client.LocalEndPoint.Port
$probe.Close()
$script:reportPort = $port

# Sends one datagram from loopback to the listener's port.
function Send-Loopback([string]$text) {
    $c = New-Object System.Net.Sockets.UdpClient
    try {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($text)
        [void]$c.Send($bytes, $bytes.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse('127.0.0.1'), $port)))
    } finally { $c.Close() }
}
# Takes in what has arrived until the listener has counted $n more than before, or 3 s pass.
function Wait-Received([int]$n) {
    $target = $script:reportReceived + $n
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($script:reportReceived -lt $target -and $sw.ElapsedMilliseconds -lt 3000) {
        [void](Receive-BoardReports)
        [System.Threading.Thread]::Sleep(5)
    }
    return ($script:reportReceived -ge $target)
}
# A program holding the port, as the vendor's software would.
function Hold-Port { return (New-Object System.Net.Sockets.UdpClient($port)) }

# (1) Classification.
$kinds = @(@('z3', 'z_home'), @('z,1234,s', 'z_pulses'), @('P', 'reset_done'), @('p', 'p_small'), @('x,1,2,s', 'other'), @('z', 'other'), @('zz1', 'other'), @('PP', 'other'))
$bad = @($kinds | Where-Object { (Get-BoardReportKind $_[0]) -cne $_[1] } | ForEach-Object { $_[0] })
Check ($bad.Count -eq 0) "(1) report kinds: z3, z,1234,s, P, p, x,1,2,s, and the non-matches z, zz1, PP are classified as expected $(if ($bad.Count) { '(wrong: ' + ($bad -join ' ') + ')' })"

# (2) Open, a held port, and reopening.
$opened = Start-ReportListener
Check ($opened -and $null -ne $script:reportUdp -and $script:reportBindError -eq "") "(2) the listener opens on UDP $port"
Check ((Start-ReportListener) -eq $true) "(2) a second Start-ReportListener while open answers true without opening another socket"
$script:reportUdp.Close(); $script:reportUdp = $null
$holder = Hold-Port
$refused = Start-ReportListener
Check (-not $refused -and $null -eq $script:reportUdp -and $script:reportBindError.Length -gt 0) "(2) with the port held, Start-ReportListener answers false and keeps the reason: '$($script:reportBindError)'"
$holder.Close()
Check ((Start-ReportListener) -eq $true -and $script:reportBindError -eq "") "(2) once the port is freed, the next Start-ReportListener opens it"

# (3) A head reset while the port is held refuses at once, before any frame.
$script:reportUdp.Close(); $script:reportUdp = $null
$holder = Hold-Port
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try { $hi = Invoke-HeadInit 1 } catch { $hi = @{ ok = $false; msg = "threw: " + $_.Exception.Message } }
$quick = $sw.Elapsed.TotalSeconds -lt 2
$holder.Close()
Check ($hi.ok -eq $false -and $quick -and $script:framesSent -eq 0 -and $hi.msg -like "*UDP $port is not open*" -and $hi.msg -like "*Press Reset again*") "(3) head reset with the port held: refused in $([Math]::Round($sw.Elapsed.TotalSeconds, 2)) s, no frame sent, the message names the port and the reason"
Start-ReportListener | Out-Null

# (4) The head's reports arrive in order through Read-HeadReport, and the newest is kept.
$seq = @('z1', 'z2', 'z3', 'z4', 'z5', 'z6', 'z7', 'z8', 'P')
$before = $script:reportReceived
foreach ($s in $seq) { Send-Loopback $s }
$arrived = Wait-Received $seq.Count
$got = @()
for ($k = 0; $k -lt $seq.Count + 3; $k++) { $m = Read-HeadReport; if ($null -eq $m) { break }; $got += $m }
Check ($arrived -and (($got -join ',') -eq ($seq -join ',')) -and $script:reportQueue.Count -eq 0) "(4) the head's nine reports arrive in order through Read-HeadReport: $($got -join ',')"
$last = $script:reportLast['head']
Check ($null -ne $last -and $last.text -eq 'P' -and $last.kind -eq 'reset_done' -and $last.from -eq '127.0.0.1' -and $last.board -eq 'head') "(4) the newest head report is kept with its text, kind, source and board"

# (5) Gantry and other sources are kept apart from the head's.
$HeadIp = '10.255.255.1'
Send-Loopback 'p'
[void](Wait-Received 1)
$otherRec = $script:reportLast['other']
Check ($null -ne $otherRec -and $otherRec.text -eq 'p' -and $otherRec.kind -eq 'p_small' -and $script:reportLast['head'].text -eq 'P') "(5) a report from an address that is neither board is kept as 'other', and the head's last report is untouched"
$HeadIp = '10.255.255.2'
$GantryIp = '127.0.0.1'
Send-Loopback 'x,1,2,s'
[void](Wait-Received 1)
$gRec = $script:reportLast['gantry']
Check ($null -ne $gRec -and $gRec.text -eq 'x,1,2,s' -and $gRec.kind -eq 'other' -and $gRec.board -eq 'gantry') "(5) a report from the gantry's address is kept as 'gantry'"
$HeadIp = '127.0.0.1'
$GantryIp = '127.0.0.2'
[void](Read-HeadReport); [void](Read-HeadReport)
while ($null -ne (Read-HeadReport)) { }

# (6) The bound: with a cap of 5 and 12 datagrams, 5 stay queued, 7 are dropped, and the newest 5 are kept.
$script:reportQueueCap = 5
$droppedBefore = $script:reportDropped
$batch = 1..12 | ForEach-Object { "n$_" }
foreach ($b in $batch) { Send-Loopback $b }
$allIn = Wait-Received 12
$dropped = $script:reportDropped - $droppedBefore
$kept = @()
while ($null -ne ($m = Read-HeadReport)) { $kept += $m }
$script:reportQueueCap = 500
Check ($allIn -and $dropped -eq 7 -and (($kept -join ',') -eq 'n8,n9,n10,n11,n12')) "(6) with a cap of 5, 12 datagrams: 7 dropped, the newest 5 kept in order ($dropped dropped; kept: $($kept -join ','))"

# (7) Nothing listening: no throw, no reports.
$script:reportUdp.Close(); $script:reportUdp = $null
$threw = $false; $nr = 'x'
try { $nr = Read-HeadReport; $nTaken = Receive-BoardReports } catch { $threw = $true }
Check (-not $threw -and $null -eq $nr -and $nTaken -eq 0) "(7) with nothing listening, Read-HeadReport answers null and Receive-BoardReports takes 0, without an error"

# (8) The status, as /api/board-reports serves it: with the port held, then listening.
$script:reportUdp = $null
$holder = Hold-Port
[void](Start-ReportListener)
$stHeld = Get-BoardReportStatus
$holder.Close()
Check ($stHeld.listening -eq $false -and $stHeld.bind_error.Length -gt 0 -and $stHeld.port -eq $port) "(8) status with the port held: listening false, the port and the bind reason are present"
[void](Start-ReportListener)
Send-Loopback 'z5'
[void](Wait-Received 1)
$stOk = Get-BoardReportStatus
Check ($stOk.listening -eq $true -and $stOk.received -ge 1 -and $stOk.last.ContainsKey('head') -and $stOk.last['head'].kind -eq 'z_home' -and $stOk.last['head'].text -eq 'z5') "(8) status while listening: the counts and the newest head report"

if ($script:reportUdp) { try { $script:reportUdp.Close() } catch { } }
"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
