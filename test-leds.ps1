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
#   - a file that passes the server's own first checks (a JSON object, no key but schema, head, plc and link, schema the integer 1,
#     head.backend a string) and says vendor-udp: ''.
#   - a file that says a plc backend: "head backend is plc: upper lamp skipped".
#   - a file that is present and cannot be read, is not JSON, or has any other shape: it fails toward not sending, with its own line.
# The path is the environment variable SMT_HEAD_BACKEND_FILE when it is set, else head-backend.json beside this script. This function sends
# nothing, and the lines below it run only when the script is run, never when it is dot-sourced, so a test can load it without sending.
# WARNING A lamp is not a safety device, and this is a host check that may itself have failed. The standing residuals hold: the E-stop is
# single-channel and needs a person; no external device monitoring; no guard interlock; no controller or drive enforces a travel limit.
function Get-LedHeadSkipReason([string]$hbPath) {
    if (-not (Test-Path -LiteralPath $hbPath)) { return '' }
    $bad = 'head-backend.json is present but is not a valid vendor-udp file: upper lamp skipped'
    $doc = $null
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $doc = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($hbPath, $utf8))
    } catch {
        return $bad
    }
    if (-not ($doc -is [System.Management.Automation.PSCustomObject])) { return $bad }
    # Combined review fix (g1 item 25): a name is looked up with its exact case, as the server does (its exact-case property lookup); PSObject.Properties['name'] folds case, so
    # {"head":{"Backend":"vendor-udp"}} answered vendor here and was refused by the server. A document with two names that differ only in case never gets this far:
    # ConvertFrom-Json throws on it, in PowerShell 7 and in Windows PowerShell 5.1, and the catch above answers $bad. This function stays self-contained: a test extracts it by name.
    $schemaProp = $null
    $headProp = $null
    foreach ($p in $doc.PSObject.Properties) {
        if (@('schema', 'head', 'plc', 'link') -cnotcontains [string]$p.Name) { return $bad }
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
    if ($backend -ceq 'vendor-udp') { return '' }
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
