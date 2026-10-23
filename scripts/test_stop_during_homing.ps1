# Offline test that STOP is served while a homing cycle holds the server (Test-StopRequested
# in webui-server.ps1), over real HTTP on localhost:18741. Moves nothing: the controller and
# the UDP links are replaced by recorders.
#
#   pwsh -NoProfile -File scripts/test_stop_during_homing.ps1
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 does not load System.Net.Http by default (PowerShell 7 does).
Add-Type -AssemblyName System.Net.Http
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and @('cal','gantryCfg','homingCfg','headCfg','motionCfg','motionLevels','motionLimits','machineState') -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$GantryIp = "x"; $HeadIp = "y"; $ZmcIp = "z"; $controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs)); . ([scriptblock]::Create($state))
$script:pendingCtx = $null
$script:sent = New-Object System.Collections.ArrayList
function Zmc-Exec([string]$c) { [void]$script:sent.Add($c); return "" }
function Send-Head-Udp([string]$c) { [void]$script:sent.Add("HEAD:$c"); return $true }
function Send-Gantry-Udp([string]$c) { [void]$script:sent.Add("GANTRY:$c"); return $true }
function Clear-FeederQueue { return @() }

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:18741/")
$listener.Start()
$client = New-Object System.Net.Http.HttpClient
function Serve-Until([System.Threading.Tasks.Task]$task) {
    $stop = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $task.IsCompleted -and $sw.ElapsedMilliseconds -lt 5000) { if (Test-StopRequested) { $stop = $true }; [System.Threading.Thread]::Sleep(10) }
    return $stop
}
$fails = 0
$machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.homing_active = $true

$task = $client.GetAsync("http://localhost:18741/api/status")
$stop = Serve-Until $task
$body = $task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json
if ($stop -or $body.error -or -not $machineState.armed) { "FAIL status during homing"; $fails++ } else { "PASS status during homing is answered, not a stop" }

$task = $client.PostAsync("http://localhost:18741/api/jog?axis=x&mm=5", $null)
$stop = Serve-Until $task
$body = $task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json
if ($stop -or $body.error -notlike "Busy*") { "FAIL jog during homing"; $fails++ } else { "PASS jog during homing is refused as busy" }

$script:sent.Clear()
$task = $client.PostAsync("http://localhost:18741/api/stop", $null)
$stop = Serve-Until $task
$body = $task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json
# Production-cycle plan step 5: the stop core sends the vendor boards' frames first, then the
# ZMC's; the homing watch no longer sends a RAPIDSTOP(2) of its own ahead of them.
$sentList = @($script:sent)
$zmcAt = -1
for ($i = 0; $i -lt $sentList.Count; $i++) { if ($sentList[$i] -notlike "HEAD:*" -and $sentList[$i] -notlike "GANTRY:*") { $zmcAt = $i; break } }
$first = $(if ($zmcAt -ge 0) { $sentList[$zmcAt] } else { "(none)" })
$boardsBefore = $true
foreach ($f in "HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") {
    $at = [array]::IndexOf($sentList, $f)
    if ($at -lt 0 -or $zmcAt -lt 0 -or $at -gt $zmcAt) { $boardsBefore = $false }
}
if (-not $stop -or $machineState.armed -or $machineState.homing_active -or $first -ne "RAPIDSTOP(2)" -or -not $boardsBefore -or $body.last -notlike "SOFTWARE STOP*") { "FAIL stop during homing (first ZMC command=$first boards first=$boardsBefore armed=$($machineState.armed) sent=$($sentList -join ','))"; $fails++ } else { "PASS stop during homing: RAPIDSTOP is the first ZMC command, and head 106r and gantry 101n/102n/106r precede it; disarmed, answered" }

$machineState.armed = $true
$task = $client.PostAsync("http://localhost:18741/api/arm?on=0", $null)
$stop = Serve-Until $task
if (-not $stop -or $machineState.armed) { "FAIL disarm during homing"; $fails++ } else { "PASS disarm during homing is treated as a stop" }

# A pending BeginGetContext is left behind; the main loop must pick up the next request from it.
[void](Test-StopRequested)
if ($null -eq $script:pendingCtx) { "FAIL no pending context left"; $fails++ }
$task = $client.GetAsync("http://localhost:18741/index.html")
$ctx = $listener.EndGetContext($script:pendingCtx); $script:pendingCtx = $null
if ($ctx.Request.Url.AbsolutePath -ne "/index.html") { "FAIL main loop pickup"; $fails++ } else { "PASS main loop picks up the request taken during homing" }
$ctx.Response.StatusCode = 200; $ctx.Response.Close()
[void]$task.Wait(2000)
$listener.Stop()
"failures: $fails"
exit [int]($fails -ne 0)
