# headplc.ps1: the head PLC's host side of backend selection (docs/HEAD-BACKEND.md sections 1.1 to 1.5, 3.1 and 9.3; step S3).
#
# webui-server.ps1 dot-sources this file beside cycle.ps1, behind Test-Path. Loading it does no I/O: it defines functions and
# a few script variables, opens no socket and starts nothing. The server calls Resolve-HeadBackend once, at the top level,
# straight after $stateFile, and only when head-backend.json exists. A missing file means vendor-udp, exactly as before.
#
# Standing residuals, restated (not softened). This file closes none of them.
# - The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may
#   itself have failed. An E-stop press is recorded nowhere.
# - There is no external device monitoring (EDM) and no guard interlock.
# - No controller or drive enforces a travel limit. Y1/Y2 racking is undetected.
# - The vendor boards acknowledge nothing: "sent" means "left this PC".
# - Nothing models a stop accepted by two of the three controllers.
# - Under plc the head leg of a software stop reaches no device in this step. The door records it as not applicable
#   (pending decision 16), and the PLC's own stop leg does not exist until steps S5 and S6.
# - The machine-evidence latch is a proxy. It notices a ZMC, a NIC on a machine /24 or a gantry board report, and nothing else.
#
# Nothing here is a safety function. docs/HEAD-PLC-GATE.json is a record, and it says NO-GO with every gate open, so
# plc-machine is refused. Decision 15 is decided (option A). Decisions 16 and 17 are not decided, and this step needs
# neither: where the code depends on them it says "pending decision 16" or "pending decision 17".
#
# Windows PowerShell 5.1 and pwsh 7 both run this file. No ternary, no null-conditional or null-coalescing operator, no
# pipeline chain operators, and nothing else that 5.1 lacks. Functions return arrays with a plain
# return, and callers count them with @(); a single value that may be an empty array is returned with a leading comma.

$script:HeadBackendModes = @('vendor-udp', 'plc-sim', 'plc-bench', 'plc-t13', 'plc-machine')
$script:HeadBackendTopKeys = @('schema', 'head', 'plc', 'link')
$script:HeadPlcKeys = @('host', 'port', 'z_pulses_per_mm', 'r_pulses_per_deg', 'z_max_down_mm', 'z_unknown_raise_max_mm', 'abort_run_on_max_mm', 'abort_hold_ms', 'gantry_settle_ms', 'lease_timeout_ms', 'valve_policy_on_stop', 'bench_session', 'bench_session_cap_min', 'motion')
$script:HeadGateKeys = @('schema', 'verdict', 'gates', 't13_window', 'bench_sessions', 'r7_hb_ok', 'residuals_sha256')
$script:HeadGateNames = @('G0', 'G1', 'G2', 'G3', 'G4', 'G5', 'G6', 'G7', 'G8')
$script:HeadGateBegin = '<!-- head-plc-gate:begin -->'
$script:HeadGateEnd = '<!-- head-plc-gate:end -->'

# The NIC watcher (step S3, docs/HEAD-BACKEND.md section 1.5). C# 5 only, so that Windows PowerShell 5.1's csc compiles it.
# The handler only sets a flag. The main thread reads and clears the flag on its tick and enumerates the NICs itself, so no
# PowerShell delegate ever runs on a thread-pool thread.
$script:HeadNetWatchSource = @'
using System;
using System.Net.NetworkInformation;

namespace SmtHeadPlc.V1 {
    public static class NetWatch {
        private static volatile bool changed;
        private static bool subscribed;

        public static bool Subscribed { get { return subscribed; } }

        public static void Subscribe() {
            if (subscribed) return;
            NetworkChange.NetworkAddressChanged += new NetworkAddressChangedEventHandler(OnChanged);
            subscribed = true;
        }

        private static void OnChanged(object sender, EventArgs e) {
            changed = true;
        }

        public static bool TakeChanged() {
            if (!changed) return false;
            changed = false;
            return true;
        }
    }
}
'@

$script:headBackend = 'vendor-udp'
$script:headBackendWhy = ''
$script:headNetWatchOn = $false
$script:headNicOnMachine = $false
$script:headRefusedPrefixes = $null
$script:headT13Window = $null

# ------------------------------------------------------------ reading values

# The names of an object's properties, exactly as written (no case folding). Returned with a leading comma.
function Get-HeadPropertyNames($obj) {
    $names = New-Object System.Collections.ArrayList
    if ($null -ne $obj -and $obj -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $obj.PSObject.Properties) { [void]$names.Add([string]$p.Name) }
    }
    return ,$names.ToArray()
}

# A property's value, looked up with exact case. $null when the object has no such property. Returned with a leading comma,
# so that an empty JSON array stays an array.
function Get-HeadPropertyValue($obj, [string]$name) {
    if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { return $null }
    foreach ($p in $obj.PSObject.Properties) {
        if ($p.Name -ceq $name) { return ,$p.Value }
    }
    return $null
}

# A refusal in the shape Resolve-HeadBackendText returns.
function New-HeadRefusal([string]$why) {
    return @{ backend = 'refused'; why = $why; t13 = $null }
}

# ------------------------------------------------------------ addresses

# A dotted IPv4 literal: four decimal groups, no leading zeros, each 0 to 255. Digits are 0 to 9 only (not every Unicode digit).
function Test-HeadIpv4Literal([string]$ip) {
    if ($ip -cnotmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$') { return $false }
    foreach ($g in @($Matches[1], $Matches[2], $Matches[3], $Matches[4])) {
        if ([int]$g -gt 255) { return $false }
    }
    return $true
}

# The /24 of an IPv4 literal, as its first three octets ("192.168.2"), or $null.
function Get-HeadPrefix([string]$ip) {
    if (-not (Test-HeadIpv4Literal $ip)) { return $null }
    $parts = $ip.Split([char]46)
    return ($parts[0] + '.' + $parts[1] + '.' + $parts[2])
}

# The two loopback literals a plc-sim host may be.
function Test-HeadLoopbackLiteral([string]$h) {
    return [bool](($h -ceq '127.0.0.1') -or ($h -ceq '::1'))
}

# The /24s the three board and controller addresses sit in. Returned as an array of three prefixes, or $null when any
# address is not an IPv4 literal (then nothing can be checked against them, and the caller refuses).
function Get-HeadRefusedPrefixes([string]$zmcIp, [string]$gantryIp, [string]$headIp) {
    $list = New-Object System.Collections.ArrayList
    foreach ($ip in @($zmcIp, $gantryIp, $headIp)) {
        $p = Get-HeadPrefix $ip
        if ($null -eq $p) { return $null }
        [void]$list.Add($p)
    }
    return $list.ToArray()
}

# Whether a plc.host lies in a refused /24, or cannot be checked at all (then it counts as a machine address).
function Test-HeadHostIsMachine([string]$h, $prefixes) {
    if ($null -eq $prefixes) { return $true }
    $p = Get-HeadPrefix $h
    if ($null -eq $p) { return $true }
    return [bool]($prefixes -contains $p)
}

# ------------------------------------------------------------ the T13 window

# A UTC time of the form 2026-11-05T09:00:00Z, or $null. Read with AssumeUniversal, so that no local time zone shifts it.
# ConvertFrom-Json types an ISO 8601 string as a DateTime under pwsh 7 and keeps it a string under Windows PowerShell 5.1. A DateTime
# whose Kind is Utc came from a text ending in Z, whatever the local zone; it is accepted when it has whole seconds. Any other
# DateTime (an offset, or no zone) is refused, as the text form is. pwsh 7 also takes a lower-case z and a zero fraction, which 5.1
# refuses as text: a window written that way is accepted under pwsh 7 and refused on the machine, which fails closed (step S3b).
function Read-HeadUtcText($text) {
    if ($text -is [DateTime]) {
        $dt = [DateTime]$text
        if (($dt.Kind -ne [DateTimeKind]::Utc) -or (($dt.Ticks % 10000000) -ne 0)) { return $null }
        return $dt
    }
    $t = [string]$text
    if ($t -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') { return $null }
    $d = [DateTime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    $ok = [DateTime]::TryParseExact($t, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)
    if ($ok) { return $d }
    return $null
}

# The problems with a t13_window object, as text. An empty list means the window is well formed and contains $nowUtc.
# A window is at most 120 minutes (max_minutes), its end is after its start, and the current time lies inside it.
function Get-HeadT13Problems($win, [DateTime]$nowUtc) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($win -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('no t13_window is committed in docs/HEAD-PLC-GATE.json')
        return $problems.ToArray()
    }
    $names = Get-HeadPropertyNames $win
    foreach ($k in @('from', 'to', 'operator', 'max_minutes')) {
        if ($names -cnotcontains $k) { [void]$problems.Add('the t13_window has no ' + $k) }
    }
    $from = Read-HeadUtcText (Get-HeadPropertyValue $win 'from')
    $to = Read-HeadUtcText (Get-HeadPropertyValue $win 'to')
    if ($null -eq $from) { [void]$problems.Add('t13_window.from must be a UTC time such as 2026-11-05T09:00:00Z') }
    if ($null -eq $to) { [void]$problems.Add('t13_window.to must be a UTC time such as 2026-11-05T11:00:00Z') }
    $op = Get-HeadPropertyValue $win 'operator'
    if (-not (($op -is [string]) -and ($op.Trim().Length -gt 0))) { [void]$problems.Add('t13_window.operator must name the operator') }
    $mm = Get-HeadPropertyValue $win 'max_minutes'
    $mmOk = [bool]((($mm -is [int]) -or ($mm -is [long])) -and ($mm -ge 1) -and ($mm -le 120))
    if (-not $mmOk) { [void]$problems.Add('t13_window.max_minutes must be an integer from 1 to 120') }
    if ($null -ne $from -and $null -ne $to) {
        if ($to -le $from) { [void]$problems.Add('t13_window.to must be after t13_window.from') }
        elseif ($mmOk -and ((($to - $from).TotalMinutes) -gt [double]$mm)) { [void]$problems.Add('the t13_window is longer than max_minutes') }
        if ($nowUtc -lt $from) { [void]$problems.Add('the T13 window has not opened yet') }
        if ($nowUtc -ge $to) { [void]$problems.Add('the T13 window has ended') }
    }
    return $problems.ToArray()
}

# Whether the T13 window has ended, or cannot be read. An unreadable window counts as ended, so that it fails closed.
function Test-HeadT13Expired($win, [DateTime]$nowUtc) {
    if (-not ($win -is [System.Management.Automation.PSCustomObject])) { return $true }
    $to = Read-HeadUtcText (Get-HeadPropertyValue $win 'to')
    if ($null -eq $to) { return $true }
    return [bool]($nowUtc -ge $to)
}

# ------------------------------------------------------------ the gate file and the GO hash

# SHA-256 of the UTF-8 bytes (no BOM) of the LF form of a text, as lowercase hex.
function Get-HeadSha256Hex([string]$text) {
    $lf = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($lf)
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant() } finally { $h.Dispose() }
}

# The gate body (docs/HEAD-BACKEND.md section 1.4): the lines strictly between the begin and end marker lines, each followed
# by LF. Each marker must occur exactly once, as a whole line, and the end marker must come after the begin marker. $null
# when the markers do not allow that.
function Get-HeadGateBody([string]$text) {
    $lines = $text.Replace("`r`n", "`n").Replace("`r", "`n").Split([char]10)
    $begin = -1
    $end = -1
    $nBegin = 0
    $nEnd = 0
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -ceq $script:HeadGateBegin) { $nBegin++; $begin = $i }
        if ($lines[$i] -ceq $script:HeadGateEnd) { $nEnd++; $end = $i }
    }
    if ($nBegin -ne 1 -or $nEnd -ne 1 -or $end -le $begin) { return $null }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $begin + 1; $i -lt $end; $i++) { [void]$sb.Append($lines[$i]).Append("`n") }
    return $sb.ToString()
}

# The problems with the parsed gate file, as text. The file must hold exactly the keys of section 1.4, NO-GO or GO, nine gates,
# a t13_window that is null or an object, a bench_sessions array, r7_hb_ok a boolean and residuals_sha256 null or 64 hex digits.
function Get-HeadGateProblems($gate) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($gate -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('docs/HEAD-PLC-GATE.json is not one JSON object')
        return $problems.ToArray()
    }
    $names = Get-HeadPropertyNames $gate
    foreach ($k in $script:HeadGateKeys) {
        if ($names -cnotcontains $k) { [void]$problems.Add("gate file key '" + $k + "' is missing") }
    }
    foreach ($n in $names) {
        if ($script:HeadGateKeys -cnotcontains $n) { [void]$problems.Add("gate file has an unknown key '" + $n + "'") }
    }
    $schema = Get-HeadPropertyValue $gate 'schema'
    if ((-not (($schema -is [int]) -or ($schema -is [long]))) -or ($schema -ne 1)) { [void]$problems.Add('gate file schema must be the integer 1') }
    $verdict = Get-HeadPropertyValue $gate 'verdict'
    if ((-not ($verdict -is [string])) -or (-not ((($verdict -ceq 'NO-GO')) -or ($verdict -ceq 'GO')))) { [void]$problems.Add("gate file verdict must be 'NO-GO' or 'GO'") }
    $gates = Get-HeadPropertyValue $gate 'gates'
    if (-not ($gates -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('gate file gates must be an object')
    } else {
        $gn = Get-HeadPropertyNames $gates
        foreach ($g in $script:HeadGateNames) {
            if ($gn -cnotcontains $g) { [void]$problems.Add('gate ' + $g + ' is missing') }
            elseif (-not ((Get-HeadPropertyValue $gates $g) -is [string])) { [void]$problems.Add('gate ' + $g + ' must be a string') }
        }
    }
    $t13 = Get-HeadPropertyValue $gate 't13_window'
    if ($null -ne $t13 -and -not ($t13 -is [System.Management.Automation.PSCustomObject])) { [void]$problems.Add('gate file t13_window must be null or an object') }
    $bench = Get-HeadPropertyValue $gate 'bench_sessions'
    if (-not ($bench -is [array])) { [void]$problems.Add('gate file bench_sessions must be an array') }
    $r7 = Get-HeadPropertyValue $gate 'r7_hb_ok'
    if (-not (($r7 -is [bool]) -and (-not $r7))) { [void]$problems.Add('gate file r7_hb_ok must be the boolean false') }
    $sha = Get-HeadPropertyValue $gate 'residuals_sha256'
    if ($null -ne $sha -and -not (($sha -is [string]) -and ($sha -cmatch '^[0-9a-f]{64}$'))) { [void]$problems.Add('gate file residuals_sha256 must be null or 64 lower-case hex digits') }
    return $problems.ToArray()
}

# A GO is honoured only when residuals_sha256 equals the SHA-256 of the gate body in docs/SAFETY-RESIDUALS.md, recomputed
# here. A NO-GO needs no check. The GO path is written and tested, but Resolve-HeadBackendText refuses plc-machine in any case.
function Test-HeadGateGo($gate, [string]$residualsText) {
    $problems = New-Object System.Collections.ArrayList
    $verdict = Get-HeadPropertyValue $gate 'verdict'
    if ($verdict -cne 'GO') { return $problems.ToArray() }
    $body = Get-HeadGateBody $residualsText
    if ($null -eq $body) {
        [void]$problems.Add('a GO needs exactly one begin marker and one end marker in docs/SAFETY-RESIDUALS.md, the end after the begin')
    } else {
        $sha = Get-HeadPropertyValue $gate 'residuals_sha256'
        if (-not (([string]$sha) -ceq (Get-HeadSha256Hex $body))) {
            [void]$problems.Add('a GO is honoured only when residuals_sha256 equals the SHA-256 of the gate body (the entry has changed, or the hash is wrong)')
        }
    }
    return $problems.ToArray()
}

# ------------------------------------------------------------ machine evidence

# The machine evidence (docs/HEAD-BACKEND.md section 1.5), as the names of the items found. $zmcSimulated removes the ZMC and
# the gantry report, because machine_sim feeds both; a NIC on a machine /24 is always evidence.
function Test-HeadMachineEvidence([bool]$zmcConnected, [bool]$zmcSimulated, [bool]$nicOnMachine, [bool]$gantryHeard) {
    $found = New-Object System.Collections.ArrayList
    if ($zmcConnected -and (-not $zmcSimulated)) { [void]$found.Add('ZMC connected') }
    if ($nicOnMachine) { [void]$found.Add('a local NIC on a machine /24') }
    if ($gantryHeard -and (-not $zmcSimulated)) { [void]$found.Add('a gantry board report') }
    return $found.ToArray()
}

# Whether this machine has an address in one of the refused /24s. Loopback never counts. $null prefixes count as yes, so that
# an address that cannot be checked fails closed.
function Test-HeadNicOnMachine($prefixes) {
    if ($null -eq $prefixes) { return $true }
    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
            $a = $ua.Address
            if ($a.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
            $t = $a.ToString()
            if ($t.StartsWith('127.', [System.StringComparison]::Ordinal)) { continue }
            $p = Get-HeadPrefix $t
            if (($null -ne $p) -and ($prefixes -contains $p)) { return $true }
        }
    }
    return $false
}

# Compiles the NIC watcher once, subscribes it, and clears any flag left over. Returns whether the subscription is in place.
# It throws when the source does not compile, and the caller turns that into a refusal.
function Start-HeadNetWatch {
    if (-not ('SmtHeadPlc.V1.NetWatch' -as [type])) {
        Add-Type -TypeDefinition $script:HeadNetWatchSource -Language CSharp
    }
    [SmtHeadPlc.V1.NetWatch]::Subscribe()
    [void][SmtHeadPlc.V1.NetWatch]::TakeChanged()
    $script:headNetWatchOn = [bool][SmtHeadPlc.V1.NetWatch]::Subscribed
    return $script:headNetWatchOn
}

# ------------------------------------------------------------ resolution

# The resolver on texts (docs/HEAD-BACKEND.md sections 1.1 to 1.4). It returns a hashtable: backend (one of vendor-udp,
# plc-sim, plc-bench, plc-t13, refused), why (text for the operator and the journal), and t13 (the window, for plc-t13).
# $prefixes are the refused /24s. $nicOnMachine is the NIC check at startup. Anything not understood is refused, and nothing
# falls back to vendor-udp.
function Resolve-HeadBackendText([string]$hbText, [string]$gateText, [string]$residualsText, [DateTime]$nowUtc, $prefixes, [bool]$nicOnMachine) {
    $hb = $null
    try { $hb = ConvertFrom-Json -InputObject $hbText } catch { return (New-HeadRefusal 'head-backend.json is not valid JSON') }
    if (-not ($hb -is [System.Management.Automation.PSCustomObject])) { return (New-HeadRefusal 'head-backend.json is not one JSON object') }
    foreach ($k in (Get-HeadPropertyNames $hb)) {
        if ($script:HeadBackendTopKeys -cnotcontains $k) { return (New-HeadRefusal ("head-backend.json has an unknown key '" + $k + "'")) }
    }
    $schema = Get-HeadPropertyValue $hb 'schema'
    if ((-not (($schema -is [int]) -or ($schema -is [long]))) -or ($schema -ne 1)) { return (New-HeadRefusal 'head-backend.json schema must be the integer 1') }
    $head = Get-HeadPropertyValue $hb 'head'
    $backend = Get-HeadPropertyValue $head 'backend'
    if ((-not ($backend -is [string])) -or ($script:HeadBackendModes -cnotcontains $backend)) {
        return (New-HeadRefusal 'head.backend must be one of vendor-udp, plc-sim, plc-bench, plc-t13, plc-machine')
    }
    if ($backend -ceq 'vendor-udp') {
        return @{ backend = 'vendor-udp'; why = 'head-backend.json says vendor-udp'; t13 = $null }
    }

    # From here a PLC backend was asked for, so the gate must be read and must check out.
    $gate = $null
    try { $gate = ConvertFrom-Json -InputObject $gateText } catch { return (New-HeadRefusal 'docs/HEAD-PLC-GATE.json is not valid JSON') }
    $gateProblems = @(Get-HeadGateProblems $gate)
    if ($gateProblems.Count -eq 0) { $gateProblems = @(Test-HeadGateGo $gate $residualsText) }
    if ($gateProblems.Count -gt 0) { return (New-HeadRefusal ('gate: ' + ($gateProblems -join '; '))) }
    if ($backend -ceq 'plc-machine') {
        return (New-HeadRefusal 'plc-machine is not built in step S3 (docs/HEAD-BACKEND.md section 1.4); refused')
    }

    $plc = Get-HeadPropertyValue $hb 'plc'
    if (-not ($plc -is [System.Management.Automation.PSCustomObject])) { return (New-HeadRefusal 'a PLC backend needs a plc object in head-backend.json') }
    foreach ($k in (Get-HeadPropertyNames $plc)) {
        if ($script:HeadPlcKeys -cnotcontains $k) { return (New-HeadRefusal ("plc has an unknown key '" + $k + "'")) }
    }
    $plcHost = [string](Get-HeadPropertyValue $plc 'host')

    if ($backend -ceq 'plc-sim') {
        if (-not (Test-HeadLoopbackLiteral $plcHost)) { return (New-HeadRefusal 'plc-sim needs plc.host 127.0.0.1 or ::1') }
        if ($nicOnMachine) { return (New-HeadRefusal 'machine evidence at startup under plc-sim: a local NIC on a machine /24') }
        return @{ backend = 'plc-sim'; why = 'head-backend.json selects plc-sim (mock PLC, no machine)'; t13 = $null }
    }

    if ($backend -ceq 'plc-bench') {
        if (-not (Test-HeadIpv4Literal $plcHost)) { return (New-HeadRefusal 'plc-bench needs a literal IPv4 plc.host outside the refused /24s') }
        if (Test-HeadHostIsMachine $plcHost $prefixes) { return (New-HeadRefusal 'plc.host lies in a refused /24 (ZMC, gantry or head)') }
        $session = Get-HeadPropertyValue $plc 'bench_session'
        if ((-not ($session -is [string])) -or ($session.Length -eq 0)) { return (New-HeadRefusal 'plc-bench needs plc.bench_session') }
        # The list is kept in a variable first. Get-HeadPropertyValue returns an array value as one item (return ,value), so
        # @(Get-HeadPropertyValue ...) wraps the whole list as a single entry, and no session would be found. The same return rule
        # holds in Windows PowerShell 5.1, but only pwsh 7.4 was run. Found by the resolve test's plc-bench case (step S3b).
        $benchList = Get-HeadPropertyValue $gate 'bench_sessions'
        $found = $false
        foreach ($b in @($benchList)) {
            if ((Get-HeadPropertyValue $b 'id') -ceq $session) { $found = $true }
        }
        if (-not $found) { return (New-HeadRefusal 'plc.bench_session names no entry in the gate file bench_sessions') }
        if ($nicOnMachine) { return (New-HeadRefusal 'machine evidence at startup under plc-bench: a local NIC on a machine /24') }
        return @{ backend = 'plc-bench'; why = 'head-backend.json selects plc-bench (bench session, no machine)'; t13 = $null }
    }

    if ($backend -ceq 'plc-t13') {
        if (-not (Test-HeadIpv4Literal $plcHost)) { return (New-HeadRefusal 'plc-t13 needs a literal IPv4 plc.host outside the refused /24s') }
        if (Test-HeadHostIsMachine $plcHost $prefixes) { return (New-HeadRefusal 'plc.host lies in a refused /24 (ZMC, gantry or head)') }
        $win = Get-HeadPropertyValue $gate 't13_window'
        $winProblems = @(Get-HeadT13Problems $win $nowUtc)
        if ($winProblems.Count -gt 0) { return (New-HeadRefusal ('t13_window: ' + ($winProblems -join '; '))) }
        return @{ backend = 'plc-t13'; why = 'head-backend.json selects plc-t13 inside the committed T13 window'; t13 = $win }
    }

    return (New-HeadRefusal 'unknown head backend')
}

# The resolver on files: what webui-server.ps1 calls at the top level. It reads the three files, decides the refused /24s,
# and, only for a PLC backend, starts the NIC watcher and checks the NICs once, at startup. A file that cannot be read throws,
# and the caller latches refused. The results are kept in script variables for the tick.
function Resolve-HeadBackend([string]$hbPath, [string]$gatePath, [string]$residualsPath, [string]$zmcIp, [string]$gantryIp, [string]$headIp) {
    $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $hbText = [System.IO.File]::ReadAllText($hbPath, $utf8)
    $gateText = ''
    if (Test-Path -LiteralPath $gatePath) { $gateText = [System.IO.File]::ReadAllText($gatePath, $utf8) }
    $residualsText = ''
    if (Test-Path -LiteralPath $residualsPath) { $residualsText = [System.IO.File]::ReadAllText($residualsPath, $utf8) }
    $prefixes = Get-HeadRefusedPrefixes $zmcIp $gantryIp $headIp
    $script:headRefusedPrefixes = $prefixes
    $res = Resolve-HeadBackendText $hbText $gateText $residualsText ([DateTime]::UtcNow) $prefixes $false
    if (($res.backend -cne 'vendor-udp') -and ($res.backend -cne 'refused')) {
        try { [void](Start-HeadNetWatch) } catch { return (New-HeadRefusal ('the NIC watcher did not start: ' + $_.Exception.Message)) }
        $script:headNicOnMachine = [bool](Test-HeadNicOnMachine $prefixes)
        $res = Resolve-HeadBackendText $hbText $gateText $residualsText ([DateTime]::UtcNow) $prefixes $script:headNicOnMachine
    }
    $script:headT13Window = $res.t13
    return $res
}

# ------------------------------------------------------------ the latch and the tick

# Latches refused (docs/HEAD-BACKEND.md section 1.3). From here on the backend reads refused: Invoke-Arm refuses, and no head
# frame is sent under the Send-Head-Udp guard. The first latch is the only one that acts. Once the backend reads refused the
# tick's check does not run, so no second safe state is entered. The cause is passed on to Enter-SafeState, which records it.
# docs/SAFETY-RESIDUALS.md (2026-11-03 (software, nothing fitted) - step S3) records that these two causes are not yet
# registered in journal_store.py CAUSES.
function Invoke-HeadBackendLatch([string]$cause, [string]$why) {
    if ([string]$script:headBackend -ceq 'refused') { return }
    $script:headBackend = 'refused'
    $script:headBackendWhy = $why
    if ($null -ne ${function:Enter-SafeState}) { Enter-SafeState $why $cause }
}

# Called from Update-BoardReports on every tick, under plc-sim, plc-bench and plc-t13 only. Under plc-t13 it ends the window
# when t13_window.to has passed; under plc-sim and plc-bench it latches on any machine evidence. Machine evidence is allowed
# under plc-t13 (docs/HEAD-BACKEND.md section 1.4).
function Invoke-HeadEvidenceCheck {
    $mode = [string]$script:headBackend
    if ($mode -ceq 'plc-t13') {
        if (Test-HeadT13Expired $script:headT13Window ([DateTime]::UtcNow)) {
            Invoke-HeadBackendLatch 'head_backend_t13_expired' 'the T13 window has ended (t13_window.to has passed): refused'
        }
        return
    }
    if (($mode -cne 'plc-sim') -and ($mode -cne 'plc-bench')) { return }
    if (('SmtHeadPlc.V1.NetWatch' -as [type]) -and [SmtHeadPlc.V1.NetWatch]::TakeChanged()) {
        $script:headNicOnMachine = [bool](Test-HeadNicOnMachine $script:headRefusedPrefixes)
    }
    $gantryHeard = $false
    if ($null -ne $script:boardRx) { $gantryHeard = ([long]$script:boardRx.stats.gantry.n -gt 0) }
    $evidence = @(Test-HeadMachineEvidence ([bool]$script:controllerConnected) ([bool]$script:zmcSimulated) ([bool]$script:headNicOnMachine) $gantryHeard)
    if ($evidence.Count -gt 0) {
        Invoke-HeadBackendLatch 'head_backend_evidence' ('machine evidence under ' + $mode + ': ' + ($evidence -join ', '))
    }
}

# ------------------------------------------------------------ refusals with no PLC behind them

# Every PLC operation answers this until step S9 wires the call sites. Nothing is sent, and no head PLC write is made.
function Submit-HeadPlcOp {
    return @{ ok = $false; code = 'head_backend_refused'; why = 'head PLC not wired (step S9)' }
}

# The text Invoke-Arm sets when the backend is not vendor-udp. It refuses before any halt is released, so the feeders and the
# door stay halted (step S11 completes the arm sequence and the Reset route's check).
function Get-HeadArmRefusal {
    return ('head_backend_refused: head backend is ' + [string]$script:headBackend + ': head PLC not wired')
}

# The head backend block of /api/status (docs/HEAD-BACKEND.md section 1.6, step S3b): one field, the backend name the resolver gave.
# The header chip shows that name and nothing more, so the block carries no reason, window or colour. It reports the backend and changes
# none. It is a label, not a safety indication: a refused or a PLC backend shown here does not mean that anything is connected, that a
# PLC answers, or that a stop reaches a device. The standing residuals of this file hold. (Plain ASCII on purpose: see the resolve test's
# section (5), which keeps this file ASCII after its BOM so that Windows PowerShell 5.1 reads it as written.)
function Get-HeadBackendStatus {
    return @{ backend = [string]$script:headBackend }
}
