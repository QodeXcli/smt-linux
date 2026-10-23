# scripts/lib/load_server.ps1 - the shared loader of the tests that need the server's own code (production-cycle plan step 17).
#
# webui-server.ps1 is a script that starts a listener when it runs, so a test cannot dot-source it. The tests parse it instead, and
# take the text of the top-level functions and assignments they need - the REAL code, not a copy. Step 17 split the server's code
# over two files: webui-server.ps1 and cycle.ps1 (dot-sourced by the server). This loader opens both with the same parser, and a
# test asks for a function or a variable by name without caring which file it is in.
#
#   . (Join-Path $PSScriptRoot 'lib/load_server.ps1')
#   $srv = Open-ServerSource                                   # both files, from the folder above scripts/
#   . ([scriptblock]::Create((Get-ServerFunctionText $srv)))   # every top-level function of both files, defined in THIS scope
#   . ([scriptblock]::Create((Get-ServerAssignText $srv @('cal', 'headCfg', 'zTimingCfg'))))   # the named top-level assignments
#
# The dot-source is the caller's, on purpose: a function defined inside this file's functions would exist only inside them.
# Every function the server defines does no I/O when it is DEFINED (the rule of plan section 4), so defining all of them is safe.
# Existing tests keep their own extraction of webui-server.ps1 alone: nothing in that text calls cycle.ps1 except behind a
# Get-Command guard, so they run unchanged; a test that goes through a route that calls the validator loads cycle.ps1 with this.
#
# WARNING None of this is a safety function. The standing residuals are unchanged: a single-channel E-stop that needs a person; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.

# Captured here, at the top level of the file, where $PSScriptRoot is the folder of this file whatever scope calls the functions below.
$script:SrvLoaderDir = $PSScriptRoot
$script:SrvFuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$script:SrvAssignAst = [System.Management.Automation.Language.AssignmentStatementAst]

# Parses one file. Returns @{ path; text; top (the top-level statements); errors (parse errors, an empty list when it is clean) }.
function Read-ServerFile([string]$Path) {
    $full = (Resolve-Path -LiteralPath $Path).Path
    $text = [System.IO.File]::ReadAllText($full, [System.Text.Encoding]::UTF8)
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errs)
    return @{ path = $full; text = $text; top = @($ast.EndBlock.Statements); errors = @($errs) }
}

# Opens webui-server.ps1 and cycle.ps1. $Root is the folder that holds them (default: the folder above scripts/); either path can
# be given on its own, to test a copy.
function Open-ServerSource([string]$Root = "", [string]$ServerPath = "", [string]$CyclePath = "") {
    if ($Root -eq "") { $Root = Join-Path $script:SrvLoaderDir "../.." }
    if ($ServerPath -eq "") { $ServerPath = Join-Path $Root "webui-server.ps1" }
    if ($CyclePath -eq "") { $CyclePath = Join-Path $Root "cycle.ps1" }
    return @{ server = (Read-ServerFile $ServerPath); cycle = (Read-ServerFile $CyclePath) }
}

# The top-level function definitions of both files: name -> @{ file; ast }. A name defined twice (in one file or in both) is an
# error, because a dot-source would silently keep the later one.
function Get-ServerFunctionAsts($Srv) {
    $map = @{}
    foreach ($which in @('server', 'cycle')) {
        foreach ($st in $Srv[$which].top) {
            if ($st -isnot $script:SrvFuncAst) { continue }
            if ($map.ContainsKey($st.Name)) { throw ("function " + $st.Name + " is defined at the top level of both " + $map[$st.Name].file + " and " + $which) }
            $map[$st.Name] = @{ file = $which; ast = $st }
        }
    }
    return $map
}

# The text of the named top-level functions (every one when no name is given), in the order of the files (the server's, then
# cycle.ps1's). A name that is not found is an error.
function Get-ServerFunctionText($Srv, [string[]]$Names = @()) {
    $map = Get-ServerFunctionAsts $Srv
    $out = New-Object System.Collections.ArrayList
    if ($Names.Count -eq 0) {
        foreach ($which in @('server', 'cycle')) {
            foreach ($st in $Srv[$which].top) { if ($st -is $script:SrvFuncAst) { [void]$out.Add($st.Extent.Text) } }
        }
    } else {
        foreach ($n in $Names) {
            if (-not $map.ContainsKey($n)) { throw ("function " + $n + " is not at the top level of webui-server.ps1 or cycle.ps1") }
            [void]$out.Add($map[$n].ast.Extent.Text)
        }
    }
    return ($out -join "`n`n")
}

# The text of the named top-level assignments ($name = ...) of webui-server.ps1, in the order asked. A name assigned other than
# once is an error: it would be ambiguous which one is wanted.
function Get-ServerAssignText($Srv, [string[]]$Names) {
    $out = New-Object System.Collections.ArrayList
    foreach ($n in $Names) {
        $hit = @($Srv.server.top | Where-Object { $_ -is $script:SrvAssignAst -and $_.Left.VariablePath -and $_.Left.VariablePath.UserPath -eq $n })
        if ($hit.Count -ne 1) { throw ("variable " + $n + " is assigned " + $hit.Count + " times at the top level of webui-server.ps1") }
        [void]$out.Add($hit[0].Extent.Text)
    }
    return ($out -join "`n")
}

# The names of the functions in one file, for a test that asserts what a file defines.
function Get-ServerFunctionNames($Srv, [string]$Which) {
    return @($Srv[$Which].top | Where-Object { $_ -is $script:SrvFuncAst } | ForEach-Object { $_.Name })
}

# The top-level statements of one file that are NOT function definitions: what running the file would do besides defining
# functions. A test of cycle.ps1 asserts this is empty (functions only).
function Get-ServerNonFunctionStatements($Srv, [string]$Which) {
    return @($Srv[$Which].top | Where-Object { $_ -isnot $script:SrvFuncAst })
}
