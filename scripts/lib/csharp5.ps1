# A language-level check for the C# here-strings this project compiles with Add-Type (combined review fix, report item r1-72, docs/SAFETY-RESIDUALS.md, 2026-11-05,
# "combined review fixes: tests"). Dot-source it:  . (Join-Path $PSScriptRoot 'lib/csharp5.ps1')
#
# Why: Windows PowerShell 5.1 compiles Add-Type sources with the .NET Framework's csc at C# 5, and treats warnings as errors. The tests ran Add-Type under pwsh 7, whose
# compiler is Roslyn at the latest language version, so a C# 6 feature (an auto-property initialiser, an exception filter, a string interpolation) compiled in CI and would
# fail on the machine PC, where the stop leg then does not start. A list of substrings catches some of them; this parses the source with Roslyn at C# 5 and compiles it.
#
# Regression review rank 34 (tests-05, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): the language level is C# 5, but the compile is against the reference assemblies of the
# PowerShell that runs it (TRUSTED_PLATFORM_ASSEMBLIES: .NET 8 under pwsh 7). The machine PC's Add-Type compiles against the .NET Framework 4.x, which lacks APIs that .NET 8 has
# (string.Contains(char), Dictionary.TryAdd, Queue.TryDequeue, Span<T> ...): they compile here and fail there, and the stop leg then does not start. The .NET Framework 4.8 or netstandard2.0
# reference assemblies are not on a machine without a download, so they are NOT compiled against. What is checked instead is a DENYLIST (below, $script:CSharp5ApiDenylist): the symbol of every
# name, call and construction in the source is resolved with Roslyn's semantic model, and one whose display form matches a rule is a problem ("not in the .NET Framework 4.x"). API
# availability is checked ONLY for what that list names; a Framework-missing API that is not on it still passes, and Windows PowerShell 5.1's own Add-Type is the only complete check.
#
# Get-CSharp5Check returns @{ skipped; why; problems }. problems is a list of strings: every parse or compile diagnostic of severity warning or error, then every API the denylist names. skipped is true only
# on Windows PowerShell (Desktop edition), which ships no Roslyn: there Add-Type is itself the C# 5 compiler, and the tests' own Add-Type check is the check. On PowerShell 7
# (Core edition) a missing Roslyn is a problem, never a skip. It sends nothing and opens no socket. Not a safety function.

# The APIs of .NET Core / .NET 5+ that the .NET Framework 4.x (4.8 included) does not have, as rules on the symbol's display form with nullable annotations (?) taken out. why says since when.
# A rule is a regular expression, anchored. A rule with minArgs is applied only to an invocation with at least that many arguments (a call that binds to a different overload on the Framework is not
# reported). Not complete, and not meant to be: see the header.
$script:CSharp5ApiDenylist = @(
    @{ pat = '^string\.(Contains|StartsWith|EndsWith)\(char(, [^)]*)?\)$'; why = 'string.Contains/StartsWith/EndsWith(char) is .NET Core 2.0 and later' },
    @{ pat = '^string\.Contains\(string, System\.StringComparison\)$'; why = 'string.Contains(string, StringComparison) is .NET Core 2.1 and later' },
    @{ pat = '^string\.Split\(string, '; why = 'string.Split(string, ...) is .NET Core 2.0 and later (the Framework has the char[] and string[] forms, and Split(new string[] { s }, options))' },
    @{ pat = '^string\.Split\(char, '; minArgs = 2; why = 'string.Split(char, options) and Split(char, count, options) are .NET Core 2.0 and later (Split(c) alone binds to the Framework''s Split(params char[]) and is fine, so only a call with two arguments or more is reported)' },
    @{ pat = '^string\.Join(<.*>)?\(char, '; why = 'string.Join(char, ...) is .NET Core 2.0 and later' },
    @{ pat = '^string\.Replace\(string, string, System\.StringComparison\)$'; why = 'string.Replace with a StringComparison is .NET Core 2.0 and later' },
    @{ pat = '^string\.(IndexOf|LastIndexOf)\(char, System\.StringComparison\)$'; why = 'string.IndexOf(char, StringComparison) is .NET Core 2.0 and later' },
    @{ pat = '^System\.Collections\.Generic\.Dictionary<.*>\.(TryAdd\(|Remove\(.*, out )'; why = 'Dictionary.TryAdd and Dictionary.Remove(key, out value) are .NET Core 2.0 and later' },
    @{ pat = '^System\.Collections\.Generic\.CollectionExtensions\.'; why = 'CollectionExtensions (GetValueOrDefault, TryAdd, Remove) is .NET Core 2.0 and later' },
    @{ pat = '^System\.Collections\.Generic\.(Queue|Stack)<.*>\.(TryDequeue|TryPeek|TryPop)\('; why = 'Queue/Stack TryDequeue, TryPeek and TryPop are .NET Core 2.0 and later' },
    @{ pat = '^System\.(Math\.Clamp|MathF\.)'; why = 'Math.Clamp and MathF are .NET Core 2.0 and later' },
    @{ pat = '^System\.(Span|ReadOnlySpan|Memory|ReadOnlyMemory)<'; why = 'Span<T>, ReadOnlySpan<T>, Memory<T> and ReadOnlyMemory<T> are not in the .NET Framework 4.x base classes' },
    @{ pat = '^System\.(Range|Index|HashCode|Half)$'; why = 'System.Range, System.Index, System.HashCode and System.Half are .NET Core 3.0 and later' },
    @{ pat = '^System\.Environment\.ProcessId$'; why = 'Environment.ProcessId is .NET 5 and later' },
    @{ pat = '^System\.Random\.Shared$'; why = 'Random.Shared is .NET 6 and later' },
    @{ pat = '^System\.Diagnostics\.Stopwatch\.GetElapsedTime\('; why = 'Stopwatch.GetElapsedTime is .NET 7 and later' },
    @{ pat = '^System\.Convert\.(ToHexString|FromHexString)\('; why = 'Convert.ToHexString and FromHexString are .NET 5 and later' },
    @{ pat = '^System\.IO\.Path\.(Join|TrimEndingDirectorySeparator)\('; why = 'Path.Join and Path.TrimEndingDirectorySeparator are .NET Core 2.1 and later' },
    @{ pat = '^System\.(Buffers|Text\.Json|Threading\.Channels|Numerics\.BitOperations)'; why = 'System.Buffers, System.Text.Json, System.Threading.Channels and BitOperations are not in the .NET Framework 4.x base classes' }
)

# The denylist applied to a syntax tree and its compilation: the display form of the symbol of every invocation, construction, member access and name. Returns problem strings.
function Get-CSharp5ApiProblems($tree, $comp) {
    $found = New-Object System.Collections.ArrayList
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $model = $comp.GetSemanticModel($tree)
    $wanted = @('InvocationExpression', 'ObjectCreationExpression', 'SimpleMemberAccessExpression', 'IdentifierName', 'GenericName')
    foreach ($n in $tree.GetRoot().DescendantNodes()) {
        if ($wanted -cnotcontains [string]$n.Kind()) { continue }
        $sym = $null
        try { $sym = [Microsoft.CodeAnalysis.CSharp.CSharpExtensions]::GetSymbolInfo($model, $n).Symbol } catch { $sym = $null }
        if ($null -eq $sym) { continue }
        # An extension method called as d.GetValueOrDefault(1) is a reduced form whose display is the receiver's; the rules name the static form, so the symbol it was reduced from is judged.
        $target = $sym
        try { if ($null -ne $sym.ReducedFrom) { $target = $sym.ReducedFrom } } catch { $target = $sym }
        $disp = ([string]$target.ToString()) -replace '\?', ''
        foreach ($rule in $script:CSharp5ApiDenylist) {
            if ($disp -cmatch [string]$rule.pat) {
                if ($rule.ContainsKey('minArgs')) {
                    # Judged on the invocation only: its argument count says which overload the Framework would bind.
                    if (([string]$n.Kind() -cne 'InvocationExpression') -or ($n.ArgumentList.Arguments.Count -lt [int]$rule.minArgs)) { break }
                }
                if ($seen.Add($disp)) {
                    $line = $n.GetLocation().GetLineSpan().StartLinePosition.Line + 1
                    [void]$found.Add('API not in the .NET Framework 4.x: ' + $disp + ' (' + [string]$rule.why + ') at line ' + $line)
                }
                break
            }
        }
    }
    return @($found)
}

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
        foreach ($ap in @(Get-CSharp5ApiProblems $tree $comp)) { [void]$problems.Add([string]$ap) }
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
