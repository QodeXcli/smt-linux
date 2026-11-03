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
# and the markers. Step S3 extends it with everything docs/HEAD-BACKEND.md section 9.3 lists for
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

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
