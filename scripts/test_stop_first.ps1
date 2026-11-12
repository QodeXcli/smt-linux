# Offline test of the request batch in webui-server.ps1 (production-cycle plan step 7). The
# server is busy for 300 ms while 20 status polls and then one STOP queue up; one pass takes
# them all and the STOP is served first, in every trial. Real HTTP on localhost:18744, with
# Get-ReadyRequests and the functions it queues through taken from webui-server.ps1. Moves nothing.
# ⚠ The serve loop below is a COPY of the main loop's drain, not the server's own: the server's loop
# is run for real by test_main_loop_tick.ps1 and test_stop_order.ps1. What this test checks is the
# order Get-ReadyRequests leaves the queue in, which is what the copy serves.
#
#   pwsh -NoProfile -File scripts/test_stop_first.ps1
param(
    [string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
    [int]$Port = 18744,
    [int]$Polls = 20,
    [int]$Trials = 20
)
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 does not load System.Net.Http by default (PowerShell 7 does).
Add-Type -AssemblyName System.Net.Http
# Every queued request must be able to open its own connection; the default is two per host.
[System.Net.ServicePointManager]::DefaultConnectionLimit = 1000
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
# Get-ReadyRequests queues through these (production-cycle plan step 7, review): each STOP-first rule,
# refusal and listener take that the batch uses.
$fnNames = 'Test-IsStopRequest', 'Get-ReadyRequests', 'Add-WaitingRequest', 'Test-IsReadOnlyRequest', 'Test-IsForbiddenRequest', 'Send-ForbiddenRequest', 'Send-SupersededRequest', 'Write-JournalOutsideRequest'
# Plan step 19: Add-WaitingRequest stamps the console-presence time of a status poll, through these two; the origin and read-only tests
# recognise an /api/ path whatever its case through Test-IsApiPath (review of step 19)
$fnNames += 'Test-IsConsolePoll', 'Get-MonoMs', 'Test-IsApiPath'
$matched = @($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $fnNames -contains $_.Name })
$defs = ($matched | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'pendingCtx', 'readyRest', 'readyMax'
$stateNames += 'boardInit', 'boardInitGraceMs', 'gantrySilentMs', 'streamRecorded', 'stateSaved', 'jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains ($_.Left.VariablePath.UserPath -replace "^script:", "") } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
if ($matched.Count -ne $fnNames.Count -or ($state -split '\n').Count -lt 3) { "FAIL could not extract the drain from $Server"; exit 1 }
$listener = $null
. ([scriptblock]::Create($defs)); . ([scriptblock]::Create($state))

$fails = 0
# ---- the main loop must not break out of its request handling: a top-level break in a handler
# would end the batch early, which is why the loop body uses continue.
$loop = $top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -Last 1
$inner = $loop.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -First 1
$breaks = @($inner.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.BreakStatementAst] }, $true))
$topBreaks = 0
foreach ($b in $breaks) {
    $p = $b.Parent
    while ($null -ne $p -and -not ($p -is [System.Management.Automation.Language.LoopStatementAst] -or $p -is [System.Management.Automation.Language.SwitchStatementAst])) { $p = $p.Parent }
    if ([object]::ReferenceEquals($p, $inner)) { $topBreaks++ }
}
if ($null -eq $inner -or $topBreaks -ne 0) { "FAIL request loop has $topBreaks top-level break(s) in its handler body"; $fails++ } else { "PASS request loop handler body has no top-level break ($($breaks.Count) break(s), all inside nested loops or switches)" }

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Start()

# The client runs in a runspace of its own: the queued polls and the STOP are sent together, and
# the server thread stays busy until they are all queued.
$client = {
    param($port, $polls, $sync)
    Add-Type -AssemblyName System.Net.Http
    $hh = New-Object System.Net.Http.HttpClientHandler
    $hh.MaxConnectionsPerServer = 1000
    $h = New-Object System.Net.Http.HttpClient($hh)
    $h.Timeout = [TimeSpan]::FromSeconds(20)
    $tasks = @()
    for ($i = 0; $i -lt $polls; $i++) {
        $tasks += $h.GetStringAsync("http://localhost:$port/api/status?i=$i")
        [System.Threading.Thread]::Sleep(2)
    }
    $tasks += $h.PostAsync("http://localhost:$port/api/stop", $null)
    $sync.sent = $true
    foreach ($task in $tasks) { try { [void]$task.Result } catch {} }
}

$results = New-Object System.Collections.ArrayList
$clock = [System.Diagnostics.Stopwatch]::StartNew()
for ($trial = 0; $trial -lt $Trials; $trial++) {
    $sync = [hashtable]::Synchronized(@{ sent = $false })
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($client).AddArgument($Port).AddArgument($Polls).AddArgument($sync)
    $handle = $ps.BeginInvoke()
    $deadline = $clock.ElapsedMilliseconds + 5000
    while (-not $sync.sent -and $clock.ElapsedMilliseconds -lt $deadline) { [System.Threading.Thread]::Sleep(1) }
    # The busy handler: nothing is read for 300 ms while the requests arrive.
    [System.Threading.Thread]::Sleep(300)

    $served = New-Object System.Collections.ArrayList
    $passes = 0
    $deadline = $clock.ElapsedMilliseconds + 8000
    while ($served.Count -lt ($Polls + 1) -and $clock.ElapsedMilliseconds -lt $deadline) {
        Get-ReadyRequests 50
        if ($script:readyRest.Count -gt 0) { $passes++ }
        while ($script:readyRest.Count -gt 0) {
            $ctx = $script:readyRest[0]
            $script:readyRest.RemoveAt(0)
            [void]$served.Add($ctx.Request.Url.AbsolutePath)
            $body = [System.Text.Encoding]::UTF8.GetBytes('{}')
            $ctx.Response.ContentLength64 = $body.Length
            $ctx.Response.OutputStream.Write($body, 0, $body.Length)
            $ctx.Response.Close()
        }
    }
    [void]$ps.EndInvoke($handle)
    $ps.Dispose()
    $rs.Close()
    $stopAt = $served.IndexOf('/api/stop')
    $statusCount = @($served | Where-Object { $_ -eq '/api/status' }).Count
    [void]$results.Add([pscustomobject]@{ trial = $trial; stop_at = $stopAt; served = $served.Count; statuses = $statusCount; passes = $passes })
}
$listener.Stop()
$listener.Close()

$firstStop = @($results | Where-Object { $_.stop_at -eq 0 }).Count
$allServed = @($results | Where-Object { $_.served -eq ($Polls + 1) -and $_.statuses -eq $Polls }).Count
$onePass = @($results | Where-Object { $_.passes -eq 1 }).Count
if ($firstStop -eq $Trials) { "PASS STOP served first, ahead of $Polls queued status polls, in $firstStop of $Trials trials" } else { "FAIL STOP served first in only $firstStop of $Trials trials"; $fails++ }
if ($allServed -eq $Trials) { "PASS every queued request is served exactly once in every trial ($Polls polls and the STOP)" } else { "FAIL requests served once each in only $allServed of $Trials trials"; $fails++ }
if ($onePass -eq $Trials) { "PASS the whole queue is taken in one pass in every trial" } else { "FAIL the queue was taken in more than one pass in some trials ($onePass of $Trials in one)"; $fails++ }
"failures: $fails"
exit [int]($fails -ne 0)
