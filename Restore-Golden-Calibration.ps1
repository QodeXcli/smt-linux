param(
  [string]$Root = $PSScriptRoot,
  [string]$GoldenDir = "$env:LOCALAPPDATA\SMT-Studio\golden-calibration-20261216",
  [switch]$IncludeJob,
  [switch]$Force
)
$ErrorActionPreference = "Stop"

if (-not (Test-Path (Join-Path $GoldenDir "SHA256SUMS.txt"))) {
  $fallback = Join-Path $Root "data\backup\golden-calibration-20261216"
  if (Test-Path (Join-Path $fallback "SHA256SUMS.txt")) { $GoldenDir = $fallback }
  else { Write-Host "ERROR: Golden backup not found in $GoldenDir or $fallback" -ForegroundColor Red; exit 1 }
}

$running = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -like "*$Root*webui-server.ps1*" }
if ($running -and -not $Force) {
  Write-Host "WARNING: webui-server.ps1 is currently RUNNING (PID: $(($running.ProcessId) -join ', '))." -ForegroundColor Yellow
  Write-Host "Stop SMT Studio first (so the running server does not overwrite machine-state.json), then run this script again (or pass -Force)." -ForegroundColor Yellow
  exit 2
}

Write-Host "== Verifying SHA-256 integrity of $GoldenDir"
$expected = @{}
foreach ($line in Get-Content (Join-Path $GoldenDir "SHA256SUMS.txt")) {
  if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
    $expected[$Matches[2].Trim()] = $Matches[1].ToLowerInvariant()
  }
}
$files = @("nozzle-calibration.json", "feeders.json", "machine-state.json", "cycle.json", "kinematic-reach.json")
if ($IncludeJob) { $files += "job.json" }

foreach ($f in $files) {
  $src = Join-Path $GoldenDir $f
  if (-not (Test-Path $src)) {
    if ($expected.ContainsKey($f)) { throw "Missing golden file: $src" }
    continue
  }
  $got = (Get-FileHash -Algorithm SHA256 $src).Hash.ToLowerInvariant()
  if ($expected[$f] -ne $got) { throw "SHA-256 mismatch for $f! Expected $($expected[$f]), got $got" }
  Write-Host "  OK  $f ($($got.Substring(0,12))...)" -ForegroundColor Green
}

if (-not $Force) {
  Write-Host ""
  Write-Host "This will restore the matched golden calibration (top_link + 8 nozzles + 80 feeders + camera scales) into:"
  Write-Host "  $Root"
  $ans = Read-Host "Type YES to continue"
  if ($ans -cne "YES") { Write-Host "Cancelled."; exit 0 }
}

$bk = Join-Path $env:LOCALAPPDATA ("SMT-Studio\backups\pre-restore-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
New-Item -ItemType Directory -Force $bk | Out-Null
foreach ($f in $files) {
  $dst = Join-Path $Root $f
  if (Test-Path $dst) { Copy-Item $dst (Join-Path $bk $f) -Force }
}
Write-Host "== Current files backed up to $bk"

foreach ($f in $files) {
  $src = Join-Path $GoldenDir $f
  if (-not (Test-Path $src)) { continue }
  $dst = Join-Path $Root $f
  if (Test-Path $dst) { Set-ItemProperty -LiteralPath $dst -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue }
  Copy-Item -LiteralPath $src -Destination $dst -Force
  Set-ItemProperty -LiteralPath $dst -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
  Write-Host "  RESTORED  $f" -ForegroundColor Cyan
}
Write-Host "== Done. Start SMT Studio and verify Reset/Home before moving." -ForegroundColor Green
