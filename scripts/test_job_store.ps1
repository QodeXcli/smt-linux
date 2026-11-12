# Offline test of the placement-job store: the working slot (job.json), the named jobs (jobs/<name>.json) and everything that is kept
# (P2, 2026-11-11: "the board's saved place stays saved"). It loads the server's OWN functions (scripts/lib/load_server.ps1) and runs them on
# a temporary folder: it starts no listener, sends nothing to any machine address, moves nothing, and writes nothing outside that folder.
# The same routes are exercised over real HTTP, against the machine simulator, by scripts/test_cycle_http.ps1 section (10).
#
#   (1)  the functions the store is made of are pinned (a new one fails here until it is tested), and the limits;
#   (2)  Test-JobName: names that are accepted (Persian, the half-space, digits, a dot inside) and a long list of names that are refused
#        (paths, drive letters, traversal, hidden, device names, control and format characters, a trailing newline, not NFC, too long, empty);
#   (3)  Get-JobQuery: the query is decoded as UTF-8 by the server itself, "+" is not a space, the first value wins, a request with no URL has no query;
#   (4)  Get-JobPath: the path lies directly inside the jobs folder and is $null for a refused name;
#   (5)  Read-JobText and Read-JobRequestBody: byte-order mark, not UTF-8, not JSON, not an object, over the limit; a body is read to the limit and no further;
#   (6)  Write-JobBytesAtomic: .bak kept, no temporary left, an interrupted swap leaves the old file whole, a retried swap works;
#   (7)  Save-JobWorking: the base / revision matrix (no check, none, a hash, a wrong hash, force, an invalid base);
#   (7b) a forced replace keeps what it displaces (jobs/.kept/working.forced-over-...), writes nothing when it cannot, and the .kept copy outlives the next autosave;
#   (8)  Save-JobNamed, Open-JobNamed, Rename-JobNamed, Remove-JobNamed: the full matrix, case-insensitive collisions, the .bak, .kept and the last-opened pointer;
#   (9)  Get-JobListView and Read-JobWorking, with a corrupt file, a file nobody should list and a limit; the working slot's three refusals
#        (bad content: job_working_unusable with a copy beside job.json; over the limit: job_too_large; locked: job_unreadable; the last two make NO copy);
#   (10) concurrent writers in runspaces of their own: a reader never sees a torn file, no temporary is left;
#   (11) a job saved before the origin carried a frame loads exactly as it was;
#   (12) the routes in the server's source: every name goes through Get-JobQuery, every path through Get-JobPath, the answer after the action;
#   (13) boundaries (limit-1, limit, limit+1), device names after a dot, a combining mark, a real revision with a newline, the sort, and each of save as, open, rename and
#        delete meeting a disk that will not take it.
#
# WARNING None of this is a safety function, and a green run says the STORE keeps what it is given. The job holds positions taught BY EYE with
# the top camera and a board origin that is a belief about a frame, not a measurement; this file tests none of that. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the host); racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. Not verified here: Windows
# PowerShell 5.1 (the file is written in its dialect), and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_job_store.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_job_store.ps1)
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
$jobFns = @(Get-ServerFunctionNames $srv 'server' | Where-Object { $_ -match '-Job' } | Sort-Object)
$expectFns = @('Clear-JobLast', 'Find-JobName', 'Get-JobBytesSha256', 'Get-JobKeptShown', 'Get-JobLast', 'Get-JobLimits', 'Get-JobListView', 'Get-JobNames', 'Get-JobPath', 'Get-JobQuery',
    'Get-JobWorking', 'Keep-JobCopy', 'Open-JobNamed', 'Read-JobRequestBody', 'Read-JobText', 'Read-JobWorking', 'Remove-JobNamed', 'Rename-JobNamed', 'Save-JobNamed', 'Save-JobWorking',
    'Set-JobLast', 'Test-JobBytesHeld', 'Test-JobName', 'Write-JobBytesAtomic') | Sort-Object
Check (($jobFns -join ",") -ceq ($expectFns -join ",")) ("(1) the job store is exactly these " + $expectFns.Count + " functions (a new one must be tested here first): " + $(if (($jobFns -join ",") -cne ($expectFns -join ",")) { "found " + ($jobFns -join ",") } else { "as pinned" }))
# P3 (2026-11-11): every job write now copies the file it replaces into data-history first (Add-HistoryCopy), so the history functions are loaded with the job store.
$histFns = @(Get-ServerFunctionNames $srv 'server' | Where-Object { $_ -match '-History' } | Sort-Object)
. ([scriptblock]::Create((Get-ServerFunctionText $srv ($jobFns + $histFns + @('Save-UnreadableDataCopy', 'Get-SavedFileExtraCopies')))))
$fnText = Get-ServerFunctionText $srv ($jobFns + $histFns + @('Save-UnreadableDataCopy', 'Get-SavedFileExtraCopies'))
$lim = Get-JobLimits
Check ([int]$lim.max_bytes -eq 8388608 -and [int]$lim.max_jobs -eq 200 -and [int]$lim.name_max -eq 60) "(1) the limits: 8 MiB a job, 200 named jobs, 60 characters a name"

$enc = New-Object System.Text.UTF8Encoding($false)
function B([string]$s) { return ,$enc.GetBytes($s) }
function T([string]$path) { return $enc.GetString([System.IO.File]::ReadAllBytes($path)) }
$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("jobstore-" + [guid]::NewGuid().ToString("N"))
[void][System.IO.Directory]::CreateDirectory($tmpRoot)
$script:caseNo = 0
# A fresh server folder for a case: $jobFile and $jobsDir are the variables the server's functions read.
function New-Case {
    $script:caseNo++
    $d = Join-Path $tmpRoot ("c" + $script:caseNo)
    [void][System.IO.Directory]::CreateDirectory($d)
    $script:jobFile = Join-Path $d "job.json"
    $script:jobsDir = Join-Path $d "jobs"
    $script:jobAtomicBeforeSwap = $null
    return $d
}
$fa = -join ([char[]](0x0628, 0x0631, 0x062F, 0x200C, 0x06A9, 0x0627, 0x0631))   # a Persian name with a half-space (U+200C)
$j1 = '{"saved_at":"2026-11-11T00:00:00Z","name":"' + $fa + '","components":[{"ref":"R1"}],"board_origin":{"x_mm":10.5,"y_mm":20,"frame":{"id":"a1b2","source":"home_switch"}}}'
$j2 = '{"name":"second","components":[{"ref":"R2"}]}'
$j3 = '{"name":"third","components":[{"ref":"R3"}]}'

# =============================== (2) names ===============================
$accepted = @('board1', $fa, 'a b', 'job (2)', 'v1.2', 'A_b-c', ([string][char]0x06F1 + [char]0x06F2 + [char]0x06F3), ('a' * 60), [string][char]0x00E9, 'x.json', 'a.b.c', '1')
$badAccepted = @($accepted | Where-Object { -not (Test-JobName $_).ok })
Check ($badAccepted.Count -eq 0) ("(2) " + $accepted.Count + " names are accepted: letters, digits, Persian digits, the half-space, a space, a dot inside, 60 characters, a name that ends in .json" + $(if ($badAccepted.Count) { " - REFUSED: " + ($badAccepted -join " | ") } else { "" }))
$refused = [ordered]@{
    'empty' = ''; 'a space' = ' '; 'forward slash' = 'a/b'; 'backslash' = 'a\b'; 'drive letter' = 'C:\x'; 'colon' = 'a:b'; 'traversal' = '../x'; 'traversal back' = '..\x';
    'two dots' = '..'; 'dots inside' = 'a..b'; 'hidden' = '.hidden'; 'the kept folder' = '.kept'; 'the pointer' = '.last'; 'trailing dot' = 'x.'; 'trailing space' = 'x ';
    'leading space' = ' x'; 'device con' = 'con'; 'device upper-case' = 'CON'; 'device with extension' = 'nul.txt'; 'device com1' = 'Com1'; 'device lpt9' = 'lpt9.x'; 'device with a space' = 'com1 .x';
    'too long (61)' = ('a' * 61); 'newline inside' = "a`nb"; 'trailing newline' = "ab`n"; 'carriage return' = "a`rb"; 'NUL' = ("a" + [char]0 + "b"); 'tab' = "a`tb";
    'right-to-left override' = ("a" + [char]0x202E + "b"); 'zero-width space' = ("a" + [char]0x200B + "b"); 'plus' = 'a+b'; 'star' = 'a*b'; 'question' = 'a?b'; 'quote' = 'a"b'; 'less-than' = 'a<b';
    'pipe' = 'a|b'; 'percent' = 'a%b'; 'hash' = 'a#b'; 'ampersand' = 'a&b'; 'equals' = 'a=b'; 'comma' = 'a,b'; 'semicolon' = 'a;b'; 'dollar' = 'a$b'; 'tilde' = 'a~b'; 'at' = 'a@b';
    'not NFC (e + combining acute)' = ("e" + [char]0x0301); 'starts with a half-space' = ([string][char]0x200C + "abc"); 'starts with a dash' = '-abc'; 'starts with a paren' = '(abc)';
    'encoded dots' = '%2e%2e'; 'double-encoded' = '%252e%252e%252fx'; 'a bell' = ("a" + [char]7); 'emoji' = ("a" + [char]::ConvertFromUtf32(0x1F600))
}
$notRefused = @($refused.Keys | Where-Object { (Test-JobName ([string]$refused[$_])).ok })
Check ($notRefused.Count -eq 0) ("(2) " + $refused.Count + " names are refused (paths, drive letters, traversal, hidden, device names, control and format characters, a trailing newline, not NFC, too long, empty)" + $(if ($notRefused.Count) { " - ACCEPTED: " + ($notRefused -join " | ") } else { "" }))
$codes = @($refused.Keys | Where-Object { (Test-JobName ([string]$refused[$_])).code -cne 'job_name_invalid' })
Check ($codes.Count -eq 0 -and [string](Test-JobName 'a/b').why -ne "") "(2) every refusal carries the code job_name_invalid and a reason"
$tn = Test-JobName $null
Check (-not $tn.ok -and $tn.code -ceq 'job_name_invalid') "(2) a null name is refused too"

# =============================== (3) the query ===============================
function Req([string]$q) { return [pscustomobject]@{ Url = [System.Uri]("http://127.0.0.1:8080/api/jobs/save" + $q) } }
$q1 = Get-JobQuery (Req ("?name=" + [System.Uri]::EscapeDataString($fa) + "&x=1"))
Check ($q1["name"] -ceq $fa -and $q1["x"] -ceq "1") "(3) a Persian name with a half-space comes back exactly (decoded as UTF-8 by the store, not by the listener)"
$q2 = Get-JobQuery (Req "?name=a+b&name=second&n2=%41")
Check ($q2["name"] -ceq "a+b" -and $q2["n2"] -ceq "A") "(3) a plus is a plus, not a space; the first value of a repeated key wins; %41 is A"
Check ((Get-JobQuery (Req "")).Count -eq 0 -and (Get-JobQuery (Req "?")).Count -eq 0 -and (Get-JobQuery (Req "?&&=x&")).Count -eq 1 -and (Get-JobQuery ([pscustomobject]@{})).Count -eq 0 -and (Get-JobQuery $null).Count -eq 0) "(3) no query, an empty one, empty pairs, a request with no URL and no request at all: an empty or near-empty table, no error"
$q3 = Get-JobQuery (Req "?name=%252e%252e%252fx&a=%00b&c=%ZZ")
Check (-not (Test-JobName $q3["name"]).ok -and -not (Test-JobName $q3["a"]).ok -and -not (Test-JobName $q3["c"]).ok) "(3) a double-encoded traversal, an encoded NUL and a malformed escape all arrive as text that is not a name"
$q4 = Get-JobQuery (Req "?flag")
Check ($q4.ContainsKey("flag") -and $q4["flag"] -ceq "") "(3) a key with no = has an empty value"

# =============================== (4) the path ===============================
$d = New-Case
$p1 = Get-JobPath 'board1'
Check ($p1 -ceq (Join-Path ([System.IO.Path]::GetFullPath($jobsDir)) 'board1.json') -and [System.IO.Path]::GetDirectoryName($p1) -ceq [System.IO.Path]::GetFullPath($jobsDir).TrimEnd('/', '\')) "(4) the path of a name is jobs/<name>.json, directly inside the jobs folder"
$pEvil = @('../x', '..\x', 'a/b', 'C:\x', '', '.hidden', 'con') | Where-Object { $null -ne (Get-JobPath $_) }
Check (@($pEvil).Count -eq 0) "(4) a refused name has no path at all (`$null), whatever it would have resolved to"
# The second line of defence, alone: the name rules are stubbed to accept anything, and the path must STILL lie directly inside the jobs folder
# and be exactly <name>.json (a name with a separator, or one that resolves to another file, has no path).
$pDeep = & {
    function Test-JobName([string]$n) { return @{ ok = $true; code = ""; why = "" } }
    @('../x', 'a/b', '../../x', 'sub/../x', 'sub/x') | Where-Object { $null -ne (Get-JobPath $_) }
}
Check (@($pDeep).Count -eq 0) "(4) behind the name rules a second check stands: with them stubbed to accept anything, a name with a separator or one that resolves to another file still has no path"
Check ((Get-JobPath $fa) -ceq (Join-Path ([System.IO.Path]::GetFullPath($jobsDir)) ($fa + '.json'))) "(4) a Persian name keeps its half-space in the path"
Check (-not (Test-Path -LiteralPath $jobsDir)) "(4) building a path creates nothing"

# =============================== (5) text and bodies ===============================
$rt = Read-JobText (B '{"a":1}')
Check ($rt.ok -and $rt.text -ceq '{"a":1}' -and $rt.obj.a -eq 1) "(5) a JSON object is read"
$bom = [byte[]](@(0xEF, 0xBB, 0xBF) + [byte[]](B '{"a":1}'))
$rb = Read-JobText $bom
Check ($rb.ok -and $rb.text -ceq '{"a":1}') "(5) a byte-order mark is not part of the text"
$tt = [ordered]@{ 'not UTF-8' = @([byte[]](0xFF, 0xFE, 0x41, 0x00), 'job_not_utf8'); 'a lone continuation byte' = @([byte[]](0x7B, 0x80, 0x7D), 'job_not_utf8'); 'truncated JSON' = @((B '{"a":'), 'job_not_json'); 'empty body' = @((B ''), 'job_not_json');
    'plain text' = @((B 'not json'), 'job_not_json'); 'an array' = @((B '[1,2]'), 'job_not_object'); 'a string' = @((B '"x"'), 'job_not_object'); 'a number' = @((B '5'), 'job_not_object'); 'null' = @((B 'null'), 'job_not_object') }
$badT = @($tt.Keys | Where-Object { $r = Read-JobText ([byte[]]$tt[$_][0]); $r.ok -or $r.code -cne [string]$tt[$_][1] })
Check ($badT.Count -eq 0) ("(5) " + $tt.Count + " bodies that are not a job are refused with their own code (not UTF-8, truncated, empty, text, an array, a string, a number, null)" + $(if ($badT.Count) { " - WRONG: " + ($badT -join " | ") } else { "" }))
Check ((Read-JobText (B '{}')).ok) "(5) an empty object is a job"
$big = New-Object byte[] ($lim.max_bytes + 1)
for ($i = 0; $i -lt $big.Length; $i++) { $big[$i] = 0x20 }
$rbig = Read-JobText $big
Check (-not $rbig.ok -and $rbig.code -ceq 'job_too_large') "(5) a body over the limit is refused (job_too_large)"
# A body is read to the limit and no further: a stream that never ends is stopped one buffer past it.
$script:reads = 0
$endless = New-Object System.IO.MemoryStream
$endless.Write((New-Object byte[] 200000), 0, 200000); $endless.Position = 0
$rq = Read-JobRequestBody $endless 100000
Check (-not $rq.ok -and $rq.code -ceq 'job_too_large') "(5) a request body past the limit is refused after the limit (200000 bytes sent, limit 100000)"
$ok1 = Read-JobRequestBody (New-Object System.IO.MemoryStream (, [byte[]](B '{"a":1}'))) 1000
Check ($ok1.ok -and $enc.GetString($ok1.bytes) -ceq '{"a":1}') "(5) a body within the limit is read whole"
$exact = Read-JobRequestBody (New-Object System.IO.MemoryStream (, (New-Object byte[] 1000))) 1000
Check ($exact.ok -and $exact.bytes.Length -eq 1000) "(5) a body of exactly the limit is accepted"
$thrower = New-Object System.IO.MemoryStream
$thrower.Dispose()
$rth = Read-JobRequestBody $thrower 1000
Check (-not $rth.ok -and $rth.code -ceq 'job_unreadable' -and [string]$rth.why -ne "") "(5) a stream that cannot be read is refused (job_unreadable), not thrown"

# =============================== (6) the atomic write ===============================
$d = New-Case
$f = Join-Path $d "w.json"
Write-JobBytesAtomic $f (B 'one') $true
Check ((T $f) -ceq 'one' -and -not [System.IO.File]::Exists($f + ".bak")) "(6) the first write creates the file and no .bak"
Write-JobBytesAtomic $f (B 'two') $true
Check ((T $f) -ceq 'two' -and (T ($f + ".bak")) -ceq 'one') "(6) the second write keeps the previous content as .bak"
Write-JobBytesAtomic $f (B 'three') $false
Check ((T $f) -ceq 'three' -and (T ($f + ".bak")) -ceq 'one') "(6) a write with no backup leaves the .bak as it was"
Check (@(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like '*.tmp' }).Count -eq 0) "(6) no temporary copy is left behind"
$script:seen = @{}
$script:jobAtomicBeforeSwap = { param($tmp, $full) $script:seen.tmpText = $enc.GetString([System.IO.File]::ReadAllBytes($tmp)); $script:seen.finalText = $enc.GetString([System.IO.File]::ReadAllBytes($full)); $script:seen.tmpName = [System.IO.Path]::GetFileName($tmp) }
Write-JobBytesAtomic $f (B 'four') $true
$script:jobAtomicBeforeSwap = $null
Check ($script:seen.tmpText -ceq 'four' -and $script:seen.finalText -ceq 'three' -and $script:seen.tmpName.StartsWith('.')) "(6) at the moment of the swap the new bytes are complete in a dotted temporary and the file still holds the old ones"
$script:tries = 0
$script:jobAtomicBeforeSwap = { param($tmp, $full) $script:tries++; throw [System.IO.IOException]::new("locked by another process") }
$threw = $null
try { Write-JobBytesAtomic $f (B 'five') $true } catch { $threw = $_ }
$script:jobAtomicBeforeSwap = $null
Check ($null -ne $threw -and $script:tries -eq 4 -and (T $f) -ceq 'four' -and @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like '*.tmp' }).Count -eq 0) "(6) a swap that keeps failing is tried 4 times, then thrown: the file still holds the old content whole and the temporary is removed"
$script:tries = 0
$script:jobAtomicBeforeSwap = { param($tmp, $full) $script:tries++; if ($script:tries -lt 3) { throw [System.IO.IOException]::new("busy") } }
Write-JobBytesAtomic $f (B 'six') $true
$script:jobAtomicBeforeSwap = $null
Check ($script:tries -eq 3 -and (T $f) -ceq 'six') "(6) a swap that fails twice and then works is retried and done"
$script:jobAtomicBeforeSwap = { param($tmp, $full) throw [System.InvalidOperationException]::new("not an IO error") }
$threw2 = $null
try { Write-JobBytesAtomic $f (B 'seven') $true } catch { $threw2 = $_ }
$script:jobAtomicBeforeSwap = $null
Check ($null -ne $threw2 -and (T $f) -ceq 'six' -and @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like '*.tmp' }).Count -eq 0) "(6) any other error is thrown at once, the old file is whole and the temporary is gone"
$uni = $enc.GetBytes($j1)
Write-JobBytesAtomic $f $uni $true
Check ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f)) -ceq [System.Convert]::ToBase64String($uni) -and [System.IO.File]::ReadAllBytes($f)[0] -ne 0xEF) "(6) the bytes are written as given: Persian intact, no byte-order mark added"

# =============================== (7) the working slot ===============================
$d = New-Case
$sha1 = Get-JobBytesSha256 (B $j1)
$sha2 = Get-JobBytesSha256 (B $j2)
$w0 = Save-JobWorking (B $j1) "" $false
Check ($w0.ok -and $w0.rev -ceq $sha1 -and (T $jobFile) -ceq $j1 -and $w0.bytes -eq (B $j1).Length -and $w0.modified -ne "") "(7) no base: written, the revision is the SHA-256 of the bytes"
$w1 = Save-JobWorking (B $j2) "none" $false
Check (-not $w1.ok -and $w1.code -ceq 'job_changed_elsewhere' -and $w1.current_rev -ceq $sha1 -and (T $jobFile) -ceq $j1) "(7) base=none over an existing file: refused (job_changed_elsewhere) with the file's revision, the file untouched"
$w2 = Save-JobWorking (B $j2) ('0' * 64) $false
Check (-not $w2.ok -and $w2.code -ceq 'job_changed_elsewhere' -and $w2.current_rev -ceq $sha1 -and (T $jobFile) -ceq $j1) "(7) a base that is not the file's revision: refused, the file untouched"
$w3 = Save-JobWorking (B $j2) $sha1 $false
Check ($w3.ok -and $w3.rev -ceq $sha2 -and (T $jobFile) -ceq $j2 -and (T ($jobFile + ".bak")) -ceq $j1) "(7) the right base: written, and the previous content is job.json.bak"
$w4 = Save-JobWorking (B $j3) $sha1 $true
Check ($w4.ok -and (T $jobFile) -ceq $j3 -and (T ($jobFile + ".bak")) -ceq $j2) "(7) force=1 writes over a different revision (the page's explicit answer to the conflict); the .bak holds the last content"
# The same bytes again are not written again: File.Replace would make the .bak a copy of the file itself and push out the older content it is there to keep.
$script:jobAtomicBeforeSwap = { param($tmp, $full) throw [System.IO.IOException]::new("a write was attempted") }
$w4b = Save-JobWorking (B $j3) "" $false
$script:jobAtomicBeforeSwap = $null
Check ($w4b.ok -and $w4b.rev -ceq (Get-JobBytesSha256 (B $j3)) -and $w4b.bytes -eq (B $j3).Length -and (T $jobFile) -ceq $j3 -and (T ($jobFile + ".bak")) -ceq $j2) "(7) the bytes the file already holds are not written again (no swap was attempted): ok with the same revision, and the .bak still holds the OLDER content, not a copy of the file"
$badBases = @('zz', ('A' * 64), ('0' * 63), ('0' * 65), (('0' * 63) + "`n"), 'NONE', ' none', ('g' * 64))
$bb = @($badBases | Where-Object { $r = Save-JobWorking (B $j1) $_ $false; $r.ok -or $r.code -cne 'job_base_invalid' })
Check ($bb.Count -eq 0 -and (T $jobFile) -ceq $j3) ("(7) " + $badBases.Count + " malformed bases are refused (job_base_invalid) and write nothing")
Remove-Item -LiteralPath $jobFile
$w5 = Save-JobWorking (B $j1) "none" $false
Check ($w5.ok -and (T $jobFile) -ceq $j1) "(7) base=none with no file: written"
Remove-Item -LiteralPath $jobFile
$w6 = Save-JobWorking (B $j2) $sha1 $false
Check ($w6.ok) "(7) a base when the file has since been removed: written (there is nothing to overwrite)"
$script:jobAtomicBeforeSwap = { param($tmp, $full) throw [System.IO.IOException]::new("locked") }
$w7 = Save-JobWorking (B $j3) "" $false
$script:jobAtomicBeforeSwap = $null
Check (-not $w7.ok -and $w7.code -ceq 'job_write_failed' -and $w7.why -ne "" -and (T $jobFile) -ceq $j2) "(7) a write that fails is refused (job_write_failed) with the reason and the old content stays whole"

# =============================== (7b) a forced replace keeps what it displaces ===============================
# The page's «replace with this page» (force=1) overwrites another writer's version ON PURPOSE. The .bak holds one generation, so the next autosave would push the
# displaced version out: Save-JobWorking, asked with $keepDisplaced, copies it to jobs/.kept first and writes NOTHING when that copy cannot be made.
function Get-KeptFiles([string]$pattern) {
    $kd = Join-Path $jobsDir ".kept"
    if (-not [System.IO.Directory]::Exists($kd)) { return @() }
    return @(Get-ChildItem -LiteralPath $kd -File | Where-Object { $_.Name -like $pattern })
}
$d = New-Case
[void](Save-JobWorking (B $j1) "" $false)
$fk1 = Save-JobWorking (B $j2) ('0' * 64) $true $true
$kf1 = @(Get-KeptFiles 'working.forced-over-*')
Check ($fk1.ok -and $kf1.Count -eq 1 -and (T $kf1[0].FullName) -ceq $j1 -and $fk1.kept -ceq ("jobs/.kept/" + $kf1[0].Name) -and (T $jobFile) -ceq $j2 -and (T ($jobFile + ".bak")) -ceq $j1) "(7b) force + keepDisplaced over another version: the displaced bytes are copied to jobs/.kept/working.forced-over-<time>-<hash>.json BEFORE the write, the answer names the copy, the file holds the new bytes"
$fk2 = Save-JobWorking (B $j3) ('0' * 64) $true $false
Check ($fk2.ok -and $fk2.kept -ceq "" -and @(Get-KeptFiles 'working.forced-over-*').Count -eq 1 -and (T $jobFile) -ceq $j3) "(7b) force WITHOUT keepDisplaced keeps nothing (Save-JobNamed and Open-JobNamed call it so: the first replaces the page's own earlier autosave, the second keeps its copy itself)"
# the autosave that follows a forced replace pushes the displaced version out of the .bak: the .kept copy is what remains
$revNow = Get-JobBytesSha256 (B $j3)
$fk3 = Save-JobWorking (B '{"name":"after","components":[]}') $revNow $false $false
Check ($fk3.ok -and (T ($jobFile + ".bak")) -ceq $j3 -and (T $kf1[0].FullName) -ceq $j1 -and @(Get-KeptFiles 'working.forced-over-*').Count -eq 1) "(7b) a forced replace followed by an autosave: the .bak now holds the forced version (one generation), and the displaced version is STILL in jobs/.kept"
[System.IO.File]::WriteAllBytes($jobFile, (B '{}'))
$fk4 = Save-JobWorking (B $j2) "" $true $true
Check ($fk4.ok -and $fk4.kept -ceq "" -and @(Get-KeptFiles 'working.forced-over-*').Count -eq 1) "(7b) an empty job ({}, nothing was saved there) is not worth a copy: none is made"
[void](Save-JobNamed 'held' (B $j1) $false)
$fk5 = Save-JobWorking (B $j2) "" $true $true
Check ($fk5.ok -and $fk5.kept -ceq "" -and @(Get-KeptFiles 'working.forced-over-*').Count -eq 1 -and (T (Join-Path $jobsDir 'held.json')) -ceq $j1) "(7b) bytes a named job already holds are not copied again (they are not lost: the named job has them)"
$script:jobAtomicBeforeSwap = { param($tmp, $full) throw [System.IO.IOException]::new("a write was attempted") }
$fk6 = Save-JobWorking (B $j2) "" $true $true
$script:jobAtomicBeforeSwap = $null
Check ($fk6.ok -and $fk6.kept -ceq "" -and @(Get-KeptFiles 'working.forced-over-*').Count -eq 1) "(7b) the same bytes again: no write and no copy"
# the copy cannot be made: nothing is written, the file is as it was
[System.IO.File]::WriteAllBytes($jobFile, (B $j3))
$kd7 = Join-Path $jobsDir ".kept"
foreach ($kf in @(Get-ChildItem -LiteralPath $kd7 -File)) { Remove-Item -LiteralPath $kf.FullName -Force }
Remove-Item -LiteralPath $kd7 -Force
[System.IO.File]::WriteAllText($kd7, "a file where the folder should be")
$fk7 = Save-JobWorking (B $j1) "" $true $true
Check (-not $fk7.ok -and $fk7.code -ceq 'job_keep_failed' -and $fk7.why -ne "" -and (T $jobFile) -ceq $j3 -and $fk7.kept -ceq "") "(7b) when the copy cannot be made (the .kept path is a file) the replace is REFUSED (job_keep_failed): nothing written, the file as it was"
Remove-Item -LiteralPath $kd7 -Force
function Keep-JobCopy([byte[]]$bytes, [string]$label, [string]$reason) { return "" }
$fk8 = Save-JobWorking (B $j1) "" $true $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Keep-JobCopy'))))
Check (-not $fk8.ok -and $fk8.code -ceq 'job_keep_failed' -and (T $jobFile) -ceq $j3) "(7b) the same when Keep-JobCopy itself answers that it kept nothing"
$fsBig = [System.IO.File]::Create($jobFile); $fsBig.SetLength([long]$lim.max_bytes + 1); $fsBig.Dispose()
$fk9 = Save-JobWorking (B $j1) "" $true $true
Check (-not $fk9.ok -and $fk9.code -ceq 'job_keep_failed' -and (Get-Item -LiteralPath $jobFile).Length -eq ([long]$lim.max_bytes + 1)) "(7b) a displaced file larger than the limit cannot be kept: the replace is refused and the file is untouched"
[System.IO.File]::WriteAllBytes($jobFile, (B $j3))
$lockFs = New-Object System.IO.FileStream($jobFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
$lockHeld = $false
try { [void][System.IO.File]::ReadAllBytes($jobFile) } catch { $lockHeld = $true }
$fk10 = Save-JobWorking (B $j1) "" $true $true
$lockFs.Dispose()
Check ($lockHeld -and -not $fk10.ok -and $fk10.code -ceq 'job_keep_failed' -and (T $jobFile) -ceq $j3) "(7b) a displaced file that is locked cannot be read, so it cannot be kept: the replace is refused (the lock really blocked a read: $lockHeld)"
# the copy is made and then the WRITE itself fails (the hook fails the swap of job.json only, not the copy under jobs/.kept): the answer is the write's refusal and names no kept
# copy, because the route journals a forced replace only for a write that happened; the file is as it was
[System.IO.File]::WriteAllBytes($jobFile, (B $j3))
$script:jobAtomicBeforeSwap = { param($tmp, $full) if ([System.IO.Path]::GetFileName($full) -ceq 'job.json') { throw [System.IO.IOException]::new("locked by another process") } }
$fk12 = Save-JobWorking (B $j2) "" $true $true
$script:jobAtomicBeforeSwap = $null
Check (-not $fk12.ok -and $fk12.code -ceq 'job_write_failed' -and $fk12.kept -ceq "" -and (T $jobFile) -ceq $j3) "(7b) when the copy is made and then the WRITE fails, the answer is job_write_failed with no kept path (a forced replace is journalled only for a write that happened) and the file is as it was"
Remove-Item -LiteralPath $jobFile -Force
$fk11 = Save-JobWorking (B $j1) "" $true $true
Check ($fk11.ok -and $fk11.kept -ceq "" -and (T $jobFile) -ceq $j1) "(7b) with no file to displace a forced write just writes"
# the boundary of «nothing worth keeping»: {} is two bytes and is the empty job the page writes; three bytes ('{ }') is anything, and is kept
$kN = @(Get-KeptFiles 'working.forced-over-*').Count
[System.IO.File]::WriteAllBytes($jobFile, (B '{ }'))
$fk13 = Save-JobWorking (B $j2) "" $true $true
Check ($fk13.ok -and [string]$fk13.kept -like 'jobs/.kept/working.forced-over-*' -and @(Get-KeptFiles 'working.forced-over-*').Count -eq ($kN + 1)) "(7b) a displaced file of three bytes ('{ }') IS kept: only the two-byte {} is the empty job that is not worth a copy"

# =============================== (8) named jobs ===============================
$d = New-Case
$n1 = Save-JobNamed $fa (B $j1) $false
Check ($n1.ok -and $n1.name -ceq $fa -and (T (Join-Path $jobsDir ($fa + ".json"))) -ceq $j1 -and $n1.working_ok -and (T $jobFile) -ceq $j1) "(8) save as: the named job is written, the working slot gets the same bytes, the Persian half-space name is kept"
$lastA = Get-JobLast
Check ($lastA.name -ceq $fa -and $lastA.how -ceq 'save' -and $lastA.exists -and [string]$lastA.at -match '^\d{4}-\d\d-\d\dT') "(8) the last-opened pointer is the job just saved, with an ISO time (not re-parsed into a date by the JSON reader)"
$n2 = Save-JobNamed $fa (B $j2) $false
Check (-not $n2.ok -and $n2.code -ceq 'job_exists' -and (T (Join-Path $jobsDir ($fa + ".json"))) -ceq $j1 -and (T $jobFile) -ceq $j1) "(8) a second save under the same name is refused (job_exists) and changes neither file"
$n3 = Save-JobNamed ("Board" + "X") (B $j2) $false
$n3b = Save-JobNamed "boardx" (B $j3) $false
Check ($n3.ok -and -not $n3b.ok -and $n3b.code -ceq 'job_exists' -and $n3b.name -ceq 'BoardX') "(8) names collide ignoring case (Windows does): boardx is refused when BoardX exists, and the answer names the one that stands"
$n3c = Save-JobNamed "boardx" (B $j3) $true
Check ($n3c.ok -and $n3c.name -ceq 'BoardX' -and (T (Join-Path $jobsDir "BoardX.json")) -ceq $j3 -and (T (Join-Path $jobsDir "BoardX.json.bak")) -ceq $j2 -and @(Get-JobNames | Where-Object { $_.name -ieq 'boardx' }).Count -eq 1) "(8) overwrite under another case replaces the one file under its own name; the previous content is its .bak; there is still one job"
$ne = @('../x', 'a/b', 'con', '', '.hidden') | Where-Object { (Save-JobNamed $_ (B $j1) $true).ok }
Check (@($ne).Count -eq 0 -and @(Get-ChildItem -LiteralPath $d -Recurse -Force -File | Where-Object { $_.Name -like 'x*' -or $_.Name -like 'a*' -or $_.Name -like 'con*' -or $_.Name -like '.hidden*' }).Count -eq 0) "(8) a refused name writes nothing anywhere"
$o1 = Open-JobNamed $fa
Check ($o1.ok -and $o1.name -ceq $fa -and $o1.text -ceq $j1 -and $o1.rev -ceq (Get-JobBytesSha256 (B $j1)) -and (T $jobFile) -ceq $j1 -and (Get-JobLast).how -ceq 'open') "(8) open: the job's text comes back as stored, the working slot is those bytes, the pointer says open"
Check (-not [System.IO.Directory]::Exists((Join-Path $jobsDir ".kept")) -or @(Get-ChildItem -LiteralPath (Join-Path $jobsDir ".kept") -File).Count -eq 0) "(8) opening a job whose bytes the working slot already holds keeps nothing (no copy of what a named job has)"
# unsaved work in the working slot is kept before an open replaces it
[void](Save-JobWorking (B '{"unsaved":"work in progress"}') "" $true)
$o2 = Open-JobNamed 'BoardX'
$kept = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir ".kept") -File | Where-Object { $_.Name -like 'working.replaced-*' })
Check ($o2.ok -and (T $jobFile) -ceq $j3 -and $kept.Count -eq 1 -and (T $kept[0].FullName) -ceq '{"unsaved":"work in progress"}' -and $o2.kept -ceq ("jobs/.kept/" + $kept[0].Name)) "(8) open over unsaved work in the working slot keeps that work first (jobs/.kept/working.replaced-...), and says where"
$o3 = Open-JobNamed 'nope'
Check (-not $o3.ok -and $o3.code -ceq 'job_not_found' -and (T $jobFile) -ceq $j3) "(8) opening a job that is not there: job_not_found, the working slot untouched"
$o4 = @('../x', 'a/b', '', 'con') | Where-Object { $r = Open-JobNamed $_; $r.ok -or $r.code -cne 'job_name_invalid' }
Check (@($o4).Count -eq 0) "(8) opening with a name that is a path or empty: job_name_invalid"
# a job file somebody dropped in that is not usable
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir "ruined.json"), [byte[]](0xFF, 0xFE, 0x41))
$o5 = Open-JobNamed 'ruined'
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir "trunc.json"), (B '{"a":'))
$o6 = Open-JobNamed 'trunc'
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir "arr.json"), (B '[1]'))
$o7 = Open-JobNamed 'arr'
Check ($o5.code -ceq 'job_not_utf8' -and $o6.code -ceq 'job_not_json' -and $o7.code -ceq 'job_not_object' -and (T $jobFile) -ceq $j3 -and (Get-JobLast).name -ceq 'BoardX') "(8) a job file that is not UTF-8, truncated or not an object is refused with its code; the working slot and the pointer are as they were"
# a job file larger than the limit
$bigPath = Join-Path $jobsDir "huge.json"
$fsb = [System.IO.File]::Create($bigPath); $fsb.SetLength([long]$lim.max_bytes + 1); $fsb.Dispose()
$o8 = Open-JobNamed 'huge'
Remove-Item -LiteralPath $bigPath
Check ($o8.code -ceq 'job_too_large' -and (T $jobFile) -ceq $j3) "(8) a job file over the limit is refused (job_too_large) and the working slot is untouched"
# the keep copy cannot be made: the open is refused and nothing changes
[void](Save-JobWorking (B '{"unsaved":"second"}') "" $true)
$keptDir = Join-Path $jobsDir ".kept"
Remove-Item -LiteralPath $keptDir -Recurse -Force
[System.IO.File]::WriteAllText($keptDir, "a file where the folder should be")
$o9 = Open-JobNamed $fa
Check (-not $o9.ok -and $o9.code -ceq 'job_keep_failed' -and (T $jobFile) -ceq '{"unsaved":"second"}' -and (Get-JobLast).name -ceq 'BoardX') "(8) when the work in the working slot cannot be kept, the open is refused (job_keep_failed) and nothing changes"
Remove-Item -LiteralPath $keptDir -Force
# rename
$d2 = New-Case
[void](Save-JobNamed 'alpha' (B $j1) $false)
[void](Save-JobNamed 'alpha' (B $j2) $true)
[void](Save-JobNamed 'beta' (B $j3) $false)
$r1 = Rename-JobNamed 'alpha' 'gamma'
Check ($r1.ok -and $r1.from -ceq 'alpha' -and $r1.name -ceq 'gamma' -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'alpha.json')) -and (T (Join-Path $jobsDir 'gamma.json')) -ceq $j2 -and (T (Join-Path $jobsDir 'gamma.json.bak')) -ceq $j1 -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'alpha.json.bak'))) "(8) rename: the file and its .bak move to the new name, the content is untouched"
$r2 = Rename-JobNamed 'gamma' 'BETA'
Check (-not $r2.ok -and $r2.code -ceq 'job_exists' -and [System.IO.File]::Exists((Join-Path $jobsDir 'gamma.json'))) "(8) rename onto a name that is taken (in any case): job_exists, nothing moved"
$r3 = Rename-JobNamed 'gamma' 'GAMMA'
$listing = @(Get-ChildItem -LiteralPath $jobsDir -File | ForEach-Object { $_.Name })
Check ($r3.ok -and ($listing -ccontains 'GAMMA.json') -and -not ($listing -ccontains 'gamma.json') -and ($listing -ccontains 'GAMMA.json.bak') -and (T (Join-Path $jobsDir 'GAMMA.json')) -ceq $j2) "(8) rename that changes only the case of a name works (through a temporary name), the .bak follows"
$r4 = @(@('nope', 'x'), @('beta', '../x'), @('beta', ''), @('../x', 'y'), @('beta', 'con')) | Where-Object { $r = Rename-JobNamed $_[0] $_[1]; $r.ok }
Check (@($r4).Count -eq 0 -and [System.IO.File]::Exists((Join-Path $jobsDir 'beta.json'))) "(8) rename with a job that is not there, or a new name that is a path, empty or a device name: refused, nothing moved"
[void](Open-JobNamed 'beta')
[void](Rename-JobNamed 'beta' 'beta2')
Check ((Get-JobLast).name -ceq 'beta2' -and (Get-JobLast).exists) "(8) the last-opened pointer follows a rename"
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir 'delta.json.bak'), (B '{"stale":"bak under the new name"}'))
$r5 = Rename-JobNamed 'GAMMA' 'delta'
$keptBak = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'delta.bak-replaced-*' })
Check ($r5.ok -and $keptBak.Count -eq 1 -and (T $keptBak[0].FullName) -ceq '{"stale":"bak under the new name"}' -and (T (Join-Path $jobsDir 'delta.json.bak')) -ceq $j1) "(8) a stale .bak already standing under the new name is kept in .kept, never overwritten unseen"
# the stale .bak cannot be kept (the .kept path is a file, the real folder set aside and put back after): the rename is REFUSED, nothing moves and the stale file is still there
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir 'echo.json.bak'), (B '{"stale":"second leftover"}'))
$keptDirR = Join-Path $jobsDir '.kept'
[System.IO.Directory]::Move($keptDirR, ($keptDirR + '.aside'))
[System.IO.File]::WriteAllText($keptDirR, "a file where the folder should be")
$r6 = Rename-JobNamed 'delta' 'echo'
Remove-Item -LiteralPath $keptDirR -Force
[System.IO.Directory]::Move(($keptDirR + '.aside'), $keptDirR)
Check (-not $r6.ok -and $r6.code -ceq 'job_keep_failed' -and [System.IO.File]::Exists((Join-Path $jobsDir 'delta.json')) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'echo.json')) -and (T (Join-Path $jobsDir 'echo.json.bak')) -ceq '{"stale":"second leftover"}') "(8) when a stale .bak under the new name cannot be kept, the rename is refused (job_keep_failed): the job stays under its old name and the stale file is not deleted unseen"
Remove-Item -LiteralPath (Join-Path $jobsDir 'echo.json.bak') -Force
# delete
[void](Open-JobNamed 'delta')
Check ((Get-JobLast).name -ceq 'delta') "(8) (setup) the job about to be deleted is the last-opened one"
$x1 = Remove-JobNamed 'delta'
$k1 = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File | Where-Object { $_.Name -like 'delta.deleted-*' })
$k2 = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File | Where-Object { $_.Name -like 'delta.deleted-bak-*' })
Check ($x1.ok -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'delta.json')) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'delta.json.bak')) -and $k2.Count -eq 1 -and (T $k2[0].FullName) -ceq $j1 -and @($k1 | Where-Object { $_.Name -notlike 'delta.deleted-bak-*' }).Count -eq 1 -and (T (@($k1 | Where-Object { $_.Name -notlike 'delta.deleted-bak-*' })[0].FullName)) -ceq $j2) "(8) delete: the job and its .bak are copied to jobs/.kept first, then removed (a delete is a hiding, never a loss)"
Check ($x1.kept -like 'jobs/.kept/delta.deleted-*' -and $x1.kept_bak -like 'jobs/.kept/delta.deleted-bak-*') "(8) ... and the answer names them as jobs/.kept/..."
$x2 = Remove-JobNamed 'delta'
Check (-not $x2.ok -and $x2.code -ceq 'job_not_found') "(8) deleting a job that is not there: job_not_found"
Check (@(@('../x', 'a/b', '', 'con') | Where-Object { $r = Remove-JobNamed $_; $r.ok -or $r.code -cne 'job_name_invalid' }).Count -eq 0) "(8) deleting by a name that is a path or empty: job_name_invalid"
Check ($null -eq (Get-JobLast) -and -not [System.IO.File]::Exists((Join-Path $jobsDir '.last.json'))) "(8) deleting the last-opened job clears the pointer (the pointer file is gone, not left naming a job that is not there)"
[void](Open-JobNamed 'beta2')
$kd = Join-Path $jobsDir '.kept'
$kfiles = @(Get-ChildItem -LiteralPath $kd -File)
foreach ($kf in $kfiles) { Remove-Item -LiteralPath $kf.FullName -Force }
Remove-Item -LiteralPath $kd -Force
[System.IO.File]::WriteAllText($kd, "a file where the folder should be")
$x3 = Remove-JobNamed 'beta2'
Check (-not $x3.ok -and $x3.code -ceq 'job_keep_failed' -and [System.IO.File]::Exists((Join-Path $jobsDir 'beta2.json'))) "(8) when the copy cannot be kept the delete is refused (job_keep_failed) and the job is still there"
Remove-Item -LiteralPath $kd -Force
# the job's own copy is made and its .bak's is not (Keep-JobCopy stubbed to answer once and then fail): the delete is refused and neither the job nor its .bak is touched
$d3b = New-Case
[void](Save-JobNamed 'kb' (B $j1) $false)
[void](Save-JobNamed 'kb' (B $j2) $true)
$script:keepCalls = 0
function Keep-JobCopy([byte[]]$bytes, [string]$label, [string]$reason) { $script:keepCalls++; if ($script:keepCalls -ge 2) { return "" }; return (Join-Path (Join-Path $jobsDir ".kept") "stub.json") }
$x4 = Remove-JobNamed 'kb'
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Keep-JobCopy'))))
Check (-not $x4.ok -and $x4.code -ceq 'job_keep_failed' -and $script:keepCalls -eq 2 -and (T (Join-Path $jobsDir 'kb.json')) -ceq $j2 -and (T (Join-Path $jobsDir 'kb.json.bak')) -ceq $j1) "(8) when the copy of the job's .bak cannot be kept the delete is refused (job_keep_failed) and neither the job nor its .bak is touched"
# deleting a job that is not the last-opened one leaves the pointer alone
$d2p = New-Case
[void](Save-JobNamed 'p1' (B $j1) $false)
[void](Save-JobNamed 'p2' (B $j1) $false)
$xp = Remove-JobNamed 'p1'
Check ($xp.ok -and (Get-JobLast).name -ceq 'p2' -and [System.IO.File]::Exists((Join-Path $jobsDir '.last.json'))) "(8) deleting a job that is not the last-opened one leaves the pointer on the one that is"
$xq = Remove-JobNamed 'P2'
Check ($xq.ok -and $null -eq (Get-JobLast) -and -not [System.IO.File]::Exists((Join-Path $jobsDir '.last.json'))) "(8) ... and deleting it by a name in another case clears the pointer (names compare case-insensitively)"
# the limit on named jobs
$d3 = New-Case
function Get-JobLimits { return @{ max_bytes = 8388608; max_jobs = 3; name_max = 60 } }
foreach ($nm in @('a1', 'a2', 'a3')) { [void](Save-JobNamed $nm (B $j1) $false) }
$m1 = Save-JobNamed 'a4' (B $j1) $false
$m2 = Save-JobNamed 'a2' (B $j2) $true
$lv = Get-JobListView
Check ($lv.count -eq 3 -and @($lv.jobs).Count -eq 3 -and $lv.truncated -eq $false) "(8) exactly at the limit (3 of 3) the list is whole and does not say it is truncated"
Check (-not $m1.ok -and $m1.code -ceq 'job_too_many' -and $m2.ok -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'a4.json'))) "(8) past the limit a new name is refused (job_too_many); overwriting a job that exists still works"
[void](Save-JobNamed 'a3' (B $j1) $true)
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir 'zz.json'), (B $j1))
$lv = Get-JobListView
Check ($lv.truncated -eq $true -and @($lv.jobs).Count -eq 3 -and $lv.count -eq 4) "(8) a folder holding more than the limit lists the first ones and says it is truncated (count 4, rows 3)"
. ([scriptblock]::Create((Get-ServerFunctionText $srv @('Get-JobLimits'))))

# =============================== (9) the list and the working slot ===============================
$d = New-Case
Check ((Get-JobListView).count -eq 0 -and (Get-JobListView).last -eq $null -and (Get-JobListView).working.exists -eq $false) "(9) no jobs folder: an empty list, no pointer, no working slot, nothing created"
Check (-not (Test-Path -LiteralPath $jobsDir)) "(9) ... and listing created nothing"
[void](Save-JobNamed 'one' (B $j1) $false)
[void](Save-JobNamed 'two' (B $j2) $false)
[void](Save-JobNamed 'two' (B $j3) $true)
$odd = @('.hidden.json', 'bad name!.json', 'a:b.json', 'three.json.bak', 'four.txt', '.five.json.123.tmp', 'six.json.rename')
foreach ($o in $odd) { [System.IO.File]::WriteAllBytes((Join-Path $jobsDir $o), (B '{}')) }
$lv = Get-JobListView
Check ($lv.kind -ceq 'job_list' -and (@($lv.jobs) | ForEach-Object { $_.name }) -join "," -ceq 'one,two' -and $lv.count -eq 2 -and -not $lv.truncated -and $lv.dir -ceq 'jobs' -and $lv.kept_dir -ceq 'jobs/.kept') "(9) the list holds the named jobs only: not a hidden file, a name that is not a name, a .bak, a temporary, another extension"
Check (@($lv.jobs)[0].bytes -eq (B $j1).Length -and [string]@($lv.jobs)[0].modified -match '^\d{4}-' -and $lv.working.exists -and $lv.working.rev -ceq (Get-JobBytesSha256 (B $j3)) -and $lv.limits.max_jobs -eq 200) "(9) each row has its size and time; the working slot's revision is there; the limits are there"
Check ($lv.last.name -ceq 'two' -and $lv.last.exists) "(9) the last-saved job is named"
# the pointer, damaged
$lp = Join-Path $jobsDir '.last.json'
[System.IO.File]::WriteAllText($lp, 'garbage{', $enc)
$g1 = Get-JobLast
[System.IO.File]::WriteAllText($lp, '{"name":"../x","at_ticks":1,"how":"open"}', $enc)
$g2 = Get-JobLast
[System.IO.File]::WriteAllText($lp, '{"name":"ghost","at_ticks":637000000000000000,"how":"open"}', $enc)
$g3 = Get-JobLast
[System.IO.File]::WriteAllText($lp, '{"name":"one","at_ticks":-5,"how":"open"}', $enc)
$g4 = Get-JobLast
Check ($null -eq $g1 -and $null -eq $g2 -and $g3.name -ceq 'ghost' -and $g3.exists -eq $false -and $g3.at -match '^\d{4}-' -and $g4.name -ceq 'one' -and $g4.at -ceq "") "(9) a damaged pointer is no pointer; one naming a path is no pointer; one naming a deleted job says it no longer exists; a bad time is an empty time"
# the working slot
$d = New-Case
$rw0 = Read-JobWorking
Check ($rw0.ok -and -not $rw0.exists -and $enc.GetString($rw0.bytes) -ceq '{}' -and $rw0.rev -ceq "") "(9) no working slot reads as {} (as it always did), with no revision"
[void](Save-JobWorking (B $j1) "" $false)
$rw1 = Read-JobWorking
Check ($rw1.ok -and $rw1.exists -and $enc.GetString($rw1.bytes) -ceq $j1 -and $rw1.rev -ceq (Get-JobBytesSha256 (B $j1))) "(9) a working slot reads back as the bytes saved, with their revision"
[System.IO.File]::WriteAllBytes($jobFile, [byte[]](0xFF, 0xFE, 0x41, 0x00))
$rw2 = Read-JobWorking
$copies = @(Get-ChildItem -LiteralPath $d -File | Where-Object { $_.Name -like 'job.json.unreadable-*' })
$rw2b = Read-JobWorking
$copies2 = @(Get-ChildItem -LiteralPath $d -File | Where-Object { $_.Name -like 'job.json.unreadable-*' })
Check (-not $rw2.ok -and $rw2.code -ceq 'job_working_unusable' -and $rw2.why -like '*job.json.unreadable-*' -and $copies.Count -eq 1 -and [System.IO.File]::ReadAllBytes($copies[0].FullName).Length -eq 4 -and $copies2.Count -eq 1 -and -not $rw2b.ok) "(9) a working slot that is not UTF-8 is refused (job_working_unusable: its content is bad) and its bytes are kept once beside it, so the next save cannot take the evidence"
[System.IO.File]::WriteAllText($jobFile, '[1]', $enc)
Check ((Read-JobWorking).code -ceq 'job_working_unusable') "(9) a working slot that is an array is refused too (job_working_unusable)"
[System.IO.File]::WriteAllBytes($jobFile, [byte[]](0xEF, 0xBB, 0xBF, 0x7B, 0x7D))
$rwb = Read-JobWorking
Check ($rwb.ok -and $rwb.bytes.Length -eq 5) "(9) a working slot with a byte-order mark (an old file written by Out-File) is read, and its bytes are returned as they are"
$gw = Get-JobWorking
Check ($gw.exists -and $gw.bytes -eq 5 -and $gw.rev -match '^[0-9a-f]{64}$' -and $gw.problem -eq "") "(9) Get-JobWorking: size and revision with no parse"

# (9h) H2 (2026-11-11): NO working slot, but a copy of it beside where it was. Before, every such case answered {} - a fresh state - and the page's next autosave then wrote a
# new working slot over the memory of the board's origin and places that sat in job.json.bak, a kept job.json.unreadable-*, or data-history/job.json/. Now it is refused
# (job_working_missing_copy), nothing is written, nothing is copied; the ways back (History -> restore, opening a named job, «replace with this page») do not read the slot here.
function Get-AllNames([string]$root) { return @(Get-ChildItem -LiteralPath $root -Recurse -Force -File | ForEach-Object { $_.FullName.Substring($root.Length) } | Sort-Object) }
$wantPre = 'The working job (job.json) is missing, but '
$wantPost = ' there. It was not answered as an empty job and nothing was written. History -> restore is the way back, or open a saved job'
# the history alone: two writes make one version (the first write had nothing to copy)
$d = New-Case
[void](Save-JobWorking (B $j1) "" $false)
[void](Save-JobWorking (B $j2) "" $false)
$hdJob = Join-Path (Join-Path $d "data-history") "job.json"
Check (@(Get-ChildItem -LiteralPath $hdJob -File -ErrorAction SilentlyContinue).Count -eq 1) "(9h) fixture: two writes leave one version in data-history/job.json/"
Remove-Item -LiteralPath $jobFile -Force
Remove-Item -LiteralPath ($jobFile + ".bak") -Force -ErrorAction SilentlyContinue
$namesBefore = @(Get-AllNames $d)
$rm = Read-JobWorking
Check (-not $rm.ok -and -not $rm.exists -and $rm.code -ceq 'job_working_missing_copy' -and $null -eq $rm.bytes -and $rm.rev -ceq "" -and $rm.why -ceq ($wantPre + "1 earlier version in data-history/job.json is" + $wantPost)) "(9h) no working slot with one version in data-history: refused as job_working_missing_copy, not answered as {}, and the sentence says History -> restore is the way back"
Check ((@(Get-AllNames $d) -join "|") -ceq ($namesBefore -join "|")) "(9h) and it wrote nothing and copied nothing: the folder is exactly as it was"
# a .bak alone
$d = New-Case
[void](Save-JobWorking (B $j1) "" $false)
[void](Save-JobWorking (B $j2) "" $false)
Remove-Item -LiteralPath (Join-Path $d "data-history") -Recurse -Force
Remove-Item -LiteralPath $jobFile -Force
Check ([System.IO.File]::Exists($jobFile + ".bak")) "(9h) fixture: a job.json.bak and no history"
$rm = Read-JobWorking
Check (-not $rm.ok -and $rm.code -ceq 'job_working_missing_copy' -and $rm.why -ceq ($wantPre + "job.json.bak is" + $wantPost)) "(9h) no working slot with only a job.json.bak beside it: refused, naming it"
# a kept .unreadable-* alone
$d = New-Case
[System.IO.File]::WriteAllText(($jobFile + ".unreadable-0123456789ab"), 'garbage{', $enc)
$rm = Read-JobWorking
Check (-not $rm.ok -and $rm.code -ceq 'job_working_missing_copy' -and $rm.why -ceq ($wantPre + "job.json.unreadable-0123456789ab is" + $wantPost)) "(9h) no working slot with only a kept job.json.unreadable-* beside it: refused, naming it"
# all three together, and two versions
$d = New-Case
[System.IO.File]::WriteAllText(($jobFile + ".bak"), '{}', $enc)
[System.IO.File]::WriteAllText(($jobFile + ".unreadable-0123456789ab"), 'garbage{', $enc)
$hdJob = Join-Path (Join-Path $d "data-history") "job.json"
[void][System.IO.Directory]::CreateDirectory($hdJob)
foreach ($nm in @("20261101T100000000Z-save.json", "20261102T100000000Z-save.json")) { [System.IO.File]::WriteAllText((Join-Path $hdJob $nm), '{}', $enc) }
$rm = Read-JobWorking
Check (-not $rm.ok -and $rm.why -ceq ($wantPre + "job.json.bak and job.json.unreadable-0123456789ab and 2 earlier versions in data-history/job.json are" + $wantPost)) "(9h) a .bak, a kept copy and two versions together: one sentence naming all of them"
# what is NOT a copy: nothing, foreign names in the history folder, another file's history, named jobs alone
$d = New-Case
$rm = Read-JobWorking
Check ($rm.ok -and -not $rm.exists -and $enc.GetString($rm.bytes) -ceq '{}') "(9h) a fresh install (no slot, no .bak, no history, no copy) still answers {} as it always did"
$d = New-Case
$hdJob = Join-Path (Join-Path $d "data-history") "job.json"
[void][System.IO.Directory]::CreateDirectory($hdJob)
foreach ($nm in @("notes.txt", "20261301T100000000Z-save.json", "20261101T100000000Z-.json", "readme.json", "20261101T100000000Z-save.txt", "20261101T100000Z-save.json")) { [System.IO.File]::WriteAllText((Join-Path $hdJob $nm), '{}', $enc) }
$rm = Read-JobWorking
Check ($rm.ok -and $enc.GetString($rm.bytes) -ceq '{}') "(9h) a history folder with only foreign names (not <stamp>-<reason>.json, or not a real time) is not a copy: {} as before"
$d = New-Case
$hdOther = Join-Path (Join-Path $d "data-history") "cycle.json"
[void][System.IO.Directory]::CreateDirectory($hdOther)
[System.IO.File]::WriteAllText((Join-Path $hdOther "20261101T100000000Z-save.json"), '{}', $enc)
$rm = Read-JobWorking
Check ($rm.ok -and $enc.GetString($rm.bytes) -ceq '{}') "(9h) a version of ANOTHER file in data-history is not a copy of the working job"
$d = New-Case
[void](Save-JobNamed 'only-named' (B $j1) $false)
Remove-Item -LiteralPath $jobFile -Force -ErrorAction SilentlyContinue
$hdNamed = Join-Path (Join-Path $d "data-history") "jobs"
$rm = Read-JobWorking
Check ($rm.ok -and $enc.GetString($rm.bytes) -ceq '{}') "(9h) a library of named jobs (and their history under data-history/jobs/) is not a copy of the WORKING slot: {} as before"
# the ways back are not closed: opening a named job and a plain save both make the slot again, and then it reads
$d = New-Case
[void](Save-JobNamed 'keepme' (B $j1) $false)
Remove-Item -LiteralPath $jobFile -Force -ErrorAction SilentlyContinue                         # a save as also writes the working slot; the case is its absence
Remove-Item -LiteralPath (Join-Path $d "data-history") -Recurse -Force -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText(($jobFile + ".bak"), '{}', $enc)
Check ((Read-JobWorking).code -ceq 'job_working_missing_copy') "(9h) fixture: a missing slot with a .bak is refused"
$sj = Save-JobWorking (B $j2) "none" $false
Check ($sj.ok -and (Read-JobWorking).ok -and $enc.GetString((Read-JobWorking).bytes) -ceq $j2) "(9h) a save (base none: the page saw no working job) still makes the slot, and it then reads"
Remove-Item -LiteralPath $jobFile -Force
$oj = Open-JobNamed 'keepme'
Check ($oj.ok -and (Read-JobWorking).ok -and $enc.GetString((Read-JobWorking).bytes) -ceq $j1) "(9h) opening a named job still makes the slot, and it then reads"
# the function's own text: no write, no copy, no history call in the missing-file branch
$rjText = [string](@((Get-ServerFunctionText $srv @('Read-JobWorking'))) -join "")
$missingBranch = $rjText.Substring(0, $rjText.IndexOf('$raw = $null'))
Check ($missingBranch -match 'Get-SavedFileExtraCopies' -and $missingBranch -notmatch 'Save-UnreadableDataCopy|WriteAll|Add-HistoryCopy|Copy-Item|Move-Item|Remove-Item|Set-Content|Out-File') "(9h) the missing-slot branch reads the folder only: it calls no copy, no write and no history function"

# =============================== (10) concurrent writers ===============================
$d = New-Case
[void](Save-JobNamed 'shared' (B ('{"v":"' + ('A' * 200000) + '"}')) $false)
$worker = {
    param($fnText, $jf, $jd, $letter, $rounds, $mode)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($fnText))
    $jobFile = $jf; $jobsDir = $jd
    $script:jobAtomicBeforeSwap = $null
    $enc = New-Object System.Text.UTF8Encoding($false)
    $out = @{ ok = 0; failed = 0; torn = 0; reads = 0; other = @() }
    for ($i = 0; $i -lt $rounds; $i++) {
        try {
            if ($mode -eq 'write') {
                $payload = $enc.GetBytes('{"v":"' + ([string]$letter * 200000) + '"}')
                $r = Save-JobNamed 'shared' $payload $true
                if ($r.ok) { $out.ok++ } else { $out.failed++; $out.other += [string]$r.code }
                $r2 = Save-JobWorking $payload "" $true
                if (-not $r2.ok) { $out.other += [string]$r2.code }
            } else {
                $p = Join-Path $jd 'shared.json'
                $b = $null
                try { $b = [System.IO.File]::ReadAllBytes($p) } catch { continue }
                $out.reads++
                $t = $enc.GetString($b)
                $o = $t | ConvertFrom-Json
                $v = [string]$o.v
                if ($v.Length -ne 200000 -or ($v.Replace([string]$v[0], "")).Length -ne 0) { $out.torn++ }
                $rw = Read-JobWorking
                if ($rw.ok -and $rw.exists) {
                    $o2 = $enc.GetString($rw.bytes) | ConvertFrom-Json
                    $v2 = [string]$o2.v
                    if ($v2.Length -ne 200000 -or ($v2.Replace([string]$v2[0], "")).Length -ne 0) { $out.torn++ }
                }
            }
        } catch { $out.other += ("EXC " + $_.Exception.Message) }
    }
    return $out
}
$pool = New-Object System.Collections.ArrayList
foreach ($mode in @(@('B', 'write'), @('C', 'write'), @('D', 'write'), @('E', 'write'), @('r1', 'read'), @('r2', 'read'))) {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($worker).AddArgument($fnText).AddArgument($jobFile).AddArgument($jobsDir).AddArgument($mode[0]).AddArgument($(if ($mode[1] -eq 'write') { 15 } else { 60 })).AddArgument($mode[1])
    [void]$pool.Add(@{ ps = $ps; handle = $ps.BeginInvoke(); mode = $mode[1] })
}
$results = @()
foreach ($w in $pool) { try { $results += ,@($w.ps.EndInvoke($w.handle))[0] } catch { $results += ,@{ ok = 0; failed = 0; torn = 0; reads = 0; other = @("END " + $_.Exception.Message) } }; $w.ps.Dispose() }
$torn = 0; $okW = 0; $reads = 0; $other = @()
foreach ($r in $results) { $torn += [int]$r.torn; $okW += [int]$r.ok; $reads += [int]$r.reads; $other += @($r.other) }
$finalT = T (Join-Path $jobsDir 'shared.json')
$finalO = $finalT | ConvertFrom-Json
$fv = [string]$finalO.v
Check ($torn -eq 0 -and $reads -gt 0) ("(10) four writers and two readers on the same job and the working slot: " + $reads + " reads, none of them torn")
Check ($okW -gt 0 -and $fv.Length -eq 200000 -and $fv.Replace([string]$fv[0], "").Length -eq 0 -and 'BCDE'.Contains([string]$fv[0])) ("(10) the file ends as one writer's whole payload (" + $okW + " writes succeeded)" + $(if ($other.Count) { " - other answers: " + ((@($other) | Select-Object -Unique) -join ", ") } else { "" }))
Check (@(Get-ChildItem -LiteralPath $jobsDir -Force | Where-Object { $_.Name -like '*.tmp' -or $_.Name -like '*.rename' }).Count -eq 0 -and @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like '*.tmp' }).Count -eq 0) "(10) and no temporary copy is left in either folder"
$unexpected = @($other | Where-Object { $_ -notlike 'job_write_failed' -and $_ -ne '' })
Check ($unexpected.Count -eq 0) ("(10) the only refusal a concurrent write may meet is job_write_failed (a swap another process held)" + $(if ($unexpected.Count) { " - got: " + (($unexpected | Select-Object -Unique) -join ", ") } else { "" }))

# =============================== (11) a job from before the origin had a frame ===============================
$d = New-Case
$old = '{"saved_at":"2026-10-01T08:00:00Z","name":"old board","components":[{"ref":"R1","x":1.5,"y":2.5}],"board_origin":{"x_mm":12,"y_mm":34}}'
[void][System.IO.Directory]::CreateDirectory($jobsDir)
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir "old board.json"), (B $old))
$oo = Open-JobNamed 'old board'
Check ($oo.ok -and $oo.text -ceq $old -and (T $jobFile) -ceq $old -and ([string]$oo.text).IndexOf('"frame"') -lt 0) "(11) a job saved before the origin carried a frame opens exactly as it was: the store adds no frame, invents no source"
$rj = Read-JobWorking
Check ($rj.ok -and $enc.GetString($rj.bytes) -ceq $old) "(11) and the working slot reads it back unchanged"

# =============================== (13) boundaries, failures and the cases a tidy test skips ===============================
# The size limits, exactly: one byte under, at, and one over.
function New-PaddedJob([long]$total) {
    $head = '{"p":"'; $tail = '"}'
    $n = [int]($total - $head.Length - $tail.Length)
    return ,$enc.GetBytes($head + ('a' * $n) + $tail)
}
$maxB = [long]$lim.max_bytes
$pjUnder = New-PaddedJob ($maxB - 1); $pjAt = New-PaddedJob $maxB; $pjOver = New-PaddedJob ($maxB + 1)
Check ($pjUnder.Length -eq ($maxB - 1) -and $pjAt.Length -eq $maxB -and $pjOver.Length -eq ($maxB + 1)) "(13) (setup) three jobs of exactly limit-1, limit and limit+1 bytes"
Check ((Read-JobText $pjUnder).ok -and (Read-JobText $pjAt).ok -and -not (Read-JobText $pjOver).ok -and (Read-JobText $pjOver).code -ceq 'job_too_large') "(13) Read-JobText: limit-1 and exactly the limit are accepted, limit+1 is refused (job_too_large)"
$d = New-Case
[System.IO.File]::WriteAllBytes($jobFile, $pjAt)
$rbAt = Read-JobWorking
[System.IO.File]::WriteAllBytes($jobFile, $pjOver)
$rbOver = Read-JobWorking
Check ($rbAt.ok -and $rbAt.bytes.Length -eq $maxB -and -not $rbOver.ok -and $rbOver.code -ceq 'job_too_large') "(13) Read-JobWorking: a working slot of exactly the limit is read, one byte more is refused (job_too_large)"
$d = New-Case
$sNamedAt = Save-JobNamed 'edge' $pjAt $false
Check ($sNamedAt.ok -and (Get-Item -LiteralPath (Join-Path $jobsDir 'edge.json')).Length -eq $maxB) "(13) a job of exactly the limit is saved under a name"
# the three ways a working slot can be refused: what was kept differs, so the code differs
$d = New-Case
$fsb2 = [System.IO.File]::Create($jobFile); $fsb2.SetLength($maxB + 1); $fsb2.Dispose()
$rwBig = Read-JobWorking
$unr = @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like 'job.json.unreadable-*' })
Check (-not $rwBig.ok -and $rwBig.exists -and $rwBig.code -ceq 'job_too_large' -and $rwBig.why -like '*no copy was made*' -and $unr.Count -eq 0 -and (Get-Item -LiteralPath $jobFile).Length -eq ($maxB + 1)) "(13) a working slot over the limit: job_too_large, NOT read, NO copy made (the answer says so), the file untouched"
[System.IO.File]::WriteAllBytes($jobFile, (B $j1))
$lockFs2 = New-Object System.IO.FileStream($jobFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
$lockBlocked = $false
try { [void][System.IO.File]::ReadAllBytes($jobFile) } catch { $lockBlocked = $true }
$rwLock = Read-JobWorking
$lockFs2.Dispose()
$unr2 = @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like 'job.json.unreadable-*' })
Check ($lockBlocked -and -not $rwLock.ok -and $rwLock.exists -and $rwLock.code -ceq 'job_unreadable' -and $rwLock.why -like '*No copy was made*' -and $unr2.Count -eq 0 -and (T $jobFile) -ceq $j1) "(13) a working slot that is LOCKED cannot be read: job_unreadable, NO copy made (the answer says so), the file untouched (the lock really blocked a read: $lockBlocked)"
[System.IO.File]::WriteAllBytes($jobFile, [byte[]](0xFF, 0xFE, 0x41, 0x00))
$rwBad = Read-JobWorking
$unr3 = @(Get-ChildItem -LiteralPath $d -Force | Where-Object { $_.Name -like 'job.json.unreadable-*' })
Check (-not $rwBad.ok -and $rwBad.code -ceq 'job_working_unusable' -and $rwBad.code -cne 'job_unreadable' -and $rwBad.why -like '*job.json.unreadable-*beside it*' -and $unr3.Count -eq 1 -and $rwBad.kept -ceq $unr3[0].FullName -and -not [System.IO.Directory]::Exists((Join-Path $jobsDir '.kept'))) "(13) a working slot whose CONTENT is bad: job_working_unusable (a different code from a lock), the copy is beside job.json and not in jobs/.kept"
$kept3 = [System.IO.File]::ReadAllBytes($unr3[0].FullName)
Check ($kept3.Length -eq 4 -and $kept3[0] -eq 0xFF) "(13) ... and the copy is byte for byte what was there"
# what the open keeps, at the edges of «nothing worth keeping»
$d = New-Case
[void](Save-JobNamed 'target' (B $j1) $false)
[System.IO.File]::WriteAllBytes($jobFile, (B '{}'))
$oe1 = Open-JobNamed 'target'
$keptE1 = @(Get-KeptFiles 'working.replaced-*').Count
[System.IO.File]::WriteAllBytes($jobFile, (B '{ }'))
$oe2 = Open-JobNamed 'target'
$keptE2 = @(Get-KeptFiles 'working.replaced-*').Count
[System.IO.File]::WriteAllBytes($jobFile, (B '{"a":1}'))
$oe3 = Open-JobNamed 'target'
$keptE3 = @(Get-KeptFiles 'working.replaced-*').Count
Check ($oe1.ok -and $keptE1 -eq 0 -and $oe1.kept -ceq "") "(13) open over a working slot that holds {} (two bytes: nothing was ever saved there) keeps nothing"
Check ($oe2.ok -and $keptE2 -eq 1 -and $oe3.ok -and $keptE3 -eq 2) "(13) open over '{ }' (three bytes) or a minimal job keeps a copy: the keep is for anything longer than two bytes, however little it holds"
# the list is sorted by name whatever order the jobs were made in
$d = New-Case
foreach ($nm in @('c', 'B', 'a')) { [void](Save-JobNamed $nm (B $j1) $false) }
Check (((@((Get-JobListView).jobs) | ForEach-Object { $_.name }) -join ",") -ceq 'a,B,c') "(13) the list is sorted by name (case-insensitively) whatever order the jobs were saved in: a, B, c after saving c, B, a"
# The order a file system hands the names over is not a promise (tmpfs hands them back newest first, which here IS alphabetical, NTFS alphabetically), so the check above could pass with
# no sort at all. Here the hand-over is made the WORST order (descending), so only Get-JobNames' own sort can put the list right.
function Get-ChildItem { param([string]$LiteralPath, [switch]$File, [switch]$Force, $ErrorAction) Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $LiteralPath -File:$File -Force:$Force -ErrorAction SilentlyContinue | Sort-Object { $_.Name } -Descending }
$worstOrder = ""
try { $worstOrder = ((@(Get-JobNames) | ForEach-Object { $_.name }) -join ",") } finally { Remove-Item -LiteralPath Function:\Get-ChildItem -ErrorAction SilentlyContinue }
Check ($worstOrder -ceq 'a,B,c' -and $null -eq (Get-Command Get-ChildItem -CommandType Function -ErrorAction SilentlyContinue)) "(13) the list is sorted by name by the function itself: handed the files in descending order (c, B, a) it still answers a, B, c"
# a body that is only whitespace is not a job; a forced write with a malformed base is still refused
Check ((Read-JobText (B '   ')).code -ceq 'job_not_json' -and (Read-JobText (B "`n")).code -ceq 'job_not_json' -and (Read-JobText (B " `r`n `t")).code -ceq 'job_not_json') "(13) a body of whitespace only is job_not_json"
$d = New-Case
[void](Save-JobWorking (B $j1) "" $false)
$fbad = Save-JobWorking (B $j2) 'zz' $true $true
Check (-not $fbad.ok -and $fbad.code -ceq 'job_base_invalid' -and (T $jobFile) -ceq $j1 -and @(Get-KeptFiles '*').Count -eq 0) "(13) force does not excuse a malformed base: job_base_invalid, nothing written, nothing kept"
# a base that is a REAL revision with a newline after it, and in capitals, is not a revision
$shaReal = Get-JobBytesSha256 (B $j1)
$bReal = @(($shaReal + "`n"), $shaReal.ToUpper(), (" " + $shaReal), ($shaReal + " "))
$bbReal = @($bReal | Where-Object { $r = Save-JobWorking (B $j2) $_ $false; $r.ok -or $r.code -cne 'job_base_invalid' })
Check ($bbReal.Count -eq 0 -and (T $jobFile) -ceq $j1) "(13) a real 64-hex revision with a newline or a space around it, or in capitals, is not a revision (job_base_invalid): the check is anchored at both ends"
# device names and the names next to them
$devRefused = @('con.a.b', 'nul.txt.bak', 'com1.x.y', 'LPT9.', 'Prn.a', 'AUX.b.c.d', 'com9.json')
$devAccepted = @('console.a', 'conx', 'com10', 'lpt0', 'nulx.y', 'auxiliary', 'com', 'a.con', 'a.nul')
$devBadR = @($devRefused | Where-Object { (Test-JobName $_).ok })
$devBadA = @($devAccepted | Where-Object { -not (Test-JobName $_).ok })
Check ($devBadR.Count -eq 0) ("(13) a device name is refused whatever follows its first dot (con.a.b, nul.txt.bak, com1.x.y, Prn.a, ...)" + $(if ($devBadR.Count) { " - ACCEPTED: " + ($devBadR -join " | ") } else { "" }))
Check ($devBadA.Count -eq 0) ("(13) and a name that only STARTS like one, or holds one after a dot, is a name (console.a, conx, com10, lpt0, auxiliary, a.con)" + $(if ($devBadA.Count) { " - REFUSED: " + ($devBadA -join " | ") } else { "" }))
# a combining mark that has no composed form is part of a letter and is a name; the decomposed spelling of a letter that has one is not
$arKasra = ([string][char]0x0628 + [char]0x0650)
Check ((Test-JobName $arKasra).ok -and (Test-JobName ($arKasra + [char]0x0631)).ok -and -not (Test-JobName ("a" + [char]0x0301)).ok -and (Test-JobName ([string][char]0x00E1)).ok) "(13) a letter with a mark that stays decomposed in normal form C (ب + kasra) is a name; a + combining acute (it has a composed form) is refused, the composed letter is accepted"

# failures, injected: each of the four actions meets a disk that will not take it, and says so with the file left as it was
$d = New-Case
[void](Save-JobNamed 'stay' (B $j1) $false)
$workBefore = T $jobFile
$script:jobAtomicBeforeSwap = { param($tmp, $full) throw [System.IO.IOException]::new("disk full") }
$sf1 = Save-JobNamed 'fresh' (B $j2) $false
$script:jobAtomicBeforeSwap = $null
Check (-not $sf1.ok -and $sf1.code -ceq 'job_write_failed' -and $sf1.why -like '*disk full*' -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'fresh.json')) -and (T $jobFile) -ceq $workBefore -and (Get-JobLast).name -ceq 'stay') "(13) save as on a disk that will not take it: job_write_failed with the reason; no named file, the working slot and the pointer as they were"
$script:jobAtomicBeforeSwap = { param($tmp, $full) if ([System.IO.Path]::GetFileName($full) -ceq 'job.json') { throw [System.IO.IOException]::new("locked second file") } }
$sf2 = Save-JobNamed 'half' (B $j2) $false
$script:jobAtomicBeforeSwap = $null
Check ($sf2.ok -and -not $sf2.working_ok -and $sf2.working_why -like '*locked second file*' -and (T (Join-Path $jobsDir 'half.json')) -ceq $j2 -and (T $jobFile) -ceq $workBefore -and (Get-JobLast).name -ceq 'half') "(13) save as where the named file is written and the working slot is not: ok, working_ok false with the reason, the named job is on disk, the working slot as it was"
[System.IO.File]::WriteAllBytes($jobFile, (B $j3))
$script:jobAtomicBeforeSwap = { param($tmp, $full) if ([System.IO.Path]::GetFileName($full) -ceq 'job.json') { throw [System.IO.IOException]::new("locked") } }
$of1 = Open-JobNamed 'stay'
$script:jobAtomicBeforeSwap = $null
Check (-not $of1.ok -and $of1.code -ceq 'job_write_failed' -and (T $jobFile) -ceq $j3 -and (Get-JobLast).name -ceq 'half') "(13) open where the working slot cannot be written: refused (job_write_failed), the working slot as it was (the unsaved work in it was also kept first, so nothing was lost either way), the pointer not moved"
$dirInWay = Join-Path $jobsDir 'taken.json'
[void][System.IO.Directory]::CreateDirectory($dirInWay)
$rf1 = Rename-JobNamed 'stay' 'taken'
Check (-not $rf1.ok -and $rf1.code -ceq 'job_write_failed' -and [System.IO.File]::Exists((Join-Path $jobsDir 'stay.json')) -and (T (Join-Path $jobsDir 'stay.json')) -ceq $j1) "(13) rename onto a path a directory stands on: refused (job_write_failed), the job still under its own name with its content"
Remove-Item -LiteralPath $dirInWay -Recurse -Force
$bakKept = Join-Path $jobsDir '.kept'
if ([System.IO.Directory]::Exists($bakKept)) { Remove-Item -LiteralPath $bakKept -Recurse -Force }
[System.IO.File]::WriteAllText($bakKept, "a file where the folder should be")
$xf1 = Remove-JobNamed 'stay'
Remove-Item -LiteralPath $bakKept -Force
Check (-not $xf1.ok -and $xf1.code -ceq 'job_keep_failed' -and [System.IO.File]::Exists((Join-Path $jobsDir 'stay.json'))) "(13) delete where the copy cannot be kept: refused (job_keep_failed), the job is still there"


# =============================== (12) the routes, in the source ===============================
$text = [string]$srv.server.text
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errs)
function Get-Route([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like ('$urlPath -eq "' + $path + '"*') }, $true) | Select-Object -First 1
    if ($null -eq $if) { return $null }
    return $if.Clauses[0].Item2.Extent.Text
}
$routes = @('/api/job/save', '/api/job/load', '/api/jobs/list', '/api/jobs/load', '/api/jobs/save', '/api/jobs/rename', '/api/jobs/delete')
$bodies = @{}
foreach ($rt2 in $routes) { $bodies[$rt2] = Get-Route $rt2 }
Check (@($routes | Where-Object { $null -eq $bodies[$_] }).Count -eq 0) "(12) the seven job routes are in the server: /api/job/save, /api/job/load and the five /api/jobs/* (the two legacy routes keep their paths)"
$named = @('/api/jobs/load', '/api/jobs/save', '/api/jobs/rename', '/api/jobs/delete', '/api/job/save')
Check (@($named | Where-Object { $bodies[$_] -notmatch 'Get-JobQuery \$request' -or $bodies[$_] -match 'QueryString' }).Count -eq 0) "(12) every route that takes a name reads its query through Get-JobQuery (UTF-8), never through the listener's QueryString"
$namePos = @($named | Where-Object { $_ -ne '/api/job/save' } | Where-Object { $b = $bodies[$_]; $b -notmatch '(Open|Save|Rename|Remove)-JobNamed' })
Check ($namePos.Count -eq 0) "(12) every named-job route calls the store's function for its action (which validates the name), not a path of its own"
$joins = New-Object System.Collections.ArrayList
$jobFnAsts = @($srv.server.top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($_.Name -match '-Job' -or $_.Name -eq 'Save-UnreadableDataCopy') })
foreach ($fa2 in $jobFnAsts) {
    foreach ($c in @($fa2.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Join-Path', 'Copy-Item', 'Move-Item', 'Remove-Item') }, $true))) { [void]$joins.Add($fa2.Name + ": " + $c.Extent.Text) }
}
foreach ($rt2 in $routes) { foreach ($c in @(([System.Management.Automation.Language.Parser]::ParseInput($bodies[$rt2], [ref]$tokens, [ref]$errs)).FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Join-Path', 'Copy-Item', 'Move-Item', 'Remove-Item') }, $true))) { [void]$joins.Add($rt2 + ": " + $c.Extent.Text) } }
$pinned = @(
    'Get-JobPath: Join-Path $root ($name + ".json")',
    'Write-JobBytesAtomic: Join-Path $dir ("." + [System.IO.Path]::GetFileName($full) + "." + [guid]::NewGuid().ToString("N") + ".tmp")',
    'Keep-JobCopy: Join-Path ([string]$jobsDir) ".kept"',
    'Keep-JobCopy: Join-Path $dir ($label + "." + $reason + "-" + $stamp + "-" + $sha + ".json")',
    'Get-JobLast: Join-Path ([string]$jobsDir) ".last.json"',
    'Set-JobLast: Join-Path ([string]$jobsDir) ".last.json"',
    'Clear-JobLast: Join-Path ([string]$jobsDir) ".last.json"',
    'Save-UnreadableDataCopy: Copy-Item -LiteralPath $path -Destination $dest -ErrorAction Stop'
)
$unpinned = @($joins | Where-Object { $pinned -cnotcontains $_ })
Check ($unpinned.Count -eq 0) ("(12) every place the job store builds a path or touches a file by a built path is one this test has read (" + $joins.Count + " found)" + $(if ($unpinned.Count) { " - NOT READ: " + ($unpinned -join " | ") } else { "" }))
$orderBad = @()
foreach ($rt2 in @('/api/jobs/load', '/api/jobs/save', '/api/jobs/rename', '/api/jobs/delete')) {
    $b = $bodies[$rt2]
    $act = [regex]::Match($b, '(Open|Save|Rename|Remove)-JobNamed').Index
    $jr = $b.IndexOf('Write-Journal')
    $sj = [Math]::Max($b.LastIndexOf('Send-Json'), $b.LastIndexOf('Send-JsonText'))
    $ref = $b.LastIndexOf('Send-Refusal')   # the refusal of the ACTION: a save's earlier refusals are about its body, which comes before
    if (-not ($act -gt 0 -and $ref -gt $act -and $jr -gt $ref -and $sj -gt $jr)) { $orderBad += $rt2 }
}
Check ($orderBad.Count -eq 0) "(12) each named-job route acts, then refuses on failure, then records, then answers (a refusal is recorded by Send-Refusal; a change only after it is made)"
Check ($bodies['/api/jobs/list'] -notmatch 'Write-Journal' -and $bodies['/api/jobs/list'] -notmatch 'Save-|Write-|Keep-|Set-JobLast') "(12) the list route writes nothing and records nothing"
Check ($text -match 'readOnly[^\r\n]*"/api/jobs/list"' -and $text -notmatch 'readOnly[^\r\n]*"/api/jobs/(save|load|rename|delete)"') "(12) only the list is on the busy gate's read-only list; every route that writes a job is not"
$sendIt = @($routes | Where-Object { $bodies[$_] -match 'Send-UdpToHead|Send-Head-Udp|Send-Gantry-Udp|Zmc-Exec|ZMC_Execute|UdpClient' })
Check ($sendIt.Count -eq 0) "(12) no job route sends a datagram or calls the controller"
$legacy = $bodies['/api/job/save']
Check ($legacy -match 'Save-JobWorking \$jb\.bytes \(\[string\]\$jq\["base"\]\) \$jforce \$jforce' -and $legacy -match '"job_replace_forced"' -and $legacy -match 'kept = \[string\]\$jsv\.kept') "(12) POST /api/job/save passes force=1 as keepDisplaced too (the version a forced replace displaces is kept first), journals the replacement with the kept copy, and answers with a kept field"
Check ($legacy -match 'Save-JobWorking' -and $legacy -match '"job_save"' -and $legacy -match 'Send-Refusal \$jt\.why \$jt\.code') "(12) POST /api/job/save still answers success=true, and still says 'Job is not valid JSON' for a body that is not JSON (the refusal text is the store's)"

Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
