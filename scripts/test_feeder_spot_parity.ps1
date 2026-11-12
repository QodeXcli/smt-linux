# Offline test of the server's side of the «two feeders on one spot» rule (H1, 2026-11-12): the run check's WARNING feeder_spot_shared and the one number and the one
# comparison it stands on, held equal to the page's.
#
#   node: scripts/test_feeder_spot_page.mjs runs the page's twin, fbkSpotHeldBy (the FBK PURE block of webui/index.html), against the SAME table.
#   this file: the server's twin, Get-RunSpotHeldBy (cycle.ps1: Get-RunSpotNear over Get-RunSpotComparable, the two halves the run check itself uses), against
#   scripts/fixtures/feeder_spot_cases.json, and the tolerance's two homes:
#
#   (1)  the number: Get-RunSpotTolMm is the fixture's tolerance_mm AND the page's FBK_SPOT_TOL_MM (read from the page's text), so changing one without the
#        other fails here and in the page test;
#   (2)  the table: every case, to 1e-9 mm on the distance, in the order the table says (nearest first, then by number); the table covers what it must (the
#        boundary on both sides, every frame verdict, no datum, a record with half a position, a key that is not a number);
#   (3)  one comparison: the twin asks Get-DatumFrameVerdict for the frame (no copy of its rules, and no hand comparison of two datum ids), and Test-RunNumber
#        for a number; the run check asks the twin's two halves, the one tolerance function (as an assignment, not a number written beside it - comments do not count),
#        and the one «taught» rule (Test-FeederTaught); it asks the frame ONCE per feeder (Get-RunSpotComparable) and never once per pair, and it looks up neighbours
#        only for feeders that are themselves in the frame in force (H1 fix round: a stale feeder with the lower number used to raise the warning);
#   (4)  it is pure: no read, no write, no send, no clock in the function's text.
#
# WARNING None of this is a safety function. A green run says the two comparisons give one answer for the cases of the table; it says nothing about where a pocket
# is. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock;
# no controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing; and no software stop is proven to reach the head board's Z lifts (the effect of 106r is unproven). Not verified here: Windows PowerShell 5.1.
#
#   pwsh -NoProfile -File scripts/test_feeder_spot_parity.ps1
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
Check ($srv.server.errors.Count -eq 0 -and $srv.cycle.errors.Count -eq 0) "(0) both server files parse"
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Get-RunSpotHeldBy', 'Get-RunSpotComparable', 'Get-RunSpotNear', 'Get-RunSpotTolMm', 'Get-DatumFrameVerdict', 'Test-DatumIdStable', 'Test-RunNumber', 'Test-FeederTaught', 'Get-FeederTaughtMissing', 'Test-FiniteNumber', 'Get-RunPlanCodes'))))

$fixPath = Join-Path $PSScriptRoot 'fixtures/feeder_spot_cases.json'
$fix = [System.IO.File]::ReadAllText($fixPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
$pagePath = Join-Path $Root 'webui/index.html'
$page = [System.IO.File]::ReadAllText($pagePath, [System.Text.Encoding]::UTF8)

# --- (1) the number ---------------------------------------------------------------------------------------------------
$tol = [double](Get-RunSpotTolMm)
Check ($fix.version -eq 1 -and [double]$fix.tolerance_mm -eq $tol -and $tol -gt 0) "(1) the server's tolerance (Get-RunSpotTolMm = $tol mm) is the fixture's tolerance_mm"
$m = [regex]::Match($page, 'const FBK_SPOT_TOL_MM = ([0-9]+(?:\.[0-9]+)?);')
Check ($m.Success -and [double]::Parse($m.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture) -eq $tol) ("(1) ... and the page's FBK_SPOT_TOL_MM (" + $m.Groups[1].Value + ") is the same number")
Check (([regex]::Matches($page, 'const FBK_SPOT_TOL_MM = ')).Count -eq 1) "(1) the page defines it once"
$tolFnText = Get-ServerFunctionText $srv @('Get-RunSpotTolMm')
Check ($tolFnText -match 'return 1\.0\s*\}' ) "(1) the server's number is a literal in one function, not computed from anything"
$cyHead = $srv.cycle.text.Substring(0, $srv.cycle.text.IndexOf('function Get-RunSpotTolMm', [System.StringComparison]::Ordinal))
$cyHead = $cyHead.Substring([Math]::Max(0, $cyHead.Length - 1400))
Check ($cyHead -match 'ONE NUMBER IN' -and $cyHead -match 'FBK_SPOT_TOL_MM' -and $cyHead -match 'feeder_spot_cases\.json' -and $cyHead -match 'never a measurement') "(1) its comment says where the other copy is, which table holds them equal, and that it is no measurement"

# --- (2) the table ----------------------------------------------------------------------------------------------------
function ConvertTo-Taught($obj) {
    $h = @{}
    foreach ($p in $obj.PSObject.Properties) {
        $t = $p.Value
        $h[[string]$p.Name] = @{ x = $t.x; y = $t.y; datum_id = $t.datum_id; datum_source = $t.datum_source }
    }
    return $h
}
$cases = @($fix.cases)
Check ($cases.Count -ge 20) ("(2) the table has " + $cases.Count + " cases")
$seenHow = @{}
$held = 0; $notHeld = 0
$badCases = New-Object System.Collections.ArrayList
foreach ($c in $cases) {
    $taught = ConvertTo-Taught $c.taught
    $got = @(Get-RunSpotHeldBy $taught ([string]$c.now_id) ([string]$c.now_source) ([double]$c.query.x) ([double]$c.query.y) ([int]$c.query.skip) $tol)
    $want = @($c.held_by)
    $same = ($got.Count -eq $want.Count)
    for ($i = 0; $same -and $i -lt $want.Count; $i++) {
        if ([int]$got[$i].feeder -ne [int]$want[$i].feeder -or [Math]::Abs([double]$got[$i].distance_mm - [double]$want[$i].distance_mm) -gt 1e-9) { $same = $false }
    }
    if (-not $same) { [void]$badCases.Add([string]$c.name) }
    if ($want.Count -gt 0) { $held++ } else { $notHeld++ }
    foreach ($p in $c.taught.PSObject.Properties) {
        $t = $p.Value
        $v = Get-DatumFrameVerdict ([string]$t.datum_id) ([string]$t.datum_source) ([string]$c.now_id) ([string]$c.now_source)
        $seenHow[[string]$v.how] = $true
    }
}
Check ($badCases.Count -eq 0) ("(2) every case of the table gives the table's answer, in its order (failed: " + ($badCases -join " | ") + ")")
Check ($held -ge 8 -and $notHeld -ge 8) "(2) the table holds both answers ($held with a neighbour, $notHeld with none)"
foreach ($how in @('same_id', 'same_unsigned', 'other_frame_changed', 'other_event', 'other_source', 'no_datum')) {
    Check ($seenHow.ContainsKey($how)) "(2) the table has a record whose frame verdict is $how"
}
function Find-Case([string]$like) { return @($cases | Where-Object { $_.name -like $like }) }
Check ((Find-Case "exactly on the tolerance*").Count -ge 2 -and (Find-Case "a micron past*").Count -eq 1 -and (Find-Case "a micron inside*").Count -eq 1) "(2) the boundary is in the table on both sides: exactly on it (along X and Y), a micron inside, a micron past"
Check ((Find-Case "a record with no X*").Count -eq 1 -and (Find-Case "a record with no Y*").Count -eq 1 -and (Find-Case "a feeder key that is not*").Count -eq 1) "(2) a record with half a position, and a key that is not a plain number, are in the table"
# The same answers in the other direction: the relation is symmetric, so feeder A holding B's spot is B holding A's.
$sym = $true
$symTaught = @{ '3' = @{ x = 200.0; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }; '5' = @{ x = 200.6; y = 40.3; datum_id = 'sh-0123456789'; datum_source = 'switch_home' } }
$ab = @(Get-RunSpotHeldBy $symTaught 'sh-0123456789' 'switch_home' 200.0 40.0 3 $tol)
$ba = @(Get-RunSpotHeldBy $symTaught 'sh-0123456789' 'switch_home' 200.6 40.3 5 $tol)
Check ($ab.Count -eq 1 -and $ba.Count -eq 1 -and [int]$ab[0].feeder -eq 5 -and [int]$ba[0].feeder -eq 3 -and [Math]::Abs([double]$ab[0].distance_mm - [double]$ba[0].distance_mm) -lt 1e-12) "(2) the relation is symmetric: 3 holds 5's spot and 5 holds 3's, at one distance"
# An input that is not a map of records never throws and finds nothing.
Check (@(Get-RunSpotHeldBy $null 'sh-0123456789' 'switch_home' 1.0 1.0 0 $tol).Count -eq 0 -and @(Get-RunSpotHeldBy @{} 'sh-0123456789' 'switch_home' 1.0 1.0 0 $tol).Count -eq 0) "(2) no map, or an empty one, finds nothing and never throws"
Check ((@(Get-RunSpotHeldBy @{ '3' = $null } 'sh-0123456789' 'switch_home' 1.0 1.0 0 $tol)).Count -eq 0) "(2) a null record in the map is skipped"
Check ((@(Get-RunSpotHeldBy @{ '3' = @{ x = '200'; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' } } 'sh-0123456789' 'switch_home' 200.0 40.0 0 $tol)).Count -eq 0) "(2) a coordinate that is a text is not a number and is skipped, as the page skips it"
# A coordinate that is not a finite number is skipped by both twins (the page: isFinite). JSON cannot carry them, so they are not in the table.
$nonFin = @{ '3' = @{ x = [double]::PositiveInfinity; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }; '4' = @{ x = 200.0; y = [double]::NaN; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }; '6' = @{ x = [double]::NegativeInfinity; y = [double]::NaN; datum_id = 'sh-0123456789'; datum_source = 'switch_home' } }
Check ((@(Get-RunSpotHeldBy $nonFin 'sh-0123456789' 'switch_home' 200.0 40.0 5 $tol)).Count -eq 0 -and (@(Get-RunSpotComparable $nonFin 'sh-0123456789' 'switch_home')).Count -eq 0) "(2) an infinite or NaN coordinate is not a number: skipped by both halves (the page skips it too)"
# THE TIE: two neighbours at the same distance come back lower number first WHATEVER order the map enumerates them in. An [ordered] map enumerates in the order its entries were
# added, so the higher number first here is a real test of the second sort key (a plain hashtable's order is not the insertion order, and the table's own tie case cannot tell).
$tieTaught = [ordered]@{ '9' = @{ x = 200.5; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }; '4' = @{ x = 200.0; y = 40.5; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }; '7' = @{ x = 199.5; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' } }
$tie = @(Get-RunSpotHeldBy $tieTaught 'sh-0123456789' 'switch_home' 200.0 40.0 5 $tol)
Check ($tie.Count -eq 3 -and [int]$tie[0].feeder -eq 4 -and [int]$tie[1].feeder -eq 7 -and [int]$tie[2].feeder -eq 9 -and [double]$tie[0].distance_mm -eq 0.5 -and [double]$tie[2].distance_mm -eq 0.5) "(2) three neighbours at one distance, entered 9, 4, 7: the answer is 4, 7, 9 (the lower number first, whatever order the map lists them in)"
# THE ANCHOR'S FRAME: the run check looks neighbours up only for feeders that are themselves in the frame in force, and Get-RunSpotComparable is what says which those are.
$mixed = @{
    '3' = @{ x = 200.0; y = 40.0; datum_id = 'D0'; datum_source = 'corner_manual' }
    '5' = @{ x = 200.5; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }
    '6' = @{ x = 300.0; y = 40.0; datum_id = 'sh-0123456789'; datum_source = 'switch_home' }
    '8' = @{ x = 400.0; y = 40.0; datum_id = 'sh-aaaaaaaaaa'; datum_source = 'switch_home' }
}
$cmp = @(Get-RunSpotComparable $mixed 'sh-0123456789' 'switch_home')
$cmpNums = @($cmp | ForEach-Object { [int]$_.feeder } | Sort-Object)
Check ($cmp.Count -eq 2 -and ($cmpNums -join ',') -eq '5,6' -and ($cmp | Where-Object { $_.feeder -isnot [int] }).Count -eq 0 -and ($cmp | Where-Object { $_.x -isnot [double] -or $_.y -isnot [double] }).Count -eq 0) "(2) Get-RunSpotComparable keeps exactly the feeders in the frame in force (5, 6: not 3 under a corner datum, not 8 under another home-switch signature), as [int] numbers and [double] coordinates"
Check (@(Get-RunSpotNear $cmp 200.0 40.0 0 $tol).Count -eq 1 -and [int](@(Get-RunSpotNear $cmp 200.0 40.0 0 $tol))[0].feeder -eq 5) "(2) ... and Get-RunSpotNear over them finds feeder 5 only (feeder 3, 0.5 mm away in ANOTHER frame, is never a neighbour)"
Check (@(Get-RunSpotComparable $mixed '' '').Count -eq 0 -and @(Get-RunSpotComparable $null 'sh-0123456789' 'switch_home').Count -eq 0 -and @(Get-RunSpotNear $null 1.0 1.0 0 $tol).Count -eq 0 -and @(Get-RunSpotNear @() 1.0 1.0 0 $tol).Count -eq 0) "(2) with no datum in force, no map, or nothing to look at, the answer is empty and nothing throws"

# --- (3) one comparison -----------------------------------------------------------------------------------------------
function Get-Code([string[]]$names) { return ((((Get-ServerFunctionText $srv $names) -split "\r?\n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n") }
$cmpCode = Get-Code @('Get-RunSpotComparable')
$nearCode = Get-Code @('Get-RunSpotNear')
$twinCode = Get-Code @('Get-RunSpotHeldBy')
$twin = Get-ServerFunctionText $srv @('Get-RunSpotHeldBy', 'Get-RunSpotComparable', 'Get-RunSpotNear')
Check ($cmpCode -match 'Get-DatumFrameVerdict' -and $cmpCode -match '\.same' -and $cmpCode -match 'Test-RunNumber') "(3) the twin asks Get-DatumFrameVerdict (its `same`) for the frame and Test-RunNumber for a number (Get-RunSpotComparable, once per feeder)"
Check ($cmpCode -notmatch "datum_id\s+-c?eq" -and $cmpCode -notmatch "sh-" -and $cmpCode -notmatch 'StartsWith') "(3) ... and holds no hand comparison of two datum ids and no copy of the stable-id prefix test"
$nearBody = $nearCode.Replace('function Get-RunSpotNear', 'function')
Check ($nearBody -notmatch 'Get-DatumFrameVerdict' -and $nearBody -notmatch 'Test-RunNumber' -and $nearBody -notmatch 'regex' -and $nearBody -notmatch '\b(Get|Test|Format|Add)-[A-Za-z]+' -and $nearBody -notmatch '\bNew-(?!Object)') "(3) Get-RunSpotNear is plain arithmetic on numbers already checked: it calls no function of the server per entry (that is what made 80 feeders cost a second)"
Check ($twinCode -match 'Get-RunSpotComparable' -and $twinCode -match 'Get-RunSpotNear') "(3) Get-RunSpotHeldBy is Get-RunSpotNear over Get-RunSpotComparable, nothing else"
$check = Get-ServerFunctionText $srv @('Test-RunPlanAgainst')
$checkCode = (($check -split "\r?\n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
Check ($checkCode -match "Add-RunPlanWarning \`$rep 'feeder_spot_shared'") "(3) the run check raises the warning"
# The tolerance: asked of the one function, in an assignment (a comment that names the function does not count), and no number written beside it.
Check ($checkCode -match '\$spotTol\s*=\s*\[double\]\(Get-RunSpotTolMm\)' -and $checkCode -notmatch '\$spotTol\s*=\s*[0-9]') "(3) the run check asks Get-RunSpotTolMm for its tolerance in an assignment, with no number written there (comments are not read)"
$spotBlock = [regex]::Match($checkCode, '(?s)\$spotTaught = @\{\}.*?Add-RunPlanWarning \$rep ''feeder_spot_shared''').Value
Check ($spotBlock.Length -gt 400 -and $spotBlock -match 'Get-RunSpotComparable' -and $spotBlock -match 'Get-RunSpotNear' -and $spotBlock -notmatch 'Get-DatumFrameVerdict' -and $spotBlock -notmatch 'Get-RunSpotHeldBy') "(3) the run check asks the frame ONCE per feeder (Get-RunSpotComparable) and looks neighbours up by Get-RunSpotNear: no verdict, and no Get-RunSpotHeldBy, per pair"
Check ($spotBlock -match 'foreach \(\$sp in \$spotSame\)' -and $spotBlock -notmatch 'foreach \(\$fd in \$feederList\)\s*\{\s*if \(-not \$spotTaught') "(3) ... and the feeder a neighbour is looked up FOR is itself taken from the same-frame list (a feeder of another frame is not an anchor, whatever its number)"
Check ($check -match 'Test-FeederTaught \$rec' -and $check -notmatch '\$null -(eq|ne) \$rec\.x_mm') "(3) ... and the one «taught» rule decides which feeders are compared"
$codes = Get-RunPlanCodes
Check (@($codes.warnings) -contains 'feeder_spot_shared' -and @($codes.problems) -notcontains 'feeder_spot_shared') "(3) feeder_spot_shared is a WARNING code, in no problem list: it blocks nothing"

# --- (4) pure ---------------------------------------------------------------------------------------------------------
$twinCode = $cmpCode + "`n" + $nearCode + "`n" + $twinCode
foreach ($bad in @('Zmc-Exec', 'Send-', 'Write-', 'Set-Content', 'Out-File', 'Get-Date', 'Start-Sleep', 'Invoke-', 'Read-ZmcInteger', 'Sync-Hardware-State', 'Start-GantryMoveTo', 'Save-CycleFile', 'Get-FeedersFileState')) {
    Check ($twinCode -notmatch [regex]::Escape($bad)) "(4) the twin's code does not name $bad (it reads its arguments and nothing else)"
}
Check ($twin -notmatch '\$script:' -and $twin -notmatch '\$global:') "(4) ... and no script or global state"

"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
