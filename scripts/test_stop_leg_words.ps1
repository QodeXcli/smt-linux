# Offline test that the three words for the outcome of one leg of a software stop are the same word on every surface
# (combined review of the head-PLC backend, completion-pass item g1-32, group rust).
#
# The words live in one shared vector file, smt-contract/testdata/stop_leg_words.txt, which the Rust test in
# smt-contract/src/stop_legs.rs also reads (it requires LegOutcome::st() and LegOutcome::label() to equal each word and every
# outcome to be listed once). This file reads the same vectors and requires each word as a quoted literal in webui-server.ps1
# and as a key of STOP_LEG_FA in webui/index.html, and requires that no surface carries the comma spelling "SENT, NOT
# CONFIRMED", which only the Rust label and the design document's templates used to carry.
#
# It reads four files and sends nothing: no socket is opened, no ZMC or PLC is reached, no datagram leaves this process.
#
#   pwsh -NoProfile -File scripts/test_stop_leg_words.ps1                                    (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_stop_leg_words.ps1
#
# Cases. The real files give no failure; three mutants of the inputs (the comma spelling in the vector file, a word missing from
# the server, a key missing from the page) are each caught by the same function; the comma spelling in a server text is caught.
#
# WARNING: this is not a safety function. It compares spellings in files; a green run says nothing about whether any stop
# reached any controller. The standing residuals are unchanged: the E-stop is single-channel, has no external device monitoring
# and no guard interlock, and needs a person; it is the only stop known to reach all three controllers; nothing stops the
# machine automatically except software that may itself have failed; the head leg of a software stop reaches no device today;
# the vendor boards acknowledge nothing.

param([string]$Vectors = '', [string]$Server = '', [string]$Page = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Vectors)) { $Vectors = Join-Path (Join-Path (Join-Path $Root 'smt-contract') 'testdata') 'stop_leg_words.txt' }
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }
if ([string]::IsNullOrEmpty($Page)) { $Page = Join-Path (Join-Path $Root 'webui') 'index.html' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
function Read-Text([string]$path) { return [System.IO.File]::ReadAllText($path, $utf8) }

# The rows of the vector file: name|word, comment lines (#) and blank lines skipped. Returns the rows as 'name|word' strings.
function Get-VectorRows([string]$vectorText) {
    $rows = @()
    foreach ($line in ($vectorText -split "`r?`n")) {
        $t = $line.TrimEnd()
        if ($t -eq '') { continue }
        if ($t.StartsWith('#')) { continue }
        $rows += $t
    }
    return $rows
}

# The problems the three texts have, as an array of strings (empty when there are none). Pure.
function Get-WordProblems([string]$vectorText, [string]$serverText, [string]$pageText) {
    $problems = @()
    $rows = @(Get-VectorRows $vectorText)
    if ($rows.Count -ne 3) { $problems += ('the vector file has ' + $rows.Count + ' rows, not 3') }
    $names = @()
    foreach ($row in $rows) {
        $parts = $row.Split('|')
        if ($parts.Count -ne 2) { $problems += ('a row is not name|word: ' + $row); continue }
        $name = $parts[0]
        $word = $parts[1]
        $names += $name
        if ($word.Contains(',')) { $problems += ('the word of ' + $name + ' has a comma: ' + $word) }
        if (-not ($word -ceq $word.ToUpperInvariant())) { $problems += ('the word of ' + $name + ' is not upper case: ' + $word) }
        if (-not $serverText.Contains("'" + $word + "'")) { $problems += ('the server has no quoted literal for ' + $word) }
        $keyPattern = 'STOP_LEG_FA\s*=\s*\{[^}]*''' + [regex]::Escape($word) + '''\s*:'
        if (-not [regex]::IsMatch($pageText, $keyPattern)) { $problems += ('STOP_LEG_FA has no key for ' + $word) }
    }
    foreach ($want in @('Acknowledged', 'SentNotConfirmed', 'NotSent')) {
        $n = @($names | Where-Object { $_ -ceq $want }).Count
        if ($n -ne 1) { $problems += ($want + ' is listed ' + $n + ' times, not once') }
    }
    $comma = 'SENT, NOT'
    if ($serverText.Contains($comma)) { $problems += 'the server carries the comma spelling' }
    if ($pageText.Contains($comma)) { $problems += 'the page carries the comma spelling' }
    return $problems
}

Check (Test-Path -LiteralPath $Vectors) 'the shared vector file exists'
Check (Test-Path -LiteralPath $Server) 'the server file exists'
Check (Test-Path -LiteralPath $Page) 'the page file exists'

$vecText = Read-Text $Vectors
$srvText = Read-Text $Server
$pgText = Read-Text $Page

# The vector file is plain ASCII, as it says (its line ends may be LF or CRLF; both readers accept either).
$nonAscii = 0
foreach ($ch in $vecText.ToCharArray()) { if ([int]$ch -gt 127) { $nonAscii = $nonAscii + 1 } }
Check ($nonAscii -eq 0) 'the vector file is plain ASCII' ('non-ASCII characters: ' + $nonAscii)

$rowsNow = @(Get-VectorRows $vecText)
Check ($rowsNow.Count -eq 3) 'the vector file has three rows' ('rows: ' + $rowsNow.Count)
Check ($rowsNow -ccontains 'Acknowledged|ACKNOWLEDGED') 'the vector file words Acknowledged as ACKNOWLEDGED'
Check ($rowsNow -ccontains 'SentNotConfirmed|SENT NOT CONFIRMED') 'the vector file words SentNotConfirmed as SENT NOT CONFIRMED, no comma'
Check ($rowsNow -ccontains 'NotSent|NOT SENT') 'the vector file words NotSent as NOT SENT'

$real = @(Get-WordProblems $vecText $srvText $pgText)
Check ($real.Count -eq 0) 'the server and the page use exactly the words of the vector file, and neither carries the comma spelling' ($real -join '; ')

# ---- mutants: each must be caught by the same function ----
$mutComma = $vecText.Replace('SentNotConfirmed|SENT NOT CONFIRMED', 'SentNotConfirmed|SENT, NOT CONFIRMED')
Check (@(Get-WordProblems $mutComma $srvText $pgText).Count -gt 0) 'mutant: the comma spelling in the vector file is caught'

$mutServer = $srvText.Replace("'SENT NOT CONFIRMED'", "'SENT-NOT-CONFIRMED'")
Check ($mutServer -cne $srvText) 'the server mutant changes the text'
Check (@(Get-WordProblems $vecText $mutServer $pgText).Count -gt 0) 'mutant: a word missing from the server is caught'

$mutPage = $pgText.Replace("'SENT NOT CONFIRMED':", "'SENT_NOT_CONFIRMED':")
Check ($mutPage -cne $pgText) 'the page mutant changes the text'
Check (@(Get-WordProblems $vecText $srvText $mutPage).Count -gt 0) 'mutant: a key missing from STOP_LEG_FA is caught'

$mutText = $srvText + "`n# legs: gantry SENT, NOT CONFIRMED`n"
Check (@(Get-WordProblems $vecText $mutText $pgText).Count -gt 0) 'mutant: the comma spelling in a server text is caught'

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
exit ([int]($script:fails -ne 0))
