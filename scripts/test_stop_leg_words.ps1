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
# Regression review rank 35 (rust-03, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): a quoted literal found anywhere in the
# 12,000-line server is not a word in use ('SENT NOT CONFIRMED' is also in the ZMC leg and in several messages), so a mutant that changed only the
# gantry leg's or only the head leg's assignment still passed. The server's use is now read in its role: every assignment of $zst, $gst and $hst in
# New-StopLegs must be one of the three words (so a changed spelling in any one of them is caught), each leg must be able to say each word it can
# say today (the ZMC leg all three, the gantry and head legs SENT NOT CONFIRMED and NOT SENT), and Get-StopLegWord must compare the two words it
# names. Mutants of one assignment at a time are caught; a control shows that the whole-file literal test they replace still passes on them.
# The role table is the design of today: a leg that gains a word (a head board that acknowledges) needs a row here, and the test says so.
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
    $problems += @(Get-RoleProblems $rows $serverText)
    return $problems
}

# The text of one top-level function of a script (from "function Name" at the start of a line to the first "}" at the start of a line), or '' when it is not found. Pure.
function Get-FunctionBlock([string]$text, [string]$name) {
    $m = [regex]::Match($text, '(?ms)^function ' + [regex]::Escape($name) + '\b.*?^\}')
    if ($m.Success) { return $m.Value }
    return ''
}

# Which leg may say which word, by vector name: the ZMC leg ($zst) can be ACKNOWLEDGED; every leg can be SENT NOT CONFIRMED or NOT SENT. The gantry board and the vendor
# head board acknowledge nothing, so $gst and $hst are never ACKNOWLEDGED (the same rule as the header of New-StopLegs).
$script:legRoles = @(
    @{ name = 'Acknowledged'; vars = @('zst') },
    @{ name = 'SentNotConfirmed'; vars = @('zst', 'gst', 'hst') },
    @{ name = 'NotSent'; vars = @('zst', 'gst', 'hst') }
)

# The problems the server's use of the words has, read in the role each literal plays (the three leg variables of New-StopLegs and the two comparisons of Get-StopLegWord). Pure.
function Get-RoleProblems($rows, [string]$serverText) {
    $problems = @()
    $words = @{}
    foreach ($row in @($rows)) { $parts = ([string]$row).Split('|'); if ($parts.Count -eq 2) { $words[$parts[0]] = $parts[1] } }
    $legs = Get-FunctionBlock $serverText 'New-StopLegs'
    if ($legs -eq '') { return @('the server has no function New-StopLegs') }
    $assigned = @{ zst = @(); gst = @(); hst = @() }
    foreach ($m in [regex]::Matches($legs, '\$(zst|gst|hst)\s*=\s*''([^'']*)''')) {
        $assigned[$m.Groups[1].Value] += $m.Groups[2].Value
    }
    foreach ($v in @('zst', 'gst', 'hst')) {
        foreach ($w in @($assigned[$v])) {
            if (-not (@($words.Values) -ccontains [string]$w)) { $problems += ('New-StopLegs assigns $' + $v + ' the literal ''' + $w + ''', which is not a word of the vector file') }
        }
    }
    foreach ($role in $script:legRoles) {
        if (-not $words.ContainsKey($role.name)) { continue }
        foreach ($v in $role.vars) {
            if (-not (@($assigned[$v]) -ccontains [string]$words[$role.name])) { $problems += ('New-StopLegs never assigns $' + $v + ' the word ' + $words[$role.name]) }
        }
    }
    foreach ($v in @('gst', 'hst')) {
        if (@($assigned[$v]) -ccontains [string]$words['Acknowledged']) { $problems += ('New-StopLegs assigns $' + $v + ' ' + $words['Acknowledged'] + ', which only the ZMC leg may be') }
    }
    $lw = Get-FunctionBlock $serverText 'Get-StopLegWord'
    if ($lw -eq '') { $problems += 'the server has no function Get-StopLegWord' }
    else {
        foreach ($n in @('Acknowledged', 'SentNotConfirmed')) {
            if ($words.ContainsKey($n) -and (-not [regex]::IsMatch($lw, '-ceq\s+''' + [regex]::Escape($words[$n]) + ''''))) { $problems += ('Get-StopLegWord does not compare with ' + $words[$n]) }
        }
    }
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

# ---- regression review rank 35: one assignment at a time, in its role ----
# Each mutant changes the spelling of ONE literal in New-StopLegs (or one comparison in Get-StopLegWord). The ZMC leg and the messages keep the full literal, so the whole-file
# test the function used to rely on ($serverText.Contains("'WORD'")) still passes on every one of them: the control checks say so, and the role checks must say otherwise.
function New-RoleMutant([string]$text, [string]$pattern, [string]$replacement) {
    return [regex]::Replace($text, $pattern, $replacement)
}
$wordLit = "'SENT NOT CONFIRMED'"
$roleMutants = @(
    @{ label = 'the gantry leg assigns SENT-NC'; text = (New-RoleMutant $srvText '(\$gst\s*=\s*)''SENT NOT CONFIRMED''' '$1''SENT-NC''') },
    @{ label = 'the head leg (PLC branch) assigns SENT-NC'; text = (New-RoleMutant $srvText '(\$hst\s*=\s*)''SENT NOT CONFIRMED''(\s*\r?\n\s*\$hcoalesced)' '$1''SENT-NC''$2') },
    @{ label = 'the head leg (vendor branch) assigns SENT-NC'; text = (New-RoleMutant $srvText '(\$hst\s*=\s*)''SENT NOT CONFIRMED''(\s*\r?\n\s*\$hwhy = ''all '')' '$1''SENT-NC''$2') },
    @{ label = 'the ZMC leg assigns SENT-NC instead of SENT NOT CONFIRMED'; text = (New-RoleMutant $srvText '(\$zst\s*=\s*)''SENT NOT CONFIRMED''' '$1''SENT-NC''') },
    @{ label = 'the ZMC leg never says ACKNOWLEDGED'; text = (New-RoleMutant $srvText '(\$zst\s*=\s*)''ACKNOWLEDGED''' '$1''ACK''') },
    @{ label = 'the head leg is made ACKNOWLEDGED (the vendor board acknowledges nothing)'; text = (New-RoleMutant $srvText '(\$hst\s*=\s*)''SENT NOT CONFIRMED''(\s*\r?\n\s*\$hwhy = ''all '')' '$1''ACKNOWLEDGED''$2') },
    @{ label = 'the gantry leg starts as NOT-SENT'; text = (New-RoleMutant $srvText '(\$gst\s*=\s*)''NOT SENT''' '$1''NOT-SENT''') },
    @{ label = 'Get-StopLegWord compares with another spelling'; text = (New-RoleMutant $srvText '-ceq ''SENT NOT CONFIRMED''\) \{ return ''SENT-NC'' \}' '-ceq ''SENT-NOT-CONFIRMED'') { return ''SENT-NC'' }') }
)
foreach ($rm in $roleMutants) {
    Check ($rm.text -cne $srvText) ('role mutant changes the text: ' + $rm.label)
    $sawWhole = $true
    if ($rm.label -notlike '*ACKNOWLEDGED*' -and $rm.label -notlike '*NOT-SENT*') { $sawWhole = $rm.text.Contains($wordLit) }
    Check $sawWhole ('control: the whole-file literal test still finds ' + $wordLit + ' in the server after: ' + $rm.label)
    $probs = @(Get-WordProblems $vecText $rm.text $pgText)
    Check ($probs.Count -gt 0) ('role mutant is caught: ' + $rm.label) ($probs -join '; ')
}

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
exit ([int]($script:fails -ne 0))
