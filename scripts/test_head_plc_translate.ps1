# Step S3 (docs/HEAD-BACKEND.md sections 3.1 and 9.3): the Send-Head-Udp guard. Under any backend other than vendor-udp no UDP
# head frame leaves this PC. The guard returns false before a socket is made, and nothing translates a frame in its place:
# the head PLC's translator is steps S5 and S6, not this step. This test takes the text of Send-Head-Udp from webui-server.ps1
# by its syntax tree and nothing else, defines that text here, and calls it under each non-vendor backend with a loopback
# listener on the port the function would use.
#
# It never calls Send-Head-Udp under vendor-udp. Under vendor-udp the function sends to the real head board, so this test reads
# the vendor path's text and does not run it. test_vendor_udp_golden.ps1 is the test that replays the vendor path.
#
# What it checks:
#   (1) Send-Head-Udp is defined once in webui-server.ps1. Its first statement is the backend guard, and the try block that
#       makes the socket follows it. The guard compares the backend with vendor-udp case-sensitively (-cne), and its body sets
#       $script:headUdpError and returns false. The vendor path after the guard still makes the UDP client and sends on it.
#   (2) Under each of plc-sim, plc-bench, plc-t13, plc-machine and refused the call returns false, sets $script:headUdpError to
#       "head backend is <backend>: no UDP head frame", leaves $script:headUdp null (no socket was made), and the loopback
#       listener receives no datagram within its receive timeout.
#
# Why an unset backend is not tested here: test_vendor_udp_golden.ps1 replays the vendor path with $script:headBackend undefined
# and requires it to match the vendor-udp replay, so an unset backend reads as vendor-udp by design. The server sets the variable
# at webui-server.ps1 startup (section 1.2), before any board frame can leave.
#
# What it does NOT prove: that the vendor path still sends byte for byte, that a PLC frame is ever translated (none is built until
# steps S5 and S6), or anything about the PLC, the machine or any gate. A green run says that the guard refuses. It moves nothing.
#
#   pwsh -NoProfile -File scripts/test_head_plc_translate.ps1                              (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_translate.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

# The statements of a function body. The parser keeps a function's statements in Body.EndBlock (pwsh 7 gives Body.Statements as
# null for a function, so an index into it fails), and in Body.Statements in some other shapes. The first that holds them is used.
function Get-FnStatements($fnAst) {
    $st = $fnAst.Body.Statements
    if ($null -eq $st) { $st = $fnAst.Body.EndBlock.Statements }
    if ($null -eq $st) { return @() }
    return @($st)
}

# ============ (1) the guard is the first statement of Send-Head-Udp, read by its syntax tree ============
$fnAst = $null
$fnText = ''
try {
    $wTk = $null
    $wEr = $null
    $wAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'webui-server.ps1'), [ref]$wTk, [ref]$wEr)
    $parseErrs = 0
    if ($null -ne $wEr) { $parseErrs = @($wEr).Count }
    Check ($parseErrs -eq 0) '(1) webui-server.ps1 parses with no error'
    $sendFns = @($wAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Send-Head-Udp') }, $true))
    Check ($sendFns.Count -eq 1) ('(1) Send-Head-Udp is defined exactly once in webui-server.ps1 (found ' + $sendFns.Count + ')')
    if ($sendFns.Count -eq 1) {
        $fnAst = $sendFns[0]
        $fnText = $fnAst.Extent.Text
        $body = @(Get-FnStatements $fnAst)
        $guard = $body[0]
        $isIf = ($guard -is [System.Management.Automation.Language.IfStatementAst])
        Check $isIf '(1) the first statement of Send-Head-Udp is an if: the backend guard, before any socket is made'
        if ($isIf) {
            $gCond = $guard.Clauses[0].Item1.Extent.Text
            $gBody = $guard.Clauses[0].Item2.Extent.Text
            Check ($gCond.Contains('headBackend') -and $gCond.Contains("-cne 'vendor-udp'")) '(1) the guard tests $script:headBackend against vendor-udp case-sensitively (-cne)'
            Check ($gBody.Contains('headUdpError') -and $gBody.Contains('return $false')) '(1) the guard sets $script:headUdpError and returns false'
        }
        Check (($body.Count -ge 2) -and ($body[1] -is [System.Management.Automation.Language.TryStatementAst])) '(1) the try block that makes the socket follows the guard'
        Check ($fnText.Contains('New-Object System.Net.Sockets.UdpClient')) '(1) the vendor path still makes the UDP client after the guard'
        Check ($fnText.Contains('[void]$script:headUdp.Send($bytes, $bytes.Length, $ep)')) '(1) the vendor path still sends on that client'
    }
} catch {
    'FAIL  (1) the syntax-tree checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (2) under every non-vendor backend the function refuses, makes no socket, and sends nothing ============
if ($null -ne $fnAst) {
    try {
        # The function's text is defined here as it is in the server, and no copy of it is kept in this file.
        . ([scriptblock]::Create($fnText))
        $HeadIp = '127.0.0.1'
        # A loopback listener on a port nothing else uses. If the guard failed, a datagram would arrive here.
        $lst = New-Object System.Net.Sockets.UdpClient -ArgumentList 0
        $lst.Client.ReceiveTimeout = 300
        $script:headPort = ([System.Net.IPEndPoint]$lst.Client.LocalEndPoint).Port
        foreach ($b in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused')) {
            $script:headBackend = $b
            $script:headUdp = $null
            $script:headUdpError = ''
            $r = Send-Head-Udp 'A'
            $buf = New-Object byte[] 64
            $arrived = $true
            try { [void]$lst.Client.Receive($buf) } catch { $arrived = $false }
            Check (($r -is [bool]) -and (-not $r)) ('(2) ' + $b + ': Send-Head-Udp returns false')
            Check ($script:headUdpError -ceq ('head backend is ' + $b + ': no UDP head frame')) ('(2) ' + $b + ': the refusal says which backend refused it')
            Check ($null -eq $script:headUdp) ('(2) ' + $b + ': no UDP client was made')
            Check (-not $arrived) ('(2) ' + $b + ': no datagram reached the loopback listener')
        }
        $lst.Close()
    } catch {
        'FAIL  (2) the guard checks threw: ' + $_.Exception.Message
        $fails = $fails + 1
    }
}

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
