# Offline test of the production counters in webui-server.ps1: /api/production/record,
# /api/production/stats and /api/production/reset-counters. Moves nothing and opens no socket.
#
# It parses the server, takes its REAL counter functions and the REAL handler bodies, and runs
# them against a temporary folder with a fake request body.
#
# From journal plan step 6 it also checks what the reset records: production.counters_reset,
# carrying the counters it replaced, caught by a stub Write-Journal. The journal is a RECORD, not
# a safety function: it stops nothing, prevents nothing and detects nothing in time. The
# machine's protection is unchanged: a single-channel E-stop that needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit;
# racking (Y1 against Y2) undetected; no software stop reaches the head board's Z lifts or
# rotations.
#
#   pwsh -NoProfile -File scripts/test_production_counters.ps1
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$want = 'New-ProductionCounters', 'Get-ProductionCounters'
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $_.Name } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like "`$urlPath -eq `"$path`"*" }, $true) | Select-Object -First 1
    if (-not $if) { throw "handler $path not found" }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$recordBody = Get-Body "/api/production/record"
$statsBody = Get-Body "/api/production/stats"
$resetBody = Get-Body "/api/production/reset-counters"

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("prodtest-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$prodLogFile = Join-Path $dir "production-log.jsonl"
$prodCountFile = Join-Path $dir "production-counters.json"
. ([scriptblock]::Create($defs))

$script:result = $null
# The journal's one call here, caught: kind, msg and data of every event the bodies record.
$script:journal = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add(@{ kind = $kind; msg = $msg; data = $data }) }
function Send-Json($o) { $script:result = $o }
function Send-Refusal([string]$m) { $script:result = @{ error = $m } }
$method = "POST"
function Invoke-Body([string]$body, [string]$json) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $script:request = [pscustomobject]@{ InputStream = (New-Object System.IO.MemoryStream(, $bytes)) }
    $script:result = $null
    foreach ($once in 1) { . ([scriptblock]::Create($body)) }
    return $script:result
}

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

$r = Invoke-Body $statsBody ""
Check ($r.counters.production.boards -eq 0 -and $r.counters.route_test.boards -eq 0 -and @($r.recent).Count -eq 0) "empty counters before any record"

$r = Invoke-Body $recordBody '{"kind":"route_test","boards":4,"placements":36,"active_s":61.5,"finished_ms":1760798400000,"profile":{"level":2,"x_speed":700}}'
Check ($r.success -and $r.counters.route_test.boards -eq 4 -and $r.counters.route_test.panels -eq 1 -and $r.counters.production.boards -eq 0) "a route test counts apart from production"

$r = Invoke-Body $recordBody '{"kind":"production","boards":2,"placements":10,"active_s":30}'
$r = Invoke-Body $recordBody '{"kind":"something-else","boards":1,"placements":5,"active_s":9}'
Check ($r.counters.production.boards -eq 2 -and $r.counters.route_test.boards -eq 5 -and $r.counters.route_test.placements -eq 41) "an unknown kind is never counted as production"

$r = Invoke-Body $recordBody '{"kind":"production","boards":0,"placements":10}'
Check ([bool]$r.error) "a record with no boards is refused"
$r = Invoke-Body $recordBody 'not json'
Check ([bool]$r.error) "a body that is not JSON is refused"

$r = Invoke-Body $statsBody ""
$rec = @($r.recent)
Check ($rec.Count -eq 3 -and $rec[0].profile.level -eq 2 -and $rec[0].active_s -eq 61.5) "history keeps every accepted record with its speed profile"
Check ($r.counters.production.boards -eq 2) "counters survive a re-read from disk"

Check ($script:journal.Count -eq 0) "recording a run or reading the stats writes no journal event (the store reads production-log.jsonl itself)"
$sinceBefore = (Get-ProductionCounters).since
$r = Invoke-Body $resetBody ""
Check ($r.counters.production.boards -eq 0 -and $r.counters.route_test.panels -eq 0 -and [bool]$r.counters.since) "reset zeroes the counters"
$ev = @($script:journal)
$p = $(if ($ev.Count -eq 1) { $ev[0].data.previous } else { $null })
Check ($ev.Count -eq 1 -and $ev[0].kind -eq "production.counters_reset" -and $p.production.boards -eq 2 -and $p.production.panels -eq 1 -and $p.production.placements -eq 10 -and $p.route_test.boards -eq 5 -and $p.route_test.panels -eq 2 -and $p.route_test.placements -eq 41 -and $p.since -eq $sinceBefore -and $ev[0].data.since -eq $r.counters.since) "reset records production.counters_reset once, carrying the counters it replaced and the new since"
$script:journal.Clear()
$r = Invoke-Body $resetBody ""
$ev = @($script:journal)
Check ($ev.Count -eq 1 -and $ev[0].data.previous.production.boards -eq 0 -and $ev[0].data.previous.route_test.panels -eq 0) "a second reset records zeros as what it replaced: a marker every time, never a silent zero"
$r = Invoke-Body $statsBody ""
Check (@($r.recent).Count -eq 3) "reset keeps the history"
Check (($r.counters.since -as [string]) -match 'UTC$') "the reset time reads back as text"

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
