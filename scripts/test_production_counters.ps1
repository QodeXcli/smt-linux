# Offline test of the production counters in webui-server.ps1: /api/production/record,
# /api/production/stats and /api/production/reset-counters. Moves nothing and opens no socket.
#
# It parses the server, takes its REAL counter functions and the REAL handler bodies, and runs
# them against a temporary folder with a fake request body.
#
# Production-cycle plan step 21: the route's work is Add-ProductionRecord, one function that also takes the record the cycle executor writes
# when a production run completes (cycle.ps1: Write-RunProductionRecord). Every check below therefore goes THROUGH it, and the last block
# calls it directly the way the executor does and asserts what a run's record changes: a 'production' record counts as production, a
# 'route_test' record (an air run, a pick-to-reject run) never does.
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
$want = 'New-ProductionCounters', 'Get-ProductionCounters', 'Add-ProductionRecord'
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

# --- plan step 21: the function itself, as the cycle executor calls it ---
$r = Invoke-Body $resetBody ""
$script:journal.Clear()
$res = Add-ProductionRecord ([pscustomobject]@{ kind = 'production'; mode = 'production'; run_uid = 'u-1'; boards = 3; placements = 24; unchecked = 24; rejected = 1; lost = 0 })
Check ($res.ok -and $res.counters.production.boards -eq 3 -and $res.counters.production.panels -eq 1 -and $res.counters.production.placements -eq 24 -and $res.counters.route_test.boards -eq 0) "Add-ProductionRecord: a production record of the executor counts as production, one panel"
$res = Add-ProductionRecord ([pscustomobject]@{ kind = 'route_test'; mode = 'pick_to_reject'; run_uid = 'u-2'; boards = 1; placements = 4 })
Check ($res.ok -and $res.counters.production.boards -eq 3 -and $res.counters.route_test.boards -eq 1 -and $res.counters.route_test.placements -eq 4) "Add-ProductionRecord: a pick-to-reject run's record is a route test and never adds to production"
$res = Add-ProductionRecord ([pscustomobject]@{ kind = 'production'; boards = 1; placements = 0 })
Check (-not $res.ok -and [string]$res.error -match 'no boards or placements') "Add-ProductionRecord: a record with no placements is refused with the reason, and no counter moves"
$res = Add-ProductionRecord $null
Check (-not $res.ok -and [string]$res.error -ne "") "Add-ProductionRecord: no record is refused"
$lines = @(Get-Content $prodLogFile -Encoding UTF8 | Where-Object { $_.Trim() })
$last = $lines[$lines.Count - 1] | ConvertFrom-Json
Check ($last.run_uid -eq 'u-2' -and $last.mode -eq 'pick_to_reject') "Add-ProductionRecord: the log is one compact JSON line per record, the executor's fields kept (run_uid, mode)"
$bak = $prodLogFile
$prodLogFile = ""
$res = Add-ProductionRecord ([pscustomobject]@{ kind = 'production'; boards = 1; placements = 2 })
$prodLogFile = $bak
Check (-not $res.ok -and [string]$res.error -match 'No production log file') "Add-ProductionRecord: with no log file set it writes nothing and says so"
Check ($script:journal.Count -eq 0) "Add-ProductionRecord writes no journal event of its own (the store reads production-log.jsonl)"

# --- D2 (docs/SETUP-STATUS.md, 2026-10-24): the POST route cannot write the air-run ledger (air-runs.jsonl). Only the cycle executor's
# completion of an air run writes that file (Write-AirRunLedger, from Complete-Run). A posted record that claims to be an air run, or to have
# come from the server, is a route test (or production) like any other record, and the ledger is left exactly as it was.
Check (-not ($recordBody -match 'airRunsFile|AirRunLedger|air-runs') -and -not ($defs -match 'airRunsFile|AirRunLedger|air-runs')) "the production route's body and Add-ProductionRecord name no air-run ledger (no path, no writer)"
$airRunsFile = Join-Path $dir "air-runs.jsonl"
Check (-not (Test-Path -LiteralPath $airRunsFile)) "fixture: there is no air-run ledger in the folder"
$cBefore = Get-ProductionCounters
$r = Invoke-Body $recordBody '{"kind":"air","mode":"air","source":"server","run_uid":"posted-air-1","boards":1,"placements":2}'
Check ($r.success -and [int]$r.counters.route_test.panels -eq ([int]$cBefore.route_test.panels + 1) -and [int]$r.counters.production.panels -eq [int]$cBefore.production.panels) "POST /api/production/record accepts a record that claims kind air and source server, and counts it as one route test (never as production)"
Check (-not (Test-Path -LiteralPath $airRunsFile)) "a posted record claiming kind air and source server does not create the air-run ledger"
$ledgerText = '{"version":1,"run_uid":"exec-1","mode":"air","outcome":"complete"}' + "`n"
[System.IO.File]::WriteAllText($airRunsFile, $ledgerText, (New-Object System.Text.UTF8Encoding($false)))
$r2 = Invoke-Body $recordBody '{"kind":"production","mode":"air","source":"server","run_uid":"posted-air-2","boards":1,"placements":2}'
Check ($r2.success -and [System.IO.File]::ReadAllText($airRunsFile) -ceq $ledgerText) "with a ledger line already there, posted records that claim to be air runs or server records leave the ledger byte for byte as it was"
$r3 = Invoke-Body $recordBody '{"kind":"route_test","mode":"air","source":"server","run_uid":"exec-1","boards":1,"placements":2}'
Check ($r3.success -and [System.IO.File]::ReadAllText($airRunsFile) -ceq $ledgerText -and @(([System.IO.File]::ReadAllLines($airRunsFile)) | Where-Object { $_.Trim() }).Count -eq 1) "a posted record that repeats the executor's run id adds no ledger line either: the ledger keeps one line"

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
