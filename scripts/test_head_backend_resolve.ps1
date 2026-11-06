# Pin test for the head-PLC gate: docs/HEAD-PLC-GATE.json and the gate markers in
# docs/SAFETY-RESIDUALS.md (docs/HEAD-BACKEND.md section 1.4, design step S0). It reads those two
# files and itself, and nothing else: it opens no socket, starts no process and moves nothing.
#
# What it checks:
#   (1) Every check below catches the defect it exists for. Each check is a function that takes
#       text or a parsed object and returns a list of problems. Each is run on synthetic bad input
#       and must report at least one problem, and on synthetic good input it must report none; the
#       text checks (Test-GateTopLevel and the marker checks) are also run clean on CRLF and lone-CR
#       forms of the same text. Get-Sha256Hex is checked on known SHA-256 vectors, one of them
#       non-ASCII, and a CRLF text must hash the same as its LF form.
#   (2) docs/HEAD-PLC-GATE.json has no BOM, is one JSON object at top level (not wrapped in an
#       array), has exactly the keys docs/HEAD-BACKEND.md section 1.4 lists, and says NO-GO:
#       schema is the integer 1, verdict is exactly "NO-GO", gates holds exactly G0 to G8 and
#       each is "open", t13_window is null, bench_sessions is an empty array, r7_hb_ok is the
#       boolean false and residuals_sha256 is null.
#   (3) docs/SAFETY-RESIDUALS.md has the line <!-- head-plc-gate:begin --> and the line
#       <!-- head-plc-gate:end --> once each, begin before end, and no other line carrying either
#       marker's text. The begin marker sits inside the entry headed
#       "## 2026-11-02 (design, software only, nothing fitted)", and nothing but whitespace lies
#       between the markers while the verdict is NO-GO. The SHA-256 of what lies between them is
#       printed for information only.
#   (4) This file contains none of the PowerShell 7 operators and cmdlet parameters that Windows
#       PowerShell 5.1 lacks (the list is in section (4)), and is either plain ASCII or saved with a
#       UTF-8 BOM (5.1 reads a file without a BOM in the ANSI code page). A parse error needs no check
#       here: the shell refuses to run the file and exits non-zero, which run_ps_tests.ps1 reports as
#       FAIL.
#
# In step S0 the resolver (headplc.ps1) does not exist yet, so this test pins only the gate file
# and the markers (step S3 has since added sections (5) to (9), below). Step S3 extends it with everything docs/HEAD-BACKEND.md section 9.3 lists for
# this file: the modes; backend resolution at webui-server.ps1:27 before the first Try-ConnectZmc
# call (:718); Try-ConnectZmc refusing itself in plc-sim and plc-bench from all four callers, with
# a static count that fails on a fifth; the refused subnets derived from $ZmcIp, $GantryIp and
# $HeadIp; the t13 window bounds and address check; a clock driven past t13_window.to under
# plc-t13 entering the safe state and latching refused; the evidence latch (evidence, safe state,
# latched refused) with the NIC flag set by the C# handler and no scriptblock delegate; no
# auto-switch; headplc.ps1 missing giving refused; $script:zmcSimulated set by machine_sim only,
# never by webui-server.ps1; a gantry report not evidence while $script:zmcSimulated is set, and
# evidence otherwise; loopback addresses never counted as a machine NIC; and the entry hash
# recomputed from the markers and compared with residuals_sha256. Changing the verdict or a gate
# needs a commit that carries hamed's decision.
# Step S18 (the GO, after G0 to G8 pass) changes this test in the same commit.
# Step S16 (a bench_sessions entry, and r7_hb_ok if hamed records P4) and step S17 (t13_window)
# also change these pins, and so does recording any single gate before the overall verdict (for
# example G3, which S14's drop waits for), if hamed takes docs/HEAD-BACKEND.md section 12.12. Each
# such change is made in the commit that carries hamed's decision.
#
# What it does NOT prove: anything about the PLC, the machine or any gate. A green run says that
# two committed files say what they should. The gate file is a record, not a safety function: it
# stops nothing, prevents nothing and detects nothing. The machine's protection is unchanged: a
# single-channel E-stop that needs a person, and nothing automatic stops the machine except
# software that may itself have failed; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; nothing yet
# models a stop accepted by two of the three controllers; and no software stop reaches a head
# device today (the vendor head board burned on 2026-10-29 and the PLC is not fitted). Fitting the
# head PLC stays NO-GO until G0 to G8 pass (docs/HEAD-PLC.md section 1.2).
#
#   pwsh -NoProfile -File scripts/test_head_backend_resolve.ps1                            (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_backend_resolve.ps1
#                                                                                (the machine PC)
param([string]$Root = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'

$script:GateKeys = @('schema', 'verdict', 'gates', 't13_window', 'bench_sessions', 'r7_hb_ok', 'residuals_sha256')
$script:GateNames = @('G0', 'G1', 'G2', 'G3', 'G4', 'G5', 'G6', 'G7', 'G8')
$script:BeginMarker = '<!-- head-plc-gate:begin -->'
$script:EndMarker = '<!-- head-plc-gate:end -->'
$script:EntryHeading = '## 2026-11-02 (design, software only, nothing fitted)'

# ------------------------------- the checks (pure functions) -------------------------------
# Each takes text, bytes or a parsed object and returns the problems it finds, as strings. An empty
# list means no problem was found. Callers wrap the result in @() to count it.

# A value as a problem text shows it.
function Format-Value($v) {
    if ($null -eq $v) { return 'null' }
    if ($v -is [array]) { return ('an array of ' + $v.Count) }
    return ("'" + [string]$v + "' (" + $v.GetType().Name + ")")
}

# The property of a parsed JSON object whose name is exactly $name (a PSObject lookup ignores case).
function Get-ExactProperty($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    foreach ($p in @($obj.PSObject.Properties)) { if ($p.Name -ceq $name) { return $p } }
    return $null
}

# Line ends as LF: CRLF first, then any lone CR.
function ConvertTo-LfText([string]$text) {
    return $text.Replace("`r`n", "`n").Replace("`r", "`n")
}

# The gate file as ConvertFrom-Json returns it: a PSCustomObject whose numbers are [int] on 5.1
# and [long] on 7, whose empty array is an empty Object[], and whose null is $null.
function Test-GateFile($obj) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($obj -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('the gate file is not a JSON object, found ' + (Format-Value $obj))
        return $problems.ToArray()
    }
    $names = @($obj.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($k in $script:GateKeys) {
        if ($names -cnotcontains $k) { [void]$problems.Add("key '$k' is missing") }
    }
    foreach ($n in $names) {
        if ($script:GateKeys -cnotcontains $n) { [void]$problems.Add("unknown key '$n' (docs/HEAD-BACKEND.md section 1.4 lists exactly these keys)") }
    }

    $p = Get-ExactProperty $obj 'schema'
    if ($null -ne $p) {
        $v = $p.Value
        if ((-not (($v -is [int]) -or ($v -is [long]))) -or ($v -ne 1)) { [void]$problems.Add('schema must be the integer 1, found ' + (Format-Value $v)) }
    }

    $p = Get-ExactProperty $obj 'verdict'
    if ($null -ne $p) {
        $v = $p.Value
        if ((-not ($v -is [string])) -or ($v -cne 'NO-GO')) { [void]$problems.Add("verdict must be exactly 'NO-GO' (case-sensitive), found " + (Format-Value $v)) }
    }

    $p = Get-ExactProperty $obj 'gates'
    if ($null -ne $p) {
        $g = $p.Value
        if (-not ($g -is [System.Management.Automation.PSCustomObject])) {
            [void]$problems.Add('gates must be a JSON object, found ' + (Format-Value $g))
        } else {
            $gateProps = @($g.PSObject.Properties)
            $gn = @($gateProps | ForEach-Object { $_.Name })
            foreach ($k in $script:GateNames) {
                if ($gn -cnotcontains $k) { [void]$problems.Add("gate $k is missing") }
            }
            foreach ($gp in $gateProps) {
                if ($script:GateNames -cnotcontains $gp.Name) {
                    [void]$problems.Add("unknown gate '" + $gp.Name + "' (only G0 to G8 exist)")
                } elseif ((-not ($gp.Value -is [string])) -or ($gp.Value -cne 'open')) {
                    [void]$problems.Add('gate ' + $gp.Name + " must be 'open' (step S0 pins every gate open; recording a gate changes this test in the same commit), found " + (Format-Value $gp.Value))
                }
            }
        }
    }

    $p = Get-ExactProperty $obj 't13_window'
    if ($null -ne $p -and $null -ne $p.Value) { [void]$problems.Add('t13_window must be null (no T13 window is committed), found ' + (Format-Value $p.Value)) }

    # @($x).Count is 0 only for an empty array: a null counts 1, and so does an object or a string.
    $p = Get-ExactProperty $obj 'bench_sessions'
    if ($null -ne $p -and @($p.Value).Count -ne 0) { [void]$problems.Add('bench_sessions must be an empty array (no bench session is committed), found ' + (Format-Value $p.Value)) }

    $p = Get-ExactProperty $obj 'r7_hb_ok'
    if ($null -ne $p) {
        $v = $p.Value
        if ((-not ($v -is [bool])) -or $v) { [void]$problems.Add('r7_hb_ok must be the boolean false, found ' + (Format-Value $v)) }
    }

    $p = Get-ExactProperty $obj 'residuals_sha256'
    if ($null -ne $p -and $null -ne $p.Value) { [void]$problems.Add('residuals_sha256 must be null while the verdict is NO-GO, found ' + (Format-Value $p.Value)) }

    return $problems.ToArray()
}

# The gate file's bytes: no UTF-8 BOM (a Python reader with encoding='utf-8' refuses one).
function Test-NoBom([byte[]]$bytes) {
    $problems = New-Object System.Collections.ArrayList
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { [void]$problems.Add('the file starts with a UTF-8 BOM') }
    return $problems.ToArray()
}

# The gate text: one JSON object at top level. pwsh 7's ConvertFrom-Json unrolls a one-element
# top-level array into its element and 5.1 does not, so the shape is checked on the text, before
# parsing, where both editions see the same thing.
function Test-GateTopLevel([string]$text) {
    $problems = New-Object System.Collections.ArrayList
    if (-not $text.TrimStart().StartsWith('{', [System.StringComparison]::Ordinal)) { [void]$problems.Add('the gate file is not one JSON object at top level (pwsh 7 unrolls a one-element top-level array, 5.1 does not)') }
    return $problems.ToArray()
}

# The gate body: the text strictly between the begin marker line and the end marker line, that is
# the lines between them, each followed by LF. A marker line is a line exactly equal to the marker
# (case-sensitive). Any other line that carries a marker's text, in any case, is a problem too.
# Returns a hashtable: body ($null when it cannot be taken), problems, beginLine and endLine (1-based
# line numbers, 0 when a marker is not found exactly once).
function Get-GateBody([string]$text) {
    $problems = New-Object System.Collections.ArrayList
    $lines = (ConvertTo-LfText $text).Split([char]10)
    $begins = New-Object System.Collections.ArrayList
    $ends = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        if ($line -ceq $script:BeginMarker) { [void]$begins.Add($i); continue }
        if ($line -ceq $script:EndMarker) { [void]$ends.Add($i); continue }
        if ($line.IndexOf($script:BeginMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $line.IndexOf($script:EndMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            [void]$problems.Add('line ' + ($i + 1) + ' carries a marker but is not exactly the marker line')
        }
    }
    if ($begins.Count -ne 1) { [void]$problems.Add('found ' + $begins.Count + " line(s) exactly '" + $script:BeginMarker + "', expected exactly 1") }
    if ($ends.Count -ne 1) { [void]$problems.Add('found ' + $ends.Count + " line(s) exactly '" + $script:EndMarker + "', expected exactly 1") }
    $body = $null
    $beginLine = 0
    $endLine = 0
    if ($begins.Count -eq 1 -and $ends.Count -eq 1) {
        $b = [int]$begins[0]
        $e = [int]$ends[0]
        $beginLine = $b + 1
        $endLine = $e + 1
        if ($e -le $b) {
            [void]$problems.Add('the end marker (line ' + ($e + 1) + ') is not after the begin marker (line ' + ($b + 1) + ')')
        } else {
            $sb = New-Object System.Text.StringBuilder
            for ($i = $b + 1; $i -lt $e; $i++) { [void]$sb.Append($lines[$i]).Append("`n") }
            $body = $sb.ToString()
        }
    }
    return @{ body = $body; problems = $problems.ToArray(); beginLine = $beginLine; endLine = $endLine }
}

# While the verdict is NO-GO the body must be whitespace only: spaces, tabs and line ends. Any
# other character, visible or not (a no-break space included), is content. Step S0 knows no other
# verdict, so any other verdict is a problem here; step S18 adds the GO check.
function Test-GateBody($body, $verdict) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($body -is [string])) {
        [void]$problems.Add('there is no gate body to check, found ' + (Format-Value $body))
        return $problems.ToArray()
    }
    if ((-not ($verdict -is [string])) -or ($verdict -cne 'NO-GO')) {
        [void]$problems.Add('verdict ' + (Format-Value $verdict) + " is not 'NO-GO', the only verdict step S0 knows")
        return $problems.ToArray()
    }
    if (-not ($body -cmatch '\A[ \t\r\n]*\z')) {
        $content = ($body -replace '[ \t\r\n]', '').Length
        [void]$problems.Add([string]$content + ' character(s) other than whitespace lie between the markers while the verdict is NO-GO')
    }
    return $problems.ToArray()
}

# The begin marker must sit inside the design entry: after the one line that starts with the
# entry's heading, with no other line starting with "## " between them ("### " subheadings are
# allowed).
function Test-GateLocation([string]$text) {
    $problems = New-Object System.Collections.ArrayList
    $lines = (ConvertTo-LfText $text).Split([char]10)
    $heads = New-Object System.Collections.ArrayList
    $begins = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ($lines[$i].StartsWith($script:EntryHeading, [System.StringComparison]::Ordinal)) { [void]$heads.Add($i) }
        if ($lines[$i] -ceq $script:BeginMarker) { [void]$begins.Add($i) }
    }
    if ($heads.Count -ne 1) { [void]$problems.Add('found ' + $heads.Count + " line(s) starting '" + $script:EntryHeading + "', expected exactly 1") }
    if ($begins.Count -ne 1) { [void]$problems.Add('found ' + $begins.Count + ' begin marker line(s), so the marker cannot be placed') }
    if ($heads.Count -eq 1 -and $begins.Count -eq 1) {
        $h = [int]$heads[0]
        $b = [int]$begins[0]
        if ($b -le $h) {
            [void]$problems.Add('the begin marker (line ' + ($b + 1) + ') is not after the design entry heading (line ' + ($h + 1) + ')')
        } else {
            for ($i = $h + 1; $i -lt $b; $i++) {
                if ($lines[$i].StartsWith('## ', [System.StringComparison]::Ordinal)) {
                    $shown = $lines[$i]
                    if ($shown.Length -gt 80) { $shown = $shown.Substring(0, 80) + '...' }
                    [void]$problems.Add('the heading at line ' + ($i + 1) + " ('" + $shown + "') lies between the design entry heading and the begin marker")
                }
            }
        }
    }
    return $problems.ToArray()
}

# SHA-256 of the UTF-8 bytes (no BOM) of the LF form of a string, as lowercase hex.
function Get-Sha256Hex([string]$s) {
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes((ConvertTo-LfText $s))
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant() } finally { $h.Dispose() }
}

# All three marker checks on one text, as the real-file section runs them.
function Test-GateMarkers([string]$text, $verdict) {
    $r = Get-GateBody $text
    $all = @($r.problems) + @(Test-GateLocation $text)
    if ($null -ne $r.body) { $all += @(Test-GateBody $r.body $verdict) }
    return $all
}

# ------------------------------------- reporting -------------------------------------
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
# A check run on bad input must report at least one problem.
function Check-Caught([string]$what, $problems) {
    $list = @($problems)
    if ($list.Count -ge 1) { Check $true ('caught: ' + $what + ' -> ' + $list[0]) } else { Check $false ('not caught: ' + $what + ' (no problem reported)') }
}
# A check run on good input must report none.
function Check-Clean([string]$what, $problems) {
    $list = @($problems)
    Check ($list.Count -eq 0) ('clean: ' + $what + $(if ($list.Count -gt 0) { ' -> ' + ($list -join '; ') } else { '' }))
}
function Join-Problems($problems) {
    $list = @($problems)
    if ($list.Count -eq 0) { return '' }
    return ': ' + ($list -join '; ')
}

# Synthetic gate files, parsed by ConvertFrom-Json so that they carry the same types as the real one.
$script:GatesOk = '{"G0": "open", "G1": "open", "G2": "open", "G3": "open", "G4": "open", "G5": "open", "G6": "open", "G7": "open", "G8": "open"}'
function New-GateJson {
    param(
        [string]$Schema = '1',
        [string]$Verdict = '"NO-GO"',
        [string]$Gates = $script:GatesOk,
        [string]$T13 = 'null',
        [string]$Bench = '[]',
        [string]$R7 = 'false',
        [string]$Sha = 'null',
        [string]$Extra = ''
    )
    return '{"schema": ' + $Schema + ', "verdict": ' + $Verdict + ', "gates": ' + $Gates + ', "t13_window": ' + $T13 + ', "bench_sessions": ' + $Bench + ', "r7_hb_ok": ' + $R7 + ', "residuals_sha256": ' + $Sha + $Extra + '}'
}
function Read-GateJson([string]$json) { return ($json | ConvertFrom-Json) }

# ============================ (1) each check catches its defect ============================
try {
    # --- Get-Sha256Hex on known vectors ---
    $fa = '' + [char]0x0647 + [char]0x062F   # the Persian word for head, two letters, 4 UTF-8 bytes (d9 87 d8 af)
    Check ((Get-Sha256Hex '') -ceq 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') '(1) SHA-256 of the empty string is the known vector'
    Check ((Get-Sha256Hex 'abc') -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') "(1) SHA-256 of 'abc' is the known vector"
    Check ((Get-Sha256Hex $fa) -ceq 'd21a1a34a0ec1c3406ecc4427d3ec6df00b8da8375d55ca1f33396a00e226bbf') '(1) SHA-256 of U+0647 U+062F is that of its UTF-8 bytes (computed with python3 hashlib), not of UTF-16 or of an ANSI code page'
    Check ((Get-Sha256Hex "`n") -ceq '01ba4719c80b6fe911b091a7c05124b64eeece964e09c058ef8f9805daca546b') '(1) SHA-256 of one LF (the gate body today) is the known vector'
    $lf = Get-Sha256Hex "a`nb"
    Check ($lf -ceq '7e18f737311b2dc3b2f269dd78396b0351f14fb66efa879f768cb23181883c78' -and (Get-Sha256Hex "a`r`nb") -ceq $lf -and (Get-Sha256Hex "a`rb") -ceq $lf) '(1) a CRLF text and a lone-CR text hash the same as their LF form'

    # --- Test-GateFile ---
    Check-Clean '(1) a correct synthetic gate object' @(Test-GateFile (Read-GateJson (New-GateJson)))
    Check-Caught '(1) verdict GO' @(Test-GateFile (Read-GateJson (New-GateJson -Verdict '"GO"')))
    Check-Caught '(1) verdict no-go (wrong case)' @(Test-GateFile (Read-GateJson (New-GateJson -Verdict '"no-go"')))
    Check-Caught "(1) verdict 'NO-GO ' (trailing space)" @(Test-GateFile (Read-GateJson (New-GateJson -Verdict '"NO-GO "')))
    Check-Caught '(1) gate G3 set to pass' @(Test-GateFile (Read-GateJson (New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open"', '"G3": "pass"')))))
    Check-Caught '(1) gate G0 set to Open (wrong case)' @(Test-GateFile (Read-GateJson (New-GateJson -Gates ($script:GatesOk.Replace('"G0": "open"', '"G0": "Open"')))))
    Check-Caught '(1) gate G8 missing' @(Test-GateFile (Read-GateJson (New-GateJson -Gates ($script:GatesOk.Replace(', "G8": "open"', '')))))
    Check-Caught '(1) an extra gate G9' @(Test-GateFile (Read-GateJson (New-GateJson -Gates ($script:GatesOk.Replace('"G8": "open"', '"G8": "open", "G9": "open"')))))
    Check-Caught '(1) gates is an array, not an object' @(Test-GateFile (Read-GateJson (New-GateJson -Gates '[]')))
    Check-Caught '(1) an extra top-level key' @(Test-GateFile (Read-GateJson (New-GateJson -Extra ', "note": "x"')))
    Check-Caught '(1) a missing top-level key (r7_hb_ok)' @(Test-GateFile (Read-GateJson ((New-GateJson).Replace(', "r7_hb_ok": false', ''))))
    Check-Caught '(1) a key in the wrong case (Verdict)' @(Test-GateFile (Read-GateJson ((New-GateJson).Replace('"verdict":', '"Verdict":'))))
    Check-Caught '(1) schema 2' @(Test-GateFile (Read-GateJson (New-GateJson -Schema '2')))
    Check-Caught '(1) schema the string "1"' @(Test-GateFile (Read-GateJson (New-GateJson -Schema '"1"')))
    Check-Caught '(1) schema 1.0, not an integer' @(Test-GateFile (Read-GateJson (New-GateJson -Schema '1.0')))
    Check-Caught '(1) t13_window set to an object' @(Test-GateFile (Read-GateJson (New-GateJson -T13 '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}')))
    Check-Caught '(1) bench_sessions with one entry' @(Test-GateFile (Read-GateJson (New-GateJson -Bench '[{"id": "b1"}]')))
    Check-Caught '(1) bench_sessions null, not an empty array' @(Test-GateFile (Read-GateJson (New-GateJson -Bench 'null')))
    Check-Caught '(1) r7_hb_ok true' @(Test-GateFile (Read-GateJson (New-GateJson -R7 'true')))
    Check-Caught '(1) r7_hb_ok the string "false"' @(Test-GateFile (Read-GateJson (New-GateJson -R7 '"false"')))
    Check-Caught '(1) residuals_sha256 set to a string' @(Test-GateFile (Read-GateJson (New-GateJson -Sha '"01ba4719c80b6fe911b091a7c05124b64eeece964e09c058ef8f9805daca546b"')))
    Check-Caught '(1) no object at all (null)' @(Test-GateFile $null)

    # --- Test-NoBom ---
    Check-Clean '(1) bytes with no BOM' @(Test-NoBom ([byte[]]@(0x7B, 0x0A, 0x7D, 0x0A)))
    Check-Caught '(1) bytes that start with a UTF-8 BOM' @(Test-NoBom ([byte[]]@(0xEF, 0xBB, 0xBF, 0x7B, 0x7D)))

    # --- Test-GateTopLevel ---
    Check-Clean '(1) a gate text that is one object' @(Test-GateTopLevel ("`n  " + (New-GateJson)))
    Check-Clean '(1) a gate text that is one object, after CRLF and lone-CR line ends' @(Test-GateTopLevel ("`r`n`r  " + (New-GateJson)))
    Check-Caught '(1) a gate object wrapped in a one-element array' @(Test-GateTopLevel ('[' + (New-GateJson) + ']'))
} catch { "FAIL (1) the gate-file self-checks threw: " + $_.Exception.Message; $fails++ }

try {
    # --- Get-GateBody, Test-GateBody and Test-GateLocation on synthetic texts ---
    $bm = $script:BeginMarker
    $em = $script:EndMarker
    $pre = "# Safety residuals (synthetic)`n`n## 2026-11-01 (earlier) - an earlier entry`n`ntext`n`n" + $script:EntryHeading + " - a synthetic entry`n`nprose`n`n### The gate record`n`n"
    $post = "`n### What this does not change`n`ntext`n`n## 2026-11-03 (later) - a later entry`n`ntext`n"
    $okText = $pre + $bm + "`n`n" + $em + "`n" + $post

    Check-Clean '(1) a correct synthetic text with an empty body (LF)' @(Test-GateMarkers $okText 'NO-GO')
    Check-Clean '(1) the same text with CRLF line ends' @(Test-GateMarkers ($okText.Replace("`n", "`r`n")) 'NO-GO')
    Check-Clean '(1) the same text with lone-CR line ends' @(Test-GateMarkers ($okText.Replace("`n", "`r")) 'NO-GO')
    Check-Clean '(1) a body of spaces, tabs and blank lines only' @(Test-GateMarkers ($pre + $bm + "`n  `t`n`n" + $em + "`n" + $post) 'NO-GO')
    $r = Get-GateBody $okText
    $rc = Get-GateBody ($okText.Replace("`n", "`r`n"))
    Check ($r.body -ceq "`n" -and $rc.body -ceq "`n") '(1) the body is exactly the lines strictly between the markers, each followed by LF: one LF here, from the LF and the CRLF text alike'
    $rx = Get-GateBody ($pre + $bm + "`nx`n" + $em + "`n" + $post)
    Check ($rx.body -ceq "x`n") '(1) the body excludes both marker lines'

    Check-Caught '(1) markers missing' @(Test-GateMarkers ($pre + $post) 'NO-GO')
    Check-Caught '(1) begin marker missing' @(Test-GateMarkers ($pre + "`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) end marker missing' @(Test-GateMarkers ($pre + $bm + "`n`n" + $post) 'NO-GO')
    Check-Caught '(1) begin marker duplicated' @(Test-GateMarkers ($pre + $bm + "`n" + $bm + "`n`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) end marker duplicated' @(Test-GateMarkers ($pre + $bm + "`n`n" + $em + "`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) end marker before begin marker' @(Test-GateMarkers ($pre + $em + "`n`n" + $bm + "`n" + $post) 'NO-GO')
    Check-Caught '(1) a non-empty body under NO-GO' @(Test-GateMarkers ($pre + $bm + "`nGO given by hamed`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) a no-break space as the body under NO-GO' @(Test-GateMarkers ($pre + $bm + "`n" + [char]0x00A0 + "`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) a begin marker with trailing text on its line' @(Test-GateMarkers ($pre + $bm + " x`n`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) an end marker with leading space on its line' @(Test-GateMarkers ($pre + $bm + "`n`n " + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) correct markers plus another line that quotes a marker' @(Test-GateMarkers ($okText + "see " + $bm + " above`n") 'NO-GO')
    Check-Caught '(1) a "## " heading between the design entry heading and the begin marker' @(Test-GateMarkers ($pre + "## 2026-11-02 (another entry) - in between`n`n" + $bm + "`n`n" + $em + "`n" + $post) 'NO-GO')
    Check-Clean '(1) a "### " subheading between them is allowed' @(Test-GateMarkers ($pre + "### Another subheading`n`n" + $bm + "`n`n" + $em + "`n" + $post) 'NO-GO')
    Check-Caught '(1) markers placed in an earlier entry, before the design entry heading' @(Test-GateMarkers ("# SR`n`n## 2026-11-01 (earlier) - x`n`n" + $bm + "`n`n" + $em + "`n`n" + $script:EntryHeading + " - y`n") 'NO-GO')
    Check-Caught '(1) the design entry heading missing' @(Test-GateMarkers ($okText.Replace($script:EntryHeading, '## 2026-11-02 (design) - renamed')) 'NO-GO')
    Check-Caught '(1) the design entry heading twice' @(Test-GateMarkers ($script:EntryHeading + " - first`n`n" + $okText) 'NO-GO')
    Check-Caught '(1) a verdict other than NO-GO (step S0 knows no GO check)' @(Test-GateBody "`n" 'GO')
    Check-Caught '(1) no body at all' @(Test-GateBody $null 'NO-GO')
} catch { "FAIL (1) the marker self-checks threw: " + $_.Exception.Message; $fails++ }

# ================================== (2) the gate file ==================================
$gate = $null
try {
    $Root = (Resolve-Path -LiteralPath $Root).ProviderPath
    $gatePath = Join-Path $Root 'docs/HEAD-PLC-GATE.json'
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $p = @(Test-NoBom ([System.IO.File]::ReadAllBytes($gatePath)))
    Check ($p.Count -eq 0) ('(2) docs/HEAD-PLC-GATE.json has no UTF-8 BOM' + (Join-Problems $p))
    $gateText = [System.IO.File]::ReadAllText($gatePath, $strictUtf8)
    $p = @(Test-GateTopLevel $gateText)
    Check ($p.Count -eq 0) ('(2) docs/HEAD-PLC-GATE.json is one JSON object at top level' + (Join-Problems $p))
    $gate = $gateText | ConvertFrom-Json
    $p = @(Test-GateFile $gate)
    Check ($p.Count -eq 0) ('(2) docs/HEAD-PLC-GATE.json says NO-GO with G0 to G8 open, no T13 window, no bench session, r7_hb_ok false and no residuals hash, and has no other key' + (Join-Problems $p))
} catch { "FAIL (2) docs/HEAD-PLC-GATE.json could not be read or parsed: " + $_.Exception.Message; $fails++ }

# ============================ (3) the markers in SAFETY-RESIDUALS ============================
try {
    $srPath = Join-Path $Root 'docs/SAFETY-RESIDUALS.md'
    $srText = [System.IO.File]::ReadAllText($srPath, (New-Object System.Text.UTF8Encoding($false, $true)))
    $gb = Get-GateBody $srText
    $p = @($gb.problems)
    Check ($p.Count -eq 0) ('(3) docs/SAFETY-RESIDUALS.md has each gate marker line exactly once, begin (line ' + $gb.beginLine + ') before end (line ' + $gb.endLine + '), and no other line carrying a marker' + (Join-Problems $p))
    $p = @(Test-GateLocation $srText)
    Check ($p.Count -eq 0) ("(3) the begin marker sits inside the entry headed '" + $script:EntryHeading + "', with no '## ' heading between them" + (Join-Problems $p))
    $verdict = $null
    $vp = Get-ExactProperty $gate 'verdict'
    if ($null -ne $vp) { $verdict = $vp.Value }
    if ($null -ne $gb.body) {
        $p = @(Test-GateBody $gb.body $verdict)
        Check ($p.Count -eq 0) ('(3) nothing but whitespace lies between the markers, as the NO-GO verdict requires' + (Join-Problems $p))
        $n = (New-Object System.Text.UTF8Encoding($false)).GetByteCount($gb.body)
        'INFO the gate body in docs/SAFETY-RESIDUALS.md is ' + $n + ' byte(s), SHA-256 ' + (Get-Sha256Hex $gb.body) + ' (information only: residuals_sha256 stays null until step S18 records a GO)'
    } else {
        Check $false '(3) the gate body could not be taken from docs/SAFETY-RESIDUALS.md, so it was not checked'
    }
} catch { "FAIL (3) docs/SAFETY-RESIDUALS.md could not be read or checked: " + $_.Exception.Message; $fails++ }

# ===================== (4) this file runs on Windows PowerShell 5.1 too =====================
try {
    $tk = $null; $er = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$tk, [ref]$er)
    $bad51 = @()
    foreach ($t in $tk) {
        if (@('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'QuestionMark', 'AndAnd', 'OrOr') -contains [string]$t.Kind) {
            $bad51 += ('line ' + $t.Extent.StartLineNumber + ' ' + $t.Text)
        }
    }
    # The words are built from parts so that this list does not find itself.
    $own = [System.IO.File]::ReadAllText($PSCommandPath)
    foreach ($w in @(('-As' + 'Hashtable'), ('-Par' + 'allel'), ('Join' + '-String'), ('System.Text' + '.Json'), ('-De' + 'pth'))) {
        if ($own.Contains($w)) { $bad51 += $w }
    }
    $ownBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
    $hasBom = ($ownBytes.Length -ge 3 -and $ownBytes[0] -eq 0xEF -and $ownBytes[1] -eq 0xBB -and $ownBytes[2] -eq 0xBF)
    $nonAscii = 0
    foreach ($byte in $ownBytes) { if ($byte -gt 127) { $nonAscii++ } }
    Check ($bad51.Count -eq 0) ('(4) this file contains none of the listed PowerShell 7 tokens and words that Windows PowerShell 5.1 lacks' + $(if ($bad51.Count -gt 0) { ': ' + ($bad51 -join '; ') } else { '' }))
    Check ($hasBom -or $nonAscii -eq 0) ('(4) this file is plain ASCII or starts with a UTF-8 BOM (' + $nonAscii + ' byte(s) above 127, BOM ' + $hasBom + '), so 5.1 reads it as written')
} catch { "FAIL (4) the self-scan threw: " + $_.Exception.Message; $fails++ }

# ============ (5) headplc.ps1 (step S3): the file, then the resolver, the gate, the window and the evidence ============
# headplc.ps1 is dot-sourced here, so its functions run in this file's script scope. Every check runs on synthetic input:
# the only files read are the ones this test already named, and no socket is opened.
$hpPath = Join-Path $Root 'headplc.ps1'
try {
    $hpBytes = [System.IO.File]::ReadAllBytes($hpPath)
    $hpBom = (($hpBytes.Length -ge 3) -and ($hpBytes[0] -eq 0xEF) -and ($hpBytes[1] -eq 0xBB) -and ($hpBytes[2] -eq 0xBF))
    $hpCr = 0
    $hpHigh = 0
    for ($i = 0; $i -lt $hpBytes.Length; $i++) {
        if ($hpBytes[$i] -eq 13) { $hpCr++ }
        if (($hpBytes[$i] -gt 127) -and (-not ($hpBom -and ($i -lt 3)))) { $hpHigh++ }
    }
    Check $hpBom '(5) headplc.ps1 starts with a UTF-8 BOM, as the other server scripts do'
    Check ($hpCr -eq 0) '(5) headplc.ps1 has LF line endings only (no CR byte)'
    Check ($hpHigh -eq 0) '(5) headplc.ps1 is plain ASCII after its BOM, so 5.1 reads its text as written'
} catch { "FAIL (5) headplc.ps1 could not be read: " + $_.Exception.Message; $fails++ }

try {
    . $hpPath
    Check ($null -ne ${function:Resolve-HeadBackendText}) '(5) headplc.ps1 loads alone and defines Resolve-HeadBackendText'
} catch { "FAIL (5) headplc.ps1 did not load: " + $_.Exception.Message; $fails++ }

# Synthetic inputs for the resolver. The clock is fixed at 10:00 UTC on 2026-11-05; the refused /24s are the three of this file.
$hpNow = New-Object DateTime 2026, 11, 5, 10, 0, 0, ([DateTimeKind]::Utc)
$hpPfx = @('192.168.0', '192.168.1', '192.168.2')
$hpGateNoGo = New-GateJson
$hpGateBench = New-GateJson -Bench '[{"id": "b1"}]'
$hpGateT13 = New-GateJson -T13 '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}'
$hpGateT13Ended = New-GateJson -T13 '{"from": "2026-11-05T08:00:00Z", "to": "2026-11-05T09:30:00Z", "operator": "hamed", "max_minutes": 120}'
$hpGateT13Later = New-GateJson -T13 '{"from": "2026-11-05T10:30:00Z", "to": "2026-11-05T11:30:00Z", "operator": "hamed", "max_minutes": 120}'
$hpGateT13Long = New-GateJson -T13 '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T13:00:00Z", "operator": "hamed", "max_minutes": 120}'
$hpResGo = "# Synthetic residuals`n`n" + $script:BeginMarker + "`nGO given`n" + $script:EndMarker + "`n"
$hpShaGo = Get-Sha256Hex "GO given`n"
$hpGateGoOk = New-GateJson -Verdict '"GO"' -Sha ('"' + $hpShaGo + '"')
$hpGateGoNull = New-GateJson -Verdict '"GO"'
$hpGateGoBad = New-GateJson -Verdict '"GO"' -Sha ('"' + ('0' * 64) + '"')
$hpGateNoG3 = New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open", ', ''))

# A head-backend.json for a PLC backend: the backend, the host, and the bench session (JSON text, or null).
function New-HpHb([string]$backend, [string]$plcHost, [string]$session = 'null') {
    # Combined review fix (g1 item 23): a PLC file carries link.python, an absolute path, because the resolver now checks what the sidecar start needs.
    return '{"schema": 1, "head": {"backend": "' + $backend + '"}, "plc": {"host": "' + $plcHost + '", "port": 502, "bench_session": ' + $session + '}, "link": {"python": "/usr/bin/python3"}}'
}
function Invoke-HpResolve([string]$hb, [string]$gate, [string]$resText = '', [bool]$nic = $false) {
    return (Resolve-HeadBackendText $hb $gate $resText $hpNow $hpPfx $nic)
}

try {
    # Each case: the name, the head-backend text, the gate text, the residuals text, the NIC flag, and the backend it must resolve to.
    $hpCases = @(
        @{ name = 'vendor-udp needs no gate'; hb = '{"schema": 1, "head": {"backend": "vendor-udp"}}'; gate = ''; res = ''; nic = $false; want = 'vendor-udp' },
        @{ name = 'no head object'; hb = '{"schema": 1}'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'head.backend misspelt'; hb = '{"schema": 1, "head": {"backnd": "plc-sim"}}'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'unknown head.backend'; hb = (New-HpHb 'plc-other' '127.0.0.1'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'schema 2'; hb = '{"schema": 2, "head": {"backend": "plc-sim"}, "plc": {"host": "127.0.0.1", "bench_session": null}}'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'schema the string 1'; hb = '{"schema": "1", "head": {"backend": "plc-sim"}, "plc": {"host": "127.0.0.1", "bench_session": null}}'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'an unknown top-level key, even under vendor-udp'; hb = '{"schema": 1, "note": "x", "head": {"backend": "vendor-udp"}}'; gate = ''; res = ''; nic = $false; want = 'refused' },
        @{ name = 'an unknown plc key'; hb = '{"schema": 1, "head": {"backend": "plc-sim"}, "plc": {"host": "127.0.0.1", "hots": "x", "bench_session": null}}'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'head-backend.json is not JSON'; hb = '{'; gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-sim on 127.0.0.1'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'plc-sim' },
        @{ name = 'plc-sim on ::1 (no reader can use it: g1 item 23)'; hb = (New-HpHb 'plc-sim' '::1'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-sim on the head board address'; hb = (New-HpHb 'plc-sim' '192.168.2.116'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-sim on a host name'; hb = (New-HpHb 'plc-sim' 'localhost'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-sim with a machine NIC found at startup'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateNoGo; res = ''; nic = $true; want = 'refused' },
        @{ name = 'plc-bench with no bench session in the gate'; hb = (New-HpHb 'plc-bench' '10.20.30.40' '"b1"'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench with a bench session in the gate'; hb = (New-HpHb 'plc-bench' '10.20.30.40' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'plc-bench' },
        @{ name = 'plc-bench on the gantry /24'; hb = (New-HpHb 'plc-bench' '192.168.1.116' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench on the ZMC /24'; hb = (New-HpHb 'plc-bench' '192.168.0.11' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench on the head /24'; hb = (New-HpHb 'plc-bench' '192.168.2.50' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench on a host name'; hb = (New-HpHb 'plc-bench' 'plc.example' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench on a short address 10.20'; hb = (New-HpHb 'plc-bench' '10.20' '"b1"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench with no session named'; hb = (New-HpHb 'plc-bench' '10.20.30.40' 'null'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-bench with a session the gate does not hold'; hb = (New-HpHb 'plc-bench' '10.20.30.40' '"b2"'); gate = $hpGateBench; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-t13 with no window in the gate'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-t13 inside its window'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateT13; res = ''; nic = $false; want = 'plc-t13' },
        @{ name = 'plc-t13 with a machine NIC (allowed under t13)'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateT13; res = ''; nic = $true; want = 'plc-t13' },
        @{ name = 'plc-t13 after its window has ended'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateT13Ended; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-t13 before its window opens'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateT13Later; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-t13 with a window longer than 120 minutes'; hb = (New-HpHb 'plc-t13' '10.20.30.40'); gate = $hpGateT13Long; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-t13 on the head board address'; hb = (New-HpHb 'plc-t13' '192.168.2.116'); gate = $hpGateT13; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-machine is not built, under NO-GO'; hb = (New-HpHb 'plc-machine' '10.20.30.40'); gate = $hpGateNoGo; res = ''; nic = $false; want = 'refused' },
        @{ name = 'plc-machine is not built, even under a GO whose hash checks out'; hb = (New-HpHb 'plc-machine' '10.20.30.40'); gate = $hpGateGoOk; res = $hpResGo; nic = $false; want = 'refused' },
        @{ name = 'a GO with no hash'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateGoNull; res = $hpResGo; nic = $false; want = 'refused' },
        @{ name = 'a GO with a wrong hash'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateGoBad; res = $hpResGo; nic = $false; want = 'refused' },
        @{ name = 'a GO with the right hash'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateGoOk; res = $hpResGo; nic = $false; want = 'plc-sim' },
        @{ name = 'a gate file that is not JSON'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = 'not json'; res = ''; nic = $false; want = 'refused' },
        @{ name = 'a gate file with no G3'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = $hpGateNoG3; res = ''; nic = $false; want = 'refused' },
        @{ name = 'a gate verdict in lower case'; hb = (New-HpHb 'plc-sim' '127.0.0.1'); gate = (New-GateJson -Verdict '"no-go"'); res = ''; nic = $false; want = 'refused' }
    )
    foreach ($c in $hpCases) {
        $r = Invoke-HpResolve $c.hb $c.gate $c.res $c.nic
        $ok = ($r.backend -ceq $c.want) -and ((($r.backend -ceq 'refused') -and ([string]$r.why).Length -gt 0) -or ($r.backend -cne 'refused'))
        Check $ok ('(5) resolve: ' + $c.name + ' gives ' + $c.want + $(if ($r.backend -ceq 'refused') { ' (' + [string]$r.why + ')' } else { '' }))
    }
    # The resolver never falls back: a refusal is never vendor-udp.
    $fb = Invoke-HpResolve (New-HpHb 'plc-bench' '192.168.1.116' '"b1"') $hpGateBench
    Check ($fb.backend -cne 'vendor-udp') '(5) a refused PLC backend never falls back to vendor-udp'
    $hpT13Win = ConvertFrom-Json -InputObject '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}'
    $hpT13Res = Invoke-HpResolve (New-HpHb 'plc-t13' '10.20.30.40') $hpGateT13
    Check ($hpT13Res.backend -ceq 'plc-t13' -and ($null -ne $hpT13Res.t13)) '(5) plc-t13 returns the window it was resolved with, for the tick to watch'
} catch { "FAIL (5) the resolver cases threw: " + $_.Exception.Message; $fails++ }

try {
    # The T13 window (section 1.4) on its own, and the end-of-window test the tick uses.
    $hpWinOk = ConvertFrom-Json -InputObject '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}'
    $hpWinEnded = ConvertFrom-Json -InputObject '{"from": "2026-11-05T08:00:00Z", "to": "2026-11-05T09:30:00Z", "operator": "hamed", "max_minutes": 120}'
    $hpWinLong = ConvertFrom-Json -InputObject '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T13:00:00Z", "operator": "hamed", "max_minutes": 120}'
    $hpWinBadMax = ConvertFrom-Json -InputObject '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 121}'
    $hpWinNoZ = ConvertFrom-Json -InputObject '{"from": "2026-11-05 09:00:00", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}'
    $hpWinNoOp = ConvertFrom-Json -InputObject '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "", "max_minutes": 120}'
    $hpWinBackwards = ConvertFrom-Json -InputObject '{"from": "2026-11-05T11:00:00Z", "to": "2026-11-05T09:00:00Z", "operator": "hamed", "max_minutes": 120}'
    Check (@(Get-HeadT13Problems $hpWinOk $hpNow).Count -eq 0) '(5) a T13 window that holds the current time has no problem'
    Check ((@(Get-HeadT13Problems $hpWinEnded $hpNow) -join ' ') -match 'has ended') '(5) a T13 window that has ended is caught'
    Check ((@(Get-HeadT13Problems $hpWinLong $hpNow) -join ' ') -match 'longer than max_minutes') '(5) a T13 window longer than max_minutes is caught'
    Check ((@(Get-HeadT13Problems $hpWinBadMax $hpNow) -join ' ') -match 'max_minutes must be') '(5) max_minutes above 120 is caught'
    Check ((@(Get-HeadT13Problems $hpWinNoZ $hpNow) -join ' ') -match 't13_window.from must be') '(5) a window time without the Z is caught'
    Check ((@(Get-HeadT13Problems $hpWinNoOp $hpNow) -join ' ') -match 'operator must name') '(5) a window with no operator is caught'
    Check ((@(Get-HeadT13Problems $hpWinBackwards $hpNow) -join ' ') -match 'after t13_window.from') '(5) a window that ends before it starts is caught'
    Check ((@(Get-HeadT13Problems $null $hpNow) -join ' ') -match 'no t13_window') '(5) no window at all is caught'
    Check (Test-HeadT13Expired $hpWinEnded $hpNow) '(5) the end-of-window test reports an ended window'
    Check (-not (Test-HeadT13Expired $hpWinOk $hpNow)) '(5) the end-of-window test does not report a window that is still open'
    Check (Test-HeadT13Expired $null $hpNow) '(5) the end-of-window test counts a missing window as ended (fails closed)'
    $hpWinUtc = Read-HeadUtcText '2026-11-05T09:00:00Z'
    Check (($null -ne $hpWinUtc) -and ($hpWinUtc.Hour -eq 9) -and ($hpWinUtc.Kind -eq [DateTimeKind]::Utc)) '(5) a window time is read as UTC, whatever the local zone'
    Check ($null -eq (Read-HeadUtcText '2026-11-05 09:00:00')) '(5) a window time without the Z is not read'
} catch { "FAIL (5) the T13 window checks threw: " + $_.Exception.Message; $fails++ }

try {
    # The committed gate file (docs/HEAD-PLC-GATE.json) and the committed NO-GO verdict.
    $hpRealGate = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $Root 'docs/HEAD-PLC-GATE.json')))
    $hpSrText = [System.IO.File]::ReadAllText((Join-Path $Root 'docs/SAFETY-RESIDUALS.md'), (New-Object System.Text.UTF8Encoding($false, $true)))
    Check (@(Get-HeadGateProblems $hpRealGate).Count -eq 0) '(5) the committed gate file passes Get-HeadGateProblems'
    Check (@(Test-HeadGateGo $hpRealGate $hpSrText).Count -eq 0) '(5) the committed NO-GO verdict needs no hash check'
    Check ((@(Get-HeadGateProblems (ConvertFrom-Json -InputObject (New-GateJson -Verdict '"maybe"'))) -join ' ') -match 'verdict') '(5) a gate verdict other than NO-GO or GO is caught'
    Check ((Get-HeadSha256Hex 'abc') -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') '(5) Get-HeadSha256Hex gives the known SHA-256 of abc'
    $hpBody = Get-HeadGateBody $hpResGo
    Check ($hpBody -ceq "GO given`n") '(5) the gate body is the lines strictly between the markers, LF-terminated'
    Check ($null -eq (Get-HeadGateBody ($hpResGo + $hpResGo))) '(5) two marker pairs give no body'
} catch { "FAIL (5) the gate checks threw: " + $_.Exception.Message; $fails++ }

try {
    # Machine evidence (section 1.5), the pure rule.
    $ev1 = @(Test-HeadMachineEvidence $true $false $false $false)
    Check (($ev1.Count -eq 1) -and ($ev1[0] -match 'ZMC')) '(5) a ZMC answering is evidence when zmcSimulated is not set'
    Check (@(Test-HeadMachineEvidence $true $true $false $false).Count -eq 0) '(5) a ZMC is not evidence while zmcSimulated is set'
    Check (@(Test-HeadMachineEvidence $false $false $false $true).Count -eq 1) '(5) a gantry board report is evidence when zmcSimulated is not set'
    Check (@(Test-HeadMachineEvidence $false $true $false $true).Count -eq 0) '(5) a gantry board report is not evidence while zmcSimulated is set'
    Check (@(Test-HeadMachineEvidence $false $false $true $false).Count -eq 1) '(5) a NIC on a machine /24 is evidence, whatever zmcSimulated says'
    Check (@(Test-HeadMachineEvidence $false $true $true $true).Count -eq 1) '(5) with zmcSimulated set, only the NIC is evidence'
    Check (@(Test-HeadMachineEvidence $false $false $false $false).Count -eq 0) '(5) with no item, there is no evidence'
} catch { "FAIL (5) the evidence rule threw: " + $_.Exception.Message; $fails++ }

try {
    # Addresses (section 1.4): literals only, digits 0 to 9, no leading zeros, and the /24s.
    Check (Test-HeadIpv4Literal '192.168.0.11') '(5) 192.168.0.11 is an IPv4 literal'
    Check (-not (Test-HeadIpv4Literal '1')) '(5) the short form 1 is not an IPv4 literal'
    Check (-not (Test-HeadIpv4Literal '256.1.1.1')) '(5) 256.1.1.1 is not an IPv4 literal'
    Check (-not (Test-HeadIpv4Literal '01.2.3.4')) '(5) a leading zero is not accepted in an IPv4 literal'
    Check (-not (Test-HeadIpv4Literal ([string][char]0x0661 + '.1.1.1'))) '(5) an Arabic-Indic digit is not a digit of an IPv4 literal'
    Check ((Get-HeadPrefix '192.168.2.116') -ceq '192.168.2') '(5) the /24 of 192.168.2.116 is 192.168.2'
    Check ($null -eq (Get-HeadPrefix 'plc.example')) '(5) a host name has no /24'
    Check (Test-HeadLoopbackLiteral '::1') '(5) ::1 is a loopback literal'
    Check (-not (Test-HeadLoopbackLiteral '127.0.0.2')) '(5) 127.0.0.2 is not one of the two loopback literals plc-sim accepts'
    $hpDerived = @(Get-HeadRefusedPrefixes '127.0.0.1' '192.168.1.116' '192.168.2.116')
    Check (($hpDerived -join ',') -ceq '127.0.0,192.168.1,192.168.2') '(5) the refused /24s are derived from the three addresses'
    Check ($null -eq (Get-HeadRefusedPrefixes '192.168.0.11' 'gantry' '192.168.2.116')) '(5) a board address that is not a literal leaves no /24 list (fails closed)'
    Check (Test-HeadHostIsMachine '192.168.2.9' $hpPfx) '(5) an address in a refused /24 is a machine address'
    Check (-not (Test-HeadHostIsMachine '10.1.2.3' $hpPfx)) '(5) an address outside the refused /24s is not a machine address'
} catch { "FAIL (5) the address rules threw: " + $_.Exception.Message; $fails++ }

try {
    # The NIC watcher (section 1.5): C# 5 source, a volatile flag set by the handler, and it compiles and subscribes.
    $hpSrc = [string]$script:HeadNetWatchSource
    Check (($hpSrc.Contains('NetworkAddressChanged')) -and ($hpSrc.Contains('volatile bool'))) '(5) the NIC watcher sets a volatile flag from NetworkChange.NetworkAddressChanged'
    $hpNotC5 = @(@('=>', 'nameof', 'out var', '$"', '?.') | Where-Object { $hpSrc.Contains($_) })
    Check ($hpNotC5.Count -eq 0) ('(5) the NIC watcher source names none of five C# 6 substrings (the language level itself is checked with Roslyn at C# 5 in test_head_plc_stop_leg.ps1, report item r1-72)' + $(if ($hpNotC5.Count -gt 0) { ': ' + ($hpNotC5 -join ' ') } else { '' }))
    $hpWatch = Start-HeadNetWatch
    Check ($hpWatch -eq $true) '(5) the NIC watcher compiles and subscribes (Add-Type is this PowerShell''s own compiler, not a C# 5 proof under pwsh 7)'
} catch { "FAIL (5) the NIC watcher did not compile or subscribe: " + $_.Exception.Message; $fails++ }

try {
    # The evidence check and the latch (sections 1.4 and 1.5), with a stand-in Enter-SafeState that only counts calls.
    function Enter-SafeState([string]$reason, [string]$cause = 'other') { $script:hpEsCalls++; $script:hpEsCause = $cause }
    $script:hpEsCalls = 0
    $script:hpEsCause = ''
    $script:headRefusedPrefixes = $hpPfx
    $script:headNicOnMachine = $false
    $script:boardRx = $null
    $script:headBackend = 'plc-sim'
    $script:controllerConnected = $true
    $script:zmcSimulated = $false
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'refused') -and ($script:hpEsCalls -eq 1) -and ($script:hpEsCause -ceq 'head_backend_evidence')) '(5) evidence under plc-sim latches refused, with one safe state and the cause head_backend_evidence'
    Invoke-HeadEvidenceCheck
    Check ($script:hpEsCalls -eq 1) '(5) a latched refused is not latched again, and no second safe state is entered'
    $script:headBackend = 'plc-bench'
    $script:controllerConnected = $true
    $script:zmcSimulated = $true
    Invoke-HeadEvidenceCheck
    Check ($script:headBackend -ceq 'plc-bench') '(5) with zmcSimulated set, a ZMC is not evidence under plc-bench'
    $script:controllerConnected = $false
    $script:zmcSimulated = $false
    $script:boardRx = @{ stats = @{ gantry = @{ n = [long]3 } } }
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'refused') -and ($script:hpEsCalls -eq 2)) '(5) a gantry board report under plc-bench latches refused when zmcSimulated is not set'
    $script:headBackend = 'plc-sim'
    $script:boardRx = $null
    $script:headNicOnMachine = $true
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'refused') -and ($script:hpEsCalls -eq 3)) '(5) a machine NIC flag latches refused under plc-sim'
    $script:headBackend = 'plc-t13'
    $script:headNicOnMachine = $true
    $script:headT13Window = ConvertFrom-Json -InputObject '{"from": "2099-01-01T00:00:00Z", "to": "2099-01-01T01:00:00Z", "operator": "hamed", "max_minutes": 60}'
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'plc-t13') -and ($script:hpEsCalls -eq 3)) '(5) under plc-t13 a machine NIC is allowed, and a window still in the future is not ended'
    $script:headT13Window = ConvertFrom-Json -InputObject '{"from": "2020-01-01T00:00:00Z", "to": "2020-01-01T01:00:00Z", "operator": "hamed", "max_minutes": 60}'
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'refused') -and ($script:hpEsCause -ceq 'head_backend_t13_expired')) '(5) a T13 window whose end has passed latches refused, with the cause head_backend_t13_expired'
    $script:headBackend = 'vendor-udp'
    $script:hpEsCalls = 0
    Invoke-HeadEvidenceCheck
    Check (($script:headBackend -ceq 'vendor-udp') -and ($script:hpEsCalls -eq 0)) '(5) under vendor-udp the evidence check does nothing'
    $script:headBackend = 'plc-sim'
    Invoke-HpResolve (New-HpHb 'plc-sim' '127.0.0.1') $hpGateNoGo | Out-Null
    Invoke-HeadBackendLatch 'head_backend_evidence' 'probe'
    Check (($script:headBackend -ceq 'refused') -and ($script:headBackendWhy -ceq 'probe')) '(5) the latch records its reason'
    $script:headBackend = 'vendor-udp'
    Check ((Submit-HeadPlcOp).code -ceq 'head_backend_refused') '(5) every PLC operation answers head_backend_refused until S9'
    Check (([string](Get-HeadArmRefusal)).Contains('head PLC not wired')) '(5) the arm refusal says the head PLC is not wired'
} catch { "FAIL (5) the evidence and latch checks threw: " + $_.Exception.Message; $fails++ }

# ============ (6) the PowerShell 7 and 5.1 guards over the three files, read by their syntax tree (step S3) ============
foreach ($pf in @('headplc.ps1', 'webui-server.ps1', 'cycle.ps1')) {
    try {
        $gp = Join-Path $Root $pf
        $gTk = $null
        $gEr = $null
        $gAst = [System.Management.Automation.Language.Parser]::ParseFile($gp, [ref]$gTk, [ref]$gEr)
        $gBad = @()
        foreach ($t in $gTk) {
            if (@('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr') -contains [string]$t.Kind) { $gBad += ('line ' + $t.Extent.StartLineNumber + ' ' + $t.Text) }
        }
        foreach ($nd in @($gAst.FindAll({ param($a) @('TernaryExpressionAst', 'PipelineChainAst') -contains $a.GetType().Name }, $true))) {
            $gBad += ('line ' + $nd.Extent.StartLineNumber + ' ' + $nd.GetType().Name)
        }
        $gText = [System.IO.File]::ReadAllText($gp)
        foreach ($w in @(('-As' + 'Hashtable'), ('-Par' + 'allel'), ('Join' + '-String'), ('System.Text' + '.Json'))) {
            if ($gText.Contains($w)) { $gBad += $w }
        }
        $gBytes = [System.IO.File]::ReadAllBytes($gp)
        $gBom = (($gBytes.Length -ge 3) -and ($gBytes[0] -eq 0xEF) -and ($gBytes[1] -eq 0xBB) -and ($gBytes[2] -eq 0xBF))
        $gCr = @($gBytes | Where-Object { $_ -eq 13 }).Count
        Check (($null -eq $gEr) -or (@($gEr).Count -eq 0)) ('(6) ' + $pf + ' parses with no error')
        Check ($gBad.Count -eq 0) ('(6) ' + $pf + ' has none of the PowerShell 7 tokens or words that Windows PowerShell 5.1 lacks' + $(if ($gBad.Count -gt 0) { ': ' + ($gBad -join '; ') } else { '' }))
        Check ($gBom -and ($gCr -eq 0)) ('(6) ' + $pf + ' starts with a UTF-8 BOM and has LF line endings only')
    } catch { "FAIL (6) " + $pf + " could not be scanned: " + $_.Exception.Message; $fails++ }
}

# The statements of a function body. The parser keeps a function's statements in Body.EndBlock (pwsh 7 gives Body.Statements as
# null for a function, so an index into it fails), and in Body.Statements in some other shapes. The first that holds them is used.
function Get-FnStatements($fnAst) {
    $st = $fnAst.Body.Statements
    if ($null -eq $st) { $st = $fnAst.Body.EndBlock.Statements }
    if ($null -eq $st) { return @() }
    return @($st)
}

# ============ (7) Try-ConnectZmc: four callers, and its own refusal first (section 1.2) ============
try {
    $wTk = $null
    $wEr = $null
    $wAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'webui-server.ps1'), [ref]$wTk, [ref]$wEr)
    $tcCalls = @($wAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ($a.GetCommandName() -ceq 'Try-ConnectZmc') }, $true))
    $tcOwners = @()
    foreach ($tc in $tcCalls) {
        $owner = '<top>'
        $up = $tc.Parent
        while ($null -ne $up) {
            if ($up -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $up.Name; break }
            $up = $up.Parent
        }
        $tcOwners += $owner
    }
    $tcWant = @('<top>', '<top>', 'Invoke-Supervision', 'Sync-Hardware-State') | Sort-Object
    $tcGot = @($tcOwners | Sort-Object)
    Check ((@($tcGot) -join ',') -ceq (@($tcWant) -join ',')) ('(7) Try-ConnectZmc has exactly the four callers of section 1.2 (found: ' + ($tcGot -join ', ') + ')')
    $tcFn = @($wAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Try-ConnectZmc') }, $true))[0]
    $tcStmts = @()
    if ($null -ne $tcFn) { $tcStmts = @(Get-FnStatements $tcFn) }
    $tcFirst = $null
    if ($tcStmts.Count -gt 0) { $tcFirst = $tcStmts[0] }
    Check (($tcFirst -is [System.Management.Automation.Language.IfStatementAst]) -and $tcFirst.Extent.Text.Contains('forbids a machine') -and $tcFirst.Extent.Text.Contains("'plc-sim'")) '(7) the refusal is the first statement of Try-ConnectZmc, before any ping or ZMC call'
} catch { "FAIL (7) the Try-ConnectZmc checks threw: " + $_.Exception.Message; $fails++ }

# ============ (8) machine_sim is the only file that sets the simulated marker (section 1.5) ============
try {
    $zsPat = 'zmc' + 'Simulated\s*='
    $zsHits = @()
    foreach ($zf in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.ps1')) {
        if (($zf.FullName -match '[\\/]\.git[\\/]') -or ($zf.FullName -ceq $PSCommandPath)) { continue }
        if ([System.IO.File]::ReadAllText($zf.FullName) -cmatch $zsPat) { $zsHits += $zf.FullName }
    }
    Check (($zsHits.Count -eq 1) -and ($zsHits[0] -like '*machine_sim.ps1')) ('(8) only scripts/sim/machine_sim.ps1 sets the simulated marker (found: ' + (@($zsHits | ForEach-Object { Split-Path -Leaf $_ }) -join ', ') + ')')
    Check ([System.IO.File]::ReadAllText((Join-Path $Root 'scripts/sim/machine_sim.ps1')).Contains('$script:zmcSimulated = $true')) '(8) machine_sim sets $script:zmcSimulated to $true'
} catch { "FAIL (8) the simulated-marker scan threw: " + $_.Exception.Message; $fails++ }

# ============ (9) the committed example and the ignore rule (section 1.1) ============
try {
    $giLines = @([System.IO.File]::ReadAllText((Join-Path $Root '.gitignore')) -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
    Check ($giLines -ccontains '/head-backend.json') '(9) .gitignore ignores /head-backend.json, the per-machine file'
    $exText = [System.IO.File]::ReadAllText((Join-Path $Root 'head-backend.example.json'), (New-Object System.Text.UTF8Encoding($false, $true)))
    $exRes = Invoke-HpResolve $exText ''
    Check ($exRes.backend -ceq 'vendor-udp') '(9) head-backend.example.json resolves to vendor-udp, the default'
} catch { "FAIL (9) the example or the ignore rule could not be checked: " + $_.Exception.Message; $fails++ }

# ============ (10) the header chip and the /api/status block (section 1.6, step S3b) ============
# The chip shows the backend name the resolver gave, and nothing more. These checks read the function text and the page text, and run the
# block's function on each of the five backend values.
try {
    $cpHp = [System.IO.File]::ReadAllText($hpPath)
    $cpWeb = [System.IO.File]::ReadAllText((Join-Path $Root 'webui-server.ps1'))
    $cpHtml = [System.IO.File]::ReadAllText((Join-Path $Root 'webui/index.html'), (New-Object System.Text.UTF8Encoding($false, $true)))
    $cpAll = $true
    foreach ($cpB in @('vendor-udp', 'plc-sim', 'plc-bench', 'plc-t13', 'refused')) {
        $script:headBackend = $cpB
        $cpSt = Get-HeadBackendStatus
        if (($cpSt -isnot [hashtable]) -or (@($cpSt.Keys).Count -ne 1) -or ($cpSt['backend'] -cne $cpB)) { $cpAll = $false }
    }
    Check $cpAll '(10) Get-HeadBackendStatus returns one key, backend, carrying the resolver name, for each of the five backends'
    $cpBody = [regex]::Match($cpHp, 'function Get-HeadBackendStatus \{([^}]*)\}').Groups[1].Value
    Check (($cpBody.Length -gt 0) -and (-not ($cpBody -match '(?i)why|window|t13|colour|color|reason'))) '(10) the block function carries no reason, window or colour'
    $cpRoute = ''
    $cpRs = $cpWeb.IndexOf('if ($urlPath -eq "/api/status")')
    $cpRe = $cpWeb.IndexOf('# 2. API: Machine Info', [Math]::Max(0, $cpRs))
    if (($cpRs -gt 0) -and ($cpRe -gt $cpRs)) { $cpRoute = $cpWeb.Substring($cpRs, $cpRe - $cpRs) }
    Check ($cpRoute.Contains('$machineState.head_backend = Get-HeadBackendStatus')) '(10) the /api/status route carries the head_backend block from Get-HeadBackendStatus'
    Check ([regex]::Matches($cpWeb, [regex]::Escape('$machineState.head_backend = Get-HeadBackendStatus')).Count -eq 1) '(10) that assignment is made once in webui-server.ps1'
    Check ($cpRoute.Contains('if ($null -ne ${function:Get-HeadBackendStatus})') -and $cpRoute.Contains('catch { $machineState.head_backend = @{ backend = ''refused'' } }')) '(10) the block is guarded by its function test, and a failure reports refused'
    Check ([regex]::Matches($cpHtml, 'id="headBackendText"').Count -eq 1 -and [regex]::Matches($cpHtml, 'id="badgeHeadBackend"').Count -eq 1) '(10) the page has one header chip, with one value element'
    $cpBadge = [regex]::Match($cpHtml, '<div class="badge" id="badgeHeadBackend">[\s\S]*?</div>').Value
    Check (($cpBadge -cmatch '<b>Head:</b> <span id="headBackendText">unknown</span>') -and (-not [regex]::IsMatch($cpBadge, '[\u0600-\u06FF]'))) '(10) the chip is the plain label Head: and a value that starts as unknown, with no Persian text'
    $cpFn = [regex]::Match($cpHtml, 'function renderHeadBackendChip\(s\) \{([\s\S]*?)\n\}').Groups[1].Value
    Check (($cpFn.Contains('s.head_backend')) -and ($cpFn.Contains('.backend')) -and (-not ($cpFn -match '(?i)why|window|t13|reason|colou?r|class'))) '(10) renderHeadBackendChip reads the backend name from s.head_backend and nothing else'
    Check ([regex]::IsMatch($cpHtml, 'function updateUI\(s\) \{\s*try \{\s*renderHeadBackendChip\(s\);')) '(10) updateUI draws the chip first, on every status it is given'
} catch { "FAIL (10) the chip and status checks threw: " + $_.Exception.Message; $fails++ }

# ============ (11) the vacuum-on-stop policy (step S14, docs/HEAD-BACKEND.md section 6.6): the key, the gate, the resolver, the kept name, the regmap pin ============
# The policy is read from the plc block for every PLC backend. An absent key means hold. Only the strings hold and drop are valid. drop is refused unless
# gates.G3 is the exact string pass (pending decision 12), whatever the verdict says, so the committed gate file, which says open, refuses it. vendor-udp
# never reads the key. Every case runs on synthetic text, and the gate file and docs/SAFETY-RESIDUALS.md are read here and never written. WARNING: host
# software, not a safety function: a refusal here stops a config from being used and stops no device, and G3 stays open (the target state is the owner's
# decision and the outputs are unmeasured). The residuals of docs/SAFETY-RESIDUALS.md hold.
$vpG3Pass = $script:GatesOk.Replace('"G3": "open"', '"G3": "pass"')
$vpT13Json = '{"from": "2026-11-05T09:00:00Z", "to": "2026-11-05T11:00:00Z", "operator": "hamed", "max_minutes": 120}'
$vpGateOpen = New-GateJson
$vpGatePass = New-GateJson -Gates $vpG3Pass
$vpGateOpenBench = New-GateJson -Bench '[{"id": "b1"}]'
$vpGatePassBench = New-GateJson -Gates $vpG3Pass -Bench '[{"id": "b1"}]'
$vpGateOpenT13 = New-GateJson -T13 $vpT13Json
$vpGatePassT13 = New-GateJson -Gates $vpG3Pass -T13 $vpT13Json
$vpGateGoOpen = New-GateJson -Verdict '"GO"' -Sha ('"' + $hpShaGo + '"')
$vpGateGoPass = New-GateJson -Verdict '"GO"' -Sha ('"' + $hpShaGo + '"') -Gates $vpG3Pass
$vpGateOthersPass = New-GateJson -Gates '{"G0": "pass", "G1": "pass", "G2": "pass", "G3": "open", "G4": "pass", "G5": "pass", "G6": "pass", "G7": "pass", "G8": "pass"}'
$vpGateUpper = New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open"', '"G3": "PASS"'))
$vpGatePassed = New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open"', '"G3": "passed"'))
$vpGateEmpty = New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open"', '"G3": ""'))
$vpGateTitle = New-GateJson -Gates ($script:GatesOk.Replace('"G3": "open"', '"G3": "Pass"'))

# A head-backend.json whose plc block carries the policy as the JSON text given, or no policy key at all when the text is '<absent>'.
function New-VpHb([string]$backend, [string]$plcHost, [string]$policyJson, [string]$session = 'null') {
    $extra = ''
    if ($policyJson -cne '<absent>') { $extra = ', "valve_policy_on_stop": ' + $policyJson }
    return '{"schema": 1, "head": {"backend": "' + $backend + '"}, "plc": {"host": "' + $plcHost + '", "port": 502, "bench_session": ' + $session + $extra + '}, "link": {"python": "/usr/bin/python3"}}'
}
function Read-VpJson([string]$t) { return (ConvertFrom-Json -InputObject $t) }

# Each case: the name, the head-backend text, the gate text, the residuals text, the backend it must resolve to, the policy name it must carry ('' for
# none) and, for a refusal, a pattern its reason must match.
$vpCases = @(
    @{ name = 'plc-sim, no policy key: hold'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '<absent>'); gate = $vpGateOpen; res = ''; want = 'plc-sim'; policy = 'hold'; why = '' },
    @{ name = 'plc-sim, hold'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"hold"'); gate = $vpGateOpen; res = ''; want = 'plc-sim'; policy = 'hold'; why = '' },
    @{ name = 'plc-sim, drop with G3 open'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateOpen; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'plc-sim, drop with G3 pass'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGatePass; res = ''; want = 'plc-sim'; policy = 'drop'; why = '' },
    @{ name = 'plc-sim, hold with G3 pass'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"hold"'); gate = $vpGatePass; res = ''; want = 'plc-sim'; policy = 'hold'; why = '' },
    @{ name = 'plc-bench, no policy key: hold'; hb = (New-VpHb 'plc-bench' '10.20.30.40' '<absent>' '"b1"'); gate = $vpGateOpenBench; res = ''; want = 'plc-bench'; policy = 'hold'; why = '' },
    @{ name = 'plc-bench, drop with G3 open'; hb = (New-VpHb 'plc-bench' '10.20.30.40' '"drop"' '"b1"'); gate = $vpGateOpenBench; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'plc-bench, drop with G3 pass'; hb = (New-VpHb 'plc-bench' '10.20.30.40' '"drop"' '"b1"'); gate = $vpGatePassBench; res = ''; want = 'plc-bench'; policy = 'drop'; why = '' },
    @{ name = 'plc-t13, hold'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"hold"'); gate = $vpGateOpenT13; res = ''; want = 'plc-t13'; policy = 'hold'; why = '' },
    @{ name = 'plc-t13, drop with G3 open'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"drop"'); gate = $vpGateOpenT13; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'plc-t13, drop with G3 pass'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"drop"'); gate = $vpGatePassT13; res = ''; want = 'plc-t13'; policy = 'drop'; why = '' },
    @{ name = 'drop under a GO whose hash checks out, G3 open: still refused'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateGoOpen; res = $hpResGo; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'drop under a GO whose hash checks out, G3 pass'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateGoPass; res = $hpResGo; want = 'plc-sim'; policy = 'drop'; why = '' },
    @{ name = 'drop with every gate but G3 pass: only G3 counts'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateOthersPass; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'drop with G3 PASS (upper case)'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateUpper; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'drop with G3 Pass (title case)'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateTitle; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'drop with G3 passed'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGatePassed; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'drop with G3 the empty string'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateEmpty; res = ''; want = 'refused'; policy = ''; why = 'G3' },
    @{ name = 'vendor-udp does not read the key: drop, no gate'; hb = '{"schema": 1, "head": {"backend": "vendor-udp"}, "plc": {"valve_policy_on_stop": "drop"}}'; gate = ''; res = ''; want = 'vendor-udp'; policy = ''; why = '' },
    @{ name = 'vendor-udp does not read the key: a bogus value'; hb = '{"schema": 1, "head": {"backend": "vendor-udp"}, "plc": {"valve_policy_on_stop": 7}}'; gate = ''; res = ''; want = 'vendor-udp'; policy = ''; why = '' }
)
# Values that are not the string hold or the string drop. Each is refused under plc-sim, with G3 recorded (so the G3 rule cannot hide the value rule) and
# with it open.
foreach ($vpBad in @('"Drop"', '"HOLD"', '"Hold"', '"DROP"', '""', '" hold"', '"hold "', '"keep"', '"holds"', 'null', '1', '0', 'true', 'false', '["hold"]', '{}')) {
    $vpCases += @{ name = 'plc-sim, policy ' + $vpBad + ', G3 pass'; hb = (New-VpHb 'plc-sim' '127.0.0.1' $vpBad); gate = $vpGatePass; res = ''; want = 'refused'; policy = ''; why = 'must be the string' }
    $vpCases += @{ name = 'plc-sim, policy ' + $vpBad + ', G3 open'; hb = (New-VpHb 'plc-sim' '127.0.0.1' $vpBad); gate = $vpGateOpen; res = ''; want = 'refused'; policy = ''; why = 'must be the string' }
}
$vpCases += @{ name = 'plc-bench, policy keep'; hb = (New-VpHb 'plc-bench' '10.20.30.40' '"keep"' '"b1"'); gate = $vpGatePassBench; res = ''; want = 'refused'; policy = ''; why = 'must be the string' }
$vpCases += @{ name = 'plc-t13, policy keep'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"keep"'); gate = $vpGatePassT13; res = ''; want = 'refused'; policy = ''; why = 'must be the string' }

# Resolve-HeadBackend, on files: it keeps the resolved name for plc-sim and plc-bench only, and clears it for any other result. The addresses are made
# up, so that a NIC of the machine running the test cannot be taken for machine evidence. Files are written to a temporary folder, which is removed at the
# end. plc-t13 is checked against the real clock by Resolve-HeadBackend, so its case builds a window that surrounds the moment the test starts (it
# keeps no name: only plc-sim and plc-bench build a link, and the result for plc-t13 still carries one, which is what the P16 mutant lets through).
$vpTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('vp-s14-' + [guid]::NewGuid().ToString('N'))
$vpUtf8 = New-Object System.Text.UTF8Encoding($false)
$vpHbPath = Join-Path $vpTmp 'head-backend.json'
$vpGatePath = Join-Path $vpTmp 'gate.json'
$vpResPath = Join-Path $vpTmp 'residuals.md'
$vpNowUtc = [DateTime]::UtcNow
$vpT13Now = '{"from": "' + $vpNowUtc.AddMinutes(-5).ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture) + '", "to": "' + $vpNowUtc.AddMinutes(25).ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture) + '", "operator": "hamed", "max_minutes": 120}'
$vpGateT13Now = New-GateJson -T13 $vpT13Now
$vpFileCases = @(
    @{ name = 'plc-sim with hold'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"hold"'); gate = $vpGateOpen; want = 'plc-sim'; kept = 'hold' },
    @{ name = 'plc-sim with no key'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '<absent>'); gate = $vpGateOpen; want = 'plc-sim'; kept = 'hold' },
    @{ name = 'plc-sim with drop and G3 pass'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGatePass; want = 'plc-sim'; kept = 'drop' },
    @{ name = 'plc-sim with drop and G3 open'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"drop"'); gate = $vpGateOpen; want = 'refused'; kept = '' },
    @{ name = 'plc-bench with drop and G3 pass'; hb = (New-VpHb 'plc-bench' '10.20.30.40' '"drop"' '"b1"'); gate = $vpGatePassBench; want = 'plc-bench'; kept = 'drop' },
    @{ name = 'plc-t13 with hold, inside a window around now, keeps no name'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"hold"'); gate = $vpGateT13Now; want = 'plc-t13'; kept = '' },
    @{ name = 'plc-t13 with drop and G3 open, inside a window around now'; hb = (New-VpHb 'plc-t13' '10.20.30.40' '"drop"'); gate = $vpGateT13Now; want = 'refused'; kept = '' },
    @{ name = 'vendor-udp keeps no name'; hb = '{"schema": 1, "head": {"backend": "vendor-udp"}, "plc": {"valve_policy_on_stop": "drop"}}'; gate = $vpGateOpen; want = 'vendor-udp'; kept = '' },
    @{ name = 'a bogus policy keeps no name'; hb = (New-VpHb 'plc-sim' '127.0.0.1' '"keep"'); gate = $vpGateOpen; want = 'refused'; kept = '' }
)

$script:vpFails = 0
$script:vpVerbose = $true
function VpExpect([bool]$ok, [string]$what) {
    if ($ok) {
        if ($script:vpVerbose) { 'PASS ' + $what }
    } else {
        $script:vpFails = $script:vpFails + 1
        if ($script:vpVerbose) { 'FAIL ' + $what }
    }
}
function Test-VpFileCases {
    foreach ($fc in $vpFileCases) {
        $fileOk = $false
        $fileDetail = ''
        try {
            [System.IO.File]::WriteAllText($vpHbPath, $fc.hb, $vpUtf8)
            [System.IO.File]::WriteAllText($vpGatePath, $fc.gate, $vpUtf8)
            $script:headPlcValvePolicy = 'stale-from-an-earlier-case'
            $fr = Resolve-HeadBackend $vpHbPath $vpGatePath $vpResPath '10.254.0.11' '10.254.1.116' '10.254.2.116'
            $fileOk = (($script:headPlcValvePolicy -ceq $fc.kept) -and ($fr.backend -ceq $fc.want))
            $fileDetail = ' gives ' + [string]$fr.backend + ' and keeps "' + [string]$script:headPlcValvePolicy + '"'
        } catch { $fileDetail = ' threw: ' + $_.Exception.Message }
        VpExpect $fileOk ('(11) Resolve-HeadBackend on files: ' + $fc.name + $fileDetail)
    }
    $script:headPlcValvePolicy = ''
}
# The by-value checks of the policy functions and the resolver. Each case that throws counts as a failure of that case.
function Test-VpBehaviour {
    $script:vpFails = 0
    foreach ($c in $vpCases) {
        $okc = $false
        $detail = ''
        try {
            $r = Invoke-HpResolve $c.hb $c.gate $c.res $false
            $okc = ($r.backend -ceq $c.want)
            if ($okc -and ($c.want -cne 'refused') -and ($c.want -cne 'vendor-udp')) { $okc = (([string]$r.valve_policy) -ceq $c.policy) }
            if ($okc -and ($c.want -ceq 'vendor-udp')) { $okc = ($null -eq $r.valve_policy) }
            if ($okc -and ($c.want -ceq 'refused')) { $okc = ((([string]$r.why) -match $c.why) -and (([string]$r.why).Length -gt 0)) }
            $detail = ' -> ' + [string]$r.backend + $(if ($r.backend -ceq 'refused') { ' (' + [string]$r.why + ')' } else { ' policy ' + [string]$r.valve_policy })
        } catch { $detail = ' threw: ' + $_.Exception.Message }
        VpExpect $okc ('(11) resolve: ' + $c.name + $detail)
    }
    # The policy function on parsed input.
    try {
        $o = Read-VpJson '{"valve_policy_on_stop": "drop"}'
        $e = Read-VpJson '{}'
        $h = Read-VpJson '{"valve_policy_on_stop": "hold"}'
        $gp = Read-VpJson '{"gates": {"G3": "pass"}}'
        $go = Read-VpJson '{"gates": {"G3": "open"}}'
        $r = Get-HeadPlcValvePolicy $h $null
        VpExpect ($r.ok -and $r.name -ceq 'hold' -and $r.code -eq 0) '(11) Get-HeadPlcValvePolicy: hold needs no gate, and its register code is 0'
        $r = Get-HeadPlcValvePolicy $e $null
        VpExpect ($r.ok -and $r.name -ceq 'hold' -and $r.code -eq 0) '(11) Get-HeadPlcValvePolicy: an absent key is hold with no gate'
        $r = Get-HeadPlcValvePolicy $o $gp
        VpExpect ($r.ok -and $r.name -ceq 'drop' -and $r.code -eq 1) '(11) Get-HeadPlcValvePolicy: drop with G3 pass is ok, and its register code is 1'
        $r = Get-HeadPlcValvePolicy $o $go
        VpExpect ((-not $r.ok) -and $r.code -eq -1 -and $r.name -ceq '') '(11) Get-HeadPlcValvePolicy: drop with G3 open is refused'
        $r = Get-HeadPlcValvePolicy $o $null
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with no gate at all is refused (fails closed)'
        $r = Get-HeadPlcValvePolicy $o (Read-VpJson '{}')
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with a gate that has no gates object is refused'
        $r = Get-HeadPlcValvePolicy $o (Read-VpJson '{"gates": "pass"}')
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with gates that is a string is refused'
        $r = Get-HeadPlcValvePolicy $o (Read-VpJson '{"gates": {"G0": "pass"}}')
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with no G3 entry is refused'
        $r = Get-HeadPlcValvePolicy $o (Read-VpJson '{"gates": {"G3": true}}')
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with G3 the boolean true is refused (only the string pass records it)'
        $r = Get-HeadPlcValvePolicy $o (Read-VpJson '{"gates": {"G3": ["pass"]}}')
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: drop with G3 an array holding the string pass is refused (only the string itself records it)'
        $r = Get-HeadPlcValvePolicy $null $gp
        VpExpect ((-not $r.ok) -and ([string]$r.why).Contains('not an object')) '(11) Get-HeadPlcValvePolicy: no plc block is refused, with its reason'
        $r = Get-HeadPlcValvePolicy 'hold' $gp
        VpExpect (-not $r.ok) '(11) Get-HeadPlcValvePolicy: a plc block that is a string is refused'
        # The committed gate file refuses drop, and takes hold.
        $r = Get-HeadPlcValvePolicy $o $hpRealGate
        VpExpect ((-not $r.ok) -and ([string]$r.why).Contains('G3')) '(11) the committed docs/HEAD-PLC-GATE.json refuses drop: G3 is open'
        $r = Get-HeadPlcValvePolicy $h $hpRealGate
        VpExpect ($r.ok -and $r.name -ceq 'hold') '(11) the committed docs/HEAD-PLC-GATE.json takes hold'
    } catch { VpExpect $false ('(11) the policy function checks threw: ' + $_.Exception.Message) }
    Test-VpFileCases
}
try {
    [void][System.IO.Directory]::CreateDirectory($vpTmp)
    [System.IO.File]::WriteAllText($vpResPath, '', $vpUtf8)
} catch { "FAIL (11) the temporary folder could not be made: " + $_.Exception.Message; $fails++ }
try {
    $script:vpVerbose = $true
    $vpOut = @(Test-VpBehaviour)
    foreach ($vpLine in $vpOut) { if ([string]$vpLine -clike 'FAIL*') { [string]$vpLine } }
    $fails = $fails + $script:vpFails
    if ($script:vpFails -eq 0) { 'PASS (11) every by-value check of the policy holds on the unmutated code (' + @($vpCases).Count + ' resolver cases, ' + @($vpFileCases).Count + ' file cases)' }
    else { 'FAIL (11) ' + $script:vpFails + ' by-value check(s) of the policy fail on the unmutated code, so the mutants prove nothing' }
} catch { "FAIL (11) the by-value policy checks threw: " + $_.Exception.Message; $fails++ }

# The codes of the CFG word against enums.valve_policy of head-plc/regmap.json, and the committed example.
try {
    $vpRm = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $Root 'head-plc/regmap.json'), (New-Object System.Text.UTF8Encoding($false, $true))))
    $vpEnum = @($vpRm.enums.valve_policy)
    $vpMatch = ($vpEnum.Count -eq 2) -and ($script:HeadPlcValvePolicyCodes.Count -eq 2)
    foreach ($ve in $vpEnum) {
        $vk = ([string]$ve.name).ToLowerInvariant()
        if ((-not $script:HeadPlcValvePolicyCodes.ContainsKey($vk)) -or ([int]$script:HeadPlcValvePolicyCodes[$vk] -ne [int]$ve.code)) { $vpMatch = $false }
    }
    Check $vpMatch '(11) the policy codes (hold 0, drop 1) are those of enums.valve_policy in head-plc/regmap.json, and it holds no other policy'
    Check (([string]$script:HeadPlcValveDropGate -ceq 'G3') -and ([string]$script:HeadPlcGateRecorded -ceq 'pass')) '(11) drop waits for gate G3 recorded as the string pass'
    $vpEx = [System.IO.File]::ReadAllText((Join-Path $Root 'head-backend.example.json'), (New-Object System.Text.UTF8Encoding($false, $true)))
    $vpExPlc = $vpEx.Replace('"backend": "vendor-udp"', '"backend": "plc-sim"')
    # The example's link.python is a Windows path, which is not rooted off Windows; only there is it swapped for a rooted one (combined review fix, g1 item 23).
    if (-not [System.IO.Path]::IsPathRooted('C:\Python314\python.exe')) { $vpExPlc = $vpExPlc.Replace('C:\\Python314\\python.exe', '/usr/bin/python3') }
    $vpExRes = Invoke-HpResolve $vpExPlc $vpGateOpen
    Check (($vpExPlc -cne $vpEx) -and $vpExRes.backend -ceq 'plc-sim' -and ([string]$vpExRes.valve_policy) -ceq 'hold') '(11) the committed head-backend.example.json, with its backend set to plc-sim, resolves with the policy hold it carries'
} catch { "FAIL (11) the regmap pin or the example check threw: " + $_.Exception.Message; $fails++ }

# The mutants: each check taken out of the function text in turn must fail the by-value checks.
$vpHpTk = $null
$vpHpEr = $null
$vpHpAst = [System.Management.Automation.Language.Parser]::ParseFile($hpPath, [ref]$vpHpTk, [ref]$vpHpEr)
function Get-VpFnText([string]$name) {
    $hits = @($vpHpAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
    if ($hits.Count -eq 1) { return $hits[0].Extent.Text }
    return ''
}
$vpMutants = @(
    @{ id = 'P1'; fn = 'Resolve-HeadBackendText'; from = '$vp = Get-HeadPlcValvePolicy $plc $gate'; to = '$vp = @{ ok = $true; name = ''hold'' }'; what = 'the resolver''s call of the policy check' },
    @{ id = 'P2'; fn = 'Resolve-HeadBackendText'; from = 'if (-not $vp.ok) { return (New-HeadRefusal ([string]$vp.why)) }'; to = ''; what = 'the resolver''s refusal on a policy that is not ok' },
    @{ id = 'P3'; fn = 'Resolve-HeadBackendText'; from = '(mock PLC, no machine)''; t13 = $null; plc = $plc; valve_policy = [string]$vp.name; endpoint = $ep }'; to = '(mock PLC, no machine)''; t13 = $null; plc = $plc; endpoint = $ep }'; what = 'the policy name in the plc-sim result' },
    @{ id = 'P3b'; fn = 'Resolve-HeadBackendText'; from = '(bench session, no machine)''; t13 = $null; plc = $plc; valve_policy = [string]$vp.name; endpoint = $ep }'; to = '(bench session, no machine)''; t13 = $null; plc = $plc; endpoint = $ep }'; what = 'the policy name in the plc-bench result' },
    @{ id = 'P4'; fn = 'Get-HeadPlcValvePolicy'; from = 'if ($name -ceq ''drop'') {'; to = 'if ($false) {'; what = 'the gate rule for drop' },
    @{ id = 'P5'; fn = 'Get-HeadPlcValvePolicy'; from = 'if (-not (Test-HeadOrdinalEq $recorded $script:HeadPlcGateRecorded)) {'; to = 'if ($false) {'; what = 'the comparison of G3 with the string pass' },
    @{ id = 'P6'; fn = 'Get-HeadPlcValvePolicy'; from = '$canon = Get-HeadOrdinalMember $raw @(''hold'', ''drop'')'; to = '$canon = Get-HeadOrdinalMember ([string]$raw).ToLowerInvariant() @(''hold'', ''drop'')'; what = 'the case-sensitive test for hold and drop' },
    @{ id = 'P7'; fn = 'Get-HeadPlcValvePolicy'; from = '$canon = Get-HeadOrdinalMember $raw @(''hold'', ''drop'')'; to = '$canon = Get-HeadOrdinalMember $raw @(''hold'', ''drop'', ''keep'')'; what = 'the list of accepted words (a third accepted)' },
    @{ id = 'P8'; fn = 'Get-HeadOrdinalMember'; from = 'if (-not ($text -is [string])) { return $null }'; to = ''; what = 'the test that the value is a string' },
    @{ id = 'P9'; fn = 'Test-HeadOrdinalEq'; from = 'if (-not ($a -is [string])) { return $false }'; to = ''; what = 'the test that the G3 record is a string' },
    @{ id = 'P10'; fn = 'Get-HeadPlcValvePolicy'; from = 'if (-not ($plc -is [System.Management.Automation.PSCustomObject])) {'; to = 'if ($false) {'; what = 'the test that the plc block is an object' },
    @{ id = 'P11'; fn = 'Get-HeadPlcValvePolicy'; from = '$name = ''hold'''; to = '$name = ''drop'''; what = 'the default (an absent key means hold)' },
    @{ id = 'P12'; fn = 'Get-HeadPlcValvePolicy'; from = 'return @{ ok = $true; name = $name; code = $code; why = '''' }'; to = 'return @{ ok = $true; name = $name; code = 1 - $code; why = '''' }'; what = 'the register code of the policy (hold and drop swapped)' },
    @{ id = 'P13'; fn = 'Resolve-HeadBackendText'; from = 'if ($backend -ceq ''vendor-udp'') {'; to = 'if ($false) {'; what = 'the early return for vendor-udp (vendor-udp would reach the gate and the key)' },
    @{ id = 'P14'; fn = 'Resolve-HeadBackend'; from = '$script:headPlcValvePolicy = [string]$res.valve_policy'; to = '$script:headPlcValvePolicy = ''hold'''; what = 'the name Resolve-HeadBackend keeps (always hold)' },
    @{ id = 'P15'; fn = 'Resolve-HeadBackend'; from = '$script:headPlcValvePolicy = '''''; to = ''; what = 'the clearing of the kept name for a refused or vendor result' },
    @{ id = 'P16'; fn = 'Resolve-HeadBackend'; from = 'if (($res.backend -ceq ''plc-sim'') -or ($res.backend -ceq ''plc-bench'')) { $script:headPlcValvePolicy ='; to = 'if ($true) { $script:headPlcValvePolicy ='; what = 'the backend test on the kept name (a refused result would keep one)' }
)
$vpKilled = 0
$vpTotal = 0
foreach ($m in $vpMutants) {
    $orig = Get-VpFnText $m.fn
    $cnt = ([regex]::Matches($orig, [regex]::Escape($m.from))).Count
    if ($cnt -ne 1) {
        'FAIL invalid ' + $m.id + ': its text occurs ' + $cnt + ' times in ' + $m.fn
        $fails++
        continue
    }
    $vpTotal++
    $mut = $orig.Replace($m.from, $m.to)
    $status = 'survived'
    try {
        . ([scriptblock]::Create($mut))
        $script:vpVerbose = $false
        [void](Test-VpBehaviour)
        $script:vpVerbose = $true
        if ($script:vpFails -gt 0) { $status = 'killed' }
    }
    catch {
        $script:vpVerbose = $true
        $status = 'error'
    }
    . ([scriptblock]::Create($orig))
    if ($status -ceq 'killed') {
        $vpKilled++
        'PASS killed ' + $m.id + ': ' + $m.what
    } else {
        'FAIL ' + $status + ' ' + $m.id + ': ' + $m.what
        $fails++
    }
}
$script:vpVerbose = $false
[void](Test-VpBehaviour)
$vpRestore = $script:vpFails
$script:vpVerbose = $true
Check ($vpRestore -eq 0) ('(11) after the policy mutants the originals hold again (' + $vpRestore + ' failing check(s))')
'policy mutants: ' + $vpKilled + ' killed of ' + $vpTotal
try { if (Test-Path -LiteralPath $vpTmp) { Remove-Item -LiteralPath $vpTmp -Recurse -Force } } catch { }
$script:headPlcValvePolicy = ''

# ============ (12) the shared samples of head-backend.json (regression review rank 23, vendor-04) ============
# docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: server". scripts/fixtures/head_backend_samples.json is a table of sample files that this section and
# head-plc/host/test_head_camera_lamp.py both read, so that the server's reading of head-backend.json and camera_service.py's cannot drift apart unseen. A row is the bytes of a file
# and whether the server resolves it to vendor-udp. This section writes each row to a temporary file and resolves it with the server's own Resolve-HeadBackend, with no gate
# and no residuals file (so a PLC mode resolves to refused, and no network watcher starts); a file that cannot be read throws, and the caller of Resolve-HeadBackend latches that
# as refused, so a throw counts as not vendor-udp here. The lamp helper must read vendor on exactly the rows that say so; a row the server refuses must never read vendor there.
# The table is verified under pwsh 7.4 only; Windows PowerShell 5.1 has a different JSON parser (an empty name, a duplicate name, a depth limit) and was not run. The rows decided by
# the text-level strict check (Test-HeadStrictObjectText: constants, control characters, number grammar, comments, white space) are the same on every PowerShell.
# Nothing here sends or opens a socket; the temporary folder is removed at the end.
$smPath = Join-Path $Root 'scripts/fixtures/head_backend_samples.json'
$smTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('hb-samples-' + [guid]::NewGuid().ToString('N'))
$smRows = @()
$smLoaded = $false
try {
    $smBytes = [System.IO.File]::ReadAllBytes($smPath)
    $smHigh = 0
    $smCr = 0
    foreach ($smB in $smBytes) { if ($smB -gt 127) { $smHigh++ }; if ($smB -eq 13) { $smCr++ } }
    Check (($smHigh -eq 0) -and ($smCr -eq 0)) ('(12) the table is plain ASCII with LF line ends (' + $smHigh + ' byte(s) above 127, ' + $smCr + ' CR), so every reader gets the same bytes')
    $smDoc = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($smPath, (New-Object System.Text.UTF8Encoding($false, $true))))
    $smRows = @($smDoc.samples)
    $smLoaded = (($smDoc.schema -eq 1) -and ($smRows.Count -gt 0))
} catch { 'FAIL (12) the table could not be read: ' + $_.Exception.Message; $fails++ }
Check $smLoaded '(12) scripts/fixtures/head_backend_samples.json is read: schema 1 and a list of samples'

function Get-SampleBytes($row) {
    $hexProp = Get-ExactProperty $row 'hex'
    if ($null -ne $hexProp) {
        $h = [string]$hexProp.Value
        $b = New-Object byte[] ([int]($h.Length / 2))
        for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring(2 * $i, 2), 16) }
        return ,$b
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes([string](Get-ExactProperty $row 'text').Value)
    return ,$bytes
}
# Whether the server resolves the row's file to vendor-udp.
function Get-SampleVerdict($row) {
    $hb = Join-Path $smTmp 'head-backend.json'
    [System.IO.File]::WriteAllBytes($hb, [byte[]](Get-SampleBytes $row))
    try {
        $res = Resolve-HeadBackend $hb (Join-Path $smTmp 'no-gate.json') (Join-Path $smTmp 'no-residuals.md') '10.254.0.11' '10.254.1.116' '10.254.2.116'
        return ([string]$res.backend -ceq 'vendor-udp')
    } catch { return $false }
}
function Get-SampleMismatches {
    $bad = New-Object System.Collections.ArrayList
    foreach ($row in $smRows) {
        $want = [bool](Get-ExactProperty $row 'vendor').Value
        if ((Get-SampleVerdict $row) -ne $want) { [void]$bad.Add([string](Get-ExactProperty $row 'name').Value) }
    }
    return $bad.ToArray()
}

if ($smLoaded) {
    [void][System.IO.Directory]::CreateDirectory($smTmp)
    $smNames = @($smRows | ForEach-Object { [string](Get-ExactProperty $_ 'name').Value })
    $smShape = $true
    foreach ($row in $smRows) {
        $hasText = ($null -ne (Get-ExactProperty $row 'text'))
        $hasHex = ($null -ne (Get-ExactProperty $row 'hex'))
        $vendorProp = Get-ExactProperty $row 'vendor'
        if (($hasText -eq $hasHex) -or ($null -eq $vendorProp) -or (-not ($vendorProp.Value -is [bool])) -or ($null -eq (Get-ExactProperty $row 'name'))) { $smShape = $false }
    }
    Check $smShape '(12) every sample has a name, a boolean vendor and exactly one of text and hex'
    Check ((@($smNames | Sort-Object -Unique).Count -eq $smNames.Count) -and (@($smNames | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique).Count -eq $smNames.Count)) '(12) the names are unique, also without case'
    $smVendorCount = @($smRows | Where-Object { [bool](Get-ExactProperty $_ 'vendor').Value }).Count
    Check (($smRows.Count -ge 100) -and ($smVendorCount -ge 20) -and (($smRows.Count - $smVendorCount) -ge 60)) ('(12) the table is not thin: ' + $smRows.Count + ' samples, ' + $smVendorCount + ' of them vendor-udp')

    $smBad = @(Get-SampleMismatches)
    Check ($smBad.Count -eq 0) ('(12) the server resolves every sample as the table says (vendor-udp or not)' + $(if ($smBad.Count -gt 0) { ': ' + ($smBad -join '; ') } else { '' }))
    foreach ($smName in @('NaN as a value in link', 'Infinity as a value in link', '-Infinity as a value in link', 'a raw tab in a string', 'an empty name in link')) {
        $smRow = @($smRows | Where-Object { [string](Get-ExactProperty $_ 'name').Value -ceq $smName })
        Check (($smRow.Count -eq 1) -and ((Get-SampleVerdict $smRow[0]) -eq $false) -and ([bool](Get-ExactProperty $smRow[0] 'vendor').Value -eq $false)) ('(12) rank 23: the server refuses "' + $smName + '", and the table says so')
    }

    # Nesting: the server's ConvertFrom-Json has a default depth of 1024 (pwsh 7: 1024 levels resolve, 1025 are refused). Windows PowerShell 5.1 has another limit that was not verified,
    # so this runs under pwsh 7 and later only, and it is not in the table. camera_service.py refuses a text nested deeper than 1024 (the lamp test checks its side).
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        foreach ($smDepth in @(@(20, $true), @(1024, $true), @(1025, $false), @(2000, $false))) {
            $smText = '{"schema":1,"head":{"backend":"vendor-udp"},"link":' + ('[' * ($smDepth[0] - 1)) + (']' * ($smDepth[0] - 1)) + '}'
            $smDeep = [pscustomobject]@{ name = ('depth ' + $smDepth[0]); vendor = $smDepth[1]; text = $smText }
            Check ((Get-SampleVerdict $smDeep) -eq $smDepth[1]) ('(12) rank 23: a file nested ' + $smDepth[0] + ' levels deep resolves to vendor-udp: ' + $smDepth[1] + ' (the server''s depth limit is 1024)')
        }
    } else { '  (12) the nesting rows are not run under Windows PowerShell 5.1: its depth limit is not verified' }

    # The suites read one file: each names it, so that none of them can go back to a list of its own (the third is scripts/test_head_plc_lamp.ps1).
    $smPy = [System.IO.File]::ReadAllText((Join-Path $Root 'head-plc/host/test_head_camera_lamp.py'), (New-Object System.Text.UTF8Encoding($false, $true)))
    Check ($smPy.Contains('head_backend_samples.json')) '(12) rank 23: head-plc/host/test_head_camera_lamp.py reads the same table'
    $smSelf = [System.IO.File]::ReadAllText($PSCommandPath)
    Check ($smSelf.Contains('head_backend_samples.json')) '(12) rank 23: this test reads the table'
    # Re-review of fix chain 2, group server (report item 5): test-leds.ps1's Get-LedHeadSkipReason is a third reader of the table, tested by scripts/test_head_plc_lamp.ps1.
    $smLamp = [System.IO.File]::ReadAllText((Join-Path $Root 'scripts/test_head_plc_lamp.ps1'), (New-Object System.Text.UTF8Encoding($false, $true)))
    Check ($smLamp.Contains('head_backend_samples.json')) '(12) re-review item 5: scripts/test_head_plc_lamp.ps1 (test-leds.ps1''s Get-LedHeadSkipReason, the third reader) reads the same table'

    # Mutants of the server's reading: each puts one check of it back to the lenient reading, and the table must catch it.
    $smMutants = @(
        @{ id = 'T1'; fn = 'Test-HeadStrictObjectText'; from = "{ return 'it holds a bare word that is not true, false or null' }"; to = '{ }'; what = 'the strict check lets a bare word through (NaN, Infinity)' },
        @{ id = 'T2'; fn = 'Test-HeadStrictObjectText'; from = "            if (`$code -lt 32) { return 'a string holds a raw control character (JSON requires it escaped)' }"; to = '            $null = 0'; what = 'a raw control character inside a string' },
        @{ id = 'T3'; fn = 'Test-HeadStrictObjectText'; from = "                return 'it holds a number that is not in the JSON number grammar'"; to = '                $null = 0'; what = 'the number grammar' },
        @{ id = 'T4'; fn = 'Read-HeadBackendRequest'; from = 'if (-not (Test-HeadOrdinalIn $k $script:HeadBackendTopKeys)) {'; to = 'if ($false) {'; what = 'the unknown top-level key check' },
        @{ id = 'T5'; fn = 'Read-HeadBackendRequest'; from = '-or ($schema -ne 1)) {'; to = '-or $false) {'; what = 'the schema must be 1' },
        @{ id = 'T6'; fn = 'Read-HeadBackendRequest'; from = '$mode = Get-HeadOrdinalMember $backend $script:HeadBackendModes'; to = '$mode = Get-HeadOrdinalMember ([string]$backend).ToLowerInvariant() $script:HeadBackendModes'; what = 'the case-sensitive comparison of the backend name' },
        @{ id = 'T7'; fn = 'Read-HeadBackendRequest'; from = "if (`$strict -ne '') {"; to = 'if ($false) {'; what = 'the strict check is not applied to the text' }
    )
    $smKilled = 0
    $smTotal = 0
    foreach ($m in $smMutants) {
        $orig = Get-VpFnText $m.fn
        $cnt = ([regex]::Matches($orig, [regex]::Escape($m.from))).Count
        if ($cnt -ne 1) {
            'FAIL invalid ' + $m.id + ': its text occurs ' + $cnt + ' times in ' + $m.fn
            $fails++
            continue
        }
        $smTotal++
        $mut = $orig.Replace($m.from, $m.to)
        $status = 'survived'
        try {
            . ([scriptblock]::Create($mut))
            if (@(Get-SampleMismatches).Count -gt 0) { $status = 'killed' }
        } catch { $status = 'error' }
        . ([scriptblock]::Create($orig))
        if ($status -ceq 'killed') { $smKilled++; 'PASS killed ' + $m.id + ': ' + $m.what }
        else { 'FAIL ' + $status + ' ' + $m.id + ': ' + $m.what; $fails++ }
    }
    'sample mutants: ' + $smKilled + ' killed of ' + $smTotal
    Check (@(Get-SampleMismatches).Count -eq 0) '(12) after the sample mutants the originals hold again (the table still matches the server)'
}
try { if (Test-Path -LiteralPath $smTmp) { Remove-Item -LiteralPath $smTmp -Recurse -Force } } catch { }

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
