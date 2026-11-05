# A language-level check for the C# here-strings this project compiles with Add-Type (combined review fix, report item r1-72, docs/SAFETY-RESIDUALS.md, 2026-11-05,
# "combined review fixes: tests"). Dot-source it:  . (Join-Path $PSScriptRoot 'lib/csharp5.ps1')
#
# Why: Windows PowerShell 5.1 compiles Add-Type sources with the .NET Framework's csc at C# 5, and treats warnings as errors. The tests ran Add-Type under pwsh 7, whose
# compiler is Roslyn at the latest language version, so a C# 6 feature (an auto-property initialiser, an exception filter, a string interpolation) compiled in CI and would
# fail on the machine PC, where the stop leg then does not start. A list of substrings catches some of them; this parses the source with Roslyn at C# 5 and compiles it.
#
# Get-CSharp5Check returns @{ skipped; why; problems }. problems is a list of strings: every parse or compile diagnostic of severity warning or error. skipped is true only
# on Windows PowerShell (Desktop edition), which ships no Roslyn: there Add-Type is itself the C# 5 compiler, and the tests' own Add-Type check is the check. On PowerShell 7
# (Core edition) a missing Roslyn is a problem, never a skip. It sends nothing and opens no socket. Not a safety function.

function Get-CSharp5Check([string]$source) {
    $out = @{ skipped = $false; why = ''; problems = @() }
    if ([string]$PSVersionTable.PSEdition -cne 'Core') {
        $out.skipped = $true
        $out.why = 'Windows PowerShell has no Roslyn; its Add-Type is the C# 5 compiler, so the test''s own Add-Type check is the check there'
        return $out
    }
    $problems = New-Object System.Collections.ArrayList
    try {
        if ($null -eq ('Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree' -as [type])) {
            Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.dll')
            Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.CSharp.dll')
        }
        $parseOptions = [Microsoft.CodeAnalysis.CSharp.CSharpParseOptions]::Default.WithLanguageVersion([Microsoft.CodeAnalysis.CSharp.LanguageVersion]::CSharp5)
        $tree = [Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree]::ParseText($source, $parseOptions)
        $refs = New-Object 'System.Collections.Generic.List[Microsoft.CodeAnalysis.MetadataReference]'
        $platform = [string][System.AppContext]::GetData('TRUSTED_PLATFORM_ASSEMBLIES')
        foreach ($path in $platform.Split([System.IO.Path]::PathSeparator)) {
            if ($path -match '\.dll$') {
                try { $refs.Add([Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile($path)) } catch { }
            }
        }
        $trees = New-Object 'System.Collections.Generic.List[Microsoft.CodeAnalysis.SyntaxTree]'
        $trees.Add($tree)
        $options = New-Object Microsoft.CodeAnalysis.CSharp.CSharpCompilationOptions -ArgumentList ([Microsoft.CodeAnalysis.OutputKind]::DynamicallyLinkedLibrary)
        $comp = [Microsoft.CodeAnalysis.CSharp.CSharpCompilation]::Create('csharp5check', $trees, $refs, $options)
        foreach ($d in @($comp.GetDiagnostics())) {
            if ([int]$d.Severity -ge [int][Microsoft.CodeAnalysis.DiagnosticSeverity]::Warning) { [void]$problems.Add($d.ToString()) }
        }
        if ($refs.Count -lt 10) { [void]$problems.Add('fewer than 10 reference assemblies were found, so the compile check proves nothing') }
    } catch {
        [void]$problems.Add('the Roslyn check could not run: ' + $_.Exception.Message)
    }
    $out.problems = @($problems)
    return $out
}

# The C# source of a double-quoted or single-quoted here-string that a script assigns to a variable, read from the script's syntax tree without running the script. The
# variable name is given with its scope as the script writes it ('$csharp', '$script:HeadNetWatchSource'). Returns the text, or $null when it is not found exactly once or
# is not a constant string. Only constant strings are returned: a here-string that interpolates a variable is not a constant, and is not C# the tests can judge.
function Get-ScriptHereStringSource([string]$scriptPath, [string]$variableText) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
    $hits = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($a.Left.Extent.Text -ceq $variableText) }, $true))
    if ($hits.Count -ne 1) { return $null }
    $rhs = $hits[0].Right
    $consts = @($rhs.FindAll({ param($a) $a -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))
    if ($consts.Count -ne 1) { return $null }
    return [string]$consts[0].Value
}
