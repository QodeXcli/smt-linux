# SMT Studio launcher: starts the journal service, the camera service and the hardware server
# without console windows, opens the UI in its own app window, and stops all three when that
# window closes. Started from the "SMT Studio" desktop shortcut (see Install-Shortcut.ps1).
#
# Order (journal plan step 8): stop what an earlier session left running; move the previous
# session's logs to logs\old (Start-Process redirection would otherwise overwrite a crashed
# session's log at this start); start the journal service first, then the camera service, then
# the server, which is given the data root explicitly; record launcher.start; wait for the
# server; open the window. When the window closes: ask the server to disarm, record what that
# POST returned, wait 500 ms so the server's journal worker writes the disarm's record, then
# stop the three processes. A start that fails is recorded, stops only what this launch started,
# and closes its spool before its message box shows.
# (Merged with production-cycle plan step 10: a STOP is posted to the server's second stop door on Port+1 first, and only
# then the disarm POST described here; the section where the window closes says so.)

$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$logDir = Join-Path $root "logs"
New-Item -ItemType Directory -Force $logDir | Out-Null
$port = 8080
$ps32 = "$env:WINDIR\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"   # zmotion.dll is 32-bit
$pythonw = "C:\Python314\pythonw.exe"

# ---------------------------------------------------------------------------------------
# The launcher's journal: what this launch did, appended line by line to its own spool file,
# <data root>\spool\launcher-<yyyymmddThhmmssZ>-<boot>.jsonl, in the v1 format the server and
# journal_client.py write (docs/JOURNAL.md, "What the launcher records"). journal_store.py
# reads it into smt.db; the journal service started below does that while SMT Studio runs.
#
# ⚠⚠ The journal is a RECORD, not a safety function. It stops nothing, prevents nothing and
# detects nothing in time, and nothing here waits on it or is refused because of it. The
# machine's protection is unchanged by it: a single-channel E-stop that needs a person; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
# limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; no software
# stop reaches the head board's Z lifts or rotations, and the effect of 106r on a Z lift is
# unproven. The E-stop input is mapped to no controller, so pressing it cannot be recorded, and
# there is deliberately no E-stop event kind.
#
# Rules for the functions below (the test, scripts/test_launcher_journal.ps1, takes them out of
# this file and runs them without the window): they do nothing when they are defined; every
# global they read may be $null; Write-LauncherEvent never throws, never writes to the pipeline
# and never refuses the launch, so a data folder that cannot be written costs the record and
# nothing else. It does wait for the disk: each line is written through and flushed before it
# returns, so a slow data folder (an unreachable network share: Windows' SMB timeout is tens of
# seconds) delays the launch, and at the window's close it delays the kill that follows the
# disarm POST, by as long as each write takes. The monotonic clock is one Stopwatch made here,
# outside any function, read only through Get-MonoMs.
# ---------------------------------------------------------------------------------------

# The data root: SMT_DATA_ROOT, else <code folder>\data - a default the owner may change
# (docs/JOURNAL.md, Decisions and defaults), the rule journal_client.data_root() and the server
# follow. SMT_DATA_ROOT is always made a full path here, once: a relative one is taken from the
# code folder (the working folder the server and the journal service are started in), and a
# drive-relative one (D: or D:data, which IsPathRooted accepts) is resolved now rather than
# read three ways by three processes. The launcher then passes the result to both explicitly,
# so all three agree. A value that is not a usable path falls back to <code folder>\data, and
# the reason is put in $why.problem when a dictionary is given (launcher.start records it as
# data_root_problem). Built by concatenation, not Join-Path, which in Windows PowerShell 5.1
# throws for a drive that does not exist.
function Get-DataRoot([string]$codeRoot, [System.Collections.IDictionary]$why = $null) {
    $default = $codeRoot.TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar + "data"
    $envRoot = ([string]$env:SMT_DATA_ROOT).Trim()
    if (-not $envRoot) { return $default }
    try {
        return [string][System.IO.Path]::GetFullPath([System.IO.Path]::Combine($codeRoot, $envRoot))
    } catch {
        if ($null -ne $why) {
            try { $why["problem"] = "SMT_DATA_ROOT (" + $envRoot + ") is not a usable path, so " + $default + " is used: " + $_.Exception.Message } catch { }
        }
        return $default
    }
}

# One command-line argument quoted as Windows (CommandLineToArgvW, the C runtime, .NET) splits
# it: quoted when it holds a space or a quote, with the backslashes before a quote, and before
# the closing quote, doubled. "C:\SMT Data\" would otherwise reach the program as C:\SMT Data".
function ConvertTo-LauncherArg([string]$a) {
    if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
    $q = $a -replace '(\\*)"', '$1$1\"'
    $q = $q -replace '(\\+)$', '$1$1'
    return '"' + $q + '"'
}

# The launcher's monotonic time in ms (a line's mono_ms), or -1 without a clock.
function Get-MonoMs {
    if ($null -eq $script:launcherClock) { return [long]-1 }
    return [long]$script:launcherClock.ElapsedMilliseconds
}

# The journal state of this launch. Its spool folder is created now; a folder that cannot be
# created is kept as the error, and every Write-LauncherEvent tries again.
function New-LauncherJournal([string]$dataRoot) {
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $boot = [guid]::NewGuid().ToString("N")
    $dir = $dataRoot.TrimEnd([char[]]@('\', '/')) + $sep + "spool"
    $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    $j = @{
        dataRoot = $dataRoot; dir = $dir; boot = $boot
        path = $dir + $sep + "launcher-" + $stamp + "-" + $boot + ".jsonl"
        seq = [long]0; written = [long]0; error = ""
        utf8 = New-Object System.Text.UTF8Encoding($false)
    }
    try { [void][System.IO.Directory]::CreateDirectory($dir) }
    catch { $j.error = "the spool folder could not be created (" + $dir + "): " + $_.Exception.Message }
    return $j
}

# Append one event to this launch's spool file and flush it through to the disk. The number
# (seq, contiguous from 1 for this launch) is spent once the line is formed, written or not, so
# a line that never reached the disk shows in the journal as a gap (journal_client's rule). The
# file is opened per line, Append + WriteThrough, and Flush($true); a fragment a failed write
# left behind gets a newline first, so it stays a line of its own. Times are the invariant
# culture's, so a Persian-calendar Windows still writes a Gregorian t. Any failure is kept in
# launcherJournal.error and swallowed: the launch goes on.
function Write-LauncherEvent([string]$kind, $data = $null, [string]$msg = "") {
    $j = $script:launcherJournal
    if ($null -eq $j) { return }
    try {
        $ticks = [DateTime]::UtcNow.Ticks
        $d = $ticks - 621355968000000000
        $mono = [long](Get-MonoMs)
        $o = [ordered]@{
            v = 1; src = "launcher"; boot = [string]$j.boot; seq = [long]$j.seq + 1
            t = (New-Object System.DateTime($ticks, ([System.DateTimeKind]::Utc))).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            t_ms = [long](($d - ($d % 10000)) / 10000); mono_ms = $null
            off = [int][Math]::Round([System.TimeZoneInfo]::Local.GetUtcOffset([DateTime]::UtcNow).TotalMinutes)
            kind = $kind; msg = $msg; subj = ""; data = @{}
        }
        if ($mono -ge 0) { $o.mono_ms = $mono }
        if ($data -is [System.Collections.IDictionary]) { $o.data = $data } elseif ($null -ne $data) { $o.data = @{ value = $data } }
        $bytes = $null
        $note = ""
        try {
            $bytes = $j.utf8.GetBytes((ConvertTo-Json -InputObject $o -Compress -Depth 6) + "`n")
            if ($bytes.Length -gt 1048576) { $note = "data not recorded: the line was " + $bytes.Length + " bytes, over the 1 MB limit"; $bytes = $null }
        } catch { $note = "data not recorded: it could not be written as JSON (" + $_.Exception.Message + ")" }
        if ($null -eq $bytes) {
            if ($o.msg.Length -gt 2000) { $o.msg = $o.msg.Substring(0, 2000) }
            $o.data = @{ journal_note = $note }
            $bytes = $j.utf8.GetBytes((ConvertTo-Json -InputObject $o -Compress -Depth 6) + "`n")
        }
        $j.seq = [long]$j.seq + 1
        [void][System.IO.Directory]::CreateDirectory([string]$j.dir)
        $last = -1
        if ([System.IO.File]::Exists([string]$j.path)) {
            $r = New-Object System.IO.FileStream([string]$j.path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]::ReadWrite))
            try { if ($r.Length -gt 0) { [void]$r.Seek(-1, [System.IO.SeekOrigin]::End); $last = $r.ReadByte() } } finally { $r.Dispose() }
        }
        $f = New-Object System.IO.FileStream([string]$j.path, ([System.IO.FileMode]::Append), ([System.IO.FileAccess]::Write), ([System.IO.FileShare]::Read), 4096, ([System.IO.FileOptions]::WriteThrough))
        try {
            if ($last -ge 0 -and $last -ne 10) { $f.WriteByte(10) }
            $f.Write($bytes, 0, $bytes.Length)
            $f.Flush($true)
        } finally { $f.Dispose() }
        $j.written = [long]$j.written + 1
        $j.error = ""
    } catch {
        try { $j.error = "the launcher's " + $kind + " line was not written (" + [string]$j.path + "): " + $_.Exception.Message } catch { }
    }
}

# Move the previous session's logs aside before anything starts: each non-empty
# logs\{server,camera,journal}{,.err}.log goes to logs\old\<base>-<yyyyMMdd-HHmmss>.log, named
# by the UTC time it was last written (when its session ended; -1, -2 ... when that name is
# taken), and only the 30 newest of each base are kept there. Without this, Start-Process
# redirection overwrites a crashed session's log at the next start. It touches no other file:
# not an empty log, not a file under any other name in logs\, and in logs\old only names of
# exactly that form. Nothing here throws: what failed is listed in the result's errors, and the
# start goes on.
function Invoke-LogRotation([string]$logDir, [int]$keep = 30) {
    $moved = New-Object System.Collections.ArrayList
    $pruned = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $oldDir = $logDir.TrimEnd([char[]]@('\', '/')) + $sep + "old"
    if ($keep -lt 1) { $keep = 1 }
    foreach ($base in @("server", "server.err", "camera", "camera.err", "journal", "journal.err")) {
        $src = $logDir.TrimEnd([char[]]@('\', '/')) + $sep + $base + ".log"
        try {
            $fi = New-Object System.IO.FileInfo($src)
            if ($fi.Exists -and $fi.Length -gt 0) {
                [void][System.IO.Directory]::CreateDirectory($oldDir)
                $stamp = $fi.LastWriteTimeUtc.ToString("yyyyMMdd-HHmmss", $inv)
                $name = $base + "-" + $stamp + ".log"
                $n = 0
                while ([System.IO.File]::Exists($oldDir + $sep + $name) -or [System.IO.Directory]::Exists($oldDir + $sep + $name)) {
                    $n++
                    $name = $base + "-" + $stamp + "-" + $n + ".log"
                }
                [System.IO.File]::Move($src, $oldDir + $sep + $name)
                [void]$moved.Add($name)
            }
        } catch {
            [void]$errors.Add($base + ".log: " + $_.Exception.Message)
        }
        try {
            if (-not [System.IO.Directory]::Exists($oldDir)) { continue }
            $rx = "^" + [regex]::Escape($base) + "-([0-9]{8}-[0-9]{6})(?:-([0-9]{1,9}))?\.log$"
            $keys = New-Object System.Collections.ArrayList
            $paths = New-Object System.Collections.ArrayList
            foreach ($p in [System.IO.Directory]::GetFiles($oldDir)) {
                $m = [regex]::Match([System.IO.Path]::GetFileName($p), $rx)
                if (-not $m.Success) { continue }
                $suffix = 0
                if ($m.Groups[2].Success) { $suffix = [int]$m.Groups[2].Value }
                [void]$keys.Add($m.Groups[1].Value + "-" + $suffix.ToString("D9", $inv))
                [void]$paths.Add($p)
            }
            if ($paths.Count -le $keep) { continue }
            $k = [string[]]$keys.ToArray()
            $v = [string[]]$paths.ToArray()
            [Array]::Sort($k, $v, [System.StringComparer]::Ordinal)
            for ($i = 0; $i -lt $v.Length - $keep; $i++) {
                try {
                    [System.IO.File]::Delete($v[$i])
                    [void]$pruned.Add([System.IO.Path]::GetFileName($v[$i]))
                } catch {
                    [void]$errors.Add("old" + $sep + [System.IO.Path]::GetFileName($v[$i]) + ": " + $_.Exception.Message)
                }
            }
        } catch {
            [void]$errors.Add("old" + $sep + $base + "-*.log: " + $_.Exception.Message)
        }
    }
    return @{ moved = [string[]]$moved.ToArray(); pruned = [string[]]$pruned.ToArray(); errors = [string[]]$errors.ToArray(); keep = $keep }
}

# What the disarm POST at the window's close came to: "timeout" when the request ran out of
# time (Windows PowerShell 5.1: a WebException with status Timeout; PowerShell 7: HttpClient's
# TaskCanceledException over a TimeoutException - the launcher cancels no request itself), else
# "error: <the first exception's message>", on one line and at most 300 characters.
function Get-DisarmPostResult($err) {
    $e = $err
    if ($e -is [System.Management.Automation.ErrorRecord]) { $e = $e.Exception }
    $first = $e
    $depth = 0
    while ($null -ne $e -and $depth -lt 10) {
        if ($e -is [System.TimeoutException] -or $e -is [System.Threading.Tasks.TaskCanceledException]) { return "timeout" }
        if ($e -is [System.Net.WebException] -and $e.Status -eq [System.Net.WebExceptionStatus]::Timeout) { return "timeout" }
        $e = $e.InnerException
        $depth++
    }
    $text = ""
    try { $text = [string]$first.Message } catch { $text = "" }
    $text = ($text -replace '[\r\n]+', ' ').Trim()
    if (-not $text) { $text = "no message" }
    if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }
    return "error: " + $text
}

# POST the disarm and say what came back: "ok" when the server answered it with a success
# status, "timeout", or "error: <msg>" (Get-DisarmPostResult). "ok" means the server took the
# request; it is not a confirmation that any drive switched off.
function Invoke-DisarmPost([string]$url, [int]$timeoutSec = 5) {
    $ProgressPreference = "SilentlyContinue"
    try {
        $null = Invoke-WebRequest -UseBasicParsing -Method Post $url -TimeoutSec $timeoutSec -ErrorAction Stop
        return "ok"
    } catch {
        return (Get-DisarmPostResult $_)
    }
}

# Stop exactly the processes this launch started, through the Process objects Start-Process
# -PassThru returned: Kill() acts on the handle Open-ProcessHandle (below) made each object keep
# right after its start, so it can reach neither a process another launch started from this
# folder nor one that took a reused PID. Used when a start fails, BEFORE the message box:
# Stop-Ours matches every server, camera and journal service whose command line names this
# folder, so run after a modal box it killed whatever a later launch (the operator
# double-clicking the shortcut again) had started meanwhile - its server too, possibly armed,
# with no disarm. $started holds @{ what; proc } entries; a $null proc (not started) or one
# that has exited is skipped. Writes one {pid, what} per process it killed, as Stop-Ours does;
# callers collect them with @(...). Never throws.
#
# ⚠⚠ A kill is not a disarm. A server killed here had not answered /api/status, so this launch
# had opened no page on it; it is killed without a disarm, as Stop-Ours killed a silent server
# before step 8, and the ZMC is left as it was last told. The standing residuals are
# unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM);
# no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing; and the effect of 106r on a Z lift is
# unproven.
function Stop-Started($started) {
    foreach ($s in @($started)) {
        if ($null -eq $s) { continue }
        try {
            $p = $s["proc"]
            if ($null -eq $p) { continue }
            if ($p.HasExited) { continue }
            $id = [int]$p.Id
            $p.Kill()
            [void]$p.WaitForExit(2000)
            @{ pid = $id; what = [string]$s["what"] }
        } catch { }
    }
}

# Make a started Process object keep its process's handle. Start-Process with redirected output
# creates the process itself and hands back Process.GetProcessById(id), an object that holds no
# handle, so each later .HasExited, .ExitCode or .Kill() opens the process again by its id (the
# known reason ExitCode reads $null in Windows PowerShell 5.1 unless .Handle was read first).
# Reading .Handle once, right after the start, makes the object keep that handle, so
# Stop-Started's Kill() reaches this process and never one that later takes its id. Never throws:
# a process already gone keeps no handle and reads as exited.
function Open-ProcessHandle($p) {
    if ($null -eq $p) { return }
    try { [void]$p.Handle } catch { }
}

$launcherClock = [System.Diagnostics.Stopwatch]::StartNew()
$dataRootWhy = @{ problem = "" }
$dataRoot = Get-DataRoot $root $dataRootWhy

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Show-Error([string]$msg) {
    [System.Windows.Forms.MessageBox]::Show($msg, "SMT Studio", "OK", "Error") | Out-Null
}

# Small splash window so the operator sees that something is happening.
$splash = New-Object System.Windows.Forms.Form
$splash.FormBorderStyle = "None"
$splash.StartPosition = "CenterScreen"
$splash.Size = New-Object System.Drawing.Size(420, 120)
$splash.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 23)
$splash.TopMost = $true
$label = New-Object System.Windows.Forms.Label
$label.Dock = "Fill"
$label.ForeColor = [System.Drawing.Color]::White
$label.Font = New-Object System.Drawing.Font("Segoe UI", 12)
$label.TextAlign = "MiddleCenter"
$splash.Controls.Add($label)
function Set-Splash([string]$t) { $label.Text = "SMT Studio`n$t"; $splash.Refresh() }
$splash.Show()

# The launcher's journal is set up once the splash shows, so a data folder that is slow to
# answer (a network share) delays a launch the operator can already see.
$launcherJournal = New-LauncherJournal $dataRoot

# Every process started from this folder: the hardware server, the camera service and the
# journal service, matched by their command lines, whichever launch started them. Writes one
# {pid, what} per process it stopped; callers collect them with @(Stop-Ours). Used at the start,
# for what an earlier session left running, and at the window's close, after the disarm POST. A
# start that fails uses Stop-Started (above) instead, which stops only what this launch started.
# Stop-Process -Force is a kill: a journal service ended this way leaves its spool without
# spool.close, which the journal reads as a session that did not end cleanly, and loses nothing
# it had written.
#
# ⚠⚠ A kill is not a disarm. Stop-Ours sends the server no disarm of its own: at the start, a
# server an earlier session left running, armed or not, is killed as it was before step 8; at
# the window's close, the disarm POST before it is all there is. A killed server leaves the
# gantry as the ZMC was last told. The standing residuals are unchanged: a single-channel E-stop
# that needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor
# boards acknowledge nothing; and the effect of 106r on a Z lift is unproven.
function Stop-Ours {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        $cl = [string]$p.CommandLine
        if (-not $cl -or $cl -notlike "*$root*") { continue }
        $what = ""
        if ($cl -like "*webui-server.ps1*") { $what = "server" }
        elseif ($cl -like "*camera_service.py*") { $what = "camera" }
        # The journal service is matched by its file name with the folder before it, so a run of
        # scripts\test_journal_service.py from this folder is not one of ours. The launcher always
        # starts it as "$root\journal_service.py". ⚠ Stop-Ours is a kill without a disarm, and the
        # standing residuals are unchanged: a single-channel E-stop that needs a person; no external
        # device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit;
        # racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; and the effect of
        # 106r on a Z lift is unproven.
        elseif ($cl -like "*\journal_service.py*") { $what = "journal" }
        if (-not $what) { continue }
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        @{ pid = [int]$p.ProcessId; what = $what }
    }
}

function Test-Up {
    try { (Invoke-WebRequest -UseBasicParsing "http://localhost:$port/api/status" -TimeoutSec 2).StatusCode -eq 200 } catch { $false }
}

# 1) A leftover instance from an earlier session holds the port, the ZMC connection and
#    journal.lock.
Set-Splash "Stopping old instances..."
$leftovers = @(Stop-Ours)
Start-Sleep -Milliseconds 500
$busy = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
if ($busy) {
    $splash.Close()
    Write-LauncherEvent "launcher.session_end" @{ ended = "port_busy"; port = $port; port_owner_pid = [int]$busy[0].OwningProcess; stopped_at_start = $leftovers } "start failed: port_busy"
    Write-LauncherEvent "spool.close" @{ stopped = @() }
    Show-Error "Port $port is used by another program (PID $($busy[0].OwningProcess)). Close it and try again."
    exit 1
}

# 2) The previous session's logs, before anything starts and writes new ones.
$rotation = Invoke-LogRotation $logDir 30

# 3) The journal service first (optional: nothing waits for it, and SMT Studio works without
#    it - the server keeps its events in data\spool until a journal service reads them).
Set-Splash "Starting the journal..."
$pythonFound = Test-Path $pythonw
$jr = $null
$journalError = ""
if ($pythonFound) {
    try {
        $jr = Start-Process -FilePath $pythonw -ArgumentList ((ConvertTo-LauncherArg "$root\journal_service.py") + " --data-root " + (ConvertTo-LauncherArg $dataRoot) + " --code-root " + (ConvertTo-LauncherArg $root)) `
            -WorkingDirectory $root -WindowStyle Hidden -PassThru -ErrorAction Stop `
            -RedirectStandardOutput "$logDir\journal.log" -RedirectStandardError "$logDir\journal.err.log"
        Open-ProcessHandle $jr
    } catch { $journalError = $_.Exception.Message }
} else {
    $journalError = "$pythonw not found"
}

# 4) Camera service (optional: the UI works without it).
Set-Splash "Starting cameras..."
$cam = $null
$cameraError = ""
if ($pythonFound) {
    try {
        $cam = Start-Process -FilePath $pythonw -ArgumentList "`"$root\camera_service.py`"" -WorkingDirectory $root -WindowStyle Hidden -PassThru -ErrorAction Stop `
            -RedirectStandardOutput "$logDir\camera.log" -RedirectStandardError "$logDir\camera.err.log"
        Open-ProcessHandle $cam
    } catch { $cameraError = $_.Exception.Message }
}

# 5) Hardware server, given the same data root for its journal spool. A start that throws (no
#    32-bit PowerShell, a log that cannot be opened) leaves $srv null and $serverError set. The
#    wait below would read a null server as one still starting and run its full 40 s, so a null
#    $srv is recorded as server_not_started before the wait (see there).
Set-Splash "Starting hardware server..."
$srv = $null
$serverError = ""
try {
    $srv = Start-Process -FilePath $ps32 -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -File `"$root\webui-server.ps1`" -Port $port -NoBrowser -DataRoot " + (ConvertTo-LauncherArg $dataRoot)) `
        -WorkingDirectory $root -WindowStyle Hidden -PassThru -ErrorAction Stop `
        -RedirectStandardOutput "$logDir\server.log" -RedirectStandardError "$logDir\server.err.log"
    Open-ProcessHandle $srv
} catch { $serverError = [string]$_.Exception.Message }
$srvPid = $null
if ($null -ne $srv) { $srvPid = [int]$srv.Id }

$browser = @(
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

$pids = @{ server = $srvPid; journal = $null; camera = $null }
if ($null -ne $jr) { $pids.journal = [int]$jr.Id }
if ($null -ne $cam) { $pids.camera = [int]$cam.Id }
$ui = "default_browser"
if ($browser) { $ui = [string]$browser }
# What this launch started, for Stop-Started when the start fails: the server first.
$started = @(
    @{ what = "server"; proc = $srv },
    @{ what = "camera"; proc = $cam },
    @{ what = "journal"; proc = $jr }
)
Write-LauncherEvent "launcher.start" @{
    python_found = [bool]$pythonFound; pythonw = $pythonw; data_root = $dataRoot; code_root = $root
    data_root_problem = [string]$dataRootWhy.problem
    pids = $pids; pid = $PID; journal_error = $journalError; camera_error = $cameraError
    rotation = $rotation; stopped_at_start = $leftovers; port = $port; ui = $ui
    ps_version = [string]$PSVersionTable.PSVersion; is64 = [bool][System.Environment]::Is64BitProcess
    spool_error = [string]$launcherJournal.error
}

# A start that fails (the server gone before it answered, or silent for 40 s): record how, stop
# what THIS launch started with Stop-Started (its own process objects, never a command-line
# match), close the spool, and only then show the message box, after which nothing runs but the
# exit. The box is modal and may stay up while the operator starts SMT Studio again; a stop
# that came after it would kill what that later launch had started, its server too, possibly
# armed and with no disarm. So a failed start leaves nothing of its own running (journal.lock
# among it) and touches nothing it did not start.
#
# ⚠⚠ The server stopped here gets no disarm: it never answered /api/status, so this launch
# opened no page on it, and the gantry is left as the ZMC was last told. The standing residuals
# are unchanged: a single-channel E-stop that needs a person; no external device monitoring
# (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
# Y2) undetected; the vendor boards acknowledge nothing; and the effect of 106r on a Z lift is
# unproven.
# The server never started, so there is no process to wait on: the box shows now, not after 40 s.
# What this launch started (the camera and journal services, not a server) is stopped the same way.
# ⚠ A server that never started gets no disarm: it never answered /api/status, so this launch opened
# no page on it, and the gantry is left as the ZMC was last told. The standing residuals are
# unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no
# guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing; and the effect of 106r on a Z lift is unproven.
if ($null -eq $srv) {
    $splash.Close()
    Write-LauncherEvent "launcher.session_end" @{ ended = "server_not_started"; ps_pid = $null; error = $serverError } "start failed: server_not_started"
    $stopped = @(Stop-Started $started)
    Write-LauncherEvent "spool.close" @{ stopped = $stopped }
    Show-Error ("The hardware server could not be started.`n`n" + $serverError)
    exit 1
}
$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Up)) {
    if ($srv.HasExited) {
        $splash.Close()
        $exitCode = $null
        try { $exitCode = $srv.ExitCode } catch { }
        Write-LauncherEvent "launcher.session_end" @{ ended = "server_exited"; ps_pid = $srvPid; exit_code = $exitCode } "start failed: server_exited"
        $stopped = @(Stop-Started $started)
        Write-LauncherEvent "spool.close" @{ stopped = $stopped }
        Show-Error ("The hardware server stopped while starting.`n`n" + ((Get-Content "$logDir\server.err.log" -ErrorAction SilentlyContinue | Select-Object -First 8) -join "`n"))
        exit 1
    }
    if ($sw.Elapsed.TotalSeconds -gt 40) {
        $splash.Close()
        Write-LauncherEvent "launcher.session_end" @{ ended = "server_timeout"; ps_pid = $srvPid; waited_s = 40 } "start failed: server_timeout"
        $stopped = @(Stop-Started $started)
        Write-LauncherEvent "spool.close" @{ stopped = $stopped }
        Show-Error "The hardware server did not answer within 40 s. See $logDir\server.log"
        exit 1
    }
    Set-Splash ("Waiting for hardware server... " + [int]$sw.Elapsed.TotalSeconds + " s")
    Start-Sleep -Milliseconds 300
}

# 6) The UI in its own app window. A private profile makes the window its own process,
#    so closing it can be detected and the services stopped.
Set-Splash "Opening..."
$profileDir = Join-Path $env:LOCALAPPDATA "SMT-Studio\browser-profile"

$splash.Close()
if ($browser) {
    # A browser that cannot be started leaves $uiProc null. Waiting on it then failed, and the close
    # went on and wrote window_closed for a window that never opened. It is recorded as
    # ui_not_started now; the close goes on as it did: the disarm POST, then the kill.
    # ⚠ No box is shown for it, so the operator is not told the window did not open, and the disarm
    # and the kill follow at once. The standing residuals are unchanged: a single-channel E-stop
    # that needs a person; no external device monitoring (EDM); no guard interlock; no controller-
    # or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
    # acknowledge nothing; and the effect of 106r on a Z lift is unproven.
    $uiProc = $null
    $uiError = ""
    try {
        $uiProc = Start-Process -FilePath $browser -PassThru -ErrorAction Stop -ArgumentList @(
            "--app=http://localhost:$port/index.html", "--user-data-dir=`"$profileDir`"",
            "--start-maximized", "--no-first-run", "--no-default-browser-check", "--disable-features=Translate")
    } catch { $uiError = [string]$_.Exception.Message }
    if ($null -ne $uiProc) {
        $uiProc.WaitForExit()
        # ⚠ Edge 155 (found on the machine PC 2026-10-23): the process Start-Process returns is a stub
        # that exits about a second after it starts, while the browser carries on under another PID.
        # Waiting on the stub alone made every launch look like a closed window 10 s after it began:
        # the launcher then sent STOP, disarmed and killed the server, the camera and the journal
        # service under a window that was still open. So wait until no browser process of this profile
        # is left (helpers with --type= are not the window). A browser that never appears within 20 s
        # is left to the code below, as before.
        $profileLike = "*" + $profileDir + "*"
        $script:profileLike = $profileLike
        $script:waitError = ""
        function Get-ProfileBrowsers {
            try {
                $all = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" -ErrorAction Stop)
                return @($all | Where-Object { $_.CommandLine -and ($_.CommandLine -like $script:profileLike) -and ($_.CommandLine -notlike "*--type=*") })
            } catch { $script:waitError = [string]$_.Exception.Message; return $null }
        }
        $appeared = $false
        $polls = 0
        $deadline = [DateTime]::Now.AddSeconds(20)
        while (-not $appeared -and [DateTime]::Now -lt $deadline) {
            $polls++
            $b = Get-ProfileBrowsers
            if ($null -ne $b -and @($b).Count -gt 0) { $appeared = $true } else { Start-Sleep -Milliseconds 500 }
        }
        $goneChecks = 0
        while ($appeared -and $goneChecks -lt 3) {
            Start-Sleep -Seconds 1
            $b = Get-ProfileBrowsers
            if ($null -ne $b -and @($b).Count -eq 0) { $goneChecks++ } else { $goneChecks = 0 }
        }
        Write-LauncherEvent "launcher.ui_wait" @{ appeared = $appeared; polls = $polls; error = $script:waitError; pattern = $profileLike }
    }
    # The window is gone: a STOP through the server's second stop door on Port+1 first (production-cycle plan step 10:
    # it does not wait for the server's main thread), then disarm (stops the ZMC axes and removes drive enable), then
    # stop services. A launcher that cannot reach the door still disarms. The launcher sends no Origin, and the door
    # accepts a request without one. WARNING: not a safety function. The standing residuals are unchanged: the E-stop
    # is single-channel, needs a person, and is the only stop known to reach all three controllers; there is no EDM,
    # no guard interlock, no controller-enforced travel limit, Y1/Y2 racking is undetected, the vendor boards
    # acknowledge nothing, and no software stop is proven to reach the head board's Z lifts (the effect of 106r on a
    # Z lift is unproven).
    try { Invoke-WebRequest -UseBasicParsing -Method Post "http://localhost:$($port + 1)/stop" -TimeoutSec 2 | Out-Null } catch {}
    # Merged with production-cycle plan step 10 (the paragraph above): the disarm POST below now comes after that STOP, not
    # first. The launcher records nothing about the STOP POST itself (a door it could not reach leaves no launcher record);
    # a STOP the door accepts is journalled by the server (cause sentinel_stop). The record of the close and the kill that
    # follows the disarm are otherwise as journal plan step 8 wrote them.
    # The window is gone: ask the server to disarm, record what the POST returned, give the
    # server's journal worker 500 ms to write the disarm's record, then stop the services.
    #
    # ⚠⚠ This is the software's disarm, and closing the window is not made any safer here. A
    # disarm the server answers ("ok") is Enter-SafeState: the feeders to rest, the vendor
    # boards' stop frames (106r head; 101n, 102n, 106r gantry), then RAPIDSTOP(2) and WDOG=0 to a
    # ZMC that is connected. Nothing acknowledges any of it, so "ok" says the server took the
    # request, never that a drive switched off. A POST that times out (the server busy past
    # 5 s) or fails (the server already gone) is followed by the kill all the same, as it always
    # was: the gantry is then left as the ZMC was last told, which the record now shows
    # (disarm_post other than "ok" makes launcher.session_end a warning) and the next session's
    # previous_session_armed banner may recall - a hint from the record, not a measurement. The
    # standing residuals are unchanged: a single-channel E-stop that needs a person; no external
    # device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
    # limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; and the
    # effect of 106r on a Z lift is unproven, so a lift may finish its commanded move.
    $serverRunning = $false
    try { $serverRunning = ($null -ne $srv) -and (-not $srv.HasExited) } catch { $serverRunning = $false }
    # The disarm POST is in a try of its own, as the door's POST above is (scripts/test_stop_sentinel.ps1 reads the launcher's
    # syntax tree for it: a failed door POST cannot skip the disarm, and a failed disarm cannot skip the record and the kill).
    # The function never throws, so the catch is a second line, and gives the result the same words if it is ever reached.
    $disarmPost = ""
    try { $disarmPost = Invoke-DisarmPost "http://localhost:$port/api/arm?on=0" 5 } catch { $disarmPost = Get-DisarmPostResult $_ }
    if ($null -ne $uiProc) {
        Write-LauncherEvent "launcher.session_end" @{ ended = "window_closed"; disarm_post = $disarmPost; ps_pid = $srvPid; server_running = $serverRunning }
    }
    # No window was ever shown (its start threw): the record says so, and the disarm and the kill
    # above and below run all the same, as they did before this record existed.
    if ($null -eq $uiProc) {
        Write-LauncherEvent "launcher.session_end" @{ ended = "ui_not_started"; error = $uiError; disarm_post = $disarmPost; ps_pid = $srvPid; server_running = $serverRunning } ("the window did not open: " + $uiError)
    }
    Start-Sleep -Milliseconds 500
    $stopped = @(Stop-Ours)
    Write-LauncherEvent "spool.close" @{ stopped = $stopped }
} else {
    Start-Process "http://localhost:$port/index.html"
    # No app window to wait for: SMT Studio runs on in the default browser.
    #
    # ⚠⚠ Nothing disarms the machine when that tab closes, as before step 8. An armed machine
    # stays armed, the ZMC's drive enable (WDOG=1) left on, until someone presses STOP or Disarm
    # on a page, or the E-stop. The services stay up until the next launch's Stop-Ours kills
    # them, which is a kill without a disarm. The standing residuals are unchanged: a
    # single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
    # interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
    # undetected; the vendor boards acknowledge nothing; and the effect of 106r on a Z lift is
    # unproven.
    Write-LauncherEvent "spool.close" @{ ui = "default_browser"; services_left_running = $true }
}
