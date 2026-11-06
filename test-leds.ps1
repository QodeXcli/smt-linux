param(
    [string]$Target = "both",
    [string]$State = "on"
)

function Send-Udp([string]$ip, [int]$port, [string]$cmd) {
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($ip), $port)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        $udp.Send($bytes, $bytes.Length, $ep) | Out-Null
        $udp.Close()
        Write-Output "Sent $cmd to $ip`:$port -> Success"
    } catch {
        Write-Output "Failed to send $cmd to $ip`:$port - $_"
    }
}

# Head-backend step S13 (docs/HEAD-BACKEND.md section 3.6; docs/SAFETY-RESIDUALS.md, step S13; pending decision 14).
# The upper lamp's frames go to the vendor head board. Under a head-PLC backend that board is out and the PLC has no lamp output,
# so they are not sent. Get-LedHeadSkipReason answers '' when the upper lamp may be sent, and otherwise the line to print.
#   - no head-backend.json: the vendor head board, as before: ''.
#   - a file that passes the server's own first checks (strict JSON text, a JSON object, no key but schema, head, plc and link, schema the integer 1,
#     head.backend a string) and says vendor-udp: ''.
#   - a file that says a plc backend: "head backend is plc: upper lamp skipped".
#   - a file that is present and cannot be read, is not strict JSON, is not JSON, or has any other shape: it fails toward not sending, with its own line.
# The path is the environment variable SMT_HEAD_BACKEND_FILE when it is set, else head-backend.json beside this script. This function sends
# nothing, and the lines below it run only when the script is run, never when it is dot-sourced, so a test can load it without sending.
# Re-review of fix chain 2, group server (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, server", report item 5): a file that the server refuses must
# never read as the vendor board here. Two gaps are closed. (1) The server (headplc.ps1) runs a strict check on the text of the file before it parses it, and a bare
# ConvertFrom-Json does not refuse what that check refuses (NaN, Infinity, a number outside the JSON grammar, a raw control character in a string, a comment, a trailing comma, a
# single-quoted string, text after the object): 23 of the 114 rows that scripts/fixtures/head_backend_samples.json held then read as vendor here. The nested function below is that check,
# copied; scripts/test_head_plc_lamp.ps1 compares its body with the body of the server's check in headplc.ps1 (so it cannot drift unseen) and runs the function over every row of the table. It must
# stay a nested function: a test extracts Get-LedHeadSkipReason by name and evaluates it alone, so it cannot rely on any other function of this file. (2) -ceq and -cnotcontains are
# case-sensitive but culture-sensitive (a soft hyphen or a zero-width character inside a word compares equal to the plain word under pwsh 7.4); the server compares ordinally
# (combined review item g1-12), and so do the comparisons here. The text-level rules are string and regular-expression operations, the same on every PowerShell; Windows PowerShell
# 5.1's ConvertFrom-Json behind them is a different parser (an empty or a repeated name, the depth limit) and was not run.
# WARNING A lamp is not a safety device, and this is a host check that may itself have failed. The standing residuals hold: the E-stop is
# single-channel and needs a person; no external device monitoring; no guard interlock; no controller or drive enforces a travel limit.
function Get-LedHeadSkipReason([string]$hbPath) {
    if (-not (Test-Path -LiteralPath $hbPath)) { return '' }
    $bad = 'head-backend.json is present but is not a valid vendor-udp file: upper lamp skipped'
    function Test-LedStrictObjectText([string]$text) {
        if ([string]::IsNullOrEmpty($text)) { return 'the text is empty' }
        $n = $text.Length
        $depth = 0
        $started = $false
        $ended = $false
        $inStr = $false
        $last = ' '
        $i = 0
        while ($i -lt $n) {
            $code = [int]$text[$i]
            if ($inStr) {
                if ($code -lt 32) { return 'a string holds a raw control character (JSON requires it escaped)' }
                if ($code -eq 92) {
                    if (($i + 1 -lt $n) -and ([int]$text[$i + 1] -lt 32)) { return 'a string holds a raw control character (JSON requires it escaped)' }
                    $i = $i + 2
                    continue
                }
                if ($code -eq 34) { $inStr = $false; $last = 'v' }
                $i++
                continue
            }
            if (($code -eq 32) -or ($code -eq 9) -or ($code -eq 10) -or ($code -eq 13)) { $i++; continue }
            if ($ended) { return 'text follows the end of the object' }
            if (-not $started) {
                if ($code -ne 123) { return 'it does not begin with an opening brace (a top-level array, or text before the object)' }
                $started = $true
                $depth = 1
                $last = '{'
                $i++
                continue
            }
            if ($code -eq 34) { $inStr = $true; $i++; continue }
            if (($code -eq 123) -or ($code -eq 91)) { $depth++; $last = [string][char]$code; $i++; continue }
            if (($code -eq 125) -or ($code -eq 93)) {
                if ($last -ceq ',') { return 'a comma stands before a closing bracket' }
                $depth--
                $last = 'v'
                if ($depth -eq 0) { $ended = $true }
                $i++
                continue
            }
            if ($code -eq 44) {
                if (($last -ceq ',') -or ($last -ceq '{') -or ($last -ceq '[') -or ($last -ceq ':')) { return 'a comma stands where a value is needed' }
                $last = ','
                $i++
                continue
            }
            if ($code -eq 58) { $last = ':'; $i++; continue }
            if ($code -eq 47) { return 'it holds a comment' }
            if ($code -eq 39) { return 'it holds a single-quoted string' }
            $isTok = ((($code -ge 48) -and ($code -le 57)) -or (($code -ge 65) -and ($code -le 90)) -or (($code -ge 97) -and ($code -le 122)) -or ($code -eq 43) -or ($code -eq 45) -or ($code -eq 46))
            if ($isTok) {
                $j = $i
                while ($j -lt $n) {
                    $cj = [int]$text[$j]
                    if ((($cj -ge 48) -and ($cj -le 57)) -or (($cj -ge 65) -and ($cj -le 90)) -or (($cj -ge 97) -and ($cj -le 122)) -or ($cj -eq 43) -or ($cj -eq 45) -or ($cj -eq 46)) { $j++ } else { break }
                }
                $tok = $text.Substring($i, $j - $i)
                $first = [int]$tok[0]
                if ((($first -ge 65) -and ($first -le 90)) -or (($first -ge 97) -and ($first -le 122))) {
                    if (($tok -cne 'true') -and ($tok -cne 'false') -and ($tok -cne 'null')) { return 'it holds a bare word that is not true, false or null' }
                } elseif (-not [regex]::IsMatch($tok, '\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z')) {
                    return 'it holds a number that is not in the JSON number grammar'
                }
                $last = 'v'
                $i = $j
                continue
            }
            return 'it holds a character that JSON does not allow outside a string'
        }
        if ($inStr) { return 'a string is not closed' }
        if (-not $ended) { return 'the object is not closed' }
        return ''
    }
    $doc = $null
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $hbText = [System.IO.File]::ReadAllText($hbPath, $utf8)
        if ((Test-LedStrictObjectText $hbText) -ne '') { return $bad }
        $doc = ConvertFrom-Json -InputObject $hbText
    } catch {
        return $bad
    }
    if (-not ($doc -is [System.Management.Automation.PSCustomObject])) { return $bad }
    # Combined review fix (g1 item 25): a name is looked up with its exact case, as the server does (its exact-case property lookup); PSObject.Properties['name'] folds case, so
    # {"head":{"Backend":"vendor-udp"}} answered vendor here and was refused by the server. A document with two names that differ only in case never gets this far:
    # ConvertFrom-Json throws on it, in PowerShell 7 and in Windows PowerShell 5.1, and the catch above answers $bad. This function stays self-contained: a test extracts it by name.
    # Re-review of fix chain 2 (report item 5): and the comparison is ordinal, not -ceq or -cnotcontains, which are culture-sensitive.
    $schemaProp = $null
    $headProp = $null
    foreach ($p in $doc.PSObject.Properties) {
        $isKnownKey = $false
        foreach ($knownKey in @('schema', 'head', 'plc', 'link')) {
            if ([string]::Equals([string]$p.Name, $knownKey, [System.StringComparison]::Ordinal)) { $isKnownKey = $true }
        }
        if (-not $isKnownKey) { return $bad }
        if ([string]::Equals([string]$p.Name, 'schema', [System.StringComparison]::Ordinal)) { $schemaProp = $p }
        if ([string]::Equals([string]$p.Name, 'head', [System.StringComparison]::Ordinal)) { $headProp = $p }
    }
    if ($null -eq $schemaProp) { return $bad }
    $schema = $schemaProp.Value
    if ((-not (($schema -is [int]) -or ($schema -is [long]))) -or ($schema -ne 1)) { return $bad }
    if ($null -eq $headProp) { return $bad }
    $headObj = $headProp.Value
    if (-not ($headObj -is [System.Management.Automation.PSCustomObject])) { return $bad }
    $backendProp = $null
    foreach ($hp in $headObj.PSObject.Properties) {
        if ([string]::Equals([string]$hp.Name, 'backend', [System.StringComparison]::Ordinal)) { $backendProp = $hp }
    }
    if ($null -eq $backendProp) { return $bad }
    $backend = $backendProp.Value
    if (-not ($backend -is [string])) { return $bad }
    if ([string]::Equals($backend, 'vendor-udp', [System.StringComparison]::Ordinal)) { return '' }
    if ($backend.StartsWith('plc-', [System.StringComparison]::Ordinal)) { return 'head backend is plc: upper lamp skipped' }
    return $bad
}

# Upper Camera: 1025q (ON) / 1025k (OFF) on 192.168.2.116:2000
# Lower Camera: 10190q (ON) / 10190k (OFF) on 192.168.1.116:1000

if ($MyInvocation.InvocationName -ne '.') {
    $hbFile = $env:SMT_HEAD_BACKEND_FILE
    if (-not $hbFile) { $hbFile = Join-Path $PSScriptRoot 'head-backend.json' }
    $headSkip = Get-LedHeadSkipReason $hbFile

    if ($Target -eq "both" -or $Target -eq "upper") {
        if ($headSkip -ne '') {
            Write-Output $headSkip
        } else {
            $cmd = if ($State -eq "on") { "1025q" } else { "1025k" }
            Send-Udp "192.168.2.116" 2000 $cmd
        }
    }

    if ($Target -eq "both" -or $Target -eq "lower") {
        $cmd = if ($State -eq "on") { "10190q" } else { "10190k" }
        Send-Udp "192.168.1.116" 1000 $cmd
    }
}
