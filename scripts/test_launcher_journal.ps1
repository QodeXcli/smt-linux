# Offline test of the launcher's journal step (journal plan step 8): the data root, its spool
# lines, the log rotation and the disarm result at the window's close.
#
#   pwsh -NoProfile -File scripts/test_launcher_journal.ps1
#   (on the machine PC: %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -File scripts\test_launcher_journal.ps1)
#
# It parses Launch-SMT-Studio.ps1 and takes the REAL Get-DataRoot, ConvertTo-LauncherArg,
# Get-MonoMs, New-LauncherJournal, Write-LauncherEvent, Invoke-LogRotation,
# Get-DisarmPostResult, Invoke-DisarmPost, Stop-Started and Open-ProcessHandle out of it, without running its top
# level (no window, no WinForms; the only processes it starts and stops are its own sleepers, in
# section 8). Everything it writes is under a temporary folder it removes; the disarm POSTs go
# to loopback ports it opens itself. No machine address is used and nothing is sent to the ZMC
# or a vendor board.
#
#   (1) The source: it parses, starts with a UTF-8 BOM and uses nothing Windows PowerShell 5.1
#       lacks; Stop-Ours also matches journal_service.py; the previous logs are rotated before
#       the first process starts; the journal service starts first (hidden, --data-root,
#       --code-root, logs\journal.log and journal.err.log) with no readiness gate, then the
#       camera service, then the server with -DataRoot; launcher.start follows the three starts
#       and comes before the wait for the server, with the data root's problem; at the window's
#       close the disarm POST, then launcher.session_end, then a 500 ms wait, then Stop-Ours,
#       then spool.close; every way out writes launcher.session_end and spool.close and only
#       then its message box, with nothing after the box but the exit; a server that never
#       started (Start-Process threw) is recorded as server_not_started before the wait, and a
#       browser that never opened as ui_not_started between the disarm POST and the kill; a start
#       that fails stops what it started with Stop-Started, between the two lines, never with
#       Stop-Ours, and says
#       "start failed: <how>" in msg; each line is written through FileStream(Append,
#       WriteThrough) and Flush($true) before Dispose; every Write-LauncherEvent names its kind
#       as a registered constant, none an E-stop kind; the clock is made once, outside any
#       function; the journal is set up once the splash shows; the comments over the journal,
#       Stop-Started, Stop-Ours, the failed start, the close and the default-browser branch
#       carry every standing residual.
#   (2) Get-DataRoot: <code folder>/data, SMT_DATA_ROOT honoured (trimmed; blank ignored; a
#       relative one taken from the code folder; every value made a full path; a value that is
#       not a path falls back to <code folder>/data with the reason).
#   (3) ConvertTo-LauncherArg: paths with spaces, quotes, trailing backslashes, a drive root and
#       Persian reach a real program's argv unchanged.
#   (4) Write-LauncherEvent: a no-op without a journal; writes nothing to the pipeline; one
#       file launcher-<utc>-<boot>.jsonl; UTF-8 without BOM, LF only; seq contiguous from 1;
#       t Gregorian under fa-IR and the same instant as t_ms; mono_ms from Get-MonoMs, null
#       without a clock; Persian round-trips through PowerShell and through Python; the lines
#       pass journal_store.py --check-spool; a torn fragment stays on its own line; a folder
#       that cannot be written raises nothing, keeps the error and spends the number, so the
#       loss shows as a gap; data too large or not JSON is replaced by a note.
#   (5) The store reads the launcher's sessions: a disarm "ok" is info, "timeout" and
#       "error: ..." are warnings, a failed start is info; spool.close closes each session
#       (none counted as unclean); boot.pid is the launcher's.
#   (6) Invoke-LogRotation: the non-empty logs move to logs\old\<base>-<UTC>.log, the newest 30
#       per base are kept, a name already taken gets -1, an empty log and every file outside the
#       list are untouched byte for byte; a logs\old that cannot be made raises nothing and
#       moves nothing.
#   (7) The disarm result: "ok" for a 2xx answer, "timeout" for a server that does not answer in
#       time (and for the exceptions Windows PowerShell 5.1 and PowerShell 7 raise for one),
#       "error: <msg>" for a 500 and for a refused connection.
#   (8) Stop-Started: of two sleepers whose command lines both name this folder and
#       journal_service.py (so Stop-Ours would match both), it kills only the one it is given,
#       lists it as {pid, what}, skips a $null entry, a process not started and one that has
#       exited, writes nothing else to the pipeline and raises nothing. Open-ProcessHandle makes
#       an object looked up by id (what 5.1's Start-Process hands back) keep its handle, and
#       raises nothing for $null or a process already gone. Each start is followed by it.
#   (9) Stop-Ours matches the head PLC sidecar (head_link_service.py, step S7b) by its file name
#       with its folder before it, as it matches the journal service; a test run of
#       scripts\test_head_link_service.py from this folder is not matched.
#
# WARNING The journal is a RECORD, not a safety function, and a green run here says nothing about
# the machine. The disarm at the window's close is the software's disarm: "ok" means the server
# took the request, never that a drive switched off. The machine's protection is unchanged: a
# single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected;
# the vendor boards acknowledge nothing; no software stop reaches the head board's Z lifts or
# rotations, and the effect of 106r on a Z lift is unproven.
param([string]$Launcher = (Join-Path $PSScriptRoot "../Launch-SMT-Studio.ps1"))
$ErrorActionPreference = 'Stop'
$launcherPath = (Resolve-Path $Launcher).Path
$repo = Split-Path -Parent $launcherPath
$storePy = Join-Path $repo "journal_store.py"
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($launcherPath, [ref]$tokens, [ref]$errs)
$src = [System.IO.File]::ReadAllText($launcherPath)
$top = $ast.EndBlock.Statements
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$wantFns = 'Get-DataRoot', 'ConvertTo-LauncherArg', 'Get-MonoMs', 'New-LauncherJournal', 'Write-LauncherEvent',
           'Invoke-LogRotation', 'Get-DisarmPostResult', 'Invoke-DisarmPost', 'Stop-Started', 'Open-ProcessHandle'
$fnAsts = @($top | Where-Object { $_ -is $FuncAst -and $wantFns -contains $_.Name })
$fnText = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$script:fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

$sep = [System.IO.Path]::DirectorySeparatorChar
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$base = [System.IO.Path]::GetTempPath().TrimEnd([char[]]@('\', '/')) + $sep + "smt-launcher-test-" + [guid]::NewGuid().ToString("N")
[void][System.IO.Directory]::CreateDirectory($base)

$python = $null
foreach ($c in @("C:\Python314\python.exe", "python3", "python")) {
    $cmd = Get-Command $c -ErrorAction SilentlyContinue
    if ($cmd) { $python = $cmd.Source; break }
}
function Invoke-CheckSpool([string]$path) {
    $out = & $python -I $storePy --check-spool $path
    $code = $LASTEXITCODE
    return [pscustomobject]@{ code = $code; report = (($out -join "`n") | ConvertFrom-Json) }
}
function Read-Lines([string]$path) {
    $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString([System.IO.File]::ReadAllBytes($path))
    return @($text.Split([char]10) | Where-Object { $_ -ne '' })
}

try {
# =============================== (1) the source ===============================
Check ($errs.Count -eq 0) "(1) Launch-SMT-Studio.ps1 parses ($($errs.Count) errors)"
$head = [System.IO.File]::ReadAllBytes($launcherPath)
Check ($head.Length -ge 3 -and $head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF) "(1) Launch-SMT-Studio.ps1 is saved UTF-8 with a BOM, as Windows PowerShell 5.1 needs for its non-ASCII text"
Check ($fnAsts.Count -eq $wantFns.Count) "(1) the launcher defines $($wantFns -join ', ') at its top level (found $($fnAsts.Count))"

# Nothing Windows PowerShell 5.1 lacks, in the launcher or in this test.
$bad51 = @()
foreach ($file in @($launcherPath, $PSCommandPath)) {
    $tk = $null; $er = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tk, [ref]$er)
    foreach ($t in $tk) {
        if (@('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'QuestionMark', 'AndAnd', 'OrOr') -contains [string]$t.Kind) {
            $bad51 += ([System.IO.Path]::GetFileName($file) + ":" + $t.Extent.StartLineNumber + " " + $t.Text)
        }
    }
    $text = [System.IO.File]::ReadAllText($file)
    foreach ($w in @('-AsHashtable', '-Parallel', 'Join-String')) {
        if ($file -eq $launcherPath -and $text.Contains($w)) { $bad51 += ([System.IO.Path]::GetFileName($file) + ": " + $w) }
    }
}
Check ($bad51.Count -eq 0) "(1) no ??, ?., ternary, && or || (nor -AsHashtable, -Parallel, Join-String in the launcher): $($bad51 -join '; ')"

$stopOurs = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Stop-Ours' })
Check ($stopOurs.Count -eq 1 -and $stopOurs[0].Extent.Text.Contains('"*\journal_service.py*"') -and $stopOurs[0].Extent.Text.Contains('"*webui-server.ps1*"') -and $stopOurs[0].Extent.Text.Contains('"*camera_service.py*"') -and $stopOurs[0].Extent.Text.Contains('"*$root*"')) "(1) Stop-Ours stops the journal service as well as the server and the camera service, only from this folder"
# The journal service's pattern is the file's own name with its folder before it, taken from the
# source and run against the two command lines that matter: the launcher's own, and a test run of
# scripts\test_journal_service.py from this folder (which a bare "journal_service.py" would match).
$jPat = $(if ($src -match '\$cl -like "([^"]*journal_service\.py\*)"') { [string]$Matches[1] } else { "" })
Check ($jPat -eq '*\journal_service.py*' -and ('"C:\SMT-Studio\journal_service.py" --data-root "C:\SMT Data"' -like $jPat) -and -not ('C:\SMT-Studio\scripts\test_journal_service.py' -like $jPat)) "(8) Stop-Ours matches the journal service by its file name with its folder before it (pattern '$jPat'): the launcher's own service is stopped, a test run of test_journal_service.py from this folder is not"
# (9) The head PLC sidecar (step S7b, docs/HEAD-BACKEND.md section 2.2) is matched the same way, as "head_link": the command line the server gives it
# (the interpreter with -I, then the quoted script path, then the arguments of Get-HeadLinkArguments) must match, and a test run of
# scripts\test_head_link_service.py from this folder must not. The pattern is taken from the source, as the journal's is.
$hPat = $(if ($src -match '\$cl -like "([^"]*head_link_service\.py\*)"') { [string]$Matches[1] } else { "" })
$hLine = '"C:\Python314\python.exe" -I "C:\SMT-Studio\head_link_service.py" --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-bench --abort-hold-ms 5000'
$hOk = ($hPat -eq '*\head_link_service.py*') -and ($hLine -like $hPat) -and -not ('"C:\Python314\python.exe" -I "C:\SMT-Studio\scripts\test_head_link_service.py"' -like $hPat)
$hBranch = $src.Contains('elseif ($cl -like "*\head_link_service.py*") { $what = "head_link" }')
$hPinned = ($hOk -and $hBranch)
Check $hPinned "(9) Stop-Ours matches the head PLC sidecar by its file name with its folder before it, as head_link (pattern '$hPat'): the server's own sidecar is stopped, a test run of test_head_link_service.py from this folder is not"
# Stop-Started kills through the Process object it was given, whose handle was kept at the start.
# A Stop-Process, taskkill or a kill by process id there would reach a process that took a reused PID.
$ssFn = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Stop-Started' })
$ssText = $(if ($ssFn.Count -eq 1) { $ssFn[0].Extent.Text } else { "" })
Check ($ssText.Contains('$p.Kill()') -and $ssText -notmatch 'Stop-Process|taskkill|Get-Process|-Id\b|\.Kill\(\$') "(8) Stop-Started kills through its own Process object (`$p.Kill()) and by no process id, so a reused PID cannot be reached"

# The top-level commands in the order they appear (function bodies excluded).
$cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object {
    $p = $_.Parent; $inFn = $false
    while ($null -ne $p) { if ($p -is $FuncAst) { $inFn = $true; break }; $p = $p.Parent }
    -not $inFn
} | Sort-Object { $_.Extent.StartOffset })
function Get-CmdName($c) { return [string]$c.GetCommandName() }
$starts = @($cmds | Where-Object { (Get-CmdName $_) -eq 'Start-Process' })
$jStart = @($starts | Where-Object { $_.Extent.Text.Contains('journal_service.py') })
$cStart = @($starts | Where-Object { $_.Extent.Text.Contains('camera_service.py') })
$sStart = @($starts | Where-Object { $_.Extent.Text.Contains('webui-server.ps1') })
$rot = @($cmds | Where-Object { (Get-CmdName $_) -eq 'Invoke-LogRotation' })
$firstStop = @($cmds | Where-Object { (Get-CmdName $_) -eq 'Stop-Ours' })
Check ($jStart.Count -eq 1 -and $cStart.Count -eq 1 -and $sStart.Count -eq 1 -and $jStart[0].Extent.StartOffset -lt $cStart[0].Extent.StartOffset -and $cStart[0].Extent.StartOffset -lt $sStart[0].Extent.StartOffset) "(1) the journal service starts first, then the camera service, then the server"
Check ($rot.Count -eq 1 -and $firstStop.Count -ge 1 -and $firstStop[0].Extent.StartOffset -lt $rot[0].Extent.StartOffset -and $rot[0].Extent.StartOffset -lt $starts[0].Extent.StartOffset -and $rot[0].Extent.Text -match '\$logDir\s+30') "(1) Invoke-LogRotation (keeping 30) runs once, after the leftovers are stopped and before the first process starts"
$jt = $(if ($jStart.Count) { $jStart[0].Extent.Text } else { "" })
Check ($jt.Contains('--data-root') -and $jt.Contains('(ConvertTo-LauncherArg $dataRoot)') -and $jt.Contains('--code-root') -and $jt.Contains('(ConvertTo-LauncherArg $root)') -and $jt.Contains('-WindowStyle Hidden') -and $jt.Contains('$pythonw') -and $jt.Contains('"$logDir\journal.log"') -and $jt.Contains('"$logDir\journal.err.log"')) "(1) the journal service is started hidden with pythonw, --data-root, --code-root, and its output in logs\journal.log and journal.err.log"
$between = ""
if ($jStart.Count -and $cStart.Count) { $between = $src.Substring($jStart[0].Extent.EndOffset, $cStart[0].Extent.StartOffset - $jStart[0].Extent.EndOffset) }
Check (-not $src.Contains('8083') -and $between -notmatch 'Start-Sleep|Test-Up|Invoke-WebRequest|WaitForExit') "(1) nothing waits for the journal service: no readiness gate, no call to its port"
$st = $(if ($sStart.Count) { $sStart[0].Extent.Text } else { "" })
Check ($st.Contains('-DataRoot " + (ConvertTo-LauncherArg $dataRoot)') -and $st.Contains('webui-server.ps1') -and $st.Contains('-NoBrowser')) "(1) the server is given -DataRoot, the same data root as the journal service"
# Each start keeps its process's handle at once (Open-ProcessHandle on the next statement), so
# Stop-Started's Kill() reaches that process and never one that later takes its id.
$pinOk = @()
foreach ($pair in @(@($jStart, '$jr'), @($cStart, '$cam'), @($sStart, '$srv'))) {
    $c = @($pair[0])
    if ($c.Count -ne 1) { $pinOk += "no start for $($pair[1])"; continue }
    $stmt = $c[0].Parent
    while ($null -ne $stmt -and -not ($stmt.Parent -is [System.Management.Automation.Language.StatementBlockAst] -or $stmt.Parent -is [System.Management.Automation.Language.NamedBlockAst])) { $stmt = $stmt.Parent }
    $list = @($stmt.Parent.Statements)
    $k = [Array]::IndexOf($list, $stmt)
    if ($k -lt 0 -or $k + 1 -ge $list.Count -or $list[$k + 1].Extent.Text -ne ('Open-ProcessHandle ' + $pair[1])) { $pinOk += $pair[1] }
}
Check ($pinOk.Count -eq 0) "(1) each Start-Process (journal service, camera service, server) is followed at once by Open-ProcessHandle on its object: missing $($pinOk -join ', ')"
Check (([regex]::Matches($src, '(?m)^\$dataRoot = Get-DataRoot \$root \$dataRootWhy\s*$')).Count -eq 1 -and ([regex]::Matches($src, '(?m)^\$dataRootWhy = @\{ problem = "" \}\s*$')).Count -eq 1 -and ([regex]::Matches($src, '(?m)^\$launcherJournal = New-LauncherJournal \$dataRoot\s*$')).Count -eq 1) "(1) the data root is resolved once, by Get-DataRoot with a dictionary for its problem, and the launcher's journal is set up from it"
$splashAt = $src.IndexOf('$splash.Show()')
$jSetAt = $src.IndexOf('$launcherJournal = New-LauncherJournal $dataRoot')
Check ($splashAt -gt 0 -and $jSetAt -gt $splashAt -and $sStart.Count -eq 1 -and $jSetAt -lt $starts[0].Extent.StartOffset) "(1) the launcher's journal is set up once the splash shows (a slow data folder delays a launch the operator can see), before anything starts"

# Each line is written through to the disk (the reason the step exists: a launcher.session_end
# that sits in the OS cache is lost when the PC loses power after the window closes). A test on
# Linux cannot see durability, so this source check is the guard.
$wleFn = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Write-LauncherEvent' })
$fsOk = $false
if ($wleFn.Count -eq 1) {
    $fsNew = @($wleFn[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$f' }, $true))
    $members = @($wleFn[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Expression.Extent.Text -eq '$f' }, $true))
    $flush = @($members | Where-Object { $_.Member.Extent.Text -eq 'Flush' -and @($_.Arguments).Count -eq 1 -and $_.Arguments[0].Extent.Text -eq '$true' })
    $write = @($members | Where-Object { $_.Member.Extent.Text -eq 'Write' })
    $dispose = @($members | Where-Object { $_.Member.Extent.Text -eq 'Dispose' })
    $tries = @($wleFn[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally -and $n.Finally.Extent.Text -match '\$f\.Dispose\(\)' }, $true))
    $flushInBody = $false
    if ($tries.Count -eq 1 -and $flush.Count -eq 1) {
        $flushInBody = ($flush[0].Extent.StartOffset -ge $tries[0].Body.Extent.StartOffset -and $flush[0].Extent.EndOffset -le $tries[0].Body.Extent.EndOffset)
    }
    $fsText = $(if ($fsNew.Count -eq 1) { $fsNew[0].Right.Extent.Text } else { "" })
    $fsOk = ($fsNew.Count -eq 1 -and $fsText -match '^New-Object System\.IO\.FileStream\(' -and $fsText.Contains('([System.IO.FileMode]::Append)') -and $fsText.Contains('([System.IO.FileAccess]::Write)') -and $fsText.Contains('([System.IO.FileOptions]::WriteThrough)') -and
             $flush.Count -eq 1 -and $write.Count -ge 1 -and $dispose.Count -eq 1 -and $flushInBody -and
             $write[$write.Count - 1].Extent.StartOffset -lt $flush[0].Extent.StartOffset -and $flush[0].Extent.StartOffset -lt $dispose[0].Extent.StartOffset)
}
Check $fsOk "(1) Write-LauncherEvent opens its file as FileStream(Append, Write, WriteThrough), writes, calls Flush(`$true) in the try body and Dispose() in its finally, in that order"

$wle = @($cmds | Where-Object { (Get-CmdName $_) -eq 'Write-LauncherEvent' })
$kinds = @()
$notConst = @()
foreach ($c in $wle) {
    $e = @($c.CommandElements)
    if ($e.Count -ge 2 -and $e[1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $kinds += $e[1].Value } else { $notConst += $c.Extent.Text }
}
$allWle = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-LauncherEvent' }, $true))
Check ($notConst.Count -eq 0 -and $allWle.Count -eq $wle.Count -and $wle.Count -ge 5) "(1) every Write-LauncherEvent call is at the top level and names its kind as a constant ($($wle.Count) calls)"
$kindSet = @($kinds | Sort-Object -Unique)
Check ((($kindSet -join ',') -eq 'launcher.session_end,launcher.start,spool.close') -and -not @($kinds | Where-Object { $_ -match '(^|\.)e_?stop' }).Count) "(1) the launcher writes launcher.start, launcher.session_end and spool.close, and no E-stop kind ($($kindSet -join ', '))"
$jAssign = $src.IndexOf('$launcherJournal = New-LauncherJournal')
Check ($wle.Count -ge 1 -and $wle[0].Extent.StartOffset -gt $jAssign -and $jAssign -gt 0) "(1) no event is written before the launcher's journal is set up"

$lStart = @($wle | Where-Object { $_.CommandElements[1].Value -eq 'launcher.start' })
$waitAt = $src.IndexOf('while (-not (Test-Up))')
Check ($lStart.Count -eq 1 -and $sStart.Count -eq 1 -and $lStart[0].Extent.StartOffset -gt $sStart[0].Extent.EndOffset -and $lStart[0].Extent.StartOffset -lt $waitAt) "(1) launcher.start is written once the three processes are started, before the wait for the server"
$ls = $(if ($lStart.Count) { $lStart[0].Extent.Text } else { "" })
Check ($ls -match 'python_found\s*=' -and $ls -match 'data_root\s*=\s*\$dataRoot' -and $ls -match 'data_root_problem\s*=\s*\[string\]\$dataRootWhy\.problem' -and $ls -match 'pids\s*=\s*\$pids' -and $ls -match '\bpid\s*=\s*\$PID' -and $ls -match 'rotation\s*=\s*\$rotation') "(1) launcher.start carries python_found, data_root and its problem, pids, the launcher's pid and the rotation"
$startedAt = $src.IndexOf('$started = @(')
$startedText = $(if ($startedAt -gt 0) { $src.Substring($startedAt, [Math]::Max(0, $src.IndexOf(')', $startedAt + 13) - $startedAt + 1)) } else { "" })
Check ($startedAt -gt $sStart[0].Extent.EndOffset -and $startedAt -lt $waitAt -and $startedText -match '@\{ what = "server"; proc = \$srv \}' -and $startedText -match '@\{ what = "camera"; proc = \$cam \}' -and $startedText -match '@\{ what = "journal"; proc = \$jr \}') "(1) `$started holds the Process objects of the server, the camera service and the journal service this launch started, before the wait"
Check ($src -match '\$pids = @\{ server = \$srvPid; journal = \$null; camera = \$null \}' -and $src -match '\$pids\.journal = \[int\]\$jr\.Id' -and $src -match '\$pids\.camera = \[int\]\$cam\.Id') "(1) pids names the server, the journal service and the camera service"

# The window's close, in order.
$closeAt = $src.IndexOf('$uiProc.WaitForExit()')
$seq = @('$uiProc.WaitForExit()', 'Invoke-DisarmPost "http://localhost:$port/api/arm?on=0" 5', 'Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = $disarmPost; ps_pid = $srvPid',
         'Start-Sleep -Milliseconds 500', '$stopped = @(Stop-Ours)', 'Write-LauncherEvent "spool.close" @{ stopped = $stopped }')
$at = @(); $from = 0
foreach ($s in $seq) { $i = $src.IndexOf($s, $from); $at += $i; if ($i -ge 0) { $from = $i + 1 } }
Check ($closeAt -gt 0 -and -not ($at -contains -1)) "(1) at the window's close: the disarm POST (5 s), launcher.session_end with disarm_post and ps_pid, 500 ms, Stop-Ours, spool.close, in that order"
# The window ends where the browser branch starts, not at the first '} else {' after the close: since step S4 the session_end call
# holds an inline '$(if ... } else { ... })' (Launch-SMT-Studio.ps1), which that first '} else {' would match, and the window would lose
# the Stop-Ours call. The marker occurs once in the launcher; if it is missing the window is empty and the check fails.
$browserAt = $(if ($closeAt -gt 0) { $src.IndexOf('Start-Process "http://localhost:$port/index.html"', $closeAt, [System.StringComparison]::Ordinal) } else { -1 })
$closeText = $(if ($closeAt -gt 0 -and $browserAt -gt $closeAt) { $src.Substring($closeAt, $browserAt - $closeAt) } else { "" })
Check (([regex]::Matches($closeText, 'Stop-Ours')).Count -eq 1 -and ([regex]::Matches($closeText, 'Invoke-DisarmPost')).Count -eq 1) "(1) the close posts the disarm once and stops the services once"

# Every way out of the launcher ends its spool with spool.close, after its launcher.session_end.
$exits = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true))
$exitOk = $true
foreach ($x in $exits) {
    $blk = $x.Parent
    $t = $blk.Extent.Text
    $rel = $x.Extent.StartOffset - $blk.Extent.StartOffset
    $ci = $t.LastIndexOf('Write-LauncherEvent "spool.close"', $rel)
    $si = $t.LastIndexOf('Write-LauncherEvent "launcher.session_end"', $rel)
    if ($ci -lt 0 -or $si -lt 0 -or $si -gt $ci) { $exitOk = $false }
}
$closes = @($kinds | Where-Object { $_ -eq 'spool.close' }).Count
Check ($exits.Count -eq 4 -and $exitOk -and $closes -eq ($exits.Count + 2)) "(1) every exit (port busy, server stopped, server silent, server never started) writes launcher.session_end then spool.close, and so do the two normal ends ($($exits.Count) exits, $closes spool.close)"
Check ($src -match 'ended = "port_busy"' -and $src -match 'ended = "server_exited"' -and $src -match 'ended = "server_timeout"' -and $src -match 'ended = "window_closed"') "(1) launcher.session_end names how the session ended"

# Each failed start, statement by statement: launcher.session_end (msg "start failed: <how>"),
# then - when this launch started anything - Stop-Started on $started, then spool.close, then the
# message box, then the exit and nothing else. A modal box comes last, so nothing that runs after
# it can kill what a later launch started; and Stop-Ours, which matches by command line, is never
# used there.
$failed = @{}
foreach ($x in $exits) {
    $blk = $x.Parent
    $stmts = @($blk.Statements)
    $iEnd = -1; $iStop = -1; $iClose = -1; $iBox = -1; $iExit = -1; $how = ""; $msgOk = $false; $oursHere = 0; $stopArg = ""
    for ($k = 0; $k -lt $stmts.Count; $k++) {
        $s = $stmts[$k]
        $t = $s.Extent.Text
        if ($s -is [System.Management.Automation.Language.ExitStatementAst]) { $iExit = $k; continue }
        if ($t -match 'Stop-Ours') { $oursHere++ }
        $cmd = @($s.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($c in $cmd) {
            $name = [string]$c.GetCommandName()
            $el = @($c.CommandElements)
            if ($name -eq 'Write-LauncherEvent' -and $el.Count -ge 2 -and $el[1].Extent.Text -eq '"launcher.session_end"') {
                $iEnd = $k
                if ($t -match 'ended = "([a-z_]+)"') { $how = $Matches[1] }
                $msgOk = ($el.Count -eq 4 -and $el[3] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $el[3].Value -eq ("start failed: " + $how))
            }
            elseif ($name -eq 'Write-LauncherEvent' -and $el.Count -ge 2 -and $el[1].Extent.Text -eq '"spool.close"') { $iClose = $k }
            elseif ($name -eq 'Stop-Started') { $iStop = $k; $stopArg = $(if ($el.Count -ge 2) { $el[1].Extent.Text } else { "" }) }
            elseif ($name -eq 'Show-Error') { $iBox = $k }
        }
    }
    $failed[$how] = @{ iEnd = $iEnd; iStop = $iStop; iClose = $iClose; iBox = $iBox; iExit = $iExit; count = $stmts.Count; msgOk = $msgOk; ours = $oursHere; stopArg = $stopArg; text = $blk.Extent.Text }
}
$pb = $failed['port_busy']; $se = $failed['server_exited']; $st2 = $failed['server_timeout']; $sn = $failed['server_not_started']
Check ($null -ne $pb -and $pb.iEnd -ge 0 -and $pb.iEnd -lt $pb.iClose -and $pb.iClose -lt $pb.iBox -and $pb.iBox -eq $pb.iExit - 1 -and $pb.iExit -eq $pb.count - 1 -and $pb.iStop -lt 0 -and $pb.ours -eq 0) "(1) port busy (nothing started yet): launcher.session_end, spool.close, then the message box, then the exit, and nothing stopped"
foreach ($pair in @(@('server_exited', $se), @('server_timeout', $st2), @('server_not_started', $sn))) {
    $h = $pair[1]
    Check ($null -ne $h -and $h.iEnd -ge 0 -and $h.iEnd -lt $h.iStop -and $h.iStop -lt $h.iClose -and $h.iClose -lt $h.iBox -and $h.iBox -eq $h.iExit - 1 -and $h.iExit -eq $h.count - 1 -and $h.stopArg -eq '$started' -and $h.ours -eq 0 -and $h.text -match '\$stopped = @\(Stop-Started \$started\)' -and $h.text -match 'Write-LauncherEvent "spool\.close" @\{ stopped = \$stopped \}') "(1) $($pair[0]): launcher.session_end, then Stop-Started `$started (what this launch started, by its process objects; never Stop-Ours), then spool.close with what it stopped, then the message box, then the exit"
}
Check ($null -ne $pb -and $pb.msgOk -and $null -ne $se -and $se.msgOk -and $null -ne $st2 -and $st2.msgOk -and $null -ne $sn -and $sn.msgOk) "(1) a failed start's launcher.session_end says 'start failed: <how>' in msg, so it stands apart from a window that closed"
# A server that never started: its Start-Process sits in a try that catches the failure into
# $serverError (with -ErrorAction Stop, so the failure is one the catch sees), Open-ProcessHandle
# follows the start inside that try, and the branch that records server_not_started comes after
# $started and before the stopwatch and the wait, so the wait never reads a null server.
$srvTryOk = [regex]::IsMatch($src, '(?s)try \{\s*\$srv = Start-Process[^}]*-ErrorAction Stop[^}]*Open-ProcessHandle \$srv\s*\}\s*catch \{\s*\$serverError = ')
$snAt = $src.IndexOf('if ($null -eq $srv) {')
$swAt = $src.IndexOf('$sw = [Diagnostics.Stopwatch]::StartNew()')
Check ($srvTryOk -and $snAt -gt $startedAt -and $snAt -gt 0 -and $snAt -lt $swAt -and $swAt -gt 0 -and $src.Substring($snAt, $swAt - $snAt) -match 'ended = "server_not_started"') "(1) a server that never started is recorded as server_not_started before the wait for it, and the wait never reads a null server"
# A browser that never opened: its Start-Process is in a try with -ErrorAction Stop, the wait for it
# is guarded, and the close records ui_not_started between the disarm POST and the kill, while the
# window_closed record stays for a window that did open. The disarm and the kill still run.
$uiTryOk = [regex]::IsMatch($src, '(?s)try \{\s*\$uiProc = Start-Process[^}]*-ErrorAction Stop[^}]*\}\s*catch \{\s*\$uiError = ')
$uiGuardOk = $src.Contains('if ($null -ne $uiProc) { $uiProc.WaitForExit() }') -and [regex]::IsMatch($src, '(?s)if \(\$null -ne \$uiProc\) \{\s*Write-LauncherEvent "launcher\.session_end" @\{ ended = "window_closed"')
$dAt = $src.IndexOf('Invoke-DisarmPost "http://localhost:$port/api/arm?on=0" 5', $closeAt)
$uAt = $src.IndexOf('ended = "ui_not_started"', $closeAt)
$kAt = $src.IndexOf('$stopped = @(Stop-Ours)', $closeAt)
Check ($uiTryOk -and $uiGuardOk -and $dAt -gt 0 -and $uAt -gt $dAt -and $kAt -gt $uAt) "(1) a browser that never opened is recorded as ui_not_started after the disarm POST and before the kill, and the close still posts the disarm and kills"
# Stop-Ours is called exactly twice: for the leftovers at the start, and at the window's close.
$oursCalls = @($cmds | Where-Object { (Get-CmdName $_) -eq 'Stop-Ours' })
Check ($oursCalls.Count -eq 2 -and $oursCalls[0].Extent.StartOffset -lt $rot[0].Extent.StartOffset -and $oursCalls[1].Extent.StartOffset -gt $closeAt) "(1) Stop-Ours (a command-line match) runs only for the leftovers at the start and after the disarm POST at the window's close ($($oursCalls.Count) calls)"

# The clock: one Stopwatch, made at the top level, read only through Get-MonoMs.
$clockAssign = @($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$launcherClock' })
$monoFn = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Get-MonoMs' })
$clockElsewhere = 0
foreach ($m in [regex]::Matches($src, 'launcherClock')) {
    $inMono = ($monoFn.Count -eq 1 -and $m.Index -ge $monoFn[0].Extent.StartOffset -and $m.Index -lt $monoFn[0].Extent.EndOffset)
    $inAssign = ($clockAssign.Count -eq 1 -and $m.Index -ge $clockAssign[0].Extent.StartOffset -and $m.Index -lt $clockAssign[0].Extent.EndOffset)
    if (-not $inMono -and -not $inAssign) { $clockElsewhere++ }
}
Check ($clockAssign.Count -eq 1 -and $clockAssign[0].Extent.Text -match 'Stopwatch\]::StartNew\(\)' -and $clockElsewhere -eq 0 -and $monoFn.Count -eq 1 -and -not ($monoFn[0].Extent.Text -match 'StartNew')) "(1) the monotonic clock is one Stopwatch made outside any function and read only by Get-MonoMs ($clockElsewhere other mentions)"

# The residuals, in the journal comment and over the close.
$residuals = @('single-channel E-stop that needs a person', 'external device monitoring (EDM)', 'no guard interlock', 'travel limit',
               'racking (Y1 against Y2) undetected', 'the vendor boards acknowledge nothing', 'the effect of 106r on a Z lift is unproven')
$i0 = $src.IndexOf("# The launcher's journal:"); $i1 = $src.IndexOf('function Get-DataRoot')
$jBlock = $(if ($i0 -ge 0 -and $i1 -gt $i0) { ($src.Substring($i0, $i1 - $i0) -replace '\s*\r?\n#\s*', ' ') } else { "" })
$gone = @($residuals | Where-Object { -not $jBlock.Contains($_) })
Check ($jBlock.Contains('RECORD, not a safety function') -and $jBlock.Contains('Z lifts or rotations') -and $jBlock.Contains('no E-stop event kind') -and $gone.Count -eq 0) "(1) the launcher's journal comment states it is a record, not a safety function, with every residual: missing $($gone -join '; ')"
$c0 = $src.IndexOf("# The window is gone"); $c1 = $src.IndexOf('$serverRunning = $false')
$cBlock = $(if ($c0 -ge 0 -and $c1 -gt $c0) { ($src.Substring($c0, $c1 - $c0) -replace '\s*\r?\n\s*#\s*', ' ') } else { "" })
$gone = @($residuals | Where-Object { -not $cBlock.Contains($_) })
Check ($cBlock.Contains('never that a drive switched off') -and $gone.Count -eq 0) "(1) the comment over the window-close disarm says 'ok' is no confirmation, with every residual: missing $($gone -join '; ')"
# The other safety-relevant comments: over Stop-Started and Stop-Ours (each a kill without a
# disarm), over the failed start, and over the default-browser branch (no disarm at all).
function Get-CommentBlock([string]$from, [string]$to) {
    $a = $src.IndexOf($from)
    if ($a -lt 0) { return "" }
    $b = $src.IndexOf($to, $a)
    if ($b -le $a) { return "" }
    return ($src.Substring($a, $b - $a) -replace '\s*\r?\n\s*#\s*', ' ')
}
$blocks = @(
    @{ name = "over Stop-Started"; text = (Get-CommentBlock '# Stop exactly the processes this launch started' 'function Stop-Started'); must = @('A kill is not a disarm', 'another launch started', 'BEFORE the message box') },
    @{ name = "over Stop-Ours"; text = (Get-CommentBlock '# Every process started from this folder' 'function Stop-Ours'); must = @('A kill is not a disarm', 'whichever launch started them') },
    @{ name = "over a failed start"; text = (Get-CommentBlock '# A start that fails (the server gone' '$sw = [Diagnostics.Stopwatch]::StartNew()'); must = @('gets no disarm', 'only then show the message box', 'never a command-line match') },
    @{ name = "over the default-browser branch"; text = (Get-CommentBlock '# No app window to wait for' 'Write-LauncherEvent "spool.close" @{ ui = "default_browser"'); must = @('Nothing disarms the machine when that tab closes', 'stays armed', 'WDOG=1', 'STOP or Disarm', 'the E-stop', 'a kill without a disarm') }
)
foreach ($b in $blocks) {
    $gone = @($residuals | Where-Object { -not $b.text.Contains($_) })
    $lack = @($b.must | Where-Object { -not $b.text.Contains($_) })
    Check ($b.text.Length -gt 0 -and $gone.Count -eq 0 -and $lack.Count -eq 0 -and $b.text.Contains([string][char]0x26A0)) "(1) the comment $($b.name) is a warning note saying what it does not do, with every residual: missing $(@($gone + $lack) -join '; ')"
}

# The comments the step-8 review added: the journal service's pattern in Stop-Ours, the server that
# never started, and the browser that never opened. Each is a safety-relevant comment and carries
# every residual, as the ones above do.
$reviewBlocks = @(
    @{ name = "over the journal service's pattern in Stop-Ours"; text = (Get-CommentBlock '# The journal service is matched by its file name' 'elseif ($cl -like "*\journal_service.py*")') },
    @{ name = "over the server that never started"; text = (Get-CommentBlock '# The server never started, so there is no process' 'if ($null -eq $srv) {') },
    @{ name = "over the browser that never opened"; text = (Get-CommentBlock '# A browser that cannot be started leaves' 'if ($null -ne $uiProc) { $uiProc.WaitForExit() }') }
)
foreach ($b in $reviewBlocks) {
    $gone = @($residuals | Where-Object { -not $b.text.Contains($_) })
    Check ($b.text.Length -gt 0 -and $gone.Count -eq 0 -and $b.text.Contains([string][char]0x26A0)) "(1) the comment $($b.name) carries the warning and every residual: missing $(@($gone) -join '; ')"
}

# Kinds against the store's registry (when a Python is found).
if ($python) {
    $dump = ((& $python -I $storePy --dump-kinds) -join "`n") | ConvertFrom-Json
    $reg = @{}
    foreach ($k in $dump.kinds) { $reg[[string]$k.kind] = [string]$k.title_fa }
    $unreg = @($kindSet | Where-Object { -not $reg.ContainsKey($_) -or -not $reg[$_].Trim() })
    Check ($unreg.Count -eq 0) "(1) every kind the launcher writes is registered with a Persian title (journal_store.py --dump-kinds): unregistered $($unreg -join ', ')"
} else { "SKIP the kinds against journal_store.py --dump-kinds (no Python found)" }

# The real functions, defined here. Without all of them (a launcher from before step 8) sections
# (2) to (8) cannot run: say so and stop with the count, rather than end on an unknown command.
if ($fnAsts.Count -ne $wantFns.Count) {
    "FAIL (1) the launcher's journal functions are missing, so sections (2) to (8) cannot run"
    $script:fails++
    "failures: $($script:fails)"
    exit 1   # the finally below still removes the temporary folder
}
. ([scriptblock]::Create($fnText))

# =============================== (2) Get-DataRoot ===============================
$savedEnv = $env:SMT_DATA_ROOT
try {
    $code = $base + $sep + "code"
    $env:SMT_DATA_ROOT = $null
    Check ((Get-DataRoot $code) -eq ($code + $sep + "data")) "(2) without SMT_DATA_ROOT the data root is <code folder>$($sep)data"
    Check ((Get-DataRoot ($code + $sep)) -eq ($code + $sep + "data")) "(2) a code folder given with a trailing separator gives no doubled separator"
    $env:SMT_DATA_ROOT = "   "
    Check ((Get-DataRoot $code) -eq ($code + $sep + "data")) "(2) a blank SMT_DATA_ROOT is ignored"
    $over = $base + $sep + "SMT Data override"
    $env:SMT_DATA_ROOT = "  " + $over + "  "
    Check ((Get-DataRoot $code) -eq $over) "(2) SMT_DATA_ROOT is honoured, trimmed"
    $env:SMT_DATA_ROOT = "rel" + $sep + "data2"
    $want = [System.IO.Path]::GetFullPath($code + $sep + "rel" + $sep + "data2")
    Check ((Get-DataRoot $code) -eq $want) "(2) a relative SMT_DATA_ROOT is taken from the code folder, as the server and the journal service (started there) read it: $(Get-DataRoot $code)"
    $env:SMT_DATA_ROOT = "rel" + $sep + ".." + $sep + "data3"
    Check ((Get-DataRoot $code) -eq ($code + $sep + "data3")) "(2) a relative SMT_DATA_ROOT with .. is made a full path: $(Get-DataRoot $code)"
    # A rooted value is made a full path too (a drive-relative D:data, which IsPathRooted accepts,
    # is resolved once here instead of three ways by three processes; on Linux, .. stands in).
    $env:SMT_DATA_ROOT = $base + $sep + "x" + $sep + ".." + $sep + "SMT Data abs"
    $why = @{ problem = "" }
    Check ((Get-DataRoot $code $why) -eq ($base + $sep + "SMT Data abs") -and $why.problem -eq "") "(2) a rooted SMT_DATA_ROOT is made a full path as well, and a usable one leaves no problem: $(Get-DataRoot $code)"
    # A value that is not a usable path: <code folder>/data, with the reason. (A NUL in the code
    # folder stands in for a path GetFullPath refuses; no environment variable can carry one.)
    $env:SMT_DATA_ROOT = "rel"
    $badCode = $base + $sep + "co" + [char]0 + "de"
    $why = @{ problem = "" }
    $threw = $false
    $got = $null
    try { $got = Get-DataRoot $badCode $why } catch { $threw = $true }
    Check (-not $threw -and $got -eq ($badCode + $sep + "data") -and $why.problem.StartsWith("SMT_DATA_ROOT (rel) is not a usable path, so ") -and $why.problem.Length -gt 60) "(2) a value GetFullPath refuses falls back to <code folder>$($sep)data, raising nothing, and the reason is kept: $($why.problem -replace [char]0, '\0')"
    $threw = $false
    try { $got = Get-DataRoot $badCode } catch { $threw = $true }
    Check (-not $threw -and $got -eq ($badCode + $sep + "data")) "(2) ... and without a dictionary for the reason it still raises nothing"
    # The override end to end: the launcher's spool lands under it.
    $env:SMT_DATA_ROOT = $over
    $script:launcherClock = [System.Diagnostics.Stopwatch]::StartNew()
    $script:launcherJournal = New-LauncherJournal (Get-DataRoot $code)
    Write-LauncherEvent "launcher.start" @{ data_root = (Get-DataRoot $code) }
    $files = @([System.IO.Directory]::GetFiles($over + $sep + "spool"))
    Check ($files.Count -eq 1 -and [System.IO.Path]::GetFileName($files[0]) -match '^launcher-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{32}\.jsonl$' -and -not [System.IO.Directory]::Exists($code + $sep + "data")) "(2) with SMT_DATA_ROOT set, the launcher's spool is written under it and nothing under the code folder"
} finally { $env:SMT_DATA_ROOT = $savedEnv }

# =============================== (3) ConvertTo-LauncherArg ===============================
if ($python) {
    $argsIn = @('C:\SMT Data\', 'C:\', 'C:\SMT-Data', 'D:\a "b"\c', '\\pc\share\SMT Data\\', '/tmp/x y/', ('C:\' + [char]0x062F + [char]0x0627 + [char]0x062F + [char]0x0647 + [char]0x200C + [char]0x0647 + [char]0x0627 + ' 1\'), '', 'plain')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $python
    $psi.Arguments = '-I -c ' + (ConvertTo-LauncherArg 'import sys,json;sys.stdout.write(json.dumps(sys.argv[1:]))') + ' ' + (($argsIn | ForEach-Object { ConvertTo-LauncherArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outText = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    $argsOut = @($outText | ConvertFrom-Json)
    $same = ($argsOut.Count -eq $argsIn.Count)
    for ($i = 0; $same -and $i -lt $argsIn.Count; $i++) { if ([string]$argsOut[$i] -cne $argsIn[$i]) { $same = $false } }
    Check $same "(3) quoted by ConvertTo-LauncherArg, $($argsIn.Count) paths (spaces, quotes, trailing backslashes, a drive root, Persian, empty) reach a program's argv unchanged: $outText"
} else { "SKIP (3) the argv round trip (no Python found)" }

# =============================== (4) Write-LauncherEvent ===============================
$script:launcherJournal = $null
$threw = $false
try { $o = @(Write-LauncherEvent "launcher.start" @{ x = 1 }) } catch { $threw = $true }
Check (-not $threw -and $o.Count -eq 0) "(4) with no journal set up, Write-LauncherEvent returns at once, raising and writing nothing"

$root4 = $base + $sep + "four"
$script:launcherClock = [System.Diagnostics.Stopwatch]::StartNew()
$j = New-LauncherJournal $root4
$script:launcherJournal = $j
Check ([System.IO.Directory]::Exists($root4 + $sep + "spool") -and $j.error -eq "" -and [System.IO.Path]::GetFileName($j.path) -match ('^launcher-[0-9]{8}T[0-9]{6}Z-' + $j.boot + '\.jsonl$') -and $j.boot -match '^[0-9a-f]{32}$') "(4) New-LauncherJournal makes spool\ and names the file launcher-<utc>-<boot>.jsonl"

$fa = [string]([char]0x0646) + [char]0x0627 + [char]0x0632 + [char]0x0644 + ' ' + [char]0x06F3 + [char]0x200C + [char]0x06CC + ' ' + [char]0x00AB + 'SMT' + [char]0x00BB
$out = @()
$out += @(Write-LauncherEvent "launcher.start" @{ python_found = $true; data_root = $root4; pids = @{ server = 101; journal = 102; camera = $null }; pid = $PID; rotation = @{ moved = [string[]]@('server-20261019-080000.log'); pruned = [string[]]@(); errors = [string[]]@(); keep = 30 }; stopped_at_start = @(@{ pid = 7; what = 'server' }) })
for ($n = 0; $n -lt 15; $n++) { $out += @(Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = "ok"; ps_pid = 101; n = $n; note = $fa } $fa) }
$out += @(Write-LauncherEvent "launcher.session_end" "a bare value")
Check ($out.Count -eq 0) "(4) Write-LauncherEvent writes nothing to the pipeline ($($out.Count) objects)"

# Under a Persian-calendar culture the time stays Gregorian.
$faCulture = $null
try { $faCulture = [System.Globalization.CultureInfo]::GetCultureInfo("fa-IR") } catch { $faCulture = $null }
if ($faCulture -and $faCulture.Calendar -is [System.Globalization.PersianCalendar]) {
    $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $faCulture
    try { Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = "timeout"; culture = "fa-IR" } } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
} else {
    "SKIP an event under fa-IR (no ICU cultures in this run): the invariant-time check below still runs"
    Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = "timeout"; culture = "invariant" }
}
# A clock the test sets, and none.
$keepMono = (Get-Command Get-MonoMs).ScriptBlock
function Get-MonoMs { return [long]987654 }
Write-LauncherEvent "spool.close" @{ probe = "mono" }
Set-Item -Path function:Get-MonoMs -Value $keepMono

$bytes = [System.IO.File]::ReadAllBytes($j.path)
$lines = Read-Lines $j.path
$objs = @($lines | ForEach-Object { $_ | ConvertFrom-Json })
Check (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) -and ([System.Array]::IndexOf($bytes, [byte]13) -lt 0) -and $bytes[$bytes.Length - 1] -eq 10) "(4) the spool is UTF-8 without a BOM, LF only, ending in a newline"
$seqOk = ($objs.Count -eq 19)
for ($i = 0; $seqOk -and $i -lt $objs.Count; $i++) { if ([long]$objs[$i].seq -ne $i + 1) { $seqOk = $false } }
Check ($seqOk -and $j.seq -eq 19 -and $j.written -eq 19) "(4) 19 lines, seq contiguous from 1 to 19 (written $($j.written))"
$shapeOk = $true
foreach ($o in $objs) {
    if ($o.v -ne 1 -or $o.src -ne 'launcher' -or $o.boot -ne $j.boot -or $o.subj -ne '' -or $null -eq $o.data) { $shapeOk = $false }
}
Check $shapeOk "(4) every line is v 1, src launcher, this launch's boot, with a data object"
$tOk = $true
$offNow = [int][Math]::Round([System.TimeZoneInfo]::Local.GetUtcOffset([DateTime]::UtcNow).TotalMinutes)
foreach ($o in $objs) {
    $line = $lines[[long]$o.seq - 1]
    if ($line -notmatch '"t":"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z)"') { $tOk = $false; continue }
    $d = [DateTime]::ParseExact($Matches[1], "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $inv, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
    $ms = [long](($d.Ticks - 621355968000000000) / 10000)
    if ($ms -ne [long]$o.t_ms -or $d.Year -lt 2020 -or $d.Year -gt 2100 -or [int]$o.off -ne $offNow) { $tOk = $false }
}
Check $tOk "(4) every t is Gregorian ISO (under fa-IR as well), the same instant as t_ms, and off is this PC's UTC offset"
$monos = @($objs | Select-Object -First 18 | ForEach-Object { [long]$_.mono_ms })
$monoUp = $true
for ($i = 1; $i -lt $monos.Count; $i++) { if ($monos[$i] -lt $monos[$i - 1]) { $monoUp = $false } }
Check ($monoUp -and $monos[0] -ge 0 -and [long]$objs[18].mono_ms -eq 987654) "(4) mono_ms comes from Get-MonoMs: never going back, and the value of a clock the test set"
Check ($objs[1].msg -ceq $fa -and $objs[1].data.note -ceq $fa -and $objs[16].data.value -eq 'a bare value' -and $objs[0].data.pids.server -eq 101 -and $null -eq $objs[0].data.pids.camera -and @($objs[0].data.rotation.moved).Count -eq 1 -and $objs[0].data.stopped_at_start[0].what -eq 'server') "(4) Persian text, nested data, arrays and a bare value read back as written"
if ($python) {
    $cs = Invoke-CheckSpool $j.path
    Check ($cs.code -eq 0 -and $cs.report.ok -and [int]$cs.report.valid -eq 19 -and @($cs.report.seq_problems).Count -eq 0) "(4) the lines pass journal_store.py --check-spool ($($cs.report.valid) valid, exit $($cs.code))"
    $pyMsgs = ((& $python -I -c "import json,sys;print(json.dumps([json.loads(l)['msg'] for l in open(sys.argv[1],encoding='utf-8') if l.strip()]))" $j.path) -join '') | ConvertFrom-Json
    Check (@($pyMsgs).Count -eq 19 -and $pyMsgs[1] -ceq $fa -and $pyMsgs[15] -ceq $fa) "(4) Python reads the Persian text back exactly as written"
} else { "SKIP the --check-spool and Python round trip (no Python found)" }

# No clock: mono_ms is null, and the line is still good.
$script:launcherClock = $null
Write-LauncherEvent "spool.close" @{ probe = "no clock" }
$script:launcherClock = [System.Diagnostics.Stopwatch]::StartNew()
$last = (Read-Lines $j.path)[-1] | ConvertFrom-Json
Check ($null -eq $last.mono_ms -and $last.seq -eq 20 -and $last.data.probe -eq 'no clock') "(4) without a clock mono_ms is null"

# A torn fragment stays on its own line, and only it is a bad line.
$frag = [System.Text.Encoding]::UTF8.GetBytes('{"v":1,"src":"launcher","boot":"' + $j.boot + '","seq":21,"t":"2026-')
$fs = New-Object System.IO.FileStream($j.path, ([System.IO.FileMode]::Append), ([System.IO.FileAccess]::Write))
try { $fs.Write($frag, 0, $frag.Length) } finally { $fs.Dispose() }
Write-LauncherEvent "spool.close" @{ probe = "after a fragment" }
$lines = Read-Lines $j.path
Check ($lines.Count -eq 22 -and $lines[20].StartsWith('{"v":1,"src":"launcher"') -and -not $lines[20].EndsWith('}') -and ($lines[21] | ConvertFrom-Json).seq -eq 21) "(4) a fragment left by a torn write stays on its own line; the next event follows it whole, as seq 21"
if ($python) {
    $cs = Invoke-CheckSpool $j.path
    Check ($cs.code -eq 1 -and @($cs.report.bad).Count -eq 1 -and [int]$cs.report.valid -eq 21 -and @($cs.report.seq_problems).Count -eq 0) "(4) --check-spool finds exactly the fragment bad and every event good ($(@($cs.report.bad).Count) bad, $($cs.report.valid) valid)"
}

# Data too large for a line, and data that is not JSON, are replaced by a note.
$big = New-Object System.String('x', 1100000)
Write-LauncherEvent "launcher.start" @{ big = $big } ("m" * 3000)
$bad = @{}
$bad[1] = "a key that is not text"
Write-LauncherEvent "launcher.start" $bad
$tail = @(Read-Lines $j.path | Select-Object -Last 2 | ForEach-Object { $_ | ConvertFrom-Json })
Check ($tail[0].seq -eq 22 -and ([string]$tail[0].data.journal_note).Contains('1 MB') -and $tail[0].msg.Length -eq 2000 -and $null -eq $tail[0].data.big) "(4) data over the 1 MB line limit is replaced by a note, the text cut to 2000 characters, and the number used"
Check ($tail[1].seq -eq 23 -and ([string]$tail[1].data.journal_note).Contains('JSON')) "(4) data that cannot be written as JSON is replaced by a note saying so: $($tail[1].data.journal_note)"

# A folder that cannot be written: nothing raised, the error kept, the number spent; once the
# folder can be written again the next line shows the gap.
$blocker = $base + $sep + "blocker"
[System.IO.File]::WriteAllText($blocker, "a file where a folder should be")
$jb = New-LauncherJournal ($blocker + $sep + "data")
$script:launcherJournal = $jb
$threw = $false
try { $o = @(Write-LauncherEvent "launcher.start" @{ x = 1 }) } catch { $threw = $true }
Check (-not $threw -and $o.Count -eq 0 -and $jb.error.Length -gt 0 -and $jb.seq -eq 1 -and $jb.written -eq 0) "(4) a spool folder that cannot be made raises nothing, keeps the error and spends the number ($($jb.error))"
$jb.dir = $base + $sep + "later" + $sep + "spool"
$jb.path = $jb.dir + $sep + [System.IO.Path]::GetFileName($jb.path)
Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = "ok" }
$o2 = (Read-Lines $jb.path) | ConvertFrom-Json
Check ($jb.error -eq "" -and $jb.written -eq 1 -and @($o2).Count -eq 1 -and $o2.seq -eq 2) "(4) once the folder can be written, the next line is seq 2, so the lost one shows as a gap"
if ($python) {
    $cs = Invoke-CheckSpool $jb.path
    Check ($cs.code -eq 1 -and @($cs.report.seq_problems).Count -eq 1 -and [int]$cs.report.seq_problems[0].seq -eq 2) "(4) --check-spool reports that gap"
}

# =============================== (5) the store reads the launcher's sessions ===============================
if ($python) {
    $root5 = $base + $sep + "five " + [char]0x0633 + [char]0x0648 + [char]0x0627 + [char]0x0628 + [char]0x0642
    $sessions = @(
        @{ name = 'ok'; end = @{ ended = 'window_closed'; disarm_post = 'ok'; ps_pid = 4242; server_running = $true } },
        @{ name = 'timeout'; end = @{ ended = 'window_closed'; disarm_post = 'timeout'; ps_pid = 4243; server_running = $true } },
        @{ name = 'error'; end = @{ ended = 'window_closed'; disarm_post = 'error: Connection refused (localhost:8080)'; ps_pid = 4244; server_running = $false } },
        @{ name = 'failed start'; end = @{ ended = 'server_exited'; ps_pid = 4245; exit_code = 1 } }
    )
    $boots = @{}
    foreach ($s in $sessions) {
        $script:launcherJournal = New-LauncherJournal $root5
        $boots[$s.name] = $script:launcherJournal.boot
        Write-LauncherEvent "launcher.start" @{ python_found = $true; data_root = $root5; pids = @{ server = $s.end.ps_pid; journal = 1; camera = 2 }; pid = 31337; rotation = @{ moved = [string[]]@(); pruned = [string[]]@(); errors = [string[]]@(); keep = 30 } }
        $endMsg = ""
        if ($s.end.ended -ne 'window_closed') { $endMsg = "start failed: " + $s.end.ended }
        Write-LauncherEvent "launcher.session_end" $s.end $endMsg
        Write-LauncherEvent "spool.close" @{ stopped = @(@{ pid = $s.end.ps_pid; what = 'server' }) }
    }
    $helper = $base + $sep + "ingest_check.py"
    [System.IO.File]::WriteAllText($helper, @'
import importlib.util, json, os, sys
repo, root = sys.argv[1], sys.argv[2]
def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(repo, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod
load("journal_client")
js = load("journal_store")
conn, info = js.open_db(os.path.join(root, js.DB_FILE))
for _ in range(1000):
    if not js.ingest_once(conn, root, root).get("progress"):
        break
day = conn.execute("SELECT local_day FROM event WHERE src='launcher' LIMIT 1").fetchone()[0]
out = {"state": info["state"],
       "events": [list(r) for r in conn.execute("SELECT boot, seq, kind, category, severity, data, msg, search FROM event WHERE src='launcher' ORDER BY boot, seq")],
       "derived": [list(r) for r in conn.execute("SELECT kind, data FROM event WHERE src='derived'")],
       "boots": [list(r) for r in conn.execute("SELECT boot, closed, finished, pid FROM boot WHERE src='launcher' ORDER BY boot")],
       "bad_lines": conn.execute("SELECT COUNT(*) FROM bad_line").fetchone()[0],
       "unclean": [u["boot"] for u in js.events_summary(conn, day)["unclean_boots"]]}
conn.close()
sys.stdout.write(json.dumps(out, ensure_ascii=True))
'@, (New-Object System.Text.UTF8Encoding($false)))
    $res = ((& $python -I $helper $repo $root5) -join '') | ConvertFrom-Json
    $sev = @{}
    $endMsgs = @{}
    $endSearch = @{}
    foreach ($e in $res.events) { if ($e[2] -eq 'launcher.session_end') { $sev[[string]$e[0]] = [string]$e[4]; $endMsgs[[string]$e[0]] = [string]$e[6]; $endSearch[[string]$e[0]] = [string]$e[7] } }
    Check ($res.state -eq 'ok' -and @($res.events).Count -eq 12 -and $res.bad_lines -eq 0 -and @($res.derived).Count -eq 0) "(5) the store takes all 12 launcher lines with no bad line, gap or clock jump ($(@($res.events).Count) events, $($res.bad_lines) bad, $(@($res.derived).Count) derived)"
    Check ($sev[$boots['ok']] -eq 'info' -and $sev[$boots['timeout']] -eq 'warning' -and $sev[$boots['error']] -eq 'warning' -and $sev[$boots['failed start']] -eq 'info') "(5) launcher.session_end: disarm 'ok' is info, 'timeout' and 'error: ...' are warnings, a failed start (no disarm posted) is info ($(($sev.Values) -join ', '))"
    $bootsOk = (@($res.boots).Count -eq 4)
    foreach ($b in $res.boots) { if ($b[1] -ne 1 -or $b[2] -ne 1 -or $b[3] -ne 31337) { $bootsOk = $false } }
    Check ($bootsOk -and @($res.unclean).Count -eq 0) "(5) spool.close closes each launcher session, none is counted as unclean, and boot.pid is the launcher's"
    Check (@($res.events | Where-Object { $_[2] -eq 'launcher.start' -and $_[3] -eq 'system' }).Count -eq 4) "(5) launcher.start is stored in category system"
    Check ($endMsgs[$boots['failed start']] -eq 'start failed: server_exited' -and $endSearch[$boots['failed start']].Contains('start failed') -and $endMsgs[$boots['ok']] -eq '' -and -not $endSearch[$boots['ok']].Contains('start failed')) "(5) a failed start's launcher.session_end keeps 'start failed: server_exited' as its msg, so a search finds it apart from a window that closed"
} else { "SKIP (5) the store reading the launcher's sessions (no Python found)" }

# =============================== (6) Invoke-LogRotation ===============================
$logs = $base + $sep + "logs"
$old = $logs + $sep + "old"
[void][System.IO.Directory]::CreateDirectory($old)
function New-LogFile([string]$path, [string]$text, [DateTime]$utc) {
    [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::SetLastWriteTimeUtc($path, $utc)
}
$t8 = New-Object DateTime(2026, 10, 19, 8, 0, 0, ([System.DateTimeKind]::Utc))
New-LogFile ($logs + $sep + "server.log") "server session S1" $t8
New-LogFile ($logs + $sep + "server.err.log") "" $t8
New-LogFile ($logs + $sep + "camera.log") "camera session" $t8.AddHours(1)
New-LogFile ($logs + $sep + "camera.err.log") "camera errors" $t8.AddHours(1)
New-LogFile ($logs + $sep + "journal.log") ('{"listening": "127.0.0.1:8083"}') $t8.AddMinutes(5)
# journal.err.log is absent.
$foreign = @("other.log", "server.log.bak", "server-20260101-000000.log", "Server.txt", "journal.err.log.1")
foreach ($f in $foreign) { New-LogFile ($logs + $sep + $f) ("foreign " + $f) $t8.AddDays(-3) }
$foreignOld = @("notes.txt", "server-foo.log", "server-20260101-000000.log.bak", "xserver-20260101-000000.log", "SERVER-20250101-000000.log", "server-2026010-000000.log", "server.err-20250101-000000.log")
foreach ($f in $foreignOld) { New-LogFile ($old + $sep + $f) ("foreign old " + $f) $t8.AddDays(-30) }
# 35 rotated server logs from earlier sessions, one a day from 1 September.
$olds = @()
for ($n = 0; $n -lt 35; $n++) {
    $d = (New-Object DateTime(2026, 9, 1, 6, 30, 0, ([System.DateTimeKind]::Utc))).AddDays($n)
    $name = "server-" + $d.ToString("yyyyMMdd-HHmmss", $inv) + ".log"
    New-LogFile ($old + $sep + $name) ("old " + $n) $d
    $olds += $name
}
# A name already taken: an earlier camera log with the same stamp.
New-LogFile ($old + $sep + "camera-20261019-090000.log") "an earlier camera log of the same second" $t8.AddHours(1)

function Get-Tree([string]$dir) {
    $h = @{}
    foreach ($p in [System.IO.Directory]::GetFiles($dir, "*", [System.IO.SearchOption]::AllDirectories)) {
        $h[$p.Substring($dir.Length)] = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($p)) + "|" + [System.IO.File]::GetLastWriteTimeUtc($p).Ticks
    }
    return $h
}
$before = Get-Tree $logs
$r = @(Invoke-LogRotation $logs 30)
$after = Get-Tree $logs
Check ($r.Count -eq 1 -and $r[0] -is [hashtable]) "(6) Invoke-LogRotation returns one result and writes nothing else to the pipeline"
$r = $r[0]
$movedSet = (@($r.moved) | Sort-Object) -join ','
Check ($movedSet -eq 'camera-20261019-090000-1.log,camera.err-20261019-090000.log,journal-20261019-080500.log,server-20261019-080000.log' -and @($r.errors).Count -eq 0) "(6) the non-empty logs move to logs\old named by their last write (UTC), a taken name getting -1: $movedSet"
Check (-not [System.IO.File]::Exists($logs + $sep + "server.log") -and [System.IO.File]::ReadAllText($old + $sep + "server-20261019-080000.log") -eq "server session S1" -and [System.IO.File]::ReadAllText($old + $sep + "camera-20261019-090000-1.log") -eq "camera session" -and [System.IO.File]::ReadAllText($old + $sep + "camera-20261019-090000.log") -eq "an earlier camera log of the same second") "(6) a moved log keeps its content, and the file already under its name is not overwritten"
Check ($after.ContainsKey($sep + "server.err.log") -and $after[$sep + "server.err.log"] -eq $before[$sep + "server.err.log"]) "(6) an empty log is left where it is, untouched"
$keptServer = @([System.IO.Directory]::GetFiles($old) | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { $_ -cmatch '^server-[0-9]{8}-[0-9]{6}(-[0-9]+)?\.log$' } | Sort-Object)
$wantKept = @(@($olds | Select-Object -Last 29) + 'server-20261019-080000.log' | Sort-Object)
Check ($keptServer.Count -eq 30 -and (($keptServer -join ',') -eq ($wantKept -join ',')) -and @($r.pruned).Count -eq 6 -and (((@($r.pruned) | Sort-Object) -join ',') -eq ((@($olds | Select-Object -First 6) | Sort-Object) -join ','))) "(6) 30 server logs are kept, the newest, and the 6 oldest are removed ($($keptServer.Count) kept, $(@($r.pruned).Count) pruned)"
$untouched = $true
$changed = @()
foreach ($k in $before.Keys) {
    $name = [System.IO.Path]::GetFileName($k)
    $isOurs = ($k -eq ($sep + "server.log") -or $k -eq ($sep + "camera.log") -or $k -eq ($sep + "camera.err.log") -or $k -eq ($sep + "journal.log") -or ($k.StartsWith($sep + "old" + $sep) -and $olds -contains $name))
    if ($isOurs) { continue }
    if (-not $after.ContainsKey($k) -or $after[$k] -ne $before[$k]) { $untouched = $false; $changed += $k }
}
$newFiles = @($after.Keys | Where-Object { -not $before.ContainsKey($_) } | Sort-Object)
Check ($untouched -and $newFiles.Count -eq 4) "(6) every file outside the list is untouched byte for byte, in logs\ and logs\old ($($foreign.Count + $foreignOld.Count + 2) of them), and only the 4 moved logs are new: changed $($changed -join ', ')"
$r2 = Invoke-LogRotation $logs 30
Check (@($r2.moved).Count -eq 0 -and @($r2.pruned).Count -eq 0 -and @($r2.errors).Count -eq 0 -and (Get-Tree $logs).Count -eq $after.Count) "(6) a second rotation right after moves and removes nothing"

# Same-second names: the higher suffix is the newer, and the oldest goes first.
$sameDir = $base + $sep + "same"
[void][System.IO.Directory]::CreateDirectory($sameDir + $sep + "old")
New-LogFile ($sameDir + $sep + "old" + $sep + "journal-20261018-120000.log") "older" $t8
New-LogFile ($sameDir + $sep + "old" + $sep + "journal-20261019-120000.log") "first of the second" $t8
New-LogFile ($sameDir + $sep + "old" + $sep + "journal-20261019-120000-1.log") "second of the second" $t8
New-LogFile ($sameDir + $sep + "old" + $sep + "journal-20261019-120000-2.log") "third of the second" $t8
$r3 = Invoke-LogRotation $sameDir 2
$left = @([System.IO.Directory]::GetFiles($sameDir + $sep + "old") | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Sort-Object)
Check ((($left -join ',') -eq 'journal-20261019-120000-1.log,journal-20261019-120000-2.log') -and @($r3.pruned).Count -eq 2) "(6) among names of the same second the higher suffix is newer, and the oldest are removed first: $($left -join ', ')"

# A logs\old that cannot be made: nothing raised, nothing moved, the reason kept.
$failDir = $base + $sep + "fail"
[void][System.IO.Directory]::CreateDirectory($failDir)
[System.IO.File]::WriteAllText($failDir + $sep + "old", "a file where logs\old should be")
New-LogFile ($failDir + $sep + "server.log") "keep me" $t8
$threw = $false
try { $r4 = Invoke-LogRotation $failDir 30 } catch { $threw = $true }
Check (-not $threw -and @($r4.moved).Count -eq 0 -and @($r4.errors).Count -ge 1 -and [System.IO.File]::ReadAllText($failDir + $sep + "server.log") -eq "keep me" -and [System.IO.File]::ReadAllText($failDir + $sep + "old") -eq "a file where logs\old should be") "(6) when logs\old cannot be made, nothing is raised or moved and the reason is listed: $(@($r4.errors)[0])"
$r5 = Invoke-LogRotation ($base + $sep + "no such folder") 30
Check (@($r5.moved).Count -eq 0 -and @($r5.errors).Count -eq 0 -and -not [System.IO.Directory]::Exists($base + $sep + "no such folder")) "(6) a logs folder that does not exist: nothing moved, nothing made, no error"

# =============================== (7) the disarm result ===============================
Check ((Get-DisarmPostResult (New-Object System.TimeoutException("The operation was canceled."))) -eq 'timeout') "(7) a TimeoutException is a timeout"
Check ((Get-DisarmPostResult (New-Object System.Threading.Tasks.TaskCanceledException("The request was canceled due to the configured HttpClient.Timeout of 5 seconds elapsing.", (New-Object System.TimeoutException("x"))))) -eq 'timeout') "(7) PowerShell 7's HttpClient timeout (TaskCanceledException over a TimeoutException) is a timeout"
Check ((Get-DisarmPostResult (New-Object System.Threading.Tasks.TaskCanceledException("A task was canceled."))) -eq 'timeout') "(7) a bare TaskCanceledException (HttpClient's timeout on the older .NET of PowerShell 7.0 and 7.1) is a timeout: the launcher cancels no request itself"
$we = New-Object System.Net.WebException("The operation has timed out", $null, ([System.Net.WebExceptionStatus]::Timeout), $null)
Check ((Get-DisarmPostResult $we) -eq 'timeout') "(7) Windows PowerShell 5.1's WebException with status Timeout is a timeout"
$we500 = New-Object System.Net.WebException("The remote server returned an error: (500) Internal Server Error.", $null, ([System.Net.WebExceptionStatus]::ProtocolError), $null)
Check ((Get-DisarmPostResult $we500) -eq 'error: The remote server returned an error: (500) Internal Server Error.') "(7) a 500 seen by Windows PowerShell 5.1 is 'error: <its message>'"
$rec = New-Object System.Management.Automation.ErrorRecord((New-Object System.InvalidOperationException(("line one`r`nline two " + ("y" * 400)))), "id", ([System.Management.Automation.ErrorCategory]::NotSpecified), $null)
$rr = Get-DisarmPostResult $rec
Check ($rr.StartsWith('error: line one line two y') -and $rr.Length -eq 307 -and $rr.IndexOf("`n") -lt 0) "(7) an error record is read through to its exception, on one line and cut to 300 characters"

# A loopback responder that answers each connection with the status asked for.
$resp = [hashtable]::Synchronized(@{ run = $true; status = '200 OK'; requests = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); errors = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$resp.listener = $listener
$rport = $listener.LocalEndpoint.Port
$rs = [runspacefactory]::CreateRunspace()
$rs.Open()
$ps = [powershell]::Create()
$ps.Runspace = $rs
[void]$ps.AddScript({
    param($s)
    $l = $s.listener
    $until = [DateTime]::UtcNow.AddSeconds(120)
    while ($s.run -and [DateTime]::UtcNow -lt $until) {
        if (-not $l.Pending()) { Start-Sleep -Milliseconds 10; continue }
        $c = $l.AcceptTcpClient()
        try {
            $c.ReceiveTimeout = 3000
            $n = $c.GetStream()
            $got = New-Object System.IO.MemoryStream
            $buf = New-Object byte[] 8192
            $text = ""
            while ($text.IndexOf("`r`n`r`n") -lt 0) {
                $k = $n.Read($buf, 0, $buf.Length)
                if ($k -le 0) { break }
                $got.Write($buf, 0, $k)
                $text = [System.Text.Encoding]::ASCII.GetString($got.ToArray())
            }
            [void]$s.requests.Add(($text -split "`r`n")[0])
            $body = '{"armed":false}'
            $b = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 " + $s.status + "`r`nContent-Type: application/json`r`nContent-Length: " + $body.Length + "`r`nConnection: close`r`n`r`n" + $body)
            $n.Write($b, 0, $b.Length)
            $n.Flush()
        } catch { [void]$s.errors.Add($_.Exception.Message) } finally { $c.Close() }
    }
}).AddArgument($resp)
$handle = $ps.BeginInvoke()
try {
    $r200 = Invoke-DisarmPost ("http://127.0.0.1:" + $rport + "/api/arm?on=0") 5
    Check ($r200 -eq 'ok' -and @($resp.requests).Count -ge 1 -and $resp.requests[0] -eq 'POST /api/arm?on=0 HTTP/1.1') "(7) a server that answers 200 gives 'ok', for a POST to /api/arm?on=0 ($r200; $($resp.requests[0]))"
    $resp.status = '500 Internal Server Error'
    $r500 = Invoke-DisarmPost ("http://127.0.0.1:" + $rport + "/api/arm?on=0") 5
    Check ($r500.StartsWith('error: ') -and $r500.Contains('500')) "(7) a server that answers 500 gives 'error: <msg>': $r500"
} finally {
    $resp.run = $false
    try { [void]$handle.AsyncWaitHandle.WaitOne(5000) } catch { }
    try { $ps.Dispose(); $rs.Dispose() } catch { }
    $listener.Stop()
}
# A server that takes the connection and never answers: a timeout, after about the time given.
$silent = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$silent.Start()
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $rt = Invoke-DisarmPost ("http://127.0.0.1:" + $silent.LocalEndpoint.Port + "/api/arm?on=0") 1
    $secs = $sw.Elapsed.TotalSeconds
    Check ($rt -eq 'timeout' -and $secs -ge 0.8 -and $secs -lt 4.5) "(7) a server that never answers gives 'timeout' after the time given ($rt, $($secs.ToString('0.00', $inv)) s for 1 s)"
} finally { $silent.Stop() }
# Nothing listening: the connection is refused.
$gone = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$gone.Start(); $gport = $gone.LocalEndpoint.Port; $gone.Stop()
$rf = Invoke-DisarmPost ("http://127.0.0.1:" + $gport + "/api/arm?on=0") 5
Check ($rf.StartsWith('error: ') -and $rf.Length -gt 7) "(7) a server that is gone gives 'error: <msg>': $rf"

# =============================== (8) Stop-Started ===============================
# Sleepers of this PowerShell, each with a command line that names a code folder and
# journal_service.py, so Stop-Ours's match would take both. Stop-Started is given one.
$hostExe = (Get-Process -Id $PID).Path
$sleepCmd = "Start-Sleep -Seconds 60 # " + $base + $sep + "code" + $sep + "journal_service.py"
function Start-Sleeper([string]$command) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $hostExe
    $psi.Arguments = '-NoProfile -NonInteractive -Command "' + $command + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($psi)
}
$mine = $null; $theirs = $null; $done = $null; $sleeper = $null; $gone2 = $null
try {
    $mine = Start-Sleeper $sleepCmd
    $theirs = Start-Sleeper $sleepCmd
    $done = Start-Sleeper "exit 0"
    [void]$done.WaitForExit(60000)
    $threw = $false
    $res = @()
    try { $res = @(Stop-Started @(@{ what = 'journal'; proc = $mine }, @{ what = 'camera'; proc = $null }, $null, @{ what = 'server'; proc = $done })) } catch { $threw = $true }
    $mineGone = $mine.WaitForExit(5000)
    Check (-not $threw -and $res.Count -eq 1 -and $res[0] -is [hashtable] -and [int]$res[0].pid -eq $mine.Id -and $res[0].what -eq 'journal' -and $mineGone -and $done.HasExited) "(8) Stop-Started kills the process it is given and lists it as {pid, what}, and writes nothing else; a `$null entry, a process not started and one that has exited are skipped ($($res.Count) listed)"
    Start-Sleep -Milliseconds 200
    Check (-not $theirs.HasExited) "(8) a process another launch started, whose command line names the same folder and journal_service.py (Stop-Ours would match it), is left running"
    $again = @(Stop-Started @(@{ what = 'journal'; proc = $mine }))
    $none = @(Stop-Started $null)
    $empty = @(Stop-Started @())
    Check ($again.Count -eq 0 -and $none.Count -eq 0 -and $empty.Count -eq 0) "(8) a process already stopped is not listed again, and nothing given stops nothing and raises nothing"

    # Open-ProcessHandle, on the kind of object Windows PowerShell 5.1's Start-Process hands back
    # when it redirects output: Process.GetProcessById(id), which holds no handle until asked.
    $flags = [System.Reflection.BindingFlags]'NonPublic, Instance'
    $haveField = $null
    foreach ($n in @('_haveProcessHandle', 'haveProcessHandle')) { if ($null -eq $haveField) { $haveField = [System.Diagnostics.Process].GetField($n, $flags) } }
    $sleeper = Start-Sleeper $sleepCmd
    $looked = [System.Diagnostics.Process]::GetProcessById($sleeper.Id)
    $heldBefore = $null
    if ($null -ne $haveField) { $heldBefore = [bool]$haveField.GetValue($looked) }
    $out8 = @()
    $threw = $false
    try { $out8 = @(Open-ProcessHandle $looked) + @(Open-ProcessHandle $null) } catch { $threw = $true }
    if ($null -ne $haveField) {
        Check (-not $threw -and $out8.Count -eq 0 -and $heldBefore -eq $false -and [bool]$haveField.GetValue($looked)) "(8) an object looked up by id holds no handle, and Open-ProcessHandle makes it keep its process's handle, writing and raising nothing ($($haveField.Name): $heldBefore before)"
    } else {
        Check (-not $threw -and $out8.Count -eq 0) "(8) Open-ProcessHandle on an object looked up by id writes and raises nothing"
        "SKIP whether the object keeps its handle: this .NET has no haveProcessHandle field to read"
    }
    $res2 = @(Stop-Started @(@{ what = 'server'; proc = $looked }))
    Check ($res2.Count -eq 1 -and [int]$res2[0].pid -eq $sleeper.Id -and $sleeper.WaitForExit(5000)) "(8) Stop-Started kills a process through such an object"
    $gone2 = Start-Sleeper $sleepCmd
    $looked2 = [System.Diagnostics.Process]::GetProcessById($gone2.Id)
    $gone2.Kill(); [void]$gone2.WaitForExit(5000)
    $threw = $false
    try { Open-ProcessHandle $looked2; $res3 = @(Stop-Started @(@{ what = 'camera'; proc = $looked2 })) } catch { $threw = $true }
    Check (-not $threw -and $res3.Count -eq 0) "(8) for a process already gone, Open-ProcessHandle raises nothing and Stop-Started lists nothing"
} finally {
    foreach ($p in @($mine, $theirs, $done, $sleeper, $gone2)) { if ($null -ne $p) { try { if (-not $p.HasExited) { $p.Kill(); [void]$p.WaitForExit(5000) } } catch { } } }
}
} catch {
    # An error no check expected (a file a broken launcher did not write, say) is a failure that
    # is counted, never a run that ends without its verdict line.
    "FAIL the test stopped on an unexpected error at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    $script:fails++
} finally {
    try { [System.IO.Directory]::Delete($base, $true) } catch { "could not remove $($base): $($_.Exception.Message)" }
}

"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
