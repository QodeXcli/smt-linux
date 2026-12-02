param(
    [int]$Port = 8080,
    [string]$ZmcIp = "192.168.0.11",
    [string]$GantryIp = "192.168.1.116",
    [string]$HeadIp = "192.168.2.116",
    [switch]$NoBrowser,
    # Where the journal's spool goes: <DataRoot>\spool. Empty means SMT_DATA_ROOT, else the
    # data folder next to this script (docs/JOURNAL.md, "Where the data lives").
    [string]$DataRoot = ''
)

$ErrorActionPreference = "Continue"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
# The production cycle's code (plan step 17, 2026-10-22): the run-plan validator now, the executor in later steps. Top-level
# functions only, so loading it does no I/O; the server calls them behind Get-Command guards. A server started without the file
# (it is not copied beside this one) still runs, and POST /api/run/check says why it cannot check a plan (run_plan_unavailable).
# ⚠ Nothing in it is a safety function. The standing residuals are unchanged: the E-stop is single-channel and needs a person;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
if (Test-Path -LiteralPath (Join-Path $scriptDir 'cycle.ps1')) { . (Join-Path $scriptDir 'cycle.ps1') }
$webuiDir = Join-Path $scriptDir "smt-linux-claude-pick-and-place-software-yl6sia\webui"
if (-not (Test-Path $webuiDir)) {
    $webuiDir = Join-Path $scriptDir "webui"
}

$stateFile = Join-Path $scriptDir "machine-state.json"
$jobFile = Join-Path $scriptDir "job.json"
# The named placement jobs (P2, 2026-11-11, docs/CYCLE-DATA.md «The placement job»): jobs\<name>.json, written only by an explicit save. job.json
# above is the WORKING slot, the one the page autosaves into. Machine data, gitignored; never in the repository.
$jobsDir = Join-Path $scriptDir "jobs"
# One line per finished run, and the counters the operator page shows. Kept apart so the
# counters can be zeroed for a new job or shift without losing the history.
$prodLogFile = Join-Path $scriptDir "production-log.jsonl"
$prodCountFile = Join-Path $scriptDir "production-counters.json"
$calibFile = Join-Path $scriptDir "nozzle-calibration.json"
# The production-cycle data (plan step 15, docs/CYCLE-DATA.md): feeders.json and cycle.json beside machine-state.json.
# Machine data, gitignored, and never written over an unreadable copy (Read-DataFile).
$feedersFile = Join-Path $scriptDir "feeders.json"
$cycleFile = Join-Path $scriptDir "cycle.json"
# The reference checks (P1, 2026-11-11, docs/CYCLE-DATA.md): what the operator measured after a Reset, one entry per press of
# the check. Machine data, gitignored, and never written over an unreadable copy (Read-DataFile). It moves no stored point.
$frameChecksFile = Join-Path $scriptDir "frame-checks.json"
# The run executor's files (plan step 18, docs/CYCLE.md): the plan a run was started with, and its checkpoint. Written atomically
# (Write-JsonAtomic, with a .bak) and only by a run; a server that starts reads run-state.json (Initialize-RunState) and starts nothing.
$runPlanFile = Join-Path $scriptDir "run-plan.json"
$runStateFile = Join-Path $scriptDir "run-state.json"

# ---------------------------------------------------------------------------------------
# The journal: what this server did, appended line by line to a spool file that
# journal_store.py reads into smt.db (docs/JOURNAL.md, spool format v1). This block comes
# before the first ZMC connect so that connect is recorded too.
#
# ⚠⚠ The journal is a RECORD, not a safety function. It stops nothing, prevents nothing and
# detects nothing in time. The machine's protection is unchanged by it: a single-channel
# E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; and no
# software stop reaches the head board's Z lifts or rotations. The E-stop input is mapped to
# no controller, so pressing it cannot be recorded, and there is deliberately no E-stop event
# kind. A ZMC alarm or link loss that follows an E-stop is recorded as what it is.
#
# The hooks sit inside the stop path, so every one keeps these rules:
#   * Write-Journal only puts the event in a queue. It never touches the disk, never waits,
#     never throws to its caller and never writes to the pipeline (a PowerShell function's
#     pipeline output IS its return value - see Enter-SafeState). A STOP never waits on it.
#   * One worker runspace owns the file. It numbers the lines (seq, contiguous from 1 for
#     this process), serialises them, appends them and flushes them through to the disk. A
#     disk that refuses shows in /api/status as journal.state "error" and NEVER refuses a
#     command; what was queued is written once the disk takes it again.
#   * The queue is bounded at journalSync.max. Past it an event is counted as dropped, and a
#     log.gap line goes out ahead of the next ones, so a loss shows as a loss. A stop or a
#     safe state may still go 1000 past the bound.
#   * No event per /api/status poll and none per successful Zmc-Exec. The two hooks that can
#     repeat as fast as something else calls them (a ZMC command answered with an error, a
#     cross-origin request) go through Test-JournalRate: one event per 10 s, counting the rest.
#   * An event says what the server SENT or SAW. Nothing reports back that a drive switched
#     off or an axis stopped, so no event claims it. The usage counts (feeder strokes, vacuum
#     opens, Z downs, feeder frames that could not be sent) are COMMANDS, never confirmed
#     actions: the vendor boards acknowledge nothing and no vacuum sensor is read.
$journalDataRoot = $(if ($DataRoot) { $DataRoot } elseif (([string]$env:SMT_DATA_ROOT).Trim()) { ([string]$env:SMT_DATA_ROOT).Trim() } else { $scriptDir + [System.IO.Path]::DirectorySeparatorChar + "data" })
$journalBoot = [guid]::NewGuid().ToString("N")
# Paths by concatenation: Join-Path in Windows PowerShell 5.1 throws on a drive that does not
# exist, and the journal must not be able to stop the server from starting.
$journalSpoolPath = $journalDataRoot + [System.IO.Path]::DirectorySeparatorChar + "spool" + [System.IO.Path]::DirectorySeparatorChar + "ps-" + [DateTime]::UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) + "-" + $journalBoot + ".jsonl"
# The request being served: its path and its number in this process. Set at the loop head.
$journalRoute = ""
$journalReq = [long]0
# The number of the request in which Invoke-SoftwareStop last ran. A safe state entered later
# in the same request (the homing route's "Stopped by the operator ...") repeats a stop already
# taken, and its record says so (follows_stop), so one press is never counted as two stops.
$journalStopReq = [long]-1
# The Y2 relink commands Lock-Gantry sent during the stop under way, for its frames_sent.
$journalRelinkSent = @()
$journalZmcFailed = $false
$journalSync = [hashtable]::Synchronized(@{
    queue = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
    max = 20000
    # Stop-class kinds: these may go keepExtra past max before they too are dropped.
    keep = @{ "stop.software" = $true; "safe_state" = $true }
    keepExtra = 1000
    # Drops: in total and by kind for this process, and the current gap (under gapLock) that
    # the worker turns into a log.gap line.
    dropped = [long]0
    droppedKinds = @{}
    gap = $null
    gapLock = New-Object System.Object
    written = [long]0
    pending = 0
    error = ""
    run = $true
    beat = $null
    # Created here, never inside a function: the monotonic clock of every line (mono_ms).
    clock = [System.Diagnostics.Stopwatch]::StartNew()
    off = [int][Math]::Round([System.TimeZoneInfo]::Local.GetUtcOffset([DateTime]::UtcNow).TotalMinutes)
    boot = $journalBoot
    dataRoot = $journalDataRoot
    dir = $journalDataRoot + [System.IO.Path]::DirectorySeparatorChar + "spool"
    path = $journalSpoolPath
    script = [string]$MyInvocation.MyCommand.Path
    # Usage counts (COMMANDS sent, never confirmed actions), "item|metric" -> n, under countLock.
    counts = @{}
    countLock = New-Object System.Object
    # Test-JournalRate's gates, "key" -> @{ at; held }: when an event under that key was last
    # recorded, and how many were held back since. Main thread only.
    rate = @{}
    # The feeder worker's synchronized state, set once the feeder block has run: the journal
    # worker records its send errors per feeder.
    feeder = $null
})

# Queue one event. Returns nothing, whatever happens.
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    if ($null -eq $journalSync) { return }
    try {
        $ticks = [DateTime]::UtcNow.Ticks
        $q = $journalSync.queue
        $n = $q.Count
        if ($n -ge $journalSync.max -and ($n -ge ($journalSync.max + $journalSync.keepExtra) -or -not $journalSync.keep.ContainsKey($kind))) {
            [System.Threading.Monitor]::Enter($journalSync.gapLock)
            try {
                $journalSync.dropped = [long]$journalSync.dropped + 1
                $journalSync.droppedKinds[$kind] = [long]$journalSync.droppedKinds[$kind] + 1
                if ($null -eq $journalSync.gap) { $journalSync.gap = @{ n = [long]0; from = $ticks; to = $ticks; toMono = [long]0; kinds = @{} } }
                $g = $journalSync.gap
                $g.n = $g.n + 1
                $g.to = $ticks
                $g.toMono = [long]$journalSync.clock.ElapsedMilliseconds
                $g.kinds[$kind] = [long]$g.kinds[$kind] + 1
            } finally { [System.Threading.Monitor]::Exit($journalSync.gapLock) }
            return
        }
        $st = $null
        if ($null -ne $machineState) {
            $st = @{ armed = [bool]$machineState.armed; en = [bool]$machineState.gantry_enabled; datum = [bool]$machineState.datum_set; x = $machineState.x; y = $machineState.y }
        }
        $q.Enqueue(@{ ticks = $ticks; mono = $journalSync.clock.ElapsedMilliseconds; kind = $kind; msg = $msg; subj = $subj; route = [string]$script:journalRoute; req = $script:journalReq; st = $st; data = $data })
    } catch { }
}

# Count n COMMANDS (never confirmed actions) against item|metric. The worker writes the sums
# as one counters line every 10 s, and in the batch that writes a stop or a safe state. A
# count the store would refuse is not counted, rather than spoiling the whole counters line:
# that includes a nozzle or a feeder without its number, a nozzle outside 1..12 and a feeder
# outside 1..80, the store's own ranges, and a fraction of a count (only an _s duration may
# have one).
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) {
    if ($null -eq $journalSync) { return }
    try {
        # Case-sensitive, as the store's patterns are: "Feeder:3" would spoil the line.
        if ($item -cnotmatch '^[a-z][a-z0-9_]*(:[A-Za-z0-9_]+)?$' -or $metric -cnotmatch '^[a-z][a-z0-9_]{0,63}$') { return }
        if ($item -cmatch '^(nozzle|feeder)(:|$)') {
            $num = 0
            if ($item -cnotmatch '^(nozzle|feeder):[0-9]{1,9}$' -or -not [int]::TryParse($item.Substring(7), [ref]$num)) { return }
            if ($num -lt 1 -or $num -gt $(if ($item.StartsWith("nozzle")) { 12 } else { 80 })) { return }
        }
        if ([double]::IsNaN($n) -or [double]::IsInfinity($n) -or $n -lt 0) { return }
        # A count goes up by whole commands; only a duration (a metric ending in _s) may hold a
        # fraction. The store refuses the whole line otherwise.
        if ($metric -cnotlike '*_s' -and [Math]::Floor($n) -ne $n) { return }
        $key = $item + "|" + $metric
        [System.Threading.Monitor]::Enter($journalSync.countLock)
        try { $journalSync.counts[$key] = [double]$journalSync.counts[$key] + $n }
        finally { [System.Threading.Monitor]::Exit($journalSync.countLock) }
    } catch { }
}

# The journal's health for /api/status, as scalars. state: ok | error | off.
function Get-JournalStatus {
    if ($null -eq $journalSync) {
        return @{ state = "off"; error = "the journal was not set up"; queued = 0; dropped = 0; written = 0; spool = ""; boot = "" }
    }
    try {
        $state = "ok"
        $why = [string]$journalSync.error
        # A worker that has not looped for 5 s is stuck (a disk that hangs inside a write), and
        # one that has not looped at all 10 s after the start never ran.
        $now = [long]$journalSync.clock.ElapsedMilliseconds
        if ($null -ne $journalSync.beat -and ($now - [long]$journalSync.beat) -gt 5000) {
            $why = "the journal worker has not run for " + [int](($now - [long]$journalSync.beat) / 1000) + " s. " + $why
        } elseif ($null -eq $journalSync.beat -and $now -gt 10000) {
            $why = "the journal worker has not started. " + $why
        }
        if ($why) { $state = "error" }
        return @{ state = $state; error = $why; queued = [int]$journalSync.queue.Count + [int]$journalSync.pending
                  dropped = [long]$journalSync.dropped; written = [long]$journalSync.written; spool = [string]$journalSync.path; boot = [string]$journalSync.boot }
    } catch {
        return @{ state = "error"; error = "the journal status could not be read"; queued = 0; dropped = 0; written = 0; spool = ""; boot = "" }
    }
}

# Try-ConnectZmc's record: every success, and only the FIRST failure after a success or at
# start, so a ZMC that is off is one line and not one every 10 s.
function Write-JournalZmcConnect([bool]$ok, $rc, [string]$ping) {
    if ($null -eq $journalSync) { return }
    try {
        if ($ok) {
            $script:journalZmcFailed = $false
            Write-Journal "zmc.connected" ("Connected to the ZMC at " + $ZmcIp + ".") @{ ip = [string]$ZmcIp } "zmc"
        } elseif (-not $script:journalZmcFailed) {
            $script:journalZmcFailed = $true
            Write-Journal "zmc.connect_failed" ("No connection to the ZMC at " + $ZmcIp + " (ping: " + $ping + "). The retries every 10 s are not recorded; zmc.connected follows when one succeeds.") @{ ip = [string]$ZmcIp; rc = $rc; ping = $ping } "zmc"
        }
    } catch { }
}

# server.start, once the listener is up: what this process is and what it started from.
# wdog_at_start is a read-only query (?WDOG, syntax not verified on this controller), RECORDED
# ONLY and never acted on. Plus config.file_unreadable when machine-state.json was not read.
# wdog_cleared and feeders_rested (production-cycle plan step 11) say what Invoke-StartRestState
# sent before the listener started: false and 0 when it did not run. When that block ran, wdog_at_start
# is the ?WDOG it read BEFORE its stop, so it is the state as found; WDOG=0 would have cleared it. This
# function reads ?WDOG itself only when the block did not run.
function Write-JournalServerStart {
    # H2: the machine-state.json the loader could not use is kept here at the latest, journal or no journal (Invoke-MachineStateKeep: Save-MachineState keeps it
    # before its first write as well, and whichever runs first does the work once).
    $kept = $null
    try { $kept = Invoke-MachineStateKeep } catch { $kept = $null }
    if ($null -eq $journalSync) { return }
    try {
        $sha = ""
        try {
            $hasher = [System.Security.Cryptography.SHA256]::Create()
            try { $sha = ([System.BitConverter]::ToString($hasher.ComputeHash([System.IO.File]::ReadAllBytes([string]$journalSync.script)))).Replace("-", "").ToLowerInvariant() }
            finally { $hasher.Dispose() }
        } catch { $sha = "" }
        $wdog = ""
        if ($null -ne $script:startRest) { $wdog = [string]$script:startRest.wdog_as_found }
        else { try { $wdog = [string](Zmc-Exec "?WDOG") } catch { $wdog = "" } }
        $load = [string]$machineStateLoad
        $wdogCleared = $false; $feedersRested = 0
        if ($null -ne $script:startRest) { $wdogCleared = [bool]$script:startRest.wdog_cleared; $feedersRested = [int]$script:startRest.feeders_rested }
        Write-Journal "server.start" ("Server started on port " + $Port + ".") @{
            ps_version = [string]$PSVersionTable.PSVersion; clr = [string][System.Environment]::Version
            is64 = [bool][System.Environment]::Is64BitProcess; culture = [string][System.Globalization.CultureInfo]::CurrentCulture.Name
            tz = [string][System.TimeZoneInfo]::Local.Id; port = $Port; pid = $PID; script_sha256 = $sha
            data_root = [string]$journalSync.dataRoot; spool = [string]$journalSync.path
            zmc_connected = [bool]$controllerConnected; wdog_at_start = $wdog; machine_state_load = $load
            wdog_cleared = $wdogCleared; feeders_rested = $feedersRested
        }
        if ($load -ne "ok") {
            $copy = ""; $bakCopy = ""; $note = ""
            if ($null -ne $kept) {
                $copy = [string]$kept.copy; $bakCopy = [string]$kept.bak_copy
                if ($copy -ne "") { $note += " Its bytes are kept as " + $copy + "." }
                if ($bakCopy -ne "") { $note += " The .bak beside it, which the first save would have replaced, is kept as " + $bakCopy + "." }
                if (-not $kept.ok) { $note += " Its bytes could not be copied aside (" + (@($kept.failed) -join " and ") + "); machine-state.json is not written until they can be." }
            }
            Write-Journal "config.file_unreadable" ("machine-state.json: " + $load + ". Every value not read from it is the built-in default." + $note) @{ file = "machine-state.json"; load = $load; copy = $copy; bak_copy = $bakCopy }
        }
    } catch { }
}

# The 500 answer's record, so an internal error is no longer visible only in an HTTP body.
function Write-JournalException($caught, [string]$route, [string]$method) {
    if ($null -eq $journalSync) { return }
    try {
        $text = ""; $type = ""; $line = 0
        try { $text = [string]$caught } catch { }
        try { $type = [string]$caught.Exception.GetType().FullName } catch { }
        try { $line = [int]$caught.InvocationInfo.ScriptLineNumber } catch { }
        Write-Journal "server.exception" $text @{ route = $route; method = $method; type = $type; line = $line }
    } catch { }
}

# head.reset: what Invoke-HeadInit reported, recorded after it returned and, when a STOP ended
# it, after the route's own safe state, so no hook comes before a stop action.
function Write-JournalHeadReset($hi, [string]$via) {
    if ($null -eq $journalSync) { return }
    try {
        Write-Journal "head.reset" ([string]$hi.msg) @{ ok = [bool]$hi.ok; homed = @($hi.homed); missing = @($hi.missing); reset_done = $hi.reset_done; reset_token = [string]$hi.reset_token; heard = @($hi.heard); heard_extra = $hi.heard_extra; since_seq = $hi.since_seq; code = [string]$hi.code; z_factor = $motionCfg.z_factor; via = $via } "head"
    } catch { }
}

# Whether an event under $key may be recorded now: at most one every $sec seconds per key, for
# the two hooks that can repeat as fast as something else calls them. $true when it may. One
# that may not is counted, and $suppressed (when given) receives the count held back since the
# last one recorded under the key, which the one now recorded carries as data.suppressed; what
# is still held when the server stops goes out with server.stop (Get-JournalSuppressed). Main
# thread only. Past 256 keys a new key shares the gate "overflow", so the table stays bounded.
function Test-JournalRate([string]$key, [int]$sec, [ref]$suppressed) {
    if ($null -eq $journalSync) { return $false }
    try {
        $rate = $journalSync.rate
        if (-not $rate.ContainsKey($key) -and $rate.Count -ge 256) { $key = "overflow" }
        $g = $rate[$key]
        if ($null -eq $g) { $g = @{ at = [long]-1; held = [long]0 }; $rate[$key] = $g }
        $now = [long]$journalSync.clock.ElapsedMilliseconds
        if ($g.at -ge 0 -and ($now - $g.at) -lt ([long]$sec * 1000)) {
            $g.held = [long]$g.held + 1
            return $false
        }
        if ($null -ne $suppressed) { $suppressed.Value = [long]$g.held }
        $g.at = $now
        $g.held = [long]0
        return $true
    } catch { return $false }
}

# Whether Test-JournalRate would let an event under $key be recorded now, read without counting
# anything or taking the gate. For a hook that keeps a record it could not write yet and tries it
# again at a later pass (Update-BoardReports, the listener gaining or losing UDP 6666): its retries
# are one event postponed, not events held back, so they must not be counted as suppressed. $false
# without a journal. Read-only; main thread only, like Test-JournalRate.
function Test-JournalRateOpen([string]$key, [int]$sec) {
    if ($null -eq $journalSync) { return $false }
    try {
        $rate = $journalSync.rate
        if (-not $rate.ContainsKey($key) -and $rate.Count -ge 256) { $key = "overflow" }
        $g = $rate[$key]
        if ($null -eq $g -or [long]$g.at -lt 0) { return $true }
        return (([long]$journalSync.clock.ElapsedMilliseconds - [long]$g.at) -ge ([long]$sec * 1000))
    } catch { return $false }
}

# What Test-JournalRate still holds back, "key" -> n, for server.stop.
function Get-JournalSuppressed {
    $out = @{}
    if ($null -eq $journalSync) { return $out }
    try {
        foreach ($k in @($journalSync.rate.Keys)) {
            $n = [long]$journalSync.rate[$k].held
            if ($n -gt 0) { $out[[string]$k] = $n }
        }
    } catch { }
    return $out
}

# zmc.execute_error: a ZMC command the controller answered with a non-zero code, or whose call
# threw. What a code means on this controller is not verified, and a controller that answers
# every command with an error would otherwise fill the journal, so it is at most one every 10 s
# per command head (the text before "(" or "="). Recorded only, never acted on: Zmc-Exec
# answers exactly as it did.
function Write-JournalZmcError([string]$cmd, $rc, [string]$why) {
    if ($null -eq $journalSync) { return }
    try {
        $head = $cmd
        $cut = $cmd.IndexOfAny([char[]]@('(', '='))
        if ($cut -ge 0) { $head = $cmd.Substring(0, $cut) }
        $head = $head.Trim()
        if ($head.Length -gt 40) { $head = $head.Substring(0, 40) }
        $held = [long]0
        if (Test-JournalRate ("zmc:" + $head) 10 ([ref]$held)) {
            $d = @{ rc = $rc; head = $head; suppressed = $held }
            if ($why) { $d.error = $why }
            Write-Journal "zmc.execute_error" $cmd $d "zmc"
        }
    } catch { }
}

# request.forbidden: the cross-origin refusal, at most one every 10 s (a page in another tab
# can send these as fast as it likes). What the request said about itself is kept to 200
# characters a field.
function Write-JournalForbidden([string]$origin, [string]$fetchSite, [string]$path, [string]$method) {
    if ($null -eq $journalSync) { return }
    try {
        $held = [long]0
        if (Test-JournalRate "forbidden" 10 ([ref]$held)) {
            $d = @{ origin = $origin; fetch_site = $fetchSite; path = $path; method = $method }
            foreach ($k in @($d.Keys)) { if ($d[$k].Length -gt 200) { $d[$k] = $d[$k].Substring(0, 200) } }
            $d.suppressed = $held
            Write-Journal "request.forbidden" "Forbidden: cross-origin request" $d
        }
    } catch { }
}

# job.saved, once job.json is written: the sha256 and size of exactly the bytes written, and
# the job's name. The body itself is the journal service's to keep (its config watcher). An
# operator's save, never on the stop path; the hash of a job file takes milliseconds.
function Write-JournalJobSaved([string]$body, $parsed, [string]$file = "job.json", [string]$how = "") {
    if ($null -eq $journalSync) { return }
    try {
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($body)
        $sha = ""
        $hasher = [System.Security.Cryptography.SHA256]::Create()
        try { $sha = ([System.BitConverter]::ToString($hasher.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant() }
        finally { $hasher.Dispose() }
        $name = ""
        try { $name = [string]$parsed.name } catch { $name = "" }
        if ($name.Length -gt 200) { $name = $name.Substring(0, 200) }
        $jd = @{ file = $file; sha256 = $sha; bytes = $bytes.Length; name = $name }
        if ($how -ne "") { $jd.how = $how }
        Write-Journal "job.saved" ($file + " written: " + $bytes.Length + " bytes.") $jd
    } catch { }
}

# The worker. It is given $journalSync and nothing else, and it never stops on an error: it
# reports it in journalSync.error and carries on.
$journalWorker = {
    param($s)
    $w = @{
        seq = [long]0; fs = $null; buf = $null; events = 0; retryAt = [long]0; failSince = [long]-1
        closing = $false; closed = $false
        countersAt = [long]$s.clock.ElapsedMilliseconds; aliveAt = [long]$s.clock.ElapsedMilliseconds
        # Set when a batch held a stop or a safe state: the counters line is then due at once.
        countersNow = $false
        # The latest time of any line put in the file so far (hi), and when this cycle and the
        # previous one began (cyc, prev): what the worker's own lines are stamped with.
        hiTicks = [long]0; hiMono = [long]-1
        prevTicks = [DateTime]::UtcNow.Ticks; prevMono = [long]$s.clock.ElapsedMilliseconds
        cycTicks = [DateTime]::UtcNow.Ticks; cycMono = [long]$s.clock.ElapsedMilliseconds
        # The feeder worker's send-error totals already counted, feeder -> n.
        feederSeen = @{}
        inv = [System.Globalization.CultureInfo]::InvariantCulture
        utf8 = New-Object System.Text.UTF8Encoding($false)
    }

    # A NaN or an infinite number, as the string PowerShell 7 writes for it ("NaN", "Infinity",
    # "-Infinity"). Windows PowerShell 5.1's ConvertTo-Json writes one bare, which is not JSON,
    # and the store would refuse the whole line, so a line holding one is written again with
    # every such number replaced, in a copy (the event's own data is never changed). Returns
    # its result as one object: call it as @(Get-JsonSafe $v 0)[0].
    function Get-JsonSafe($v, [int]$depth) {
        if ($v -is [double] -or $v -is [single]) {
            if ([double]::IsNaN([double]$v)) { return "NaN" }
            if ([double]::IsPositiveInfinity([double]$v)) { return "Infinity" }
            if ([double]::IsNegativeInfinity([double]$v)) { return "-Infinity" }
            return ,$v
        }
        if ($null -eq $v -or $v -is [string] -or $depth -ge 8) { return ,$v }
        if ($v -is [System.Collections.IDictionary]) {
            $h = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($k in @($v.Keys)) { $h[[string]$k] = @(Get-JsonSafe $v[$k] ($depth + 1))[0] }
            return ,$h
        }
        if ($v -is [System.Management.Automation.PSCustomObject]) {
            $h = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($p in $v.PSObject.Properties) { $h[[string]$p.Name] = @(Get-JsonSafe $p.Value ($depth + 1))[0] }
            return ,$h
        }
        if ($v -is [System.Collections.IEnumerable]) {
            $list = New-Object System.Collections.ArrayList
            foreach ($x in $v) { [void]$list.Add(@(Get-JsonSafe $x ($depth + 1))[0]) }
            return ,($list.ToArray())
        }
        return ,$v
    }

    # One event -> one numbered line in the batch. Times are the invariant culture's, so a
    # Persian-calendar Windows still writes 2026-10-19T00:07:31.123Z. A line that cannot be
    # serialised, or is over 1 MB, is written with its data replaced by a note saying so; a
    # line that cannot be written even then uses no number.
    function Add-SpoolLine($w, $s, $e) {
        $d = [long]$e.ticks - 621355968000000000
        $o = [ordered]@{
            v = 1; src = "ps"; boot = [string]$s.boot; seq = $w.seq + 1
            t = (New-Object System.DateTime([long]$e.ticks, ([System.DateTimeKind]::Utc))).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $w.inv)
            t_ms = [long](($d - ($d % 10000)) / 10000); mono_ms = [long]$e.mono; off = [int]$s.off
            kind = [string]$e.kind; msg = [string]$e.msg; subj = [string]$e.subj
            route = [string]$e.route; req = [long]$e.req; st = $e.st; data = @{}
        }
        if ($e.data -is [System.Collections.IDictionary]) { $o.data = $e.data } elseif ($null -ne $e.data) { $o.data = @{ value = $e.data } }
        $bytes = $null; $note = ""
        try {
            $json = ConvertTo-Json -InputObject $o -Compress -Depth 6
            if ($json.IndexOf("NaN", [System.StringComparison]::Ordinal) -ge 0 -or $json.IndexOf("Infinity", [System.StringComparison]::Ordinal) -ge 0) {
                $o.st = @(Get-JsonSafe $o.st 0)[0]
                $o.data = @(Get-JsonSafe $o.data 0)[0]
                $json = ConvertTo-Json -InputObject $o -Compress -Depth 6
            }
            $bytes = $w.utf8.GetBytes($json + "`n")
            if ($bytes.Length -gt 1048576) { $note = "data not recorded: the line was " + $bytes.Length + " bytes, over the 1 MB limit"; $bytes = $null }
        } catch { $note = "data not recorded: it could not be written as JSON (" + $_.Exception.Message + ")" }
        if ($null -eq $bytes) {
            if ($o.msg.Length -gt 2000) { $o.msg = $o.msg.Substring(0, 2000) }
            $o.st = @(Get-JsonSafe $o.st 0)[0]
            $o.data = @{ journal_note = $note }
            $bytes = $w.utf8.GetBytes((ConvertTo-Json -InputObject $o -Compress -Depth 6) + "`n")
        }
        $w.buf.Write($bytes, 0, $bytes.Length)
        $w.seq = $w.seq + 1
        $w.events = $w.events + 1
        if ([long]$e.mono -gt $w.hiMono -or ([long]$e.mono -eq $w.hiMono -and [long]$e.ticks -gt $w.hiTicks)) {
            $w.hiMono = [long]$e.mono; $w.hiTicks = [long]$e.ticks
        }
    }
    # The worker's own line (log.gap, counters, alive, spool.close), stamped with the latest of:
    # the last line put in the file, the start of the previous cycle, and $atTicks/$atMono when
    # given (log.gap: its last drop). So it is never earlier than a line before it. It is formed
    # only once the queue is empty, and the request thread queues its events in the order it
    # stamps them, so an event stamped before the previous cycle began - 20 ms or more ago - is
    # already in the file: times in the spool never go back, unless that thread stalls for a
    # whole cycle between taking an event's time and queuing it. Even then journal_store counts
    # no stretch of time twice.
    function New-SpoolEvent($w, $s, [string]$kind, [string]$msg, $data, [long]$atTicks = 0, [long]$atMono = -1) {
        $ticks = [long]$w.prevTicks; $mono = [long]$w.prevMono
        if ($w.hiMono -gt $mono) { $ticks = [long]$w.hiTicks; $mono = [long]$w.hiMono }
        if ($atMono -gt $mono) { $ticks = $atTicks; $mono = $atMono }
        return @{ ticks = $ticks; mono = $mono; kind = $kind; msg = $msg; subj = ""; route = ""; req = 0; st = $null; data = $data }
    }
    function Get-EpochMs([long]$ticks) {
        $d = $ticks - 621355968000000000
        return [long](($d - ($d % 10000)) / 10000)
    }

    # The feeder worker keeps a running total of the frames it could not send, per feeder
    # (feederSync.sendErrors, written by that worker alone). The increase since the last
    # counters line goes into $delta as feeder:<n>|send_errors, added to what the request
    # thread counted for the stroke's first frame. COMMAND frames that did not go out.
    function Add-FeederSendErrors($w, $s, $delta) {
        $f = $s.feeder
        if ($null -eq $f) { return }
        $by = $f.sendErrors
        if ($null -eq $by) { return }
        $now = @{}
        [System.Threading.Monitor]::Enter($by.SyncRoot)
        try { foreach ($k in @($by.Keys)) { $now[[int]$k] = [long]$by[$k] } }
        finally { [System.Threading.Monitor]::Exit($by.SyncRoot) }
        foreach ($k in @($now.Keys)) {
            $d = $now[$k] - [long]$w.feederSeen[$k]
            $w.feederSeen[$k] = $now[$k]
            if ($d -gt 0 -and $k -ge 1 -and $k -le 80) {
                $key = "feeder:" + $k + "|send_errors"
                $delta[$key] = [double]$delta[$key] + $d
            }
        }
    }

    # The next batch: up to 2000 queued events and, once the queue is empty, the worker's own
    # lines: log.gap if the queue dropped anything, the counters (every 10 s, and in the batch
    # that writes a stop or a safe state), alive (every 60 s) and, when stopping, spool.close.
    function New-SpoolBatch($w, $s, [bool]$stopping) {
        $w.buf = New-Object System.IO.MemoryStream
        $w.events = 0
        try { Add-SpoolBatchLines $w $s $stopping }
        finally {
            # Whatever went wrong part way, the lines already in the batch are kept and written.
            $s.pending = $w.events
            if ($w.events -eq 0) { $w.buf = $null }
        }
    }
    function Add-SpoolBatchLines($w, $s, [bool]$stopping) {
        $q = $s.queue
        $taken = 0
        while ($taken -lt 2000 -and $q.Count -gt 0) {
            $e = $q.Dequeue()
            $taken++
            # A stop or a safe state brings the counters line forward to this batch, so the
            # counts up to it - the launcher's disarm at the window's close among them - do not
            # wait up to 10 s for the next one.
            if ($s.keep.ContainsKey([string]$e.kind)) { $w.countersNow = $true }
            try { Add-SpoolLine $w $s $e } catch { }
        }
        # The worker's own lines wait while a backlog lasts, so none is written ahead of an
        # event queued before it (New-SpoolEvent); the drops stay in the gap meanwhile.
        if ($q.Count -gt 0) { return }
        $now = [long]$s.clock.ElapsedMilliseconds
        $g = $null
        [System.Threading.Monitor]::Enter($s.gapLock)
        try { $g = $s.gap; $s.gap = $null } finally { [System.Threading.Monitor]::Exit($s.gapLock) }
        if ($null -ne $g) {
            $byKind = @{}
            foreach ($k in @($g.kinds.Keys)) { $byKind[[string]$k] = $g.kinds[$k] }
            try { Add-SpoolLine $w $s (New-SpoolEvent $w $s "log.gap" ("" + $g.n + " events were not recorded: the journal's queue was full.") @{ dropped = $g.n; by_kind = $byKind; from_ms = (Get-EpochMs $g.from); to_ms = (Get-EpochMs $g.to) } ([long]$g.to) ([long]$g.toMono)) } catch { }
        }
        if ($stopping -or $w.countersNow -or ($now - $w.countersAt) -ge 10000) {
            $w.countersAt = $now
            $w.countersNow = $false
            $delta = @{}
            [System.Threading.Monitor]::Enter($s.countLock)
            try {
                foreach ($k in @($s.counts.Keys)) { $delta[[string]$k] = $s.counts[$k] }
                $s.counts.Clear()
            } finally { [System.Threading.Monitor]::Exit($s.countLock) }
            try { Add-FeederSendErrors $w $s $delta } catch { }
            if ($delta.Count -gt 0) {
                try { Add-SpoolLine $w $s (New-SpoolEvent $w $s "counters" "" @{ delta = $delta }) } catch { }
            }
        }
        if (($now - $w.aliveAt) -ge 60000) {
            $w.aliveAt = $now
            try { Add-SpoolLine $w $s (New-SpoolEvent $w $s "alive" "" @{ queued = $q.Count; written = [long]$s.written; dropped = [long]$s.dropped }) } catch { }
        }
        if ($stopping -and -not $w.closing) {
            try {
                Add-SpoolLine $w $s (New-SpoolEvent $w $s "spool.close" "" @{ written = [long]$s.written + $w.events; dropped = [long]$s.dropped })
                $w.closing = $true
            } catch { }
        }
    }

    # Open (or reopen) the file for appending, through to the disk. The newline guard: when
    # the last byte is not a newline (a write that failed half way), one is written first, so
    # the fragment stays on its own line and journal_store quarantines it alone.
    function Open-SpoolFile($s) {
        [void][System.IO.Directory]::CreateDirectory([string]$s.dir)
        $last = -1
        if ([System.IO.File]::Exists([string]$s.path)) {
            $r = New-Object System.IO.FileStream([string]$s.path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]::ReadWrite))
            try { if ($r.Length -gt 0) { [void]$r.Seek(-1, [System.IO.SeekOrigin]::End); $last = $r.ReadByte() } } finally { $r.Dispose() }
        }
        $f = New-Object System.IO.FileStream([string]$s.path, ([System.IO.FileMode]::Append), ([System.IO.FileAccess]::Write), ([System.IO.FileShare]::Read), 65536, ([System.IO.FileOptions]::WriteThrough))
        try {
            if ($last -ge 0 -and $last -ne 10) { $f.WriteByte(10); $f.Flush($true) }
        } catch { $f.Dispose(); throw }
        return $f
    }

    while ($true) {
        $stopping = -not $s.run
        try {
            $now = [long]$s.clock.ElapsedMilliseconds
            $s.beat = $now
            $w.prevTicks = $w.cycTicks; $w.prevMono = $w.cycMono
            $w.cycTicks = [DateTime]::UtcNow.Ticks; $w.cycMono = $now
            if ($null -eq $w.buf) { New-SpoolBatch $w $s $stopping }
            if ($null -ne $w.buf -and $now -ge $w.retryAt) {
                try {
                    if ($null -eq $w.fs) { $w.fs = Open-SpoolFile $s }
                    $w.fs.Write($w.buf.GetBuffer(), 0, [int]$w.buf.Length)
                    $w.fs.Flush($true)
                    $s.written = [long]$s.written + $w.events
                    $s.pending = 0
                    $s.error = ""
                    $w.buf = $null
                    $w.failSince = [long]-1
                    if ($w.closing) { $w.closed = $true }
                } catch {
                    # The same lines, with the same numbers, are written again on the retry: the
                    # store keeps the first copy of a number it has already read.
                    $s.error = "the spool file could not be written (" + [string]$s.path + "): " + $_.Exception.Message
                    try { if ($null -ne $w.fs) { $w.fs.Dispose() } } catch { }
                    $w.fs = $null
                    $w.retryAt = $now + $(if ($stopping) { 100 } else { 1000 })
                    if ($w.failSince -lt 0) { $w.failSince = $now }
                }
            }
            if ($stopping) {
                if ($w.closed) { break }
                # A disk that still refuses after 2 s of stopping: give up, and say so.
                if ($w.failSince -ge 0 -and ($now - $w.failSince) -ge 2000) { break }
            }
        } catch {
            $s.error = "the journal worker: " + $_.Exception.Message
        }
        Start-Sleep -Milliseconds $(if ($stopping) { 5 } else { 20 })
    }
    try { if ($null -ne $w.fs) { $w.fs.Dispose() } } catch { }
}

$journalShell = $null
$journalHandle = $null
if ($null -ne $journalSync) {
    try {
        $journalRunspace = [runspacefactory]::CreateRunspace()
        $journalRunspace.Open()
        $journalShell = [powershell]::Create()
        $journalShell.Runspace = $journalRunspace
        [void]$journalShell.AddScript($journalWorker).AddArgument($journalSync)
        $journalHandle = $journalShell.BeginInvoke()
    } catch {
        $journalSync.error = "the journal worker did not start: " + $_.Exception.Message
    }
}

# C# P/Invoke for 32-bit zmotion.dll
$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcHardware {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_Execute(IntPtr handle, string pszCommand, uint timeoutMs, StringBuilder pszResponse, uint uiResponseLen);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_Close(IntPtr handle);
}
"@

Add-Type -TypeDefinition $csharp

# ZMC_OpenEth blocks for many seconds when the controller is absent, and this server is
# single-threaded: called on every UI poll it froze the whole UI. So a connect is only
# attempted after a fast ping answers, and at most once every 10 s.
$script:lastConnectTry = [DateTime]::MinValue
# -NoRelink (production-cycle plan step 11): a connection made here does not take Lock-Gantry's Y2 relink.
# Invoke-StartRestState's extra attempt is made this way, because its RAPIDSTOP(2) and WDOG=0 must come
# before any relink; Sync-Hardware-State relinks Y2 after them, as it does at any sync.
function Try-ConnectZmc([switch]$NoRelink) {
    if (([DateTime]::Now - $script:lastConnectTry).TotalSeconds -lt 10) { return $false }
    $script:lastConnectTry = [DateTime]::Now
    try {
        $reply = (New-Object System.Net.NetworkInformation.Ping).Send($ZmcIp, 300)
        if ($reply.Status -ne 'Success') { Write-JournalZmcConnect $false $null ([string]$reply.Status); return $false }
    } catch { Write-JournalZmcConnect $false $null ("ping failed: " + $_.Exception.Message); return $false }
    $h = [IntPtr]::Zero
    $r = [ZmcHardware]::ZMC_OpenEth($ZmcIp, [ref]$h)
    if ($r -eq 0 -and $h -ne [IntPtr]::Zero) {
        $script:zmcHandle = $h
        $script:controllerConnected = $true
        # A (re)connection may follow a controller reboot, which zeroes every DPOS: the datum
        # taken before it no longer means anything.
        if ($machineState) { $machineState.datum_set = $false }
        # At startup Lock-Gantry is not defined yet; the first status sync takes the lock. -NoRelink leaves it to the sync.
        if (-not $NoRelink -and (Get-Command Lock-Gantry -ErrorAction SilentlyContinue)) { [void](Lock-Gantry) }
        if (Get-Command Apply-GantryEndStops -ErrorAction SilentlyContinue) { [void](Apply-GantryEndStops) }
        Write-JournalZmcConnect $true $r "Success"
        return $true
    }
    Write-JournalZmcConnect $false $r "Success"
    return $false
}

# Connect to ZMC
$zmcHandle = [IntPtr]::Zero
$controllerConnected = $false
[void](Try-ConnectZmc)

# The ZMC's answer to a command. A call waits up to 1000 ms, or what a wait has set in $script:zmcCallTimeoutMs
# for its poll (Wait-IdleServingStop sets 100 ms; null otherwise).
$script:zmcCallTimeoutMs = $null
# The answer is the same whatever the return code. A non-zero code, or a call that throws, is
# recorded (zmc.execute_error, at most one per command head every 10 s) and changes nothing
# else; a command answered with 0 is never recorded.
function Zmc-Exec([string]$cmd) {
    # The return code of the last Zmc-Exec call, or $null when that call did not reach the controller
    # (production-cycle plan step 11: Invoke-StartRestState reads RAPIDSTOP(2)'s and WDOG=0's). Cleared
    # first on every call, so a call that is not made, or that threw, leaves no code.
    $script:zmcLastRc = $null
    # The last call as a whole (production-cycle plan step 12): its command, its return code (null when it did not
    # reach the controller or threw) and its duration in ms, on Get-MonoMs. Written on every call; the answer
    # returned below is unchanged. Start-GantryMoveTo reads a MOVE's return code from here.
    $callStart = 0.0
    try { $callStart = [double](Get-MonoMs) } catch { $callStart = 0.0 }
    $script:zmcLast = @{ cmd = $cmd; rc = $null; ms = 0.0 }
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) { return "" }
    $timeoutMs = 1000
    if ($null -ne $script:zmcCallTimeoutMs) { $timeoutMs = [int]$script:zmcCallTimeoutMs }
    try {
        $sb = New-Object System.Text.StringBuilder 1024
        $r = [ZmcHardware]::ZMC_Execute($zmcHandle, $cmd, $timeoutMs, $sb, 1024)
        $script:zmcLastRc = [int]$r
        $callEnd = $callStart
        try { $callEnd = [double](Get-MonoMs) } catch { $callEnd = $callStart }
        $script:zmcLast = @{ cmd = $cmd; rc = [int]$r; ms = [Math]::Max(0.0, $callEnd - $callStart) }
        if ($r -ne 0) { Write-JournalZmcError $cmd $r "" }
        return $sb.ToString().Trim()
    } catch {
        $callEnd = $callStart
        try { $callEnd = [double](Get-MonoMs) } catch { $callEnd = $callStart }
        $script:zmcLast = @{ cmd = $cmd; rc = $null; ms = [Math]::Max(0.0, $callEnd - $callStart) }
        Write-JournalZmcError $cmd $null $_.Exception.Message
        return ""
    }
}

# This server's monotonic clock in ms (production-cycle plan step 5): what the stop core times
# its frames and the ZMC's answers with. The Stopwatch is made here, outside every function, so a
# test can put a simulated clock in Get-MonoMs's place; where it is missing (a test that loads the
# functions alone) the same performance counter is read directly.
$monoClock = [System.Diagnostics.Stopwatch]::StartNew()
function Get-MonoMs {
    if ($null -ne $script:monoClock) { return $script:monoClock.Elapsed.TotalMilliseconds }
    return ([System.Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [System.Diagnostics.Stopwatch]::Frequency)
}

# UDP Communication helpers
#
# One socket per vendor board (production-cycle plan step 4, 2026-10-19). Until then every frame
# made a UdpClient of its own and closed it again, as the vendor's software does
# (docs/udp-protocol.md section 1), so each of a stop's frames cost a socket. Now
# Send-Head-Udp and Send-Gantry-Udp each keep one ($script:headUdp, $script:gantryUdp), made on
# that board's first frame. A send that throws closes it, and the next frame makes a new one.
# They answer as before: $true once the datagram was handed to this PC's network stack, $false
# when it was not; $script:headUdpError and $script:gantryUdpError keep why the last send
# failed, so that a refusal can name it.
#   - A frame whose send threw is never sent again here. Whether any of it left is not known,
#     and a relative frame repeated (the rail's 10<steps>B, a Z lift) would move twice.
#   - Except a stop's own frames, which their callers send once more when the first send fails
#     (the stop core's Send-StopFrame, Clear-FeederQueue). They are idempotent - 106r, 101n,
#     102n and a feeder's rest frame 01<n>k leave the same state however often they arrive - and
#     the failure has just dropped the socket, so the second try goes out through a new one. A
#     kept socket gone bad, for whatever reason (none has been seen on the machine; an error an
#     earlier datagram left on the socket is one candidate, unverified), would otherwise cost a
#     stop the one frame that met it, which a socket made per frame never could.
#   - Every frame from this thread to a board now leaves from one source port for the life of
#     the server, where the vendor's left from a new one each time. The boards report to this
#     PC's port 6666 whatever the source, so this is expected to change nothing for them; it is
#     not yet tested on the machine.
#   - These two sockets belong to the request thread that calls these functions. The feeder
#     worker sends from its own runspace, with one socket of its own (production-cycle plan
#     step 3).
# WARNING $true says the datagram LEFT this PC, nothing more. The boards acknowledge nothing, and
# a datagram sent to a subnet with no live port is lost without an error, which is why the head
# board's commands ask Get-HeadBoardProblem first and the gantry board's Get-BoardPortProblem. A
# stop asks neither: it is never refused, and sends whatever the answer.
#
# ⚠⚠ None of this is a safety function: it spares each of a stop's board frames a socket of its
# own and changes nothing about what they reach. The standing residuals are unchanged: the
# E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and
# no guard interlock; no controller or drive enforces a travel limit (the soft limits live only
# in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so
# a Z height is a belief; and no software stop is proven to reach the head board's Z lifts (the
# effect of 106r is unproven).
$script:headUdp = $null
$script:gantryUdp = $null
$script:headUdpError = ""
$script:gantryUdpError = ""
# The head board's UDP port. A test points it at a private loopback port; nothing else changes it.
$headPort = 2000

function Send-Head-Udp([string]$cmd) {
    try {
        $port = 2000
        if ($script:headPort) { $port = [int]$script:headPort }
        if ($null -eq $script:headUdp) { $script:headUdp = New-Object System.Net.Sockets.UdpClient }
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($HeadIp), $port)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        [void]$script:headUdp.Send($bytes, $bytes.Length, $ep)
        return $true
    } catch {
        # The .NET reason, not PowerShell's "Exception calling Send" around it, on one line.
        $e = $_.Exception
        if ($null -ne $e.InnerException) { $e = $e.InnerException }
        $script:headUdpError = ($e.Message -replace '\s+', ' ').Trim().TrimEnd('.')
        # Not trusted again: the next frame to the head board makes a new socket.
        if ($null -ne $script:headUdp) { try { $script:headUdp.Close() } catch { } }
        $script:headUdp = $null
        return $false
    }
}

# The vendor boards acknowledge nothing, so whether this PC has a live network port on the
# board's subnet is the one thing the server can know about their link: a datagram sent to a
# subnet with no live port is lost without an error. Returns "" when a port on that /24 is up,
# otherwise why not; $null when the check itself could not run.
function Get-BoardPortProblem([string]$ip) {
    try {
        $prefix = $ip.Substring(0, $ip.LastIndexOf('.') + 1)
        $down = @()
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($u in $nic.GetIPProperties().UnicastAddresses) {
                if ($u.Address.AddressFamily -eq 'InterNetwork' -and $u.Address.ToString().StartsWith($prefix)) {
                    # "Unknown" is not evidence of a dead port: only a port reported down refuses.
                    if ($nic.OperationalStatus -eq 'Up' -or $nic.OperationalStatus -eq 'Unknown') { return "" }
                    $down += ("'" + $nic.Name + "' (" + $u.Address + ") is " + $nic.OperationalStatus)
                }
            }
        }
        if ($down.Count -gt 0) { return ("this PC's network port for $ip, " + ($down -join ", ") + ": no cable, or the board is off") }
        # Windows shows no address on a port with no cable, so this is usually the same thing.
        return ("this PC has no live network port on ${prefix}x (a port with no cable shows no address), so nothing reaches $ip")
    } catch { return $null }
}

# A live port is not a live board. On 2026-10-18 the head board's port on the PC was up while
# the board answered nothing at all, not even ARP: every lift and rotation was lost without a
# message, and the server still recorded each move as made. The board answers ping (docs/
# camera-integration.md, 2026-09-12), so a head command checks the port and the board's answer
# to ping first; an answer is trusted for 5 s, so jogging stays quick. Returns "" when the board
# answered, otherwise why not; $null when the check itself could not run.
#
# Production-cycle plan step 9 (2026-10-20): the ping is no longer sent and waited for here (up
# to 300 ms of the request thread, at each head command 5 s after the last answer). The tick sends
# one every 2 s without waiting (Update-HeadPing, Ping.SendPingAsync) and reads its answer at a
# later pass; this reads what the tick last heard. The port check stays here, and synchronous.
# Only when the tick has kept no answer up to date (none read in the last 2.5 s: the first second
# after start-up, or a long request such as homing, a park or the bottom-camera move holding the
# thread) does this send one ping and wait for it, as it always did. A ping that left this PC and
# came back says the board's network stack answers; it says nothing about its lifts.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and
# the effect of 106r on a Z lift is unproven.
function Get-HeadBoardProblem {
    $port = Get-BoardPortProblem $HeadIp
    if ($port) { return $port }
    $now = $null
    try { $now = [double](Get-MonoMs) } catch { $now = $null }
    $hp = $script:headPing
    $trust = 5000.0
    if ($script:headPingTrustMs) { $trust = [double]$script:headPingTrustMs }
    $kept = 2500.0
    if ($script:headPingEveryMs) { $kept = [double]$script:headPingEveryMs + 500.0 }
    if ($null -ne $hp -and $null -ne $now) {
        if ($null -ne $hp.seenMs -and ($now - [double]$hp.seenMs) -lt $trust) { return "" }
        if ($null -ne $hp.checkedMs -and ($now - [double]$hp.checkedMs) -lt $kept -and [string]$hp.status -ne 'Success') {
            return (Get-HeadPingProblemText ([string]$hp.status))
        }
    }
    $st = Invoke-HeadPingNow
    if ($null -eq $st) { return $null }
    if ($st -eq 'Success') { return "" }
    return (Get-HeadPingProblemText $st)
}

# Why a head command is refused when the board's answer to ping was not Success.
function Get-HeadPingProblemText([string]$status) {
    return ("the head board $HeadIp does not answer this PC (ping: " + $status + "), although this PC's port on its network is up: the board is off, its cable is in another port, or its address is not $HeadIp")
}

# The refusal for a head motion while the head board has restarted (plan step 9): one text wherever a head motion
# is refused for it (Test-HeadReachable, Move-NozzleZ, the bottom-camera route), beginning with the words the
# page's REFUSAL_FA matches. The lifts ignore motion until the head reset (101w) has run again (docs/udp-protocol.md
# section 10.39). Making this text sends nothing. ⚠ Residuals, unchanged: the E-stop is single-channel and needs a
# person; there is no external device monitoring (EDM) and no guard interlock; no controller- or drive-enforced
# travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing; and the effect of 106r on a Z lift is unproven.
function Get-HeadRebootedText {
    return ("The head board restarted (it announced itself on UDP 6666 at " + [string]$machineState.head_restarted_at + ", after this session's head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.")
}

# The head board's ping, kept by the tick (plan step 9): task (the ping in flight, or $null) and
# ping (the Ping that owns it); startedMs, when it was sent (Get-MonoMs); status, the newest answer
# read ('Success', 'TimedOut', ...; 'error' when the ping could not run, with error; 'no answer' when
# it was given up); checkedMs, when that answer was read; seenMs, when the newest ping that was
# answered Success was SENT (the earlier of the two, so the 5 s of trust are never stretched by the
# 300 ms of the ping's own timeout). Made by the first Update-HeadPing or Invoke-HeadPingNow.
function New-HeadPingState {
    return @{ task = $null; ping = $null; startedMs = $null; status = ""; error = ""; checkedMs = $null; seenMs = $null }
}

# One ICMP echo to the head board, not waited for: @{ ping; task }, task a Task of PingReply.
# It sends one datagram, so it is called only from the tick (Update-HeadPing), never when defined.
function Start-HeadPing {
    $p = New-Object System.Net.NetworkInformation.Ping
    return @{ ping = $p; task = $p.SendPingAsync([string]$HeadIp, 300) }
}

# One ICMP echo to the head board, waited for (up to 300 ms): its status as text, or $null when the
# ping could not run. The answer is kept as the tick's would be.
function Invoke-HeadPingNow {
    $st = $null
    try { $st = [string]((New-Object System.Net.NetworkInformation.Ping).Send([string]$HeadIp, 300)).Status } catch { return $null }
    try {
        if ($null -eq $script:headPing) { $script:headPing = New-HeadPingState }
        $t = [double](Get-MonoMs)
        $script:headPing.status = $st
        $script:headPing.error = ""
        $script:headPing.checkedMs = $t
        if ($st -eq 'Success') { $script:headPing.seenMs = $t }
    } catch { }
    return $st
}

# At every pass of the tick: read the answer of the ping in flight once it has come, and send the
# next one 2 s after the last. Never waits; a ping that has not ended 5 s after it was sent (its own
# timeout is 300 ms) is given up and counted as "no answer". Emits nothing.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing;
# and the effect of 106r on a Z lift is unproven. A ping answers the network stack, not the lifts.
function Update-HeadPing($now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    if ($null -eq $script:headPing) { $script:headPing = New-HeadPingState }
    $hp = $script:headPing
    if ($null -ne $hp.task) {
        $over = ($null -ne $hp.startedMs -and ($now - [double]$hp.startedMs) -gt 5000)
        $doneNow = $false
        try { $doneNow = [bool]$hp.task.IsCompleted } catch { $doneNow = $true }
        if (-not $doneNow -and -not $over) { return }
        $st = "no answer"
        if ($doneNow) {
            try { $st = [string]$hp.task.Result.Status; $hp.error = "" } catch {
                $e = $_.Exception
                while ($null -ne $e.InnerException) { $e = $e.InnerException }
                $st = "error"
                $hp.error = ($e.Message -replace '\s+', ' ').Trim()
            }
        }
        $hp.status = $st
        $hp.checkedMs = $now
        if ($st -eq 'Success' -and $null -ne $hp.startedMs) { $hp.seenMs = [double]$hp.startedMs }
        try { if ($null -ne $hp.ping) { $hp.ping.Dispose() } } catch { }
        $hp.task = $null
        $hp.ping = $null
    }
    $every = 2000.0
    if ($script:headPingEveryMs) { $every = [double]$script:headPingEveryMs }
    if ($null -eq $hp.startedMs -or ($now - [double]$hp.startedMs) -ge $every) {
        $hp.startedMs = $now
        try {
            $started = Start-HeadPing
            $hp.task = $started.task
            $hp.ping = $started.ping
        } catch {
            $hp.status = "error"
            $hp.error = ($_.Exception.Message -replace '\s+', ' ').Trim()
            $hp.checkedMs = $now
        }
    }
}
# The tick's ping (plan step 9): one every 2 s; an answer that said Success is trusted for 5 s.
$script:headPing = $null
$script:headPingEveryMs = 2000
$script:headPingTrustMs = 5000

# ---- Head board start-up (found on the machine 2026-10-18) -------------------------------
# After power-on the head board does ONE move and then ignores motion until it has been given
# its motion parameters and the vendor's head reset (101w). Measured: with the eight factory
# parameter frames below and 101w, nozzle 4 went down/up three times and rotated three times;
# without them, one move and nothing more. The board reports each nozzle reaching its home
# sensor as z1..z12, then "P", to the factory PC's address 192.168.2.106 on UDP 6666 - so that
# address must be on this PC (Ethernet 2) and this server listens on 6666.
# 102w (home twelve Z axes) is still never sent: it hangs this board until a power cycle.
# ---- Vendor-board reports on UDP 6666 (production-cycle plan step 8, 2026-10-20) ---------------
# Both vendor boards send what they have to say to this PC's UDP port 6666: a nozzle at its home
# sensor (z1..z12), the end of the head reset (P), a lift that stopped (z,<pulses>,s), a hardware
# limit (x+ ...), the gantry board's own position counters about 48 times a second (x,X,Y,s), and
# words nobody has decoded (docs/commands.md, inbound table; docs/udp-protocol.md section 10.40).
# One listener owns that port for the life of the server:
#   - $boardRx is its state, a synchronized hashtable made at top level below, and $boardRxWorker
#     its loop, started in a runspace of its own by top-level statements, as the feeder and journal
#     workers are. It binds UdpClient(6666) at start (IPv4, ExclusiveAddressUse, no address reuse)
#     with a 50 ms receive timeout. While the bind fails it tries again every second, so a port
#     freed later (the vendor's software closed) is taken without restarting this server.
#   - Each datagram becomes {seq, mono_ms, utc, ip, port, text}. seq counts every datagram this
#     process received; mono_ms is $monoClock's, the clock Get-MonoMs reads. The board is decided
#     by the source address alone (ConvertFrom-BoardReport): $HeadIp is the head, $GantryIp the
#     gantry, and any other sender is foreign - counted, never queued, never used.
#   - The gantry board's position stream (x,X,Y,s) and any board's heartbeat (t) are counted and
#     the latest kept, never queued. Everything else from the two boards goes into THAT board's
#     queue, 4096 deep, the oldest dropped and counted: one queue per board, so a flood from one
#     board cannot push the other's reports out.
#   - The request thread takes the queues (Receive-BoardReports) at every pass of the main loop
#     (Update-BoardReports, from Invoke-MachineTick) and whenever a reader asks (Read-HeadReport).
#     The listener's own thread keeps receiving while the request thread is held by a long wait
#     (homing, park, the bottom camera), so no report waits in the OS buffer for a pass any more.
#   - Each take is bounded: at most $boardRxTakeMax reports (256), oldest first by seq across both
#     boards, the rest left queued for the next pass. Each report taken costs the request thread
#     its record and its journal check, and while it works nothing serves a STOP: the main loop
#     takes waiting requests only between passes, and the head reset asks Test-StopRequested only
#     between two Read-HeadReport calls. Taking a whole backlog at once (2 x 4096 reports) took
#     about 0.9 s under pwsh 7 (review of step 8); a bounded take keeps that wait to one batch.
#     The time stamp a report carries is the listener's, made when it arrived, so a report taken a
#     pass later is still timed (and paired in the Z log) by when it came.
#   - KK (a board asking for a placement cycle to start), by (asking for the rails to widen) and bc
#     (asking for four outputs to be set) are counted and recorded (board.motion_token,
#     board.report) and NEVER acted on: nothing in this server sends a frame because a board said
#     something. The listener itself sends nothing at all.
# ⚠⚠ This is a listener, not a safety function, and it adds none. A report is what a board SAID,
# not proof that anything moved, and the absence of a report proves nothing either. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person; there is no external
# device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit
# (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor
# boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
# The listener's own residuals (docs/SAFETY-RESIDUALS.md, 2026-10-20, step 8):
#   - Port 6666 is one socket. While another program (the vendor's software) holds it, no report
#     reaches this server: status shows bound=false, the page says so, and the head reset and Reset
#     refuse before any frame or any motion.
#   - A burst larger than the OS receive buffer (1 MB is asked for) between two receives is dropped
#     by the OS with no error this server can see. A queue overflow is counted; an OS drop is not.
#   - A report's board is its source address. A board whose address is not $HeadIp or $GantryIp is
#     foreign and what it says is ignored, even if it is one of this machine's boards.

# What one datagram from a vendor board is (plan step 8). Pure: no I/O, no state written, the same
# answer for the same input; the listener's runspace runs this same text. $ip decides the board;
# $text is matched case-sensitively, digits as ASCII 0-9 only. Returns @{ board; kind; text } and,
# for some kinds, the numbers in the text: nozzle (z_home), pulses (z_pos), x and y (gantry_pos),
# axis and end (limit). The kinds (docs/commands.md, inbound table):
#   heartbeat t; gantry_pos x,<X>,<Y>,s; z_pos z,<pulses>,s, which carries NO nozzle id; z_home
#   z1..z12; reset_done P or p from the head only; link_up ok from the gantry, OK from the head;
#   limit x+ x- y+ y-; motion_end B; feeder_marker k, d, f and jt; start_request KK; widen_request
#   by; outputs_request bc; word for anything else, including P, p and OK from the gantry, ok from
#   the head, D, cf1, Cb, Cc, Ca, bk, A and Z.
# KK, by and bc are decoded so that they can be counted and recorded; nothing acts on them.
function ConvertFrom-BoardReport([string]$ip, [string]$text) {
    if ($null -eq $text) { $text = "" }
    $board = 'foreign'
    if ($ip -and $ip -eq [string]$HeadIp) { $board = 'head' } elseif ($ip -and $ip -eq [string]$GantryIp) { $board = 'gantry' }
    $r = @{ board = $board; kind = 'word'; text = $text }
    if ($text -ceq 't') { $r.kind = 'heartbeat'; return $r }
    if ($text -cmatch '^x,(-?[0-9]{1,10}),(-?[0-9]{1,10}),s\z') { $r.kind = 'gantry_pos'; $r.x = [long]$Matches[1]; $r.y = [long]$Matches[2]; return $r }
    if ($text -cmatch '^z,(-?[0-9]{1,10}),s\z') { $r.kind = 'z_pos'; $r.pulses = [long]$Matches[1]; return $r }
    if ($text -cmatch '^z([1-9]|1[0-2])\z') { $r.kind = 'z_home'; $r.nozzle = [int]$Matches[1]; return $r }
    if ($text -ceq 'P' -or $text -ceq 'p') { if ($board -eq 'head') { $r.kind = 'reset_done' }; return $r }
    if ($text -ceq 'ok') { if ($board -eq 'gantry') { $r.kind = 'link_up' }; return $r }
    if ($text -ceq 'OK') { if ($board -eq 'head') { $r.kind = 'link_up' }; return $r }
    if ($text -cmatch '^([xy])([+-])\z') { $r.kind = 'limit'; $r.axis = $Matches[1]; $r.end = $Matches[2]; return $r }
    if ($text -ceq 'B') { $r.kind = 'motion_end'; return $r }
    if ($text -ceq 'k' -or $text -ceq 'd' -or $text -ceq 'f' -or $text -ceq 'jt') { $r.kind = 'feeder_marker'; return $r }
    if ($text -ceq 'KK') { $r.kind = 'start_request'; return $r }
    if ($text -ceq 'by') { $r.kind = 'widen_request'; return $r }
    if ($text -ceq 'bc') { $r.kind = 'outputs_request'; return $r }
    return $r
}

# One sender's counts in $boardRx.stats. n counts every datagram from it ("count" in the status:
# a hashtable key named count would hide .Count in PowerShell).
function New-BoardRxStats {
    return @{
        n = [long]0; stream = [long]0; heartbeats = [long]0; queued = [long]0; dropped = [long]0; linkUps = [long]0
        lastMono = $null; lastUtc = ""; lastText = ""; lastKind = ""; lastIp = ""; lastPort = 0
        wordMono = $null; wordUtc = ""; wordText = ""; wordKind = ""; linkUpMono = $null; linkUpUtc = ""
    }
}

$boardRx = [hashtable]::Synchronized(@{
    port = 6666
    headIp = [string]$HeadIp
    gantryIp = [string]$GantryIp
    # The receive timeout, the wait between two binds while the port is held, each board's queue
    # depth, the OS receive buffer asked for, and the longest text kept from one datagram.
    timeoutMs = 50
    retryMs = 1000
    cap = 4096
    rcvBuf = 1048576
    textMax = 200
    run = $true
    bound = $false
    bindError = ""
    # Why the bind failed, as a stable code for the page (Get-BoardRxProblemCode): port_held (another
    # program holds the port), port_denied (Windows refused it: held exclusively, or reserved),
    # bind_failed (anything else), socket_failing (being bound again after 20 failed receives),
    # not_started (the runspace did not start); "" while bound or before the first try.
    bindCode = ""
    bindTries = [long]0
    boundUtc = ""
    rxError = ""
    rxErrors = [long]0
    # When the listener last looped, on clock: Get-BoardRxProblem calls a listener silent for 2 s
    # stuck.
    beat = $null
    seq = [long]0
    # Get-MonoMs's Stopwatch, made at top level above: mono_ms and the Z log share one timebase.
    clock = $monoClock
    # Every read or write of queues, stats, tokens and gantryPos is under this lock.
    lock = New-Object System.Object
    queues = @{ head = (New-Object System.Collections.Queue); gantry = (New-Object System.Collections.Queue) }
    stats = @{ head = (New-BoardRxStats); gantry = (New-BoardRxStats); foreign = (New-BoardRxStats) }
    tokens = @{ KK = [long]0; by = [long]0; bc = [long]0 }
    lastToken = $null
    gantryPos = $null
    # ConvertFrom-BoardReport's text, which the listener's runspace defines for itself.
    decoder = ""
})
$boardRx.decoder = $(try { "function ConvertFrom-BoardReport {`n" + ${function:ConvertFrom-BoardReport}.ToString() + "`n}" } catch { "" })

# The listener's loop, in its own runspace. It sends nothing.
$boardRxWorker = {
    param($s)
    $HeadIp = [string]$s.headIp
    $GantryIp = [string]$s.gantryIp
    $decoded = $false
    try {
        if ($s.decoder) { . ([scriptblock]::Create([string]$s.decoder)); $decoded = $true }
    } catch { $s.rxError = "the report decoder did not load: " + $_.Exception.Message }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $any = [System.Net.IPAddress]::Any
    $udp = $null
    $nextBind = [double]0
    $errRun = 0
    while ($s.run) {
        try {
            $now = $s.clock.Elapsed.TotalMilliseconds
            $s.beat = $now
            if ($null -eq $udp) {
                if ($now -lt $nextBind) { Start-Sleep -Milliseconds 20; continue }
                $s.bindTries = [long]$s.bindTries + 1
                $u = $null
                try {
                    $u = New-Object System.Net.Sockets.UdpClient([System.Net.Sockets.AddressFamily]::InterNetwork)
                    # No address reuse: while another program holds the port, this bind fails and says so.
                    $u.ExclusiveAddressUse = $true
                    $u.Client.ReceiveTimeout = [int]$s.timeoutMs
                    try { $u.Client.ReceiveBufferSize = [int]$s.rcvBuf } catch { }
                    $u.Client.Bind((New-Object System.Net.IPEndPoint($any, [int]$s.port)))
                    $udp = $u
                    $errRun = 0
                    $s.bindError = ""
                    $s.bindCode = ""
                    $s.boundUtc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $inv)
                    $s.bound = $true
                } catch {
                    try { if ($null -ne $u) { $u.Close() } } catch { }
                    $e = $_.Exception
                    while ($null -ne $e.InnerException) { $e = $e.InnerException }
                    $bc = "bind_failed"
                    if ($e -is [System.Net.Sockets.SocketException]) {
                        if ($e.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AddressAlreadyInUse) { $bc = "port_held" }
                        elseif ($e.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AccessDenied) { $bc = "port_denied" }
                    }
                    # The code before the text, so a reader between the two never takes this failure for another.
                    $s.bindCode = $bc
                    $s.bindError = ($e.Message -replace '\s+', ' ').Trim().TrimEnd('.')
                    $s.bound = $false
                    $nextBind = $now + [double]$s.retryMs
                }
                continue
            }
            # Wait up to the receive timeout for a datagram, then take every one that is waiting.
            $ready = $false
            try { $ready = $udp.Client.Poll([int]$s.timeoutMs * 1000, [System.Net.Sockets.SelectMode]::SelectRead) }
            catch { $ready = $true }
            if (-not $ready) { continue }
            for ($k = 0; $k -lt 256 -and $s.run; $k++) {
                $ep = New-Object System.Net.IPEndPoint($any, 0)
                $bytes = $null
                try {
                    $bytes = $udp.Receive([ref]$ep)
                    $errRun = 0
                } catch {
                    $e = $_.Exception
                    while ($null -ne $e.InnerException) { $e = $e.InnerException }
                    if (-not ($e -is [System.Net.Sockets.SocketException] -and $e.SocketErrorCode -eq [System.Net.Sockets.SocketError]::TimedOut)) {
                        $s.rxErrors = [long]$s.rxErrors + 1
                        $s.rxError = ($e.Message -replace '\s+', ' ').Trim().TrimEnd('.')
                        $errRun++
                        # A socket that keeps failing is closed and bound again, as at start.
                        if ($errRun -ge 20) {
                            try { $udp.Close() } catch { }
                            $udp = $null
                            $s.bindCode = "socket_failing"
                            $s.bindError = "the socket kept failing (" + [string]$s.rxError + ") and is being bound again"
                            $s.bound = $false
                            $nextBind = $s.clock.Elapsed.TotalMilliseconds + [double]$s.retryMs
                        }
                        Start-Sleep -Milliseconds 10
                    }
                    break
                }
                $text = ""
                try { $text = [System.Text.Encoding]::ASCII.GetString($bytes) } catch { $text = "" }
                $text = $text.Trim([char]0, [char]32, [char]9, [char]13, [char]10)
                if ($text.Length -gt [int]$s.textMax) { $text = $text.Substring(0, [int]$s.textMax) }
                $ip = $ep.Address.ToString()
                $r = $null
                if ($decoded) { try { $r = ConvertFrom-BoardReport $ip $text } catch { $r = $null } }
                if ($null -eq $r) {
                    $b0 = 'foreign'
                    if ($ip -eq $HeadIp) { $b0 = 'head' } elseif ($ip -eq $GantryIp) { $b0 = 'gantry' }
                    $r = @{ board = $b0; kind = 'word'; text = $text }
                }
                $b = [string]$r.board
                $kind = [string]$r.kind
                $mono = [Math]::Round($s.clock.Elapsed.TotalMilliseconds, 2)
                $utc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $inv)
                [System.Threading.Monitor]::Enter($s.lock)
                try {
                    $seq = [long]$s.seq + 1
                    $s.seq = $seq
                    $st = $s.stats[$b]
                    $st.n = [long]$st.n + 1
                    $st.lastMono = $mono; $st.lastUtc = $utc; $st.lastText = $text; $st.lastKind = $kind
                    $st.lastIp = $ip; $st.lastPort = [int]$ep.Port
                    if ($b -eq 'foreign') {
                        # Counted above, and nothing more.
                    } elseif ($kind -eq 'heartbeat') {
                        $st.heartbeats = [long]$st.heartbeats + 1
                    } elseif ($kind -eq 'gantry_pos' -and $b -eq 'gantry') {
                        $st.stream = [long]$st.stream + 1
                        $s.gantryPos = @{ x = $r.x; y = $r.y; text = $text; mono_ms = $mono; utc = $utc; seq = $seq }
                    } else {
                        $r.seq = $seq; $r.mono_ms = $mono; $r.utc = $utc; $r.ip = $ip; $r.port = [int]$ep.Port; $r.len = $bytes.Length
                        $q = $s.queues[$b]
                        while ($q.Count -ge [int]$s.cap) { [void]$q.Dequeue(); $st.dropped = [long]$st.dropped + 1 }
                        $q.Enqueue($r)
                        $st.queued = [long]$st.queued + 1
                        $st.wordMono = $mono; $st.wordUtc = $utc; $st.wordText = $text; $st.wordKind = $kind
                        if ($kind -eq 'link_up') { $st.linkUps = [long]$st.linkUps + 1; $st.linkUpMono = $mono; $st.linkUpUtc = $utc }
                        if ($kind -eq 'start_request' -or $kind -eq 'widen_request' -or $kind -eq 'outputs_request') {
                            $s.tokens[$text] = [long]$s.tokens[$text] + 1
                            $s.lastToken = @{ board = $b; token = $text; kind = $kind; utc = $utc; mono_ms = $mono; seq = $seq }
                        }
                    }
                } finally { [System.Threading.Monitor]::Exit($s.lock) }
                try { if ($udp.Available -le 0) { break } } catch { break }
            }
        } catch {
          # Whatever failed, the loop goes on: recorded, and a short pause so a fault cannot spin.
          $s.rxErrors = [long]$s.rxErrors + 1
          $s.rxError = "the listener: " + $_.Exception.Message
          Start-Sleep -Milliseconds 10
        }
    }
    try { if ($null -ne $udp) { $udp.Close() } } catch { }
    $s.bound = $false
}

# The listener, started here at top level and never inside a function.
$boardRxShell = $null
$boardRxRunspace = $null
$boardRxHandle = $null
try {
    $boardRxRunspace = [runspacefactory]::CreateRunspace()
    $boardRxRunspace.Open()
    $boardRxShell = [powershell]::Create()
    $boardRxShell.Runspace = $boardRxRunspace
    [void]$boardRxShell.AddScript($boardRxWorker).AddArgument($boardRx)
    $boardRxHandle = $boardRxShell.BeginInvoke()
} catch {
    $boardRx.bindError = "the listener did not start: " + $_.Exception.Message
    $boardRx.bindCode = "not_started"
}

# The request thread's side: the head board's reports taken from the queue (newest last, 4096 kept),
# how far Read-HeadReport has read them, the gantry board's newest 64 reports taken (for
# /api/board-reports), each board's rate window, the listener state Update-BoardReports last
# RECORDED and the foreign count it last saw, and how many reports one take may hand on.
$boardHeadRing = New-Object System.Collections.ArrayList
$boardHeadRingCap = 4096
$boardHeadReadSeq = [long]-1
$boardGantryRing = New-Object System.Collections.ArrayList
$boardGantryRingCap = 64
$boardRate = @{}
$boardRxState = ""
$boardForeignSeen = [long]0
$boardRxTakeMax = 256

# Why the boards' reports cannot reach this server now, or "" when the listener holds the port and
# has looped within the last 2 s.
function Get-BoardRxProblem {
    $s = $script:boardRx
    if ($null -eq $s) { return "the listener for the boards' reports was not set up" }
    try {
        if (-not $s.bound) {
            $why = [string]$s.bindError
            if (-not $why) { $why = "the listener has not bound the port yet" }
            return $why
        }
        if ($null -ne $s.beat -and $null -ne $s.clock) {
            $age = $s.clock.Elapsed.TotalMilliseconds - [double]$s.beat
            if ($age -gt 2000) { return ("the listener has not run for " + [int]($age / 1000) + " s") }
        }
        return ""
    } catch { return "the listener's state could not be read" }
}

# The listener's port (6666 unless a test chose another), and the number of the newest datagram
# received, or -1 when there is no listener.
# The same answer as Get-BoardRxProblem, as a stable code for the page, which keys its Persian by it:
# "" (the reports are heard), not_set_up, binding (no bind tried yet), the listener's bindCode while
# unbound (port_held, port_denied, bind_failed, socket_failing, not_started), stalled (the listener has
# not looped for 2 s) or state_unreadable. Read-only.
function Get-BoardRxProblemCode {
    $s = $script:boardRx
    if ($null -eq $s) { return "not_set_up" }
    try {
        if (-not $s.bound) {
            $c = [string]$s.bindCode
            if ($c) { return $c }
            if ([string]$s.bindError) { return "bind_failed" }
            return "binding"
        }
        if ($null -ne $s.beat -and $null -ne $s.clock) {
            if (($s.clock.Elapsed.TotalMilliseconds - [double]$s.beat) -gt 2000) { return "stalled" }
        }
        return ""
    } catch { return "state_unreadable" }
}
function Get-BoardRxPort {
    if ($null -ne $script:boardRx -and $script:boardRx.port) { return [int]$script:boardRx.port }
    return 6666
}
function Get-BoardRxSeq {
    if ($null -eq $script:boardRx) { return [long]-1 }
    try { return [long]$script:boardRx.seq } catch { return [long]-1 }
}

# What a refusal says when the reports cannot be heard: @{ state; advice }, or $null when they can.
# state names the port and why ("UDP 6666 is not bound on this PC (<why>)", or, for a listener that
# holds the port and has stopped looping, "UDP 6666 is bound on this PC, but its listener has
# stopped reading it (<why>)"); advice is what to do about that one. Read-only.
function Get-BoardRxRefusalParts {
    $why = Get-BoardRxProblem
    if (-not $why) { return $null }
    $port = Get-BoardRxPort
    if ((Get-BoardRxProblemCode) -eq "stalled") {
        return @{ state = ("UDP " + $port + " is bound on this PC, but its listener has stopped reading it (" + $why + ")"); advice = "If this does not clear within a few seconds, restart this server." }
    }
    return @{ state = ("UDP " + $port + " is not bound on this PC (" + $why + ")"); advice = ("Close the vendor's software, or any other program that holds UDP " + $port + "; this server takes the port within a second of it being freed.") }
}

# How many reports the two boards' queues hold that the request thread has not taken yet; 0 without
# a listener. Read-only: counted under the listener's lock, nothing taken.
function Get-BoardRxWaiting {
    $s = $script:boardRx
    if ($null -eq $s) { return 0 }
    try {
        [System.Threading.Monitor]::Enter($s.lock)
        try { return [int]($s.queues.head.Count + $s.queues.gantry.Count) } finally { [System.Threading.Monitor]::Exit($s.lock) }
    } catch { return 0 }
}

# Takes at most $max reports (0: $boardRxTakeMax, 256 unless set) from the two boards' queues, the
# oldest first by seq across both, and hands each to Add-BoardReportRecord; whatever is left stays
# queued, in order, for the next call. Bounded so that one call costs the request thread at most one
# batch, between which the main loop serves a STOP and the head reset checks for one (the listener
# block's comment). Returns how many were taken. Sends nothing.
function Receive-BoardReports([int]$max = 0) {
    $s = $script:boardRx
    if ($null -eq $s) { return 0 }
    if ($max -le 0) {
        $max = 256
        if ($script:boardRxTakeMax -and [int]$script:boardRxTakeMax -gt 0) { $max = [int]$script:boardRxTakeMax }
    }
    $batch = New-Object System.Collections.ArrayList
    [System.Threading.Monitor]::Enter($s.lock)
    try {
        $hq = $s.queues.head
        $gq = $s.queues.gantry
        while ($batch.Count -lt $max -and ($hq.Count -gt 0 -or $gq.Count -gt 0)) {
            if ($gq.Count -eq 0 -or ($hq.Count -gt 0 -and [long]$hq.Peek().seq -lt [long]$gq.Peek().seq)) { [void]$batch.Add($hq.Dequeue()) }
            else { [void]$batch.Add($gq.Dequeue()) }
        }
    } finally { [System.Threading.Monitor]::Exit($s.lock) }
    foreach ($rec in $batch) { Add-BoardReportRecord $rec }
    return $batch.Count
}

# One report taken from a queue: a head report is kept for Read-HeadReport, a lift's report is paired
# into the Z log, and each is recorded - board.motion_token for KK and by, board.report for every
# other kind, at most one per sender and kind every 10 s (the rest counted, as data.suppressed).
# Records only: nothing is sent and nothing is decided here.
function Add-BoardReportRecord($rec) {
    if ($null -eq $rec) { return }
    $b = [string]$rec.board
    $k = [string]$rec.kind
    $t = [string]$rec.text
    if ($b -eq 'head') {
        if ($null -eq $script:boardHeadRing) { $script:boardHeadRing = New-Object System.Collections.ArrayList }
        [void]$script:boardHeadRing.Add($rec)
        $cap = 4096
        if ($script:boardHeadRingCap) { $cap = [int]$script:boardHeadRingCap }
        if ($script:boardHeadRing.Count -gt $cap) { $script:boardHeadRing.RemoveRange(0, $script:boardHeadRing.Count - $cap) }
        if ($k -eq 'z_pos' -or $t -ceq 'D') { Add-ZLogReport $rec }
    } elseif ($b -eq 'gantry') {
        # Only for /api/board-reports (Get-BoardRecentReports): nothing reads the gantry's reports back.
        if ($null -eq $script:boardGantryRing) { $script:boardGantryRing = New-Object System.Collections.ArrayList }
        [void]$script:boardGantryRing.Add($rec)
        $gcap = 64
        if ($script:boardGantryRingCap) { $gcap = [int]$script:boardGantryRingCap }
        if ($script:boardGantryRing.Count -gt $gcap) { $script:boardGantryRing.RemoveRange(0, $script:boardGantryRing.Count - $gcap) }
    }
    # Plan step 9: a link_up outside this board's init window is a restart (Register-BoardLinkUp), and that
    # refuses motion until the board's init or reset succeeds. It is recorded below as well, as board.report,
    # as every other kind is. ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no external
    # device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1
    # against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
    if ($k -eq 'link_up') { try { Register-BoardLinkUp $rec } catch { } }
    # Plan step 18: a limit token from the gantry board (x+, x-, y+, y-) is COUNTED, for the run executor to see (Get-RunWatchProblem:
    # a limit reported during a run is a fault). The record below is unchanged. The count is never reset; a run compares it with the
    # figure it read at its start.
    if ($k -eq 'limit' -and $b -eq 'gantry') {
        $script:boardLimitTokens = [long]$script:boardLimitTokens + 1
        $script:boardLimitLast = $t
    }
    $held = [long]0
    if ($k -eq 'start_request' -or $k -eq 'widen_request') {
        if (Test-JournalRate ("board.motion_token:" + $b + ":" + $t) 10 ([ref]$held)) {
            Write-Journal "board.motion_token" ("The " + $b + " board sent '" + $t + "' (" + $k + "). Recorded only: this server never acts on it.") @{ board = $b; token = $t; kind = $k; ip = [string]$rec.ip; port = $rec.port; seq = $rec.seq; at = [string]$rec.utc; acted_on = $false; suppressed = $held } ("board:" + $b)
        }
        return
    }
    if (Test-JournalRate ("board.report:" + $b + ":" + $k) 10 ([ref]$held)) {
        $note = "."
        if ($k -eq 'outputs_request') { $note = ". Recorded only: this server never acts on it." }
        Write-Journal "board.report" ("The " + $b + " board reported '" + $t + "' (" + $k + ")" + $note) @{ board = $b; kind = $k; text = $t; ip = [string]$rec.ip; port = $rec.port; seq = $rec.seq; at = [string]$rec.utc; suppressed = $held } ("board:" + $b)
    }
}

# The next report from the head board's address, or $null when none is waiting. Each is returned
# once. With $sinceSeq, only a report received after datagram $sinceSeq (Get-BoardRxSeq) counts, so a
# reader that took the number before it sent anything sees only what arrived since. It takes one
# bounded batch first (Receive-BoardReports), so behind a backlog it can answer $null while a head
# report is still queued: a reader that waits for one asks Get-BoardRxWaiting before it sleeps, and
# checks for a STOP between two calls.
function Read-HeadReport([long]$sinceSeq = -1) {
    [void](Receive-BoardReports)
    $ring = $script:boardHeadRing
    if ($null -eq $ring -or $ring.Count -eq 0) { return $null }
    $after = [long]$script:boardHeadReadSeq
    if ($sinceSeq -gt $after) { $after = $sinceSeq }
    $i = $ring.Count
    while ($i -gt 0 -and [long]$ring[$i - 1].seq -gt $after) { $i-- }
    if ($i -ge $ring.Count) { return $null }
    $rec = $ring[$i]
    $script:boardHeadReadSeq = [long]$rec.seq
    return [string]$rec.text
}

# At every pass of the main loop (Invoke-MachineTick): take in the reports, record the listener
# gaining or losing the port and any foreign sender, measure each board's rate over at least 1 s, and
# put the listener's state in $machineState.boards for /api/status. Emits nothing.
function Update-BoardReports {
    $s = $script:boardRx
    if ($null -eq $s) { return }
    try {
        [void](Receive-BoardReports)
        # The listener gaining or losing the port: recorded at each change, and at the first pass
        # when it never had it; "starting" (no bind tried yet) is neither, and nor is the first bind
        # at start-up. $script:boardRxState is the state last RECORDED, and it moves only once the
        # row is written (or at once, with no journal to write to): at most one row a second, and a
        # change that meets that gate is kept and written at a later pass, never dropped. The gate
        # and the listener's bind retry share their 1 s period, so a bind that follows a failure
        # within a second is the usual case, not a rare one (review of step 8: the bind's row used
        # to be lost there, leaving "not bound" as the journal's last word on a bound port). The
        # retries are one change postponed, not changes held back, so they are not counted as
        # suppressed (Test-JournalRateOpen); a port that flaps faster than a row a second shows as
        # bind_tries rising, and only the state each row finds is recorded.
        $rxState = "starting"
        if ($s.bound) { $rxState = "bound" } elseif ([string]$s.bindError) { $rxState = "unbound" }
        if ($rxState -ne "starting" -and $rxState -ne [string]$script:boardRxState) {
            if (-not [string]$script:boardRxState -and $rxState -eq "bound") {
                # Bound at start-up: nothing to record.
                $script:boardRxState = $rxState
            } elseif ($null -eq $journalSync) {
                $script:boardRxState = $rxState
            } elseif (Test-JournalRateOpen "board.report:listener" 1) {
                $held = [long]0
                if (Test-JournalRate "board.report:listener" 1 ([ref]$held)) {
                    if ($rxState -eq "bound") {
                        Write-Journal "board.report" ("The boards' reports are heard again: UDP " + $s.port + " is bound.") @{ board = "listener"; kind = "listener_bound"; port = $s.port; bind_tries = [long]$s.bindTries; suppressed = $held } "board:listener"
                    } else {
                        Write-Journal "board.report" ("The boards' reports cannot be heard: UDP " + $s.port + " is not bound (" + [string]$s.bindError + "). A head reset and Reset refuse until it is.") @{ board = "listener"; kind = "listener_unbound"; port = $s.port; bind_error = [string]$s.bindError; bind_code = (Get-BoardRxProblemCode); bind_tries = [long]$s.bindTries; suppressed = $held } "board:listener"
                    }
                    $script:boardRxState = $rxState
                }
            }
        }
        $fn = [long]0; $fIp = ""; $fText = ""
        [System.Threading.Monitor]::Enter($s.lock)
        try { $fn = [long]$s.stats.foreign.n; $fIp = [string]$s.stats.foreign.lastIp; $fText = [string]$s.stats.foreign.lastText }
        finally { [System.Threading.Monitor]::Exit($s.lock) }
        if ($fn -gt [long]$script:boardForeignSeen) {
            $held = [long]0
            if (Test-JournalRate "board.report:foreign" 10 ([ref]$held)) {
                Write-Journal "board.report" ("A sender that is neither board (" + $fIp + ") sent " + ($fn - [long]$script:boardForeignSeen) + " datagram(s) to UDP " + $s.port + "; counted and ignored.") @{ board = "foreign"; kind = "foreign"; n = ($fn - [long]$script:boardForeignSeen); ip = $fIp; text = $fText; suppressed = $held } "board:foreign"
                $script:boardForeignSeen = $fn
            }
        }
        $now = $s.clock.Elapsed.TotalMilliseconds
        if ($null -eq $script:boardRate) { $script:boardRate = @{} }
        foreach ($b in @('head', 'gantry')) {
            $n = [long]$s.stats[$b].n
            $w = $script:boardRate[$b]
            if ($null -eq $w) { $script:boardRate[$b] = @{ n = $n; mono = $now; hz = $null }; continue }
            $dt = $now - [double]$w.mono
            if ($dt -ge 1000) {
                $w.hz = [Math]::Round(($n - [long]$w.n) * 1000.0 / $dt, 1)
                $w.n = $n
                $w.mono = $now
            }
        }
        if ($null -ne $machineState) { $machineState.boards = Get-BoardReportStatus }
    } catch {
        $held = [long]0
        if (Test-JournalRate "board.report:error" 60 ([ref]$held)) { Write-JournalException $_ "tick" "" }
    }
}

# The listener's state, counts and the newest report per sender, for /api/board-reports and
# $machineState.boards. Read-only: a snapshot taken under the listener's lock.
function Get-BoardReportStatus {
    $s = $script:boardRx
    if ($null -eq $s) {
        return @{ bound = $false; listening = $false; port = 6666; problem = (Get-BoardRxProblem); problem_code = (Get-BoardRxProblemCode); bind_error = ""; seq = -1; received = 0; dropped = 0; queued = 0
                  head = $null; gantry = $null; foreign = $null; last = @{}; motion_tokens = @{ count = 0; acted_on = $false } }
    }
    $now = $s.clock.Elapsed.TotalMilliseconds
    $out = @{
        bound = [bool]$s.bound; listening = [bool]$s.bound; port = [int]$s.port; problem = (Get-BoardRxProblem); problem_code = (Get-BoardRxProblemCode)
        bind_error = [string]$s.bindError; bind_tries = [long]$s.bindTries; bound_at = [string]$s.boundUtc
        rx_error = [string]$s.rxError; rx_errors = [long]$s.rxErrors; cap = [int]$s.cap
        last = @{}
        note = "What the boards said, attributed by source address. A report is not proof that anything moved, and KK, by and bc are never acted on."
    }
    [System.Threading.Monitor]::Enter($s.lock)
    try {
        $out.seq = [long]$s.seq
        $out.received = [long]$s.seq
        $out.queued = [int]($s.queues.head.Count + $s.queues.gantry.Count)
        $dropped = [long]0
        foreach ($b in @('head', 'gantry')) {
            $st = $s.stats[$b]
            $dropped += [long]$st.dropped
            $age = $null
            if ($null -ne $st.lastMono) { $age = [int][Math]::Max(0, $now - [double]$st.lastMono) }
            $wordAge = $null
            if ($null -ne $st.wordMono) { $wordAge = [int][Math]::Max(0, $now - [double]$st.wordMono) }
            $hz = $null
            if ($null -ne $script:boardRate -and $null -ne $script:boardRate[$b]) { $hz = $script:boardRate[$b].hz }
            $restarted = $null
            if ($st.linkUpUtc) { $restarted = [string]$st.linkUpUtc }
            $ip = [string]$s.headIp
            if ($b -eq 'gantry') { $ip = [string]$s.gantryIp }
            $out[$b] = @{
                ip = $ip; count = [long]$st.n; age_ms = $age; rate_hz = $hz
                last_word = [string]$st.wordText; last_kind = [string]$st.wordKind; word_age_ms = $wordAge
                restarted_at = $restarted; link_ups = [long]$st.linkUps
                heartbeats = [long]$st.heartbeats; stream = [long]$st.stream; words = [long]$st.queued; dropped = [long]$st.dropped
            }
            if ($st.lastUtc) { $out.last[$b] = @{ text = [string]$st.lastText; kind = [string]$st.lastKind; from = [string]$st.lastIp; age_ms = $age } }
        }
        $gp = $s.gantryPos
        if ($null -ne $gp) {
            $out.gantry.position = @{ x = $gp.x; y = $gp.y; age_ms = [int][Math]::Max(0, $now - [double]$gp.mono_ms)
                                      note = "The vendor gantry board's own counters, not the gantry's position: the ZMC drives X, Y1 and Y2." }
        }
        $f = $s.stats.foreign
        $fAge = $null
        if ($null -ne $f.lastMono) { $fAge = [int][Math]::Max(0, $now - [double]$f.lastMono) }
        $out.foreign = @{ count = [long]$f.n; age_ms = $fAge; last_ip = [string]$f.lastIp; last_port = [int]$f.lastPort; last_text = [string]$f.lastText }
        if ($f.lastUtc) { $out.last.foreign = @{ text = [string]$f.lastText; kind = [string]$f.lastKind; from = [string]$f.lastIp; age_ms = $fAge } }
        $out.dropped = $dropped
        $tk = $s.tokens
        $lt = $null
        if ($null -ne $s.lastToken) {
            $lt = @{ board = [string]$s.lastToken.board; token = [string]$s.lastToken.token; at = [string]$s.lastToken.utc; age_ms = [int][Math]::Max(0, $now - [double]$s.lastToken.mono_ms) }
        }
        $out.motion_tokens = @{ count = ([long]$tk.KK + [long]$tk.by + [long]$tk.bc); KK = [long]$tk.KK; by = [long]$tk.by; bc = [long]$tk.bc; acted_on = $false; last = $lt }
    } finally { [System.Threading.Monitor]::Exit($s.lock) }
    return $out
}

# The newest $n reports one board sent that the request thread has taken (oldest first), each as
# {seq, mono_ms, utc, ip, port, kind, text}: the head's from the ring Read-HeadReport reads (4096 kept),
# the gantry's from its own 64. Not its position stream or heartbeats, which are counted and never
# queued. For GET /api/board-reports, so that the order of what arrived after a 101w (z1..zN, P or p,
# OK) and from which address can be read off the PC: the 101w's own seq is in the Z log, and every
# report numbered above it came after it. Read-only.
function Get-BoardRecentReports([string]$board, [int]$n = 64) {
    $ring = $null
    if ($board -eq 'head') { $ring = $script:boardHeadRing } elseif ($board -eq 'gantry') { $ring = $script:boardGantryRing }
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $ring -or $n -le 0) { return ,@($out.ToArray()) }
    try {
        $from = [Math]::Max(0, $ring.Count - $n)
        for ($i = $from; $i -lt $ring.Count; $i++) {
            $r = $ring[$i]
            [void]$out.Add(@{ seq = $r.seq; mono_ms = $r.mono_ms; utc = [string]$r.utc; ip = [string]$r.ip; port = $r.port; kind = [string]$r.kind; text = [string]$r.text })
        }
    } catch { }
    return ,@($out.ToArray())
}

# ---- The Z log (plan step 8): what each lift was told, and what the head board said after it -----
# Move-NozzleZ adds every Z frame it sent, Invoke-HeadInit its 101w, and the stop core every 106r that
# left for the head board (Send-StopBoardFrames), as {nozzle, steps, target, cmd, mono_ms, seq}. A
# command is logged only once its frame was handed to the network, and its stamp (Get-ZLogStamp) is read
# just before that, so every report it causes has a later time and a larger seq. A
# z,<pulses>,s or D report from the head address is paired with the newest command sent before it
# arrived - by time only, because z,<pulses>,s names no nozzle - so a lift's report after a STOP is
# paired with the 106r, not with the Z move before it. 64 commands are kept, up to 32 reports each
# (the rest counted as extra). GET /api/head/z-log serves it. NOTHING is decided from it: a pairing is
# a guess about which lift spoke, and a report is not proof of a height. Both times are on one clock
# ($boardRx.clock, the Stopwatch Get-MonoMs reads): a report's is the listener's, taken when it
# arrived, never when the request thread took it in.
$zLog = New-Object System.Collections.ArrayList
$zLogMax = 64
$zLogUnpaired = [long]0

# The Z log's clock now, in ms: the listener's ($boardRx.clock), else $monoClock, else the performance
# counter. Read-only.
function Get-BoardRxMonoMs {
    $clk = $null
    if ($null -ne $script:boardRx) { try { $clk = $script:boardRx.clock } catch { $clk = $null } }
    if ($null -eq $clk) { $clk = $script:monoClock }
    if ($null -ne $clk) { try { return [double]$clk.Elapsed.TotalMilliseconds } catch { } }
    return ([System.Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [System.Diagnostics.Stopwatch]::Frequency)
}

# The stamp a Z-log command carries: the listener's clock and the newest datagram's number, read BEFORE the
# frame is handed to the network. A report that frame causes arrives after the send, so it has a later
# clock reading and a larger number than this stamp. Read after the send instead, a report that arrived in
# between would sort before the command it answers (plan step 8, review). Reads two numbers and sends
# nothing. Null when the listener's clock cannot be read: the command is then stamped when it is recorded.
function Get-ZLogStamp {
    try { return @{ mono = [double](Get-BoardRxMonoMs); seq = [long](Get-BoardRxSeq) } } catch { return $null }
}

# One command in the Z log, recorded once its frame has been handed to the network: a frame that did not
# leave is never logged. $stamp is what Get-ZLogStamp read before that send; without one, the command is
# stamped now. Never throws, and returns nothing.
function Add-ZLogCommand($nozzle, $steps, $target, [string]$cmd, $stamp = $null) {
    if ($null -eq $script:zLog) { return }
    try {
        $mono = $null; $seq = $null
        if ($null -ne $stamp) { $mono = $stamp.mono; $seq = $stamp.seq }
        if ($null -eq $mono) { $mono = Get-BoardRxMonoMs }
        if ($null -eq $seq) { $seq = Get-BoardRxSeq }
        [void]$script:zLog.Add(@{
            nozzle = $nozzle; steps = $steps; target = $target; cmd = $cmd; mono_ms = [Math]::Round([double]$mono, 2)
            utc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            seq = $seq; reports = (New-Object System.Collections.ArrayList); extra = [long]0
        })
        $max = 64
        if ($script:zLogMax) { $max = [int]$script:zLogMax }
        while ($script:zLog.Count -gt $max) { $script:zLog.RemoveAt(0) }
    } catch { }
}

function Add-ZLogReport($rec) {
    if ($null -eq $script:zLog) { return }
    try {
        $mono = [double]$rec.mono_ms
        $cmd = $null
        for ($i = $script:zLog.Count - 1; $i -ge 0; $i--) { if ([double]$script:zLog[$i].mono_ms -le $mono) { $cmd = $script:zLog[$i]; break } }
        if ($null -eq $cmd) { $script:zLogUnpaired = [long]$script:zLogUnpaired + 1; return }
        $rep = @{ seq = $rec.seq; kind = [string]$rec.kind; text = [string]$rec.text; pulses = $rec.pulses; at = [string]$rec.utc; after_ms = [Math]::Round($mono - [double]$cmd.mono_ms, 1) }
        if ($cmd.reports.Count -lt 32) { [void]$cmd.reports.Add($rep) } else { $cmd.extra = [long]$cmd.extra + 1 }
    } catch { }
}

# GET /api/head/z-log: the Z log, newest command first. Read-only.
function Get-ZLog {
    $cmds = New-Object System.Collections.ArrayList
    if ($null -ne $script:zLog) {
        for ($i = $script:zLog.Count - 1; $i -ge 0; $i--) {
            $c = $script:zLog[$i]
            [void]$cmds.Add(@{ nozzle = $c.nozzle; steps = $c.steps; target = $c.target; cmd = $c.cmd; mono_ms = $c.mono_ms; at = $c.utc; seq = $c.seq; reports = @($c.reports.ToArray()); extra = $c.extra })
        }
    }
    return @{
        commands = @($cmds.ToArray()); unpaired = [long]$script:zLogUnpaired; max = 64
        note = "Each z,<pulses>,s or D report from the head board is paired with the newest Z command sent before it arrived (a Z move, the head reset's 101w, or a stop's 106r), by time only: z,<pulses>,s names no nozzle. A record: nothing is decided from it."
    }
}

# ---- Board liveness (production-cycle plan step 9) -------------------------------------------
# Three facts about the vendor boards, kept from what the listener takes in (step 8) and from this
# server's own init frames. None of them sends a frame or stops anything. They refuse a command the
# board will not take as it was, and show a chip on the page.
#   - A board that says link_up (ok from the gantry, OK from the head) OUTSIDE its own init window,
#     after this session has initialised that board, has restarted: the boards announce themselves on
#     connect. A head that restarted ignores motion until its head reset (101w) has run again
#     (docs/udp-protocol.md section 10.39; 2026-10-18), so head_needs_reset refuses head motion with
#     head_rebooted until a head reset succeeds. A gantry board that restarted has lost the parameter
#     set its ok-handshake push sends (section 10.37), so gantry_board_restarted refuses the feeders, the
#     pump on, the conveyor, the clamp and the rail until a gantry-board init succeeds. The window is the
#     init's own time, and 5 s after it ends, so what a board says to its own frames is not a restart.
#     Before any init this session nothing is flagged, as the boards' power-on announcements are not
#     restarts of anything this server has set up.
#   - The gantry board's position stream (x,X,Y,s, 45-48 Hz) silent for more than 1 s, after it was first
#     heard this session: gantry_stream_silent, a chip only. Nothing is refused on it.
#   - The listener's port, reported as the port_unbound chip (board_alerts) when it is not heard.
# ⚠ A restart is what a board SAID. The boards acknowledge nothing, so a restart the server did not hear
# (a frame the board never answered, a link_up lost in the OS buffer) is not flagged, and a flag does not
# prove the board lost anything. The standing residuals are unchanged: the E-stop is single-channel and
# needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or
# drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is
# proven to reach the head board's Z lifts (the effect of 106r is unproven).
#
# Each board's init window: started (frames about to leave), startMs and endMs (Get-MonoMs's clock, the
# listener's clock in production), and before (the window it replaced, restored when no frame left).
$script:boardInitGraceMs = 5000.0
$script:gantrySilentMs = 1000.0
$script:boardInit = @{
    head   = @{ started = $false; startMs = $null; endMs = $null; before = $null }
    gantry = @{ started = $false; startMs = $null; endMs = $null; before = $null }
}
# Whether the gantry stream silence last recorded in the journal, so a change the journal's rate gate
# held back is written at a later pass.
$script:streamRecorded = $false
# For each board, the start (Get-MonoMs) of its newest init that succeeded after sending frames. A link_up
# that arrived before that start was answered by that init's frames, so it is not a restart; it can be
# judged only at the tick's drain, after the init has ended (Register-BoardLinkUp).
$script:boardCuredMs = @{ head = $null; gantry = $null }

# An init of one board is starting: its frames are about to leave. Any link_up from it from now until
# the init ends (and grace after) is the init's own answer, not a restart.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and
# the effect of 106r on a Z lift is unproven.
function Start-BoardInit([string]$board, $now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    $old = $script:boardInit[$board]
    $script:boardInit[$board] = @{ started = $true; startMs = [double]$now; endMs = $null; before = $old }
}

# An init of one board has ended. $sent says whether any of its frames left this PC: when none did, the
# window it replaced stands, so a board that restarted after an earlier init is still flagged. $ok says
# the init succeeded, which clears that board's restart flag (the reset or the init is what cures it).
# A head reset counts as succeeded when Invoke-HeadInit returns ok: at least one nozzle reported home, or the
# head's P came (docs/udp-protocol.md section 10.38 calls P the end of a reset; a reset with homing reports and
# no P is accepted as complete, a decision recorded for hamed in docs/SAFETY-RESIDUALS.md, 2026-10-21, step 9).
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and
# the effect of 106r on a Z lift is unproven. Clearing a restart flag re-admits motion, so it is one of this
# step's decisions, not a convenience.
function Complete-BoardInit([string]$board, [bool]$ok, [bool]$sent, $now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    $cur = $script:boardInit[$board]
    if ($null -eq $cur) { $cur = @{ started = $false; startMs = $null; endMs = $null; before = $null } }
    if ($sent) {
        $cur.endMs = [double]$now
        $cur.before = $null
        $script:boardInit[$board] = $cur
    } elseif ($null -ne $cur.before) {
        $script:boardInit[$board] = $cur.before
    } else {
        $script:boardInit[$board] = @{ started = $false; startMs = $null; endMs = $null; before = $null }
    }
    if ($ok) {
        # The init that cured the board: a link_up that arrived before its start is not a restart (Register-BoardLinkUp).
        if ($sent -and $null -ne $cur.startMs) {
            if ($null -eq $script:boardCuredMs) { $script:boardCuredMs = @{ head = $null; gantry = $null } }
            $script:boardCuredMs[$board] = [double]$cur.startMs
        }
        if ($board -eq 'head') { $machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null }
        elseif ($board -eq 'gantry') { $machineState.gantry_board_restarted = $false; $machineState.gantry_restarted_at = $null }
    }
}

# A link_up from a board, taken from the listener's queue (Add-BoardReportRecord). Sets the board's
# restart flag when the board has been initialised this session and the report is outside its window.
# Records board.restarted, at most one every 10 s per board; the flag is set whether or not that row is
# written. Sends nothing.
# A report that arrived before the start of an init which then succeeded is not a restart: that init's
# frames answered it (boardCuredMs). The window is judged on when the report ARRIVED (mono_ms), not when
# the tick takes it, so a report queued before an init is not flagged after the init by a late drain.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing,
# so a restart is what a board said, not proof; and the effect of 106r on a Z lift is unproven.
function Register-BoardLinkUp($rec) {
    if ($null -eq $rec) { return }
    $b = [string]$rec.board
    if ($b -ne 'head' -and $b -ne 'gantry') { return }
    $st = $script:boardInit[$b]
    if ($null -eq $st -or -not $st.started) { return }
    $t = [double]$rec.mono_ms
    $cured = $null
    if ($null -ne $script:boardCuredMs) { $cured = $script:boardCuredMs[$b] }
    if ($null -ne $cured -and $t -lt [double]$cured) { return }
    $inWindow = ($t -ge [double]$st.startMs) -and ($null -eq $st.endMs -or $t -le ([double]$st.endMs + [double]$script:boardInitGraceMs))
    if ($inWindow) { return }
    $utc = [string]$rec.utc
    if ($b -eq 'head') { $machineState.head_needs_reset = $true; $machineState.head_restarted_at = $utc }
    else { $machineState.gantry_board_restarted = $true; $machineState.gantry_restarted_at = $utc }
    $held = [long]0
    if (Test-JournalRate ("board.restarted:" + $b) 10 ([ref]$held)) {
        $what = "the head reset (101w)"
        if ($b -eq 'gantry') { $what = "the gantry-board init" }
        Write-Journal "board.restarted" ("The " + $b + " board announced itself again (" + [string]$rec.text + ") after this session's " + $(if ($b -eq 'head') { "head reset" } else { "gantry-board init" }) + ". Refused until " + $what + " succeeds. Nothing was sent.") @{ board = $b; text = [string]$rec.text; ip = [string]$rec.ip; port = $rec.port; seq = $rec.seq; at = $utc; suppressed = $held; refused_until = $what } ("board:" + $b)
    }
}

# At every pass of the tick: the gantry stream's silence, the chips in $machineState.board_alerts, and
# the journal rows for the silence changing. Never waits, sends nothing. $now is Get-MonoMs's clock.
# It sets no refusal itself: the restart flags are set by Register-BoardLinkUp and cleared by a successful
# init. ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and
# the effect of 106r on a Z lift is unproven. A silent position stream means the page's position is stale.
function Update-BoardLiveness($now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    $s = $script:boardRx
    if ($null -ne $s) {
        $seen = $false; $gpMono = $null
        [System.Threading.Monitor]::Enter($s.lock)
        try {
            $seen = ([long]$s.stats.gantry.stream -gt 0)
            if ($null -ne $s.gantryPos) { $gpMono = [double]$s.gantryPos.mono_ms }
        } finally { [System.Threading.Monitor]::Exit($s.lock) }
        $silent = $false; $age = $null
        if ($seen -and $null -ne $gpMono) {
            $gap = $now - $gpMono
            $age = [int][Math]::Max(0, $gap)
            $silent = ($gap -gt [double]$script:gantrySilentMs)
        }
        $machineState.gantry_stream_age_ms = $age
        $machineState.gantry_stream_silent = $silent
        if ($silent -ne [bool]$script:streamRecorded) {
            $held = [long]0
            if ($silent) {
                if (Test-JournalRate "board.stream:gantry" 10 ([ref]$held)) {
                    Write-Journal "board.stream_silent" ("The gantry board's position stream (x,X,Y,s) has been silent for " + $age + " ms. The gantry's position on this page is not being updated; nothing is refused on it.") @{ board = "gantry"; age_ms = $age; suppressed = $held } "board:gantry"
                    $script:streamRecorded = $true
                }
            } else {
                if (Test-JournalRate "board.stream:gantry" 10 ([ref]$held)) {
                    Write-Journal "board.stream_resumed" "The gantry board's position stream (x,X,Y,s) is heard again." @{ board = "gantry"; suppressed = $held } "board:gantry"
                    $script:streamRecorded = $false
                }
            }
        }
    }
    $alerts = New-Object System.Collections.ArrayList
    $portCode = ""
    try { $portCode = [string](Get-BoardRxProblemCode) } catch { $portCode = "state_unreadable" }
    if ($portCode) { [void]$alerts.Add(@{ code = 'port_unbound'; detail = $portCode }) }
    if ($machineState.gantry_stream_silent) { [void]$alerts.Add(@{ code = 'gantry_silent'; detail = [string]$machineState.gantry_stream_age_ms }) }
    if ($machineState.head_needs_reset) { [void]$alerts.Add(@{ code = 'head_restarted'; detail = [string]$machineState.head_restarted_at }) }
    if ($machineState.gantry_board_restarted) { [void]$alerts.Add(@{ code = 'gantry_restarted'; detail = [string]$machineState.gantry_restarted_at }) }
    $machineState.board_alerts = @($alerts.ToArray())
}

# The nozzles whose vacuum a head reset leaves OPEN (plan step 21): none unless cycle.json head_reset_keeps_held is true and a run that a
# stop or a restart ended (or that is paused) holds a part on the nozzle with its vacuum believed open. Reads cycle.json and memory;
# sends nothing; never throws and answers an empty list when anything cannot be read (the default behaviour: every nozzle is closed).
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a nozzle
# believed to hold a part may hold none; the effect of 106r on a Z lift is unproven.
function Get-HeadResetKeptNozzles {
    $kept = @()
    try {
        if ($null -eq (Get-Command Get-CycleFileState -ErrorAction SilentlyContinue)) { return @() }
        $cs = Get-CycleFileState
        if ($null -eq $cs -or [string]$cs.problem -ne "" -or $null -eq $cs.data) { return @() }
        if (-not [bool](Get-CycleValue $cs.data 'head_reset_keeps_held')) { return @() }
        $r = $script:run
        if ($null -eq $r -or $null -eq $r.held) { return @() }
        $st = [string]$r.state
        if ($st -cne 'stopped' -and $st -cne 'interrupted' -and $st -cne 'paused') { return @() }
        foreach ($k in @($r.held.Keys | Sort-Object { [int]$_ })) {
            $n = [int]$k
            if ($null -ne $machineState -and $null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n") -and [bool]$machineState.valves["v_$n"]) { $kept += $n }
        }
    } catch { return @() }
    return @($kept)
}

# Parameters, the vendor reset's nozzle outputs, 101w, then wait for z1..zN and P.
# Returns @{ ok; homed; missing; msg; reset_done; reset_token; heard; heard_extra; since_seq } and,
# when it refused, code: board_reports_unbound (UDP 6666 not heard, nothing sent) or head_reset_not_sent (the
# 101w did not leave this PC; the head board was not asked to reset). reset_token is the text that ended the wait
# as the head's reset_done ("P" or "p"), "" when none came; heard is every head report the reset read, in the order read (64 kept,
# heard_extra counts the rest); since_seq is the datagram number it started after. They are there to
# be read off the result and the head.reset row on the machine (docs/udp-protocol.md section 10.39:
# which token answers 101w is not established). Nothing is decided from them beyond reset_done.
# Plan step 9: this reset is also the cure for a restarted head (Complete-BoardInit clears head_needs_reset when it
# returns ok). Its init window is closed on every exit, a throw included (the finally at the end of this function).
# Plan step 20 review (2026-10-22): the 00<n>q it sends to every nozzle CLOSES every vacuum valve, so it also drops a part held on a
# nozzle where the head stands, and the server's belief of each valve ($machineState.valves) now follows each frame that left.
# Plan step 21 (2026-10-22): a run that a stop or a restart ended is told which parts a reset let go (Resolve-RunAfterHeadReset), and
# cycle.json head_reset_keeps_held = true makes the reset skip 00<n>q for the nozzles such a run holds a part on (Get-HeadResetKeptNozzles).
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring
# (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so ok and P are what the head
# said, not proof that its lifts moved; and the effect of 106r on a Z lift is unproven.
function Invoke-HeadInit([double]$timeoutSec = 30) {
    # The reports reach this server only through the listener (plan step 8). While it does not hold
    # UDP 6666, or holds it and has stopped reading it, refuse before any frame goes: a reset that
    # cannot hear z1..zN and P would send 101w blind and wait 30 s for nothing.
    $rx = Get-BoardRxRefusalParts
    if ($null -ne $rx) { return @{ ok = $false; code = "board_reports_unbound"; homed = @(); missing = @(); reset_done = $false; reset_token = ""; heard = @(); heard_extra = 0; since_seq = (Get-BoardRxSeq); msg = ("The head reset cannot hear the boards' reports: " + $rx.state + ". Nothing was sent to the head board. " + $rx.advice + " Then try again.") } }
    $why = Get-HeadBoardProblem
    if ($why) { return @{ ok = $false; homed = @(); missing = @(); reset_done = $false; reset_token = ""; heard = @(); heard_extra = 0; since_seq = (Get-BoardRxSeq); msg = "Head board command not delivered: $why" } }
    # Only what arrives from here on counts: the newest datagram's number now, before any frame, where
    # this used to throw away up to 200 waiting reports. P or p counts only from the head's address
    # (Read-HeadReport reads nothing else), so a p from the gantry board cannot complete it.
    $since = Get-BoardRxSeq
    # The eight :2000 frames of the vendor's 保存设置 from this machine's run-parameter file
    # (smt_link::udp ParameterUpload::as_read), without the Z-reset groups 51/52/53p, which move nozzles.
    # Z high speed (71p, 300) and Z acceleration (81p, 100) are scaled by motion.z_factor (1 unless
    # the owner raised it on the page); the unit of both is not known (run-parameter-file.md).
    $zf = [Math]::Max(1.0, [Math]::Min(2.0, [double]$motionCfg.z_factor))
    $zHigh = "71" + [int][Math]::Round(300 * $zf) + "p"
    $zAcc = "81" + [int][Math]::Round(100 * $zf) + "p"
    # Each frame's result is kept. A frame that did not leave this PC is named in the reset's message, and the
    # reset still runs, as before (plan step 8, review 3). Refusing a reset whose parameters did not all leave is
    # a behaviour decision not taken here: docs/SAFETY-RESIDUALS.md, 2026-10-20 (step 8, review 3), Deviations.
    # Plan step 9: this board's init window opens here, before its first frame. Its link_up answers inside
    # the window (and 5 s after it) are not restarts. Complete-BoardInit closes it on every return below; the
    # finally at the end closes it when this leaves by an exception (review, blocking: an open window after a
    # throw hid a real head restart). $headSent is set as soon as one frame of this init leaves this PC.
    $headSent = $false
    $headWindowOpen = $false
    Start-BoardInit 'head'
    $headWindowOpen = $true
    try {
        $unsentParams = New-Object System.Collections.ArrayList
        foreach ($f in @("50100.00p", "61100p", "6210p", $zHigh, "72100p", $zAcc, "8210p", "91300p")) { if (Send-Head-Udp $f) { $headSent = $true } else { [void]$unsentParams.Add($f) }; Start-Sleep -Milliseconds 8 }
        # Each 00<n>q is a vacuum-OFF frame, so the belief of that valve follows the frame that left (as Send-VacuumFrame does): a run that held a
        # part on a nozzle and was paused would otherwise still believe the valve open after this reset let the part go (plan step 20 review:
        # the executor's vacuum_changed watch and the pick-mode start check read that belief). A frame that did not leave changes nothing.
        # Plan step 21: when cycle.json head_reset_keeps_held is true (hamed's switch, false until he has seen 101w home the lifts with these
        # frames left out), a nozzle a stopped, interrupted or paused run holds a part on, with its vacuum believed open, is NOT sent 00<n>q: the
        # part stays held, and the resumed run carries it to the reject station. Every other nozzle is sent it as always. With the switch false
        # (the default) every nozzle is sent it and a held part FALLS where the head stands: the run (a stopped or interrupted one) is told at
        # once, so that its held list is true (Resolve-RunAfterHeadReset). The page's Reset warns before this is done.
        $keptOpen = @()
        if ($null -ne (Get-Command Get-HeadResetKeptNozzles -ErrorAction SilentlyContinue)) { $keptOpen = @(Get-HeadResetKeptNozzles) }
        for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
            if ($keptOpen -contains $n) { continue }
            $fq = "00" + $n + "q"
            if (Send-Head-Udp $fq) {
                $headSent = $true
                if ($null -ne $machineState -and $null -ne $machineState.valves) { $machineState.valves["v_$n"] = $false }
                if ($null -ne (Get-Command Resolve-RunAfterHeadReset -ErrorAction SilentlyContinue)) { [void](Resolve-RunAfterHeadReset $n) }
            } else { [void]$unsentParams.Add($fq) }
            Start-Sleep -Milliseconds 5
        }
        $unsentNote = ""
        if ($keptOpen.Count) { $unsentNote += " The vacuum of nozzle " + ($keptOpen -join ", ") + " was left OPEN (cycle.json head_reset_keeps_held): a run holds a part there." }
        if ($unsentParams.Count) { $unsentNote += " Frames of the parameter set that did NOT leave this PC: " + (@($unsentParams.ToArray()) -join ", ") + ". The head board was not sent them, so its reset may have run without them." }
        # The reset command. It is logged in the Z log only if it was handed to the network, and the result says
        # so when it was not. The wait below is unchanged: the homing route's sweep, and how long a STOP can wait
        # before it, follow from how long this waits (plan step 8, review).
        $zStamp101 = $null
        try { $zStamp101 = Get-ZLogStamp } catch { $zStamp101 = $null }
        $sent101w = [bool](Send-Head-Udp "101w")
        if ($sent101w) { $headSent = $true }
        $notSent101w = ""
        if ($sent101w) { try { Add-ZLogCommand $null $null $null "101w" $zStamp101 } catch { } }
        else {
            $why101 = [string]$script:headUdpError
            if (-not $why101) { $why101 = "no reason was given" }
            $notSent101w = " The reset command 101w did not leave this PC (" + $why101 + "), so the head board was not asked to reset."
        }
        # $headSent (set above) says whether any frame of this init left the PC (the parameters or the 101w): only then
        # is the window one that a restart can be measured against (Complete-BoardInit).
        $homed = @{}; $done = $false; $token = ""
        $heard = New-Object System.Collections.ArrayList; $heardExtra = 0
        $w = [System.Diagnostics.Stopwatch]::StartNew(); $iter = 0
        while ($w.Elapsed.TotalSeconds -lt $timeoutSec -and $iter -lt 6000) {
            $iter++
            if ((Get-Command Test-StopRequested -ErrorAction SilentlyContinue) -and (Test-StopRequested)) {
                Complete-BoardInit 'head' $false $headSent
                $headWindowOpen = $false
                return @{ ok = $false; homed = @($homed.Keys); missing = @(); reset_done = $done; reset_token = $token; heard = @($heard.ToArray()); heard_extra = $heardExtra; since_seq = $since; msg = "Stopped by the operator during the head reset." }
            }
            $m = Read-HeadReport $since
            if ($null -eq $m) {
                # Read-HeadReport takes one bounded batch: behind a backlog it answers null with reports
                # still queued, and the next call takes the next batch at once, after the STOP check above.
                if ((Get-BoardRxWaiting) -le 0) { Start-Sleep -Milliseconds 10 }
                continue
            }
            if ($heard.Count -lt 64) { [void]$heard.Add([string]$m) } else { $heardExtra++ }
            $r = ConvertFrom-BoardReport $HeadIp $m
            if ($r.kind -eq 'z_home') { $homed[[int]$r.nozzle] = $true }
            elseif ($r.kind -eq 'reset_done') { if (-not $done) { $token = [string]$m }; $done = $true }
            $all = $true
            for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { if (-not $homed.ContainsKey($n)) { $all = $false } }
            if ($done -and ($all -or $w.Elapsed.TotalSeconds -gt 3)) { break }
        }
        $missing = @(); for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { if (-not $homed.ContainsKey($n)) { $missing += $n } }
        # The lifts' state is written only by a reset whose 101w left this PC (plan step 8, review 3). A reset that did
        # not run records nothing about the lifts, whatever the head is heard to report in its wait: a z<n> from an
        # earlier reset, or a late P, is no answer to this one, and taking it as one would mark every nozzle homed and
        # at the top while none had moved.
        if ($sent101w) {
            for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
                if ($homed.ContainsKey($n)) {
                    $machineState.z_heights["z_$n"] = 0
                    # Plan step 13: the home sensor puts this nozzle at the top, which supersedes the hold an unsent move put on it.
                    Set-NozzleZBeliefSuperseded $n
                }
            }
            $machineState.z_unhomed = $missing
            if ($homed.Count -gt 0) { $machineState.z_homed = $true }
        }
        # A reset whose 101w never left this PC was not run, whatever the board is heard to say in this wait: ok is
        # true only when the command was handed to the network (plan step 8, review). This return comes before the
        # timeout's, so one cause has one message, whether or not the board said anything in the wait.
        if (-not $sent101w) {
            Complete-BoardInit 'head' $false $headSent
            $headWindowOpen = $false
            return @{ ok = $false; code = "head_reset_not_sent"; homed = @($homed.Keys | Sort-Object); missing = $missing; reset_done = $done; reset_token = $token; heard = @($heard.ToArray()); heard_extra = $heardExtra; since_seq = $since; msg = ("Head reset NOT done." + $notSent101w + " Nothing the head board reported in this wait is taken for that reset's answer." + $unsentNote) }
        }
        if (-not $done -and $homed.Count -eq 0) {
            Complete-BoardInit 'head' $false $headSent
            $headWindowOpen = $false
            return @{ ok = $false; homed = @(); missing = $missing; reset_done = $false; reset_token = ""; heard = @($heard.ToArray()); heard_extra = $heardExtra; since_seq = $since; msg = ("The head board did not report its reset within $timeoutSec s (is 192.168.2.106 on Ethernet 2?)." + $unsentNote) }
        }
        $msg = "Head reset done: " + $homed.Count + " of " + $headCfg.nozzle_count + " nozzles reached their home sensor."
        if ($missing.Count) { $msg += " NOT homed: nozzle " + ($missing -join ", ") + " - check its home sensor; it may still be down." }
        if (-not $done) { $msg += " The head board did not report the end of its reset (P) within $timeoutSec s." }
        $msg += $unsentNote
        Complete-BoardInit 'head' $true $headSent
        $headWindowOpen = $false
        return @{ ok = $true; homed = @($homed.Keys | Sort-Object); missing = $missing; reset_done = $done; reset_token = $token; heard = @($heard.ToArray()); heard_extra = $heardExtra; since_seq = $since; msg = $msg }
    } finally {
        if ($headWindowOpen) { Complete-BoardInit 'head' $false $headSent }
    }
}

function Send-Gantry-Udp([string]$cmd) {
    try {
        # The gantry board's port is kept with the feeder worker's state, which that worker's
        # runspace reads too, so its frames and these go to the same port: 1000, unless a test
        # has pointed both at a private loopback port.
        $gantryPort = 1000
        if ($null -ne $feederSync -and $feederSync.gantryPort) { $gantryPort = [int]$feederSync.gantryPort }
        # The board's one socket (see "UDP Communication helpers").
        if ($null -eq $script:gantryUdp) { $script:gantryUdp = New-Object System.Net.Sockets.UdpClient }
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($GantryIp), $gantryPort)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        [void]$script:gantryUdp.Send($bytes, $bytes.Length, $ep)
        return $true
    } catch {
        # The .NET reason, not PowerShell's "Exception calling Send" around it, on one line.
        $e = $_.Exception
        if ($null -ne $e.InnerException) { $e = $e.InnerException }
        $script:gantryUdpError = ($e.Message -replace '\s+', ' ').Trim().TrimEnd('.')
        # Not trusted again: the next frame to the gantry board makes a new socket.
        if ($null -ne $script:gantryUdp) { try { $script:gantryUdp.Close() } catch { } }
        $script:gantryUdp = $null
        return $false
    }
}

# ---------------------------------------------------------------------------------------
# Feeder strokes, run on their own thread so the gantry does not wait for them.
#
# The vendor's pneumatic stroke is "01<n>k", wait, "01<n>q", wait, "01<n>k"
# (docs/udp-protocol.md 10.21). Those waits are the HOST's: the gantry board is UDP and
# acknowledges nothing, so nothing about the link requires the host to stand still across
# them. Until now this server did stand still - two Start-Sleep calls inside the request
# handler, on the one thread that also owns $listener.GetContext(). That cost twice over:
#   1. the gantry could not be travelling while a feeder advanced, which is the largest
#      piece of avoidable host-side time in a run of several hundred placements; and
#   2. WARNING: /api/stop could not be SERVED while a stroke was sleeping. A stop request
#      arriving mid-stroke waited out the sleeps before a single stop frame went out.
#
# So the three frames are timestamped and handed to a worker runspace, and the handler
# returns at once. smt_planner::overlap is the scheduling model this mirrors: it decides
# when a stroke must START so it has FINISHED as the nozzle arrives.
#
# WARNING A stop must cancel what is queued. Separating the frames in time means a stop
# issued between them would otherwise leave an "01<n>q" pending - a solenoid energised
# AFTER the machine was told to stop. Clear-FeederQueue is called from Enter-SafeState,
# and it sends the "off" frame for every feeder it cancels rather than only dropping the
# queue. That is the one rule this split owes and the code must keep.
#
# WARNING The boards never acknowledge, so nobody can know a stroke completed. Serial
# execution hid that behind a wait that happened to be long enough; this does not. The
# tape's settle time after the last datagram is NOT measured on this machine.
#
# How that rule is kept (production-cycle plan step 3, 2026-10-19). Until then the worker took
# its due frames under the queue lock and sent them after letting it go, so a stop whose
# Clear-FeederQueue ran in between sent its "01<n>k" first and the worker's "01<n>q" after it:
# 11 of 200 stops on loopback left a feeder's last frame "q", a solenoid energised after the
# stop (scripts/test_feeder_stop.ps1, which fails on that code). Now:
#   - the worker takes AND sends its due frames while holding the queue lock (a UDP send is
#     well under a millisecond), so a frame it has taken is on the wire before
#     Clear-FeederQueue's off frame, never after it. Under the lock it only takes, orders and
#     sends: its one socket is made outside it and kept for its life (a new one only after a
#     send that failed), and the frames are ordered by a plain loop, not Sort-Object. Every stop
#     waits for this lock before its own frames go, so a stop also waits for the worker's sends,
#     and for any pause (a garbage collection) that lands inside them. Measured on loopback in
#     PowerShell 7, at a random instant with 1 to 6 strokes in flight: a median of 0.01 ms, 99 in
#     100 under 2.3 ms, the worst 8.7 ms; with garbage collections forced alongside, 99 in 100
#     under 8.4 ms and the worst 41 ms. NOT measured in Windows PowerShell 5.1 x86 on the machine
#     PC, where it must be before anything leans on it;
#   - Clear-FeederQueue sets $feederSync.halt under that same lock. While it is set the worker
#     sends nothing and Add-FeederStroke queues and sends nothing (it returns $false). Only
#     Invoke-Arm clears it, so after any stop the feeders stay still until the operator arms;
#   - a stroke's last "01<n>k" never leaves sooner than the interval after its "01<n>q" did,
#     even when a late pass (a garbage collection, a busy PC) sent the "q" late: the vendor's
#     Sleep between the two promised as much, and a shorter "on" may not complete the advance.
#     Measured on the UTC clock the queue has always run on, which Windows may advance in
#     steps of up to 15.6 ms, so the real gap can be short of the interval by one such step;
#   - $feederSync.restAt[n] is when feeder n's last stroke finished: the UTC ticks at which its
#     final "01<n>k" left this PC. It is set only when all three frames of the stroke left and
#     nothing else for that feeder is queued; a new stroke removes it, and a stroke cut short by
#     a stop never sets it. Test-FeederAtRest reads it.
#
# "k" is treated as the rest state whichever letter energises the solenoid, because it is the
# first and the last frame of the vendor's own stroke k, q, k (docs/udp-protocol.md 10.21): the
# vendor leaves every feeder on "k". If the owner's stroke video shows otherwise, every rest
# frame here (this worker, Clear-FeederQueue, the stops that call it) is wrong together.
# WARNING The boards acknowledge nothing: restAt is when the frame LEFT this PC, not when the
# board received it and not when the tape settled.
# WARNING Residual, not closed here: a server process killed or frozen between a stroke's "q"
# and its last "k" still leaves that solenoid energised. Nothing on the gantry board turns it
# off (production-cycle plan step 11).
# Step 11 (Invoke-StartRestState) narrows this, and does not close it: at each server start
# "01<n>k" goes to all 80 feeders, so a solenoid left energised by a killed server stays so only
# until the next start, and only if those frames arrive. That also assumes "k" is the rest state
# (see above). The boards acknowledge nothing, and nothing turns off a solenoid that a killed
# server left energised, while the server runs.
#
# ⚠⚠ None of this is a safety function, and the standing residuals are unchanged: the E-stop is
# single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; and no software stop is proven to reach the head board's Z lifts (the
# effect of 106r is unproven).
$feederSync = [hashtable]::Synchronized(@{})
$feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$feederSync.gantryIp = $GantryIp
# The gantry board's UDP port, for this worker and Send-Gantry-Udp alike. A test points it at a
# private loopback port; nothing else changes it.
$feederSync.gantryPort = 1000
$feederSync.run = $true
# Set by Clear-FeederQueue (every stop), cleared only by Invoke-Arm. While set, nothing is sent
# or queued for any feeder.
$feederSync.halt = $false
# Feeder -> UTC ticks at which its last stroke's final "01<n>k" left this PC (Test-FeederAtRest).
$feederSync.restAt = [hashtable]::Synchronized(@{})
# Frames this worker could not send, feeder -> n, for the journal (feeder:<n>|send_errors).
# Written by the worker alone; counted, never acted on.
$feederSync.sendErrors = [hashtable]::Synchronized(@{})

$feederWorker = {
    param($sync)
    # One socket, kept, and the board's address parsed only when it changes, both outside the
    # queue lock: under it this loop only takes, orders and sends, because every stop waits for
    # that lock (Clear-FeederQueue) before its own frames go.
    $udp = $null
    $ep = $null; $epKey = $null
    while ($sync.run) {
        $port = 1000
        if ($sync.gantryPort) { $port = [int]$sync.gantryPort }
        $key = [string]$sync.gantryIp + ":" + $port
        if ($key -ne $epKey) {
            $epKey = $key
            try { $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($sync.gantryIp), $port) } catch { $ep = $null }
        }
        if ($null -eq $udp) { try { $udp = New-Object System.Net.Sockets.UdpClient } catch { $udp = $null } }
        $now = [datetime]::UtcNow
        # Take AND send under the queue lock: Clear-FeederQueue takes the same lock to halt, so a
        # frame taken here is on the wire before its off frame, and none is taken after it.
        [System.Threading.Monitor]::Enter($sync.queue.SyncRoot)
        try {
            if (-not $sync.halt) {
                $due = @()
                for ($i = $sync.queue.Count - 1; $i -ge 0; $i--) {
                    $e = $sync.queue[$i]
                    # A stroke's last "k" waits for its "q" to have gone, and then for the interval.
                    $ready = $e.due -le $now
                    if ($ready -and $e.last -and $null -ne $e.stroke) {
                        $ready = $null -ne $e.stroke.qAt -and $now -ge $e.stroke.qAt.AddMilliseconds($e.stroke.gap)
                    }
                    if ($ready) {
                        $due += ,$e
                        $sync.queue.RemoveAt($i)
                    }
                }
                # Oldest first, by a plain insertion sort over these few: a Sort-Object pipeline
                # costs milliseconds, and a stop waits for this lock.
                for ($a = 1; $a -lt $due.Count; $a++) {
                    $x = $due[$a]; $b = $a - 1
                    while ($b -ge 0 -and $due[$b].due -gt $x.due) { $due[$b + 1] = $due[$b]; $b-- }
                    $due[$b + 1] = $x
                }
                for ($j = 0; $j -lt $due.Count; $j++) {
                    $f = $due[$j]
                    $sent = $false
                    try {
                        if ($null -eq $ep) { throw "the gantry board's address does not parse" }
                        $bytes = [System.Text.Encoding]::ASCII.GetBytes($f.cmd)
                        [void]$udp.Send($bytes, $bytes.Length, $ep)
                        $sent = $true
                    } catch {
                        # A frame that did not go out is counted for the journal and nothing
                        # else: the worker carries on exactly as before. Inside its own try, so
                        # counting can never end this loop.
                        try { $sync.sendErrors[[int]$f.feeder] = [long]$sync.sendErrors[[int]$f.feeder] + 1 } catch { }
                    }
                    if (-not $sent) {
                        # The socket is not trusted again. A new one at once, here, so the next
                        # frame (perhaps a stroke's last "k") does not fail with it: the only
                        # socket made under the lock, and only after a send that failed. The frame
                        # that failed is not sent again.
                        try { if ($null -ne $udp) { $udp.Close() } } catch { }
                        $udp = $null
                        try { $udp = New-Object System.Net.Sockets.UdpClient } catch { $udp = $null }
                    }
                    if ($null -eq $f.stroke) { continue }
                    if (-not $sent) { $f.stroke.failed = $true }
                    if (-not $f.last) { $f.stroke.qAt = [datetime]::UtcNow; continue }
                    # The stroke's final "k": it is at rest from now, if every frame of it left and
                    # no later frame for the same feeder is waiting (a second stroke queued on top).
                    if ($f.stroke.failed -or $null -eq $sync.restAt) { continue }
                    $more = $false
                    for ($m = $j + 1; $m -lt $due.Count; $m++) { if ($due[$m].feeder -eq $f.feeder) { $more = $true } }
                    foreach ($e in $sync.queue) { if ($e.feeder -eq $f.feeder) { $more = $true } }
                    if (-not $more) { $sync.restAt[[int]$f.feeder] = [datetime]::UtcNow.Ticks }
                }
            }
        } finally { [System.Threading.Monitor]::Exit($sync.queue.SyncRoot) }
        Start-Sleep -Milliseconds 4
    }
    try { if ($null -ne $udp) { $udp.Close() } } catch { }
}

$feederRunspace = [runspacefactory]::CreateRunspace()
$feederRunspace.Open()
$feederShell = [powershell]::Create()
$feederShell.Runspace = $feederRunspace
[void]$feederShell.AddScript($feederWorker).AddArgument($feederSync)
[void]$feederShell.BeginInvoke()

# The journal worker reads the feeder worker's send errors from here (journal plan step 6).
if ($null -ne $journalSync) { $journalSync.feeder = $feederSync }

# Queue one pneumatic stroke. The first frame goes out on this thread so the response the
# operator gets is not ahead of the machine; the other two are timestamped and left to the
# worker. Returns immediately - the caller is free to command a move in the same breath.
# Returns $true once the stroke is queued, and $false, having sent and queued nothing, while
# the feeders are halted by a stop (until the next arm). The halt is read under the queue lock,
# with the first frame sent under it too, so no stroke can start after Clear-FeederQueue's.
# Also $false, with nothing queued, when the first frame could not be sent (production-cycle
# plan step 4): the stroke goes no further, so its "q" can never follow a rest frame this PC
# failed to send, and /api/feeder/advance can say the command was not delivered without a
# stroke still running behind that answer. Until then the stroke was queued all the same.
function Add-FeederStroke([int]$fd, [int]$intervalMs) {
    $off = "01" + $fd + "k"
    $on  = "01" + $fd + "q"
    $firstSent = $false
    [System.Threading.Monitor]::Enter($feederSync.queue.SyncRoot)
    try {
        if ($feederSync.halt) { return $false }
        $firstSent = Send-Gantry-Udp $off
        $t0 = [datetime]::UtcNow
        # Unfinished from now: Test-FeederAtRest answers $null until the worker's last "k".
        if ($null -ne $feederSync.restAt) { $feederSync.restAt.Remove($fd) }
        if ($firstSent) {
            $stroke = [pscustomobject]@{ gap = $intervalMs; qAt = $null; failed = $false }
            [void]$feederSync.queue.Add([pscustomobject]@{ due = $t0.AddMilliseconds($intervalMs);       cmd = $on;  feeder = $fd; stroke = $stroke; last = $false })
            [void]$feederSync.queue.Add([pscustomobject]@{ due = $t0.AddMilliseconds(2 * $intervalMs);   cmd = $off; feeder = $fd; stroke = $stroke; last = $true })
        }
    } finally { [System.Threading.Monitor]::Exit($feederSync.queue.SyncRoot) }
    # Counted for the journal: a stroke COMMANDED, never one seen to advance the tape (the
    # gantry board acknowledges nothing), and the first frame when it could not be sent, which
    # leaves no stroke to count; the worker counts the other two.
    if (-not $firstSent) {
        Add-JournalCount ("feeder:" + $fd) "send_errors"
        return $false
    }
    Add-JournalCount ("feeder:" + $fd) "strokes_cmd"
    return $true
}

# Halt the feeders, drop every queued frame and de-energise each feeder that had one. Returns
# the feeder numbers affected. The halt, the list and the clearing happen under the queue lock
# the worker sends under, so by the time this holds the lock every frame the worker took has
# gone out, and it takes none after: its "01<n>q" can no longer follow the "01<n>k" sent here.
# The halt holds until Invoke-Arm.
# WARNING Dropping the queue alone is not enough: a cancelled stroke may already have had its
# "01<n>q" sent, so the "off" frame goes out unconditionally for every feeder that appears in
# the queue. Like every frame to the gantry board it is unacknowledged: it LEFT this PC.
# $failed, when given (a list), receives each feeder whose off frame this PC could not send, for
# the stop core's record (production-cycle plan step 5). Nothing else changes with it.
function Clear-FeederQueue($failed = $null) {
    $feeders = @()
    if ($null -eq $feederSync -or $null -eq $feederSync.queue) { return $feeders }
    [System.Threading.Monitor]::Enter($feederSync.queue.SyncRoot)
    try {
        $feederSync.halt = $true
        foreach ($e in $feederSync.queue) { if ($feeders -notcontains $e.feeder) { $feeders += $e.feeder } }
        $feederSync.queue.Clear()
    } finally { [System.Threading.Monitor]::Exit($feederSync.queue.SyncRoot) }
    # A rest frame whose send fails is sent once more, through the new socket the failure left
    # (production-cycle plan step 4): it is idempotent, and a stop must not lose it to a kept
    # socket gone bad. A stroke's own frames are never sent twice.
    foreach ($fd in $feeders) {
        $rest = "01" + $fd + "k"
        $sent = [bool](Send-Gantry-Udp $rest)
        if (-not $sent) { $sent = [bool](Send-Gantry-Udp $rest) }
        if (-not $sent -and $null -ne $failed) { [void]$failed.Add($fd) }
    }
    return $feeders
}

# How long feeder $fd has been at rest, in ms: the time since its last stroke's final
# "01<n>k" left this PC. $null while a stroke is queued or under way, after a stroke a stop cut
# short or one with a frame that could not be sent, and for a feeder not stroked since the
# server started. A FACT about this PC's socket only: the board acknowledges nothing, and the
# tape's settle time after that frame is not measured on this machine, so a caller that needs
# the tape still adds a settle time of its own.
function Test-FeederAtRest([int]$fd) {
    if ($null -eq $feederSync -or $null -eq $feederSync.restAt) { return $null }
    $at = $feederSync.restAt[$fd]
    if ($null -eq $at) { return $null }
    return ([datetime]::UtcNow.Ticks - [long]$at) / [double][TimeSpan]::TicksPerMillisecond
}

# ⚠⚠ SAFETY RESIDUALS (CLAUDE.md "Non-negotiable", docs/SAFETY-RESIDUALS.md):
#   single-channel safety wiring, no external device monitoring, no guard interlock,
#   and the E-stop needs a person - nothing stops this machine automatically except
#   software that may itself have failed. Racking (Y1 vs Y2) is NOT detected by anything.
#   Homing (since 2026-10-18, home sensors on ZMC IN0/IN1): Reset runs a real homing cycle
#   once the on-machine sensor check has proven both inputs; until then the only datum is a
#   hand-pushed corner reference. Homing does NOT square the gantry, and no controller or
#   drive enforces a travel limit - the reed limits on IN2/IN3 are read by nothing.
#   This server talks to three controllers over three links; there is no known stop
#   command for the head board, so a software stop cannot reach the Z lifts / rotations.

# One gantry axis's speed, acceleration, deceleration and S-curve, from $motionCfg (axis 0 = X,
# 1 = Y1, 2 = Y2, which follows Y1 while linked). $capMmS lowers the speed for a move that has
# its own ceiling. Leaves BASE on that axis, so the MOVE that follows goes to it. At level 1
# these are exactly the figures every move used before 2026-10-18. FASTDEC (RAPIDSTOP) never
# drops below what arming set before: X 6000, Y 4000 mm/s^2.
function Set-GantryProfile([int]$axis, [double]$capMmS = 0) {
    $isX = ($axis -eq 0)
    $ppm = $(if ($isX) { $cal.pulses_per_mm_x } else { $cal.pulses_per_mm_y })
    $v = $(if ($isX) { $motionCfg.x_speed } else { $motionCfg.y_speed })
    if ($capMmS -gt 0) { $v = [Math]::Min($v, $capMmS) }
    $acc = $(if ($isX) { $motionCfg.x_accel } else { $motionCfg.y_accel })
    $dec = $(if ($isX) { $motionCfg.x_decel } else { $motionCfg.y_decel })
    $sp = [long][Math]::Min($motionLimits.max_pps, [Math]::Round($v * $ppm))
    $ac = [long][Math]::Round($acc * $ppm)
    $dc = [long][Math]::Round($dec * $ppm)
    $fd = [long][Math]::Max(1.5 * $dc, $(if ($isX) { 6000 } else { 4000 }) * $ppm)
    Set-AxisParams $axis ([ordered]@{ SPEED = $sp; ACCEL = $ac; DECEL = $dc; FASTDEC = $fd; SRAMP = [int]$motionCfg.sramp_ms })
}

# Y2 follows Y1 through CONNECT, but RAPIDSTOP ends that link (see Lock-Gantry) and each side
# then brakes on its OWN parameters. So Y1 and Y2 carry the same SPEED, ACCEL, DECEL, FASTDEC and
# SRAMP at every moment: a write to Y1 goes to Y2 first, and BASE is left on Y1 for the MOVE that
# follows. Until 2026-10-18 a speed-level change rewrote Y1 alone, and a stop at level 5 would
# have braked Y1 at 13,500 mm/s^2 and Y2 at 4,000 - about 88 mm of commanded racking from
# 1000 mm/s (docs/SAFETY-RESIDUALS.md, 2026-10-18). ⚠ How CONNECT behaves under RAPIDSTOP on
# this ZMC is unmeasured, and nothing detects racking.
# Production-cycle plan step 12 (review of 2026-10-21): every write is still sent, as before, except the parameters after a
# refused BASE (below), and the first write the ZMC refused, or that got no return code, is kept in $script:axisWriteRefusal.
# The caller that moves an axis
# (Set-GantryProfileChecked, Set-GantryBaseChecked) reads it and refuses the move. It is kept in a variable and not
# returned, because the homing sequence calls this as a statement, and its pipeline must not change.
# ⚠ UNVERIFIED on this controller: that an ordinary BASE or parameter write answers 0. A refused write refuses the move
# (nothing is sent by that refusal). A FASTDEC or DECEL write that failed leaves the stop's braking at its old value.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of
# 106r on a Z lift is unproven.
function Set-AxisParams([int]$axis, [System.Collections.Specialized.OrderedDictionary]$p) {
    $targets = $(if ($axis -eq 1) { @(2, 1) } else { @($axis) })
    foreach ($t in $targets) {
        Zmc-Exec "BASE($t)" | Out-Null
        $baseRefused = ($null -eq $script:zmcLastRc -or [int]$script:zmcLastRc -ne 0)
        Note-ZmcWrite ("BASE($t)")
        # After a refused BASE the controller has not selected this axis, so a parameter written now would land on whichever
        # axis it had selected. None is written, and the caller refuses the move (review of 2026-10-21).
        if ($baseRefused) { return }
        foreach ($k in $p.Keys) {
            Zmc-Exec ($k + "=" + $p[$k]) | Out-Null
            Note-ZmcWrite ($k + "=" + $p[$k])
        }
    }
}

# Keeps the first refusal of a ZMC write in $script:axisWriteRefusal: a non-zero return code, or none at all (the call threw,
# or the controller is not connected). Reads $script:zmcLastRc, which Zmc-Exec set for the call just made. Emits nothing.
function Note-ZmcWrite([string]$cmd) {
    if ($null -ne $script:axisWriteRefusal) { return }
    $rc = $script:zmcLastRc
    if ($null -eq $rc) { $script:axisWriteRefusal = ("ZMC not answering: " + $cmd + " got no return code"); return }
    if ([int]$rc -ne 0) { $script:axisWriteRefusal = ("ZMC refused " + $cmd + " (rc " + [int]$rc + ")") }
}

# Set-GantryProfile for a move that is about to be sent (production-cycle plan step 12). Returns $null when every write the
# ZMC answered was accepted, else the refusal: no MOVE may follow it. Nothing moves in this call. The profile writes are all
# made before the first MOVE of a move, so a refusal here sends no MOVE and records no target.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift
# is unproven.
function Set-GantryProfileChecked([int]$axis, [double]$capMmS = 0) {
    $script:axisWriteRefusal = $null
    Set-GantryProfile $axis $capMmS
    $why = $script:axisWriteRefusal
    $script:axisWriteRefusal = $null
    if ($null -eq $why) { return $null }
    $name = $(if ($axis -eq 0) { "X" } else { "Y" })
    return (New-ActuatorRefusal ("The " + $name + " profile was not written: " + $why + ". No MOVE was sent, and no target was recorded."))
}

# BASE(axis) for the Y MOVE that follows the X MOVE (Start-GantryMoveTo). Returns $null when the ZMC accepted it, else the
# reason as text. Nothing moves in this call.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift
# is unproven.
function Set-GantryBaseChecked([int]$axis) {
    $script:axisWriteRefusal = $null
    $cmd = "BASE(" + $axis + ")"
    Zmc-Exec $cmd | Out-Null
    Note-ZmcWrite $cmd
    $why = $script:axisWriteRefusal
    $script:axisWriteRefusal = $null
    return $why
}

# Gantry drive configuration. Applied ONLY when the operator arms (never at startup).
# The Y2 follow ratio must be confirmed on the machine (docs/HARDWARE-FINDINGS.md §3f:
# hand-turn test with couplings open) and recorded in machine-state.json as
#   "gantry": { "y2_connect_ratio": -1, "y2_direction_verified": true }
# Until then arming is refused.
# End / limit sensors are on the ZMC itself (IN0..IN3), not the gantry or head UDP boards.
# Documented map, HARDWARE-FINDINGS.md section 17.8f (owner "decide now", 2026-10-18) and
# machine-state.json homing.x_datum_in / y1_datum_in / x_limit_in / y_limit_in:
#   IN0 X home optical, far RIGHT
#   IN1 Y home optical, far REAR
#   IN2 X reed limit, far LEFT
#   IN3 Y reed limit, far FRONT
# Axis signs (calibration.x_sign = -1): operator right / X+ is negative DPOS(0), so the
# right-hand sensor is REV_IN on axis 0 and the left-hand sensor is FWD_IN. Operator front
# is positive DPOS(1), so the front reed is FWD_IN on Y and the rear home is REV_IN.
# Y2 (axis 2) gets the same Y assignment so a front or back hit still stops that side if
# CONNECT drops. DATUM_IN is left at -1: Reset Home is the software MOVE search, not DATUM().
# ZMotion treats FWD_IN/REV_IN as active when the (possibly inverted) input is OFF. The
# fitted sensors go ON when blocked, so INVERT_IN(n, ON) is required or a clear travel
# path looks like both limits and AXISSTATUS 48 blocks the axis (found 2026-10-18).
$script:endSensorInvert = $null
$script:endStopsApplied = $false
$script:endStopsNote = ""
$script:endStopsLive = $null

function Get-EndSensorInputNumbers {
    $nums = @()
    foreach ($n in @($homingCfg.x_datum_in, $homingCfg.y1_datum_in, $homingCfg.x_limit_in, $homingCfg.y_limit_in)) {
        if ($null -ne $n -and [int]$n -ge 0) { $nums += [int]$n }
    }
    if ($nums.Count -eq 0) { return @() }
    return @($nums | Select-Object -Unique)
}

function Apply-EndSensorInvert([string]$state) {
    foreach ($n in (Get-EndSensorInputNumbers)) {
        Zmc-Exec ("INVERT_IN(" + $n + "," + $state + ")") | Out-Null
    }
    $script:endSensorInvert = $state
}

function Read-ZmcInputAsRaw([int]$n) {
    # Return the physical input as the controller would with invert off: -1 (or any
    # non-zero) = ON, 0 = OFF. Does not change INVERT_IN, so hardware FWD_IN/REV_IN
    # polarity stays put during a home search or a status poll.
    $v = Zmc-Exec ("?IN(" + $n + ")")
    if (-not ($v -match '^-?\d+$')) { return $v }
    if ($script:endSensorInvert -eq "ON") {
        if ([int]$v -eq 0) { return -1 } else { return 0 }
    }
    return [int]$v
}

function Get-EndStopsStatus {
    return [ordered]@{
        controller = "ZMotion ZMC303X"
        ip = $ZmcIp
        source = "HARDWARE-FINDINGS.md section 17.8f; machine-state.json homing inputs. Sensors are on the ZMC, not the gantry or head UDP boards."
        applied = [bool]$script:endStopsApplied
        invert = $script:endSensorInvert
        datum_in = -1
        map = [ordered]@{
            x_right_home = [ordered]@{ input = $homingCfg.x_datum_in; role = "REV_IN axis 0 (operator right, negative DPOS)" }
            x_left_limit = [ordered]@{ input = $homingCfg.x_limit_in; role = "FWD_IN axis 0 (operator left, positive DPOS)" }
            y_rear_home  = [ordered]@{ input = $homingCfg.y1_datum_in; role = "REV_IN axes 1 and 2 (operator rear, negative DPOS)" }
            y_front_limit = [ordered]@{ input = $homingCfg.y_limit_in; role = "FWD_IN axes 1 and 2 (operator front, positive DPOS)" }
        }
        note = $script:endStopsNote
        live = $script:endStopsLive
    }
}

function Update-EndStopsLive {
    # Read-only: inputs, FWD_IN/REV_IN, AXISSTATUS, Y2 link. No motion, no WDOG, no ARM.
    $live = [ordered]@{
        readable = $false
        in = $null
        axisstatus = $null
        fwd_in = $null
        rev_in = $null
        datum_in = $null
        invert = $script:endSensorInvert
        link_axis_2 = $null
        active_limits = @()
        note = ""
    }
    $script:endStopsLive = $live
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) {
        $live.note = "ZMC not connected; live end-stop registers were not read."
        return $live
    }
    $ins = [ordered]@{}
    foreach ($n in 0, 1, 2, 3) {
        $v = Read-ZmcInputAsRaw $n
        if ("$v" -match '^-?\d+$') { $ins["in_$n"] = [int]$v } else { $ins["in_$n"] = $v }
    }
    $live.in = $ins
    $stMap = [ordered]@{}; $fwd = [ordered]@{}; $rev = [ordered]@{}; $dat = [ordered]@{}
    $active = @()
    foreach ($ax in 0, 1, 2) {
        $stv = Zmc-Exec ("?AXISSTATUS(" + $ax + ")")
        $stMap["axis_$ax"] = $stv
        $fv = Zmc-Exec ("?FWD_IN(" + $ax + ")")
        $rv = Zmc-Exec ("?REV_IN(" + $ax + ")")
        $dv = Zmc-Exec ("?DATUM_IN(" + $ax + ")")
        if (-not ($fv -match '^-?\d+$')) { Zmc-Exec ("BASE(" + $ax + ")") | Out-Null; $fv = Zmc-Exec "?FWD_IN"; $rv = Zmc-Exec "?REV_IN"; $dv = Zmc-Exec "?DATUM_IN" }
        $fwd["axis_$ax"] = $fv
        $rev["axis_$ax"] = $rv
        $dat["axis_$ax"] = $dv
        if ($stv -match '^\d+$') {
            $n = [int]$stv
            if (($n -band 16) -ne 0) { $active += ("axis " + $ax + " forward hardware limit") }
            if (($n -band 32) -ne 0) { $active += ("axis " + $ax + " reverse hardware limit") }
        }
    }
    $live.axisstatus = $stMap
    $live.fwd_in = $fwd
    $live.rev_in = $rev
    $live.datum_in = $dat
    $live.link_axis_2 = Zmc-Exec "?LINK_AXIS(2)"
    $live.active_limits = $active
    $live.readable = $true
    if ($active.Count -gt 0) {
        $live.note = "Directional hardware limit active: " + ($active -join "; ") + ". That direction is stopped on the ZMC; the opposite direction (and Reset Home off that end) is still allowed. This does not disarm the machine."
    } else {
        $live.note = "No hardware end-stop bit is active on axes 0/1/2."
    }
    $script:endStopsLive = $live
    return $live
}

function Apply-GantryEndStops {
    # Writes FWD_IN / REV_IN / INVERT_IN on the ZMC. Does not set WDOG, does not ARM,
    # and does not move. DATUM_IN stays -1.
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) {
        $script:endStopsApplied = $false
        $script:endStopsNote = "ZMC not connected; end stops were not written to the controller."
        return $false
    }
    $xFwd = $homingCfg.x_limit_in
    $xRev = $homingCfg.x_datum_in
    $yFwd = $homingCfg.y_limit_in
    $yRev = $homingCfg.y1_datum_in
    if ($null -eq $xFwd -or $null -eq $xRev -or $null -eq $yFwd -or $null -eq $yRev) {
        $script:endStopsApplied = $false
        $script:endStopsNote = "A homing input is missing; FWD_IN/REV_IN were not assigned."
        return $false
    }
    Apply-EndSensorInvert "ON"
    Zmc-Exec "BASE(0)" | Out-Null
    Zmc-Exec ("FWD_IN=" + [int]$xFwd) | Out-Null
    Zmc-Exec ("REV_IN=" + [int]$xRev) | Out-Null
    Zmc-Exec "DATUM_IN=-1" | Out-Null
    foreach ($ax in 1, 2) {
        Zmc-Exec ("BASE(" + $ax + ")") | Out-Null
        Zmc-Exec ("FWD_IN=" + [int]$yFwd) | Out-Null
        Zmc-Exec ("REV_IN=" + [int]$yRev) | Out-Null
        Zmc-Exec "DATUM_IN=-1" | Out-Null
    }
    $blocked = @()
    foreach ($ax in 0, 1, 2) {
        $st = Zmc-Exec ("?AXISSTATUS(" + $ax + ")")
        if ($st -match '^\d+$' -and (([int]$st -band 48) -eq 48)) { $blocked += $ax }
    }
    $script:endStopsApplied = $true
    if ($blocked.Count -gt 0) {
        # Leave the assignment in place: clearing it is what used to leave the gantry
        # unprotected. AXISSTATUS 48 means that axis will not move in either direction
        # until the inputs read clear or the map is corrected.
        $script:endStopsNote = "FWD_IN/REV_IN assigned with INVERT_IN ON (IN0 right/X REV, IN2 left/X FWD, IN1 rear/Y REV, IN3 front/Y FWD; DATUM_IN=-1). AXISSTATUS reports both hardware limits already active on axis " + ($blocked -join ",") + " - that axis is blocked in both directions until those inputs read clear. Invert was not flipped off (that is the 2026-10-18 false trigger)."
        Write-Output $script:endStopsNote
        return $true
    }
    $script:endStopsNote = "FWD_IN/REV_IN assigned with INVERT_IN ON: IN0 right/X REV, IN2 left/X FWD, IN1 rear/Y REV, IN3 front/Y FWD; DATUM_IN=-1. A trip on those inputs stops that axis immediately on the ZMC."
    return $true
}

function Enable-Drives {
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
        Write-Output "Operator arm: configuring axes 0/1/2 and enabling drives..."
        # Stop whatever program the controller is running in task 0 so it cannot move axes
        # behind this server's back.
        Zmc-Exec "STOPTASK 0"

        # MAIN.BAS (another machine's program, autorun at every ZMC boot) used to map limit
        # and origin inputs onto these home/limit sensors: found 2026-10-18 FWD_IN(0)=REV_IN(0)=0
        # and FWD_IN(1)=2, which raised AXISSTATUS 48 and blocked X. Those assignments are
        # no longer cleared. After STOPTASK 0, the documented IN0-IN3 map is applied with
        # INVERT_IN ON so a trip stops that axis immediately on the ZMC (Apply-GantryEndStops).
        # DATUM_IN stays -1: Reset Home is the software search, not DATUM().
        [void](Apply-GantryEndStops)

        # The controller's own pulse ceiling: a SPEED above MAX_SPEED is clipped by the ZMC
        # (AXISSTATUS 4096), so a faster level would quietly not be faster.
        $mx = Zmc-Exec "?MAX_SPEED(0)"
        if ($mx -match '^\d+(\.\d+)?$' -and [double]$mx -gt 0) {
            $motionLimits.controller_max_speed = [double]$mx
            $motionLimits.max_pps = [long][Math]::Min(500000, [double]$mx)
        }

        Zmc-Exec "BASE(1)"
        Zmc-Exec "CANCEL(2)"
        Zmc-Exec ("ATYPE=" + $(if ($gantryCfg.y_encoders_wired) { 4 } else { 1 }))
        Zmc-Exec "UNITS=1"
        Set-GantryProfile 1

        Zmc-Exec "BASE(2)"
        Zmc-Exec ("ATYPE=" + $(if ($gantryCfg.y_encoders_wired) { 4 } else { 1 }))
        Zmc-Exec "UNITS=1"
        Set-GantryProfile 2

        # Software gear link on the ZMC: axis 2 follows axis 1 at the verified ratio.
        # This is a controller-side follow, not a hardware lock, and it does not detect racking.
        # AXIS_MODE back to 0 (an earlier version set 2 = "keep the link through alarms/limits").
        [void](Lock-Gantry)

        Zmc-Exec "BASE(0)"
        Zmc-Exec "CANCEL(2)"
        Zmc-Exec ("ATYPE=" + $(if ($gantryCfg.x_encoder_wired) { 4 } else { 1 }))
        Zmc-Exec "UNITS=1"
        Set-GantryProfile 0

        Zmc-Exec "WDOG=1"
        Write-Output ("Drives enabled. Axis 2 follows axis 1 at ratio " + $gantryCfg.y2_connect_ratio)
    }
}

# Keep Y2 linked to Y1 whenever the ZMC is connected, armed or not, so that nothing - this
# server, RTSys, a controller program - can move Y1 alone. Never enables the drives.
# Only with a verified ratio. Returns $true when the link is in place.
function Lock-Gantry {
    # y2_direction_verified is an operator record, not a hardware reading. Still attempt the
    # CONNECT so ARM and motion are not blocked on that flag. A link that does not actually
    # take is reported by LINK_AXIS(2) / y2_locked; this does not invent a Y2 connection.
    if (-not $controllerConnected) { return $false }
    if ((Zmc-Exec "?LINK_AXIS(2)") -eq "1") { $machineState.lock_note = ""; return $true }
    # Never behind a program that is running on the controller (found 2026-10-16: MAIN.BAS in
    # task 0, with UNITS(1)=302.8181 and UNITS(2)=2000). Arming stops it and equalises UNITS.
    if ((Zmc-Exec "?*task") -match 'Task:0 Running') {
        $machineState.lock_note = "Y2 not locked: a program is running on the ZMC (task 0). Arming stops it and locks."
        return $false
    }
    # A ratio of -1 is only right if both axes count the same unit.
    $u1 = Zmc-Exec "?UNITS(1)"; $u2 = Zmc-Exec "?UNITS(2)"
    if ($u1 -ne $u2) {
        $machineState.lock_note = "Y2 not locked: UNITS(1)=$u1 and UNITS(2)=$u2 differ. Arming sets both to 1 and locks."
        return $false
    }
    # Not while Y1 is moving: a link taken mid-move would start Y2 from a different point.
    if ((Zmc-Exec "?IDLE(1)") -ne "-1") { return $false }
    Zmc-Exec "BASE(2)" | Out-Null
    Zmc-Exec "AXIS_MODE=0" | Out-Null
    Zmc-Exec "CLUTCH_RATE=1000000" | Out-Null
    Zmc-Exec ("CONNECT(" + $gantryCfg.y2_connect_ratio + ", 1)") | Out-Null
    # For the journal only: the four commands just sent, as sent, which a software stop lists
    # in its frames_sent (Disable-Drives empties this before it calls here).
    $script:journalRelinkSent = @("BASE(2)", "AXIS_MODE=0", "CLUTCH_RATE=1000000", ("CONNECT(" + $gantryCfg.y2_connect_ratio + ", 1)"))
    Start-Sleep -Milliseconds 100
    return ((Zmc-Exec "?LINK_AXIS(2)") -eq "1")
}

# Stop every axis on the ZMC and remove drive enable. RAPIDSTOP also ends the Y2 CONNECT,
# so the link is put back straight away (drives off, nothing moves).
# Production-cycle plan step 5: $rec, when given, is the stop core's record (Invoke-Stop), and
# RAPIDSTOP(2) and WDOG=0 are listed in it as each call returns; the relink's four commands are
# listed together once Lock-Gantry has returned, so they share the ms at which it finished. The
# relink is left out when WDOG=0 took 500 ms or more: that is a controller that does not answer,
# whose call runs to its 1000 ms timeout, and the relink's five reads would hold this thread
# about 5 s more for nothing (a dead ZMC's stop: about 2.3 s instead of 7.3 s).
# Sync-Hardware-State relinks Y2 on its next pass, as it always has after a stop that found the
# link gone.
# ⚠ Asked, never confirmed: no answer here says a drive switched off, and a ZMC that does not
# answer is still sent RAPIDSTOP(2) and WDOG=0, which it may never receive. The standing
# residuals: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; and no software stop is proven to reach the head board's Z lifts (the
# effect of 106r is unproven).
function Disable-Drives($rec = $null) {
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
        Zmc-Exec "RAPIDSTOP(2)" | Out-Null
        if ($null -ne $rec) { Add-StopFrame $rec "RAPIDSTOP(2)" $null }
        Start-Sleep -Milliseconds 300
        $wdogAt = $null
        try { $wdogAt = [double](Get-MonoMs) } catch { $wdogAt = $null }
        Zmc-Exec "WDOG=0" | Out-Null
        if ($null -ne $rec) { Add-StopFrame $rec "WDOG=0" $null }
        # For the journal only, after the stop: Lock-Gantry lists here the relink it sends.
        $script:journalRelinkSent = @()
        $slow = $false
        if ($null -ne $wdogAt) { try { $slow = (([double](Get-MonoMs) - $wdogAt) -ge 500) } catch { $slow = $false } }
        if ($slow) {
            if ($null -ne $rec) { $rec.relink_skipped = $true }
        } else {
            [void](Lock-Gantry)
            if ($null -ne $rec) { foreach ($f in @($script:journalRelinkSent)) { if ($f) { Add-StopFrame $rec ([string]$f) $null } } }
        }
    }
}

# The pause between two of the start's 80 feeder rest frames (gantry.feeder_rest_gap_ms), as whole
# milliseconds: the number given, rounded and clamped to 0..100. Anything that is not a finite number (a
# null, a bool, a string that does not parse, NaN, an infinity) gives the default, 50. Pure: no I/O.
function Get-FeederRestGapMs($value) {
    $default = 50
    if ($null -eq $value -or $value -is [bool]) { return $default }
    $d = 0.0
    if (-not [double]::TryParse([string]$value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $default }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $default }
    return [int][Math]::Round([Math]::Min(100.0, [Math]::Max(0.0, $d)))
}

# Server start sends the stop and rest frames (production-cycle plan step 11, the owner's default:
# RAPIDSTOP, WDOG=0 and every feeder to rest). It is called once, from the top level, after the
# first connection attempt and before Sync-Hardware-State and the listener, so the server's own
# start-up follows them:
#   1. only while the ZMC is connected: ?WDOG, read as found, then RAPIDSTOP(2), 300 ms, WDOG=0. The
#      order and the wait are the stop core's (Disable-Drives), but not its Y2 relink: this block never
#      relinks, and Sync-Hardware-State relinks Y2 on this same start when the gantry is off and the link
#      is down, as it does at any sync. Until now WDOG=0 was sent only by Disable-Drives (Enable-Drives
#      sends WDOG=1). So a server killed while its drives were enabled could leave them enabled behind a
#      new server that starts DISARMED, unless nothing else cleared WDOG. That is the reasoning for this
#      block; it was not measured on the machine. The ?WDOG is read before anything here clears WDOG, so
#      it is the state as found, and server.start records it.
#   2. always, to the gantry board and never to the ZMC: 01<n>k for n = 1..80, the rest frame of each
#      feeder, gantry.feeder_rest_gap_ms apart (50 ms by default; the owner's answer 2026-10-21 was "with
#      a gap", and 0 is the old back-to-back burst), each sent once more when its first send fails (the
#      rule Clear-FeederQueue follows, since the frame is idempotent). "k" is ASSUMED to be the rest
#      state whichever letter energises a solenoid: it is the first and last frame of the vendor's
#      stroke k, q, k (docs/udp-protocol.md 10.21), and the owner's stroke video has not been checked. If it shows otherwise, every start
#      energises all 80 feeders and every rest frame here is wrong together. A feeder that was never
#      energised is assumed to take "k" as a no-op; that is not measured here.
# The one extra connection attempt before this block, when the ZMC is not connected (Try-ConnectZmc
# -NoRelink, at most one every 10 s), may add a ping of up to 300 ms and a ZMC_OpenEth call.
# NOT sent, on purpose: the vacuum (00<n>q and 00<n>k, 10188q and 10188k, the blow pairs) and the
# head board's 106r. The owner's default leaves the vacuum alone, because a dropped part is worse
# than a held one. Nothing here reads a head or a pump back.
# NOT done, on purpose: this block does not read or stop a program the ZMC runs in task 0. The vendor's
# MAIN.BAS runs there from every boot, so task 0 running is the normal state before arming. Whether
# RAPIDSTOP(2) stops such a program is not measured here, and the code elsewhere says it does not
# (Sync-Hardware-State's restart branch: "neither stops its program (arming does)"). This block must not
# be read as stopping a program in task 0, and one there may still command motion.
# WARNING Neither frame is acknowledged. The ZMC answers its commands; the vendor boards acknowledge
# nothing, so feeders_rested counts the frames that LEFT this PC, not frames a board received.
# wdog_cleared is WDOG=0's own return code from the ZMC, 0 or not. Whether RAPIDSTOP(2) halts a move
# the ZMC was already running is not measured here, and no answer here says that a drive switched off.
# The result is kept in $script:startRest, which server.start records as wdog_at_start (the as-found
# read), wdog_cleared and feeders_rested. Nothing is written to the pipeline: whatever a function prints
# there is part of its return. Start-up delay: a connected block takes up to about 3.3 s when the ZMC
# answers none of its three calls (1000 ms each, and the 300 ms wait between two of them), plus 79 pauses
# between the feeder frames (nominal: about 4 s at the default 50 ms, at least 7.9 s at the 100 ms
# ceiling, since Start-Sleep never returns early), and no HTTP request, the STOP door included, is
# served until it returns. Launch-SMT-Studio.ps1 waits 40 s for the server to answer.
# ⚠ This is not a safety function, and the standing residuals are unchanged: the E-stop is
# single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces
# a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
function Invoke-StartRestState {
    $rest = @{ connected = $false; wdog_as_found = ""; rapidstop_rc = $null; wdog_rc = $null; wdog_cleared = $false; feeders_rested = 0; feeders_failed = 0; feeder_gap_ms = 0 }
    $script:startRest = $rest
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
        $rest.connected = $true
        $rest.wdog_as_found = [string](Zmc-Exec "?WDOG")
        [void](Zmc-Exec "RAPIDSTOP(2)")
        $rest.rapidstop_rc = $script:zmcLastRc
        Start-Sleep -Milliseconds 300
        [void](Zmc-Exec "WDOG=0")
        $rest.wdog_rc = $script:zmcLastRc
        $rest.wdog_cleared = ($script:zmcLastRc -eq 0)
        # Put the documented ZMC end stops and invert in place while remaining DISARMED.
        # Does not set WDOG=1, does not ARM, and does not move. If vendor Task 0 is still
        # running it may overwrite these; ARM (STOPTASK 0 then Enable-Drives) reapplies them.
        [void](Apply-GantryEndStops)
    }
    # The 80 feeders, one frame every gantry.feeder_rest_gap_ms (the owner, 2026-10-21: "with a gap"; a
    # stop's own rest frames, which Clear-FeederQueue sends, are never delayed). Whether the gantry
    # board takes 80 datagrams in one burst is not measured here: the bursts docs/udp-protocol.md
    # records from the vendor are of twelve. The vendor's own spacing between the frames of one feeder's
    # stroke is that feeder's interval (50 ms on 63 of the factory file's 64 lanes, 100 ms on one), and
    # between other frames to one board it pauses 5 to 58 ms. The gap is not measured either, so a rest
    # frame the board drops is still not seen, and no pause is taken after the last frame. A frame whose first send fails is sent once
    # more: the failure has closed the board's socket, so the second try goes out through a new one, and
    # the frame is idempotent (the rule Clear-FeederQueue follows for a stop's rest frames).
    $gap = Get-FeederRestGapMs $gantryCfg.feeder_rest_gap_ms
    $rest.feeder_gap_ms = $gap
    for ($n = 1; $n -le 80; $n++) {
        $frame = "01" + $n + "k"
        $sent = [bool](Send-Gantry-Udp $frame)
        if (-not $sent) { $sent = [bool](Send-Gantry-Udp $frame) }
        if ($sent) { $rest.feeders_rested = $rest.feeders_rested + 1 } else { $rest.feeders_failed = $rest.feeders_failed + 1 }
        if ($gap -gt 0 -and $n -lt 80) { Start-Sleep -Milliseconds $gap }
    }
}

# Arm: head, feeders and conveyor are authorised, and the gantry drives are enabled when
# the ZMC and the verified Y2 ratio allow it. Shared by the ARM button and by Reset, which
# arms first when it has to (owner, 2026-10-18: one button). What happened to the gantry is
# left in $script:armGantryMsg; $machineState.gantry_enabled says whether it is live.
function Invoke-Arm {
    # Arming is what releases the feeders a stop halted (Clear-FeederQueue): the operator's
    # authorisation, never something a stop or a timer undoes on its own.
    if ($null -ne $feederSync) { $feederSync.halt = $false }
    # The second stop door's halt lasts as long as the feeders' does: until the operator arms (plan step 10).
    if ($null -ne $script:stopSync) { $script:stopSync.halt = $false }
    $machineState.armed = $true
    $machineState.armed_by = "Operator at machine"
    if (-not $controllerConnected) {
        $script:armGantryMsg = "Gantry NOT enabled: ZMC not connected."
    } else {
        # Enable-Drives sends STOPTASK 0 (stops the vendor MAIN.BAS) and attempts CONNECT at the
        # configured ratio even when gantry.y2_direction_verified is still false. The verified flag
        # is not a hard block. If the link does not actually take, the drives are switched off again
        # so Y1 cannot run alone; y2_locked stays false.
        Enable-Drives
        Start-Sleep -Milliseconds 200
        if ((Zmc-Exec "?LINK_AXIS(2)") -ne "1") {
            # Second try: Enable-Drives already ran STOPTASK 0 and set UNITS=1, which is what
            # Lock-Gantry needs. A first CONNECT can miss if it raced the task stop.
            [void](Lock-Gantry)
            Start-Sleep -Milliseconds 100
        }
        if ((Zmc-Exec "?LINK_AXIS(2)") -ne "1") {
            # Not a stop cause, so not the stop core (production-cycle plan step 5): an arm whose
            # gantry half did not take. Only the drives this arm just enabled are switched off
            # again; the head, the feeders and the conveyor stay armed by design, and the page says
            # the gantry is not enabled. ⚠ Asked, not confirmed: nothing says the drives switched
            # off. The standing residuals: the E-stop
            # is single-channel and needs a person, and it is the only stop known to reach all
            # three controllers; there is no external device monitoring (EDM) and no guard
            # interlock; no controller or drive enforces a travel limit (the soft limits live only
            # in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
            # nothing, so a Z height is a belief; and no software stop is proven to reach the head
            # board's Z lifts (the effect of 106r is unproven).
            Disable-Drives
            $script:armGantryMsg = "Gantry NOT enabled: Y2 link did not take after CONNECT - drives disabled again."
        } else {
            $machineState.gantry_enabled = $true
            $script:armGantryMsg = "Gantry drives enabled."
            if (-not $gantryCfg.y2_direction_verified) {
                $script:armGantryMsg += " (Y2 follow ratio is in place at the configured ratio, but has not been marked verified.)"
            }
        }
    }
    $machineState.last = "ARMED - head, feeders and conveyor live. $script:armGantryMsg Hand on the E-stop: it is the only stop that reaches all three controllers."
    Write-Journal "arm" $script:armGantryMsg @{ gantry_enabled = [bool]$machineState.gantry_enabled; zmc_connected = [bool]$controllerConnected } "machine"
}

function Test-AxesIdle {
    if (-not $controllerConnected) { return $false }
    # Axis 2 is not checked: while it follows axis 1 its CONNECT is itself a running move.
    foreach ($ax in 0, 1) {
        if ((Zmc-Exec "?IDLE($ax)") -ne "-1") { return $false }
    }
    return $true
}

# Returns $true once both axes are idle, $false when the time runs out or a STOP from the second stop door
# (production-cycle plan step 10) was carried out here, which ends the wait within one poll. The standing
# residuals are those of the stop core (Invoke-Stop): the E-stop is single-channel and needs a person, and it is
# the only stop known to reach all three controllers; no EDM; no guard interlock; no controller-enforced travel
# limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Wait-AxesIdle([int]$timeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        if ($null -ne ${function:Invoke-SentinelStopIfRequested} -and (Invoke-SentinelStopIfRequested)) { return $false }
        if (Test-AxesIdle) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

# Drives are NOT enabled here. The controller's own program is left running until the operator arms.

# Machine Calibration & Safety Bounds (2 cm margins)
$cal = @{
    pulses_per_mm_x = 500.0
    # Wire sign of X: -1 = negative DPOS(0) is X+ (to the operator's right, standing in front
    # of the machine). Confirmed by the owner 2026-10-16 after a +1 trial moved the gantry the
    # wrong way.
    x_sign = -1
    pulses_per_mm_y = 500.0
    x_total_stroke_mm = 680.0
    y_total_stroke_mm = 520.0
    safety_margin_mm = 20.0
    x_min_safe_mm = 20.0
    x_max_safe_mm = 660.0
    y_min_safe_mm = 20.0
    y_max_safe_mm = 500.0
}

# Y2 follow ratio: unverified until the operator records it (see Enable-Drives).
$gantryCfg = @{
    y2_connect_ratio = -1
    y2_direction_verified = $false
    # Delta ASD-A2-L encoder outputs (OA/OB/OZ) wired to the ZMC303X DB15 EA/EB/EZ of Y1 and Y2
    # (HARDWARE-FINDINGS.md 16.2). Off until the wiring is done. When on, axes 1 and 2 run
    # ATYPE 4 (pulse/dir out + quadrature in) and MPOS is the drive's real position.
    # P1-44=128, P1-45=1 -> 10000 command pulses/rev; P1-46=2500 -> 10000 encoder counts/rev,
    # so DPOS and MPOS are in the same unit.
    y_encoders_wired = $false
    x_encoder_wired = $false
    # Limits, in mm. Following error = DPOS - MPOS on one axis. Racking = the two Y following
    # errors disagreeing (both sides lagging together is not racking; one side lagging is).
    following_error_limit_mm = 3.0
    racking_limit_mm = 0.5
    # What Sync-Hardware-State does when it finds the ZMC lost (production-cycle plan step 5,
    # 2026-10-19): its connection lost, not answering, or its own program running again, while
    # the machine is armed or the gantry enabled. The restart check runs while the datum is set,
    # or while armed with this flag true (2026-10-20; see Sync-Hardware-State). Arming without a ZMC
    # is allowed, so a machine armed with the gantry off whose connection is lost is disarmed at the
    # next sync (the owner's
    # decision, card of 2026-10-19 13:51, time zone not recorded, in force from 2026-10-20).
    # true: the full stop, Enter-SafeState with cause zmc_lost, zmc_not_answering or
    # zmc_restarted, so the feeders go to rest and halt, both vendor boards get their stop frames
    # and the machine is disarmed. false: what it did before, only this server's gantry_enabled
    # and datum flags cleared, armed left as it was and nothing sent.
    # true is a default taken for the owner, which he may change; it is not his decision yet
    # (production-cycle plan, owner decision 1). Only a JSON false in machine-state.json's
    # "gantry" section turns it off. ⚠ Neither value is known to reach a ZMC that is gone: a move
    # it was running goes on until it ends or until the E-stop. The standing residuals: the
    # E-stop is single-channel and needs a person, and it is the only stop known to reach all
    # three controllers; there is no external device monitoring (EDM) and no guard interlock; no
    # controller or drive enforces a travel limit (the soft limits live only in this host);
    # racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height
    # is a belief; and no software stop is proven to reach the head board's Z lifts (the effect
    # of 106r is unproven).
    zmc_lost_stops = $true
    # The pause, in milliseconds, between two of the 80 feeder rest frames a server start sends
    # (Invoke-StartRestState). The owner answered "with a gap" (2026-10-21) and named no figure. 50 is the
    # default taken for him: the vendor's own interval between the frames of one feeder's stroke (the
    # factory feeder file's interval column: 50 ms on 63 of its 64 lanes, 100 ms on one;
    # smt-migration/src/feeder.rs), which is neither measured on the gantry board nor proof of the
    # spacing the board needs between datagrams to different feeders. Clamped to 0..100 when loaded: 79
    # pauses of 100 ms hold the start, and so the STOP door, shut for at least 7.9 s. 0 is the old
    # back-to-back burst. Only the start block reads it: a stop's rest frames are never delayed. Read
    # once, when the server starts: edit machine-state.json with the server stopped.
    feeder_rest_gap_ms = 50
    # Park position, the code default: the owner's measured park, X 567.7 and Y 132.6 (2026-10-26). Reset stops on its sensor
    # point first (X 566.67, Y 135, from homing.x/y_stop_from_home_mm) and the page then sends /api/park to this park. A
    # machine-state.json park overrides this default when the file has one. The earlier 557.0 / 118.1 (read off this UI
    # 2026-10-16) is superseded by the owner's measurement and is no longer the code default.
    park_x_mm = 567.7
    park_y_mm = 132.6
    # Vision datum: a fixed round mark on the frame, seen by the top camera. mark_* is its
    # position in this machine's coordinates (taught once); cam_* is how the mark moves in
    # the top-camera preview (960x640 px) per +1 mm of gantry X and Y (measured by the UI).
    mark_x_mm = $null
    mark_y_mm = $null
    cam_xx = $null; cam_xy = $null; cam_yx = $null; cam_yy = $null
    # Same for the bottom (fixed) camera, measured with a nozzle tip over it.
    bcam_xx = $null; bcam_xy = $null; bcam_yx = $null; bcam_yy = $null
}

# ──────────────────────────────────────────────────────────────────────────────
# Homing: how the machine finds out where the gantry is after a power-on.
#
# ⚠⚠ WHY THIS EXISTS. The drives take a pulse train (PT mode) and the motors are
# 17-bit *incremental* encoders (HARDWARE-FINDINGS.md §10.3, §16.3). The only
# position anyone holds is the ZMC's own pulse count, and that count is zero at
# every power-on, wherever the gantry happens to be standing. Nothing in the chain
# remembers an absolute position across a power cycle.
#
# ⚠⚠ The machine's X / Y home and limit switches exist, but they are wired to the
# VENDOR GANTRY BOARD, not to the ZMC (HARDWARE-FINDINGS.md §12.3 item 3). The
# vendor's own XY-home button (`XY轴回零`) sent `101g` to that board and the board
# did the homing. Motion moved to the ZMC; the switches did not. So the ZMC has no
# home signal at all today, and `method = "none"` is the honest default.
#
# Three ways out, in the order they should be taken:
#   "switch" — land the existing X / Y home switches on the ZMC's inputs and set
#              x_datum_in / y1_datum_in here. Then /api/datum/home is a real homing
#              cycle: a search per axis, fast onto the switch and creeping off it.
#   "mark"   — no new wiring: the top camera recovers the datum from the fixed
#              reference mark, with no motion at all, whenever the mark is in view
#              (park over the mark at shutdown). /api/datum/recover-from-mark.
#   manual   — what the machine does today: push the gantry into the rear-right
#              corner by hand and press the corner reference.
#
# Nothing here is measured. Every value is a placeholder until it is set on the
# machine, which is why `method` starts at "none" and /api/datum/home refuses and
# names what is missing rather than guessing a direction.
#
# ⚠ The sensors themselves are on the machine (HARDWARE-FINDINGS.md 17.5, owner 2026-10-17):
# two AOMINGGS EE-SX672-WR slot photomicrosensors on the right-hand side - the upper one sees
# the head at the end of the beam (X), the lower one the end of the right rail (Y). One per
# axis, which is what a homing cycle needs. There is no second sensor at either opposite end
# and none on the left Y side, so nothing here can square the gantry or enforce a travel limit.
$homingCfg = @{
    method = "none"                  # "none" | "switch"
    # ZMC input numbers carrying the home switches (IN0..IN23). $null = not wired.
    # x_datum_in is the upper sensor (head at the end of the beam), y1_datum_in the lower
    # one (end of the right rail). Wiring: brown +24V, blue 0V with the ZMC's input common,
    # black to the input, pink (L) left open = dark-ON - and never to 0V.
    # 2026-10-17: the planned wiring, given to the owner off the controller manual -
    # upper sensor (head at the end of the beam) to IN10, lower sensor (end of the right
    # rail) to IN11, both on the board's IN8..IN15 block, blues on that block's two EGND
    # pins. ⚠ Not yet confirmed by an /api/io/inputs read on the machine, which is why
    # method stays "none" and /api/datum/home still refuses.
    # ⚠⚠ Changed 2026-10-18 from IN10/IN11 to IN0/IN1, before the wiring was made, at the
    # owner's "decide now, there is no time to come back and change it". IN0/IN1 are
    # ORDINARY inputs as well as the hardware position latch (锁存 A/B), so a home search on
    # them behaves exactly as it would on IN10/IN11 - today the two wirings are indistinguishable.
    # What putting the HOME switches there buys is that the latch option stays open without
    # a rewire, and a latch captures the axis position at the signal edge in hardware, which
    # is a better datum than a creep. ⚠ Nothing in this server uses the latch yet; this repo
    # holds one line about it (HARDWARE-FINDINGS.md §18.2). The choice is low-regret, not a
    # promise. See §17.8f.
    x_datum_in = 0
    y1_datum_in = 1
    # The two reed TRAVEL LIMITS (HARDWARE-FINDINGS.md §17.8c): X's at the left end of the
    # beam, Y's at the front of the gantry. ⚠ Recorded so the wiring has one home, and read
    # by nothing yet - no input is configured as a controller-side limit, so
    # SafetyResidual::NoControllerSideTravelLimit stands for both axes.
    x_limit_in = 2
    y_limit_in = 3
    # ⚠⚠ Set to $true ONLY by /api/io/datum-check, which watches the input change while the
    # operator triggers that sensor on the machine. Not a checkbox and not a note: the
    # controller has to have SEEN the input move, because the whole homing cycle is an
    # unbounded move at a switch nothing else can vouch for. When both are $true the server
    # sets method = "switch" itself and the hand-pushed corner reference retires.
    x_input_confirmed = $false
    y1_input_confirmed = $false
    # The raw level (-1 = ON, 0 = OFF, as ?IN() answers) each home input reads WHILE ITS
    # SENSOR IS TRIGGERED. Recorded by /api/io/datum-check from what the controller was seen
    # to read, never typed. The home search (Invoke-GantryHome) compares the raw input with
    # this level, so it does not depend on how the controller itself reads an origin input -
    # ZMotion takes one as ACTIVE WHEN OFF ("ZMC控制器输入OFF时,认为有信号输入"), while the
    # EE-SX672 in dark-ON mode pulls its input ON when the flag is in the slot, which is why
    # the DATUM() search this replaced needed INVERT_IN. HARDWARE-FINDINGS.md §17.8g.
    x_home_active_level = $null
    y1_home_active_level = $null
    # Which END of each axis its home sensor is at, in the operator's terms (owner,
    # 2026-10-18): X at the RIGHT end (+1, towards X+), Y at the REAR (-1, towards Y-).
    # The controller direction of the search is derived from this and cal.x_sign, so it is
    # never a free number that can disagree with where the sensor physically is.
    #
    # ⚠⚠ Until 2026-10-18 both modes were a typed 3, with a comment calling 3 the NEGATIVE
    # search. ZMotion's own example describes datum(3) as searching FORWARD (正向). Both homes
    # are in the negative controller direction (X because x_sign = -1, Y because the rear is
    # Y-), so mode 3 would have driven both axes AWAY from their sensors into the far end
    # stops, with a travel bound larger than either stroke.
    x_home_dir = 1
    y_home_dir = -1
    # Search and creep speeds, in pulses/s on the wire (500 pulses/mm today). The home is
    # where the input clears on the CREEP, so precision depends on creep_speed only. The
    # search speed decides how far an axis slides past the point its sensor fires, and the
    # owner says each sensor sits at the mechanical extreme with a margin nobody has measured.
    # Raised 20 -> 50 mm/s on 2026-10-18 at the owner's request, with the stop made sharper
    # (no S-curve, cancel before reading, Invoke-GantryHome) so the slide stays ~0.5 mm, and
    # every Reset now reports the slide it measured (docs/SAFETY-RESIDUALS.md, fourth entry).
    # Not doubled when the owner asked for a Reset twice as fast: the first Reset at 50 mm/s
    # measured 1.5 mm past each sensor, three times the estimate, and the margin is unmeasured.
    # X and Y search together instead, which halves the search time (fifth entry).
    search_speed = 25000             # 50 mm/s
    creep_speed = 1000               # 2 mm/s
    # Upper cap on the search travel. The bound actually used is the axis stroke + 20 mm,
    # whichever is smaller: a bound longer than the stroke bounds nothing.
    search_max_mm = 750.0
    # A search that STARTS on its sensor (the gantry was left at home, or pushed there) first
    # moves this far at most away from the end stop, until the input clears. The flag on this
    # machine is not measured; if it is longer than this, Reset says so and stops.
    sensor_escape_max_mm = 30.0
    # Distance from each axis's mechanical end stop to the point where its home sensor fires.
    # The owner: "the sensor reaches it and the travel is finished" - so 0 until measured.
    # The homed coordinate is derived from the corner frame (rear-right = X stroke, Y 0), so
    # a switch home lands in the SAME frame as the corner reference it replaces.
    #
    # ⚠⚠ This replaces x_at_home_mm / y_at_home_mm, which were 0.0 placeholders. X = 0 at the
    # RIGHT end is the wrong frame: the soft-limit rule lets a jog run "inward" toward 20 mm,
    # which from X = 0 is X+ - physically INTO the right-hand end stop.
    x_home_gap_mm = 0.0
    y_home_gap_mm = 0.0
    # The vendor's INITIAL STOP POSITION, from the machine's own 贴片机运行参数.txt and
    # uploaded by the vendor software as `51...S` / `52...S` (smt_link::udp as_read():
    # 11333 and 13500 pulses at the file's 100 pulses/mm). Carried here as the factory
    # default at the owner's instruction, 2026-10-17.
    #
    # ⚠ This is where the vendor PARKED the gantry after homing, not where the sensor
    # fires: X 113.33 mm in from the right end, Y 135.00 mm. The owner's own reading off
    # this console with the gantry parked there (gantry.park_x_mm 557.0, park_y_mm 118.1, the code default before 2026-10-26)
    # agrees on X to ~0.3 mm against a ~670 mm stroke and differs on Y by ~17 mm.
    # Applied since 2026-10-18 as the last step of Reset, which is what the owner described:
    # "it finds the sensors, goes slower, then comes forward and stops on home". From the
    # homed corner that is X 680 - 113.33 = 566.67 and Y 0 + 135 = 135 mm.
    # ⚠ The pairing is not settled: the owner's own figures were "about 11 cm forward and
    # 13 cm left", the file's opposite way round (HARDWARE-FINDINGS.md §17.8e). The file is
    # used; a tape measure from the stopped gantry to the rear end settles it (110 vs 135 mm).
    x_stop_from_home_mm = 113.33
    y_stop_from_home_mm = 135.00
    # Camera datum recovery: the largest offset from the reference mark that will be
    # accepted. A mark inside the top camera's field cannot be further away than this,
    # so a larger figure means the detection or the calibration is wrong.
    mark_recover_max_mm = 30.0
}

# Head configuration (machine-state.json "head"). This machine has 8 nozzles fitted
# (docs/head-geometry.md: heads 1-8 populated, 9-12 empty), so nothing is sent to 9-12.
# Z: the wire command is a RELATIVE step count, so the position below is only what this
# server has commanded since the last head reset (101w). 100 pulses/mm is the vendor
# run-parameter value, measured on 2026-10-18 (1000 steps = 10 mm); 42 mm is the owner's
# limit (the feeder pick is 39 mm down; head-geometry.md had 15 mm by feel).
# Inside this server "down" is positive. On the wire the sign is z_down_sign: observed on
# this machine 2026-10-16 that NEGATIVE step counts move a nozzle DOWN, so z_down_sign = -1.
$headCfg = @{
    nozzle_count = 8
    z_pulses_per_mm = 100.0
    z_max_down_mm = 42.0   # owner 2026-10-18: the feeder pick is 39 mm down; 100 pulses/mm measured
    z_down_sign = -1
    # How far below home a nozzle goes to pick from a feeder. 33 mm is the owner's figure
    # (2026-10-18 12:24, "about 33 mm down the nozzle reaches the feeder"); a depth taught on
    # the machine with 'save pick depth' replaces it.
    pick_depth_mm = 33.0
}

# Motion profile (machine-state.json "motion"): gantry speed and acceleration in mm/s and
# mm/s^2, the S-curve in ms, and a factor on the head board's Z speed. Every gantry move this
# server makes (jog, absolute move, park, the end of Reset, the bottom camera) takes its speed
# from here; homing keeps its own search and creep speeds.
#
# Made adjustable 2026-10-18 at the owner's request ("raise the pick speed and the
# acceleration, I want maximum performance"). Level 1 is what every move used before, and
# stays the default: X 500 mm/s and 3000 mm/s^2, Y 200 mm/s and 1000 mm/s^2. Levels 2-5 are
# one press on the page, so a faster profile is written to the controller only when the owner
# picks it, and the page's repeatability test (marker, far corner, back, five times) says what
# each level costs in accuracy before a level is kept. docs/SAFETY-RESIDUALS.md 2026-10-18.
#
# ⚠⚠ Faster is not checked by anything on the machine. No controller or drive enforces a
# travel limit, the drives' alarm outputs reach nothing (HARDWARE-FINDINGS.md 16.2: DB15 pin 7
# not wired), so a Delta drive that trips on a hard acceleration goes servo-off while the ZMC
# keeps counting - and if that is one Y side, the gantry racks and nothing detects it. The
# E-stop is single-channel and needs a person, and from a higher speed the gantry runs further
# before it stops.
#
# z_factor multiplies the vendor's Z high speed (71p, 300) and Z acceleration (81p, 100), sent
# at the next head reset. ⚠ Z is an open-loop stepper with no position feedback: a stall loses
# height silently, and a nozzle that did not come all the way up is still recorded at 0. So
# it stays 1 until the owner raises it and checks by eye that a nozzle still just touches at
# the pick depth after a run of fast strokes.
$motionCfg = @{
    level = 1
    x_speed = 500.0; x_accel = 3000.0; x_decel = 4000.0
    y_speed = 200.0; y_accel = 1000.0; y_decel = 2000.0
    sramp_ms = 50
    z_factor = 1.0
    # A gantry move longer than travel_jog_mm is refused while any nozzle was last sent more
    # than z_travel_clear_mm down. 10 mm is inferred, not measured: it leaves the 33 mm pick
    # plane with 23 mm of air, and lets a nozzle sit at its bottom-camera focus (about 6 mm)
    # while the gantry centres it.
    z_travel_clear_mm = 10.0
    travel_jog_mm = 2.0
    # True once the owner picks a level on the page; until then the file's copy is an old
    # default written back by the sync, and is not loaded.
    set_by_operator = $false
}
# Z timing model (production-cycle plan step 13): how long a nozzle's Z move is BELIEVED to take, in ms:
# base_ms + ms_per_mm x |mm|. 300 ms and 100 ms/mm are the figures vision_session.py (141-143) already
# assumes. source stays 'assumed' until hamed sets a measured value (the measurement is
# /api/head/z-timing); the model is read from cycle.json once plan step 15 exists. window_ms is how long
# each stroke's head reports are timed, at least; a stroke is timed for its predicted time plus margin_ms when that is
# longer (Invoke-ZTimingStroke), so the next stroke is never sent while the belief still holds this one busy. ⚠ Z is open
# loop: the head board reports z,<pulses>,s on its own schedule, a stall or a lost datagram leaves the belief wrong, and in
# timed mode nothing detects it.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no external device monitoring
# (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and the effect of 106r on a
# Z lift is unproven.
$zTimingCfg = @{ base_ms = 300.0; ms_per_mm = 100.0; source = 'assumed'; window_ms = 3000.0; margin_ms = 1000.0 }
$motionLevels = @(
    @{ level = 1; x_speed = 500; x_accel = 3000; x_decel = 4000; y_speed = 200; y_accel = 1000; y_decel = 2000; sramp_ms = 50 },
    @{ level = 2; x_speed = 700; x_accel = 5000; x_decel = 6000; y_speed = 400; y_accel = 2500; y_decel = 3000; sramp_ms = 40 },
    @{ level = 3; x_speed = 850; x_accel = 8000; x_decel = 9000; y_speed = 600; y_accel = 4000; y_decel = 5000; sramp_ms = 30 },
    @{ level = 4; x_speed = 1000; x_accel = 12000; x_decel = 12000; y_speed = 800; y_accel = 6000; y_decel = 7000; sramp_ms = 25 },
    @{ level = 5; x_speed = 1000; x_accel = 16000; x_decel = 16000; y_speed = 1000; y_accel = 9000; y_decel = 9000; sramp_ms = 20 }
)
# The ZMC's pulse output tops out at 500 kpps, which is also the motors' 3000 rpm at
# 10,000 pulses/rev (P1-44/45 = 128/1): 1000 mm/s at 500 pulses/mm. Arming reads the
# controller's own MAX_SPEED and lowers this if that is lower.
$motionLimits = @{
    max_pps = 500000
    max_accel = 20000.0
    min_speed = 10.0
    min_accel = 100.0
    z_factors = @(1.0, 1.25, 1.5, 2.0)
}

# ZMC AXISSTATUS bits, by ZMotion's table (Get-AxisStatusText): remote-axis link error (4),
# remote drive error (8), forward / reverse hardware limit (16 / 32), HOLD input (128),
# following error limit (256), forward / reverse soft limit (512 / 1024).
# $axisAlarmMask names every bit we care about. $axisDisarmMask is what enters the safe
# state. Hardware end-stop bits 16 and 32 are NOT in the disarm mask: FWD_IN/REV_IN already
# stop that direction only, and sitting on one end (for example the left reed IN2 raising
# AXISSTATUS 16) must not abort ARM or Reset. Reset's home search moves the other way,
# off that sensor, onto the rear-right homes. Both-limits (48) is reported in end_stops
# and also does not auto-disarm, because clearing the inputs was the old false-trigger
# path and flipping invert would drop protection. Other alarm bits still safe-state.
$axisAlarmMask = 4 + 8 + 16 + 32 + 128 + 256 + 512 + 1024
$axisDisarmMask = 4 + 8 + 128 + 256 + 512 + 1024

# The AXISSTATUS bits as words, so a disarm says WHY instead of a bare number. ZMotion's
# AXISSTATUS table; 32 (reverse hardware limit), 64 (homing), 512 (+ soft limit, "576 =
# homing past the forward soft limit") and 4096 (pulse rate) are confirmed against ZMotion's
# own worked examples, the rest are the table as read.
function Get-AxisStatusText($st) {
    if (-not ("$st" -match '^\d+')) { return "unreadable" }
    $n = [int]$st
    # Pairs, not an [ordered] table: indexing an ordered table with an integer reads by
    # position, not by key.
    $names = @(
        @(2, "following error warning"), @(4, "remote axis link error"), @(8, "remote drive error"),
        @(16, "forward hardware limit"), @(32, "reverse hardware limit"), @(64, "homing in progress"),
        @(128, "HOLD input"), @(256, "following error limit"), @(512, "past the forward soft limit"),
        @(1024, "past the reverse soft limit"), @(2048, "CANCEL in progress"),
        @(4096, "pulse rate above MAX_SPEED"), @(4194304, "alarm input")
    )
    $on = @()
    $rest = $n
    foreach ($pair in $names) {
        if (($n -band $pair[0]) -ne 0) { $on += ("" + $pair[0] + " " + $pair[1]) }
        $rest = $rest -band (-bnot $pair[0])
    }
    if ($rest -ne 0) { $on += ("other bits " + $rest) }
    if ($on.Count -eq 0) { return "no bits" }
    return ($on -join ", ")
}

# How the load went, for the journal's server.start: ok | missing | unreadable: <why>.
# The park position as the code gives it, kept apart from the machine-state.json value read at load: the park report
# (Get-ParkReport) shows both and resolves neither (plan step 15). $parkFileValue stays $null unless the file gives one.
$parkCodeDefault = [ordered]@{ x_mm = [double]$gantryCfg.park_x_mm; y_mm = [double]$gantryCfg.park_y_mm }
$parkFileValue = $null
$machineStateLoad = "missing"
if (Test-Path $stateFile) {
    try {
        $loaded = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($loaded.gantry) {
            if ($null -ne $loaded.gantry.y2_connect_ratio) { $gantryCfg.y2_connect_ratio = [int]$loaded.gantry.y2_connect_ratio }
            $gantryCfg.y2_direction_verified = ($loaded.gantry.y2_direction_verified -eq $true)
            $gantryCfg.y_encoders_wired = ($loaded.gantry.y_encoders_wired -eq $true)
            $gantryCfg.x_encoder_wired = ($loaded.gantry.x_encoder_wired -eq $true)
            if ($loaded.gantry.following_error_limit_mm) { $gantryCfg.following_error_limit_mm = [double]$loaded.gantry.following_error_limit_mm }
            if ($loaded.gantry.racking_limit_mm) { $gantryCfg.racking_limit_mm = [double]$loaded.gantry.racking_limit_mm }
            if ($loaded.gantry.zmc_lost_stops -is [bool] -and -not $loaded.gantry.zmc_lost_stops) { $gantryCfg.zmc_lost_stops = $false }
            # A number of any type (Windows PowerShell 5.1 returns a fraction as a decimal, pwsh 7 an integer
            # past a long as a big integer), clamped to 0..100. A string, an array or a null keeps the
            # default, and Get-FeederRestGapMs gives the default for a JSON true or a date.
            $gapLoaded = $loaded.gantry.feeder_rest_gap_ms
            if ($gapLoaded -is [ValueType]) { $gantryCfg.feeder_rest_gap_ms = Get-FeederRestGapMs $gapLoaded }
            if ($null -ne $loaded.gantry.park_x_mm) { $gantryCfg.park_x_mm = [double]$loaded.gantry.park_x_mm }
            if ($null -ne $loaded.gantry.park_y_mm) { $gantryCfg.park_y_mm = [double]$loaded.gantry.park_y_mm }
            if ($null -ne $loaded.gantry.park_x_mm -and $null -ne $loaded.gantry.park_y_mm) { $parkFileValue = [ordered]@{ x_mm = [double]$loaded.gantry.park_x_mm; y_mm = [double]$loaded.gantry.park_y_mm } }
            foreach ($k in 'mark_x_mm', 'mark_y_mm', 'cam_xx', 'cam_xy', 'cam_yx', 'cam_yy', 'bcam_xx', 'bcam_xy', 'bcam_yx', 'bcam_yy') {
                if ($null -ne $loaded.gantry.$k) { $gantryCfg[$k] = [double]$loaded.gantry.$k }
            }
        }
        if ($loaded.homing) {
            if ($loaded.homing.method) { $homingCfg.method = [string]$loaded.homing.method }
            foreach ($k in @("x_input_confirmed", "y1_input_confirmed")) {
                if ($null -ne $loaded.homing.$k) { $homingCfg[$k] = [bool]$loaded.homing.$k }
            }
            # ⚠ This server saves the WHOLE homing block on every sync, so a value in the file is
            # usually just an old default written back, not a choice anyone made. Loading every
            # field made defaults impossible to change: the IN0/IN1 move of 2026-10-18 would
            # have been silently replaced by the IN10/IN11 still sitting in the file. So:
            #  - an input number and its polarity are taken from the file only once the sensor
            #    check has CONFIRMED them on the machine;
            #  - the datum modes are not loaded at all (derived from x_home_dir / y_home_dir);
            #  - x_at_home_mm / y_at_home_mm are not loaded (replaced by the *_home_gap_mm pair);
            #  - search and creep speed are not loaded (lowered 2026-10-18, see above).
            if ($homingCfg.x_input_confirmed) {
                if ($null -ne $loaded.homing.x_datum_in) { $homingCfg.x_datum_in = [int]$loaded.homing.x_datum_in }
                if ($null -ne $loaded.homing.x_home_active_level) { $homingCfg.x_home_active_level = [int]$loaded.homing.x_home_active_level }
            }
            if ($homingCfg.y1_input_confirmed) {
                if ($null -ne $loaded.homing.y1_datum_in) { $homingCfg.y1_datum_in = [int]$loaded.homing.y1_datum_in }
                if ($null -ne $loaded.homing.y1_home_active_level) { $homingCfg.y1_home_active_level = [int]$loaded.homing.y1_home_active_level }
            }
            foreach ($k in 'x_limit_in', 'y_limit_in') {
                if ($null -ne $loaded.homing.$k) { $homingCfg[$k] = [int]$loaded.homing.$k }
            }
            foreach ($k in 'search_max_mm', 'sensor_escape_max_mm', 'x_home_gap_mm', 'y_home_gap_mm', 'mark_recover_max_mm', 'x_stop_from_home_mm', 'y_stop_from_home_mm') {
                if ($null -ne $loaded.homing.$k) { $homingCfg[$k] = [double]$loaded.homing.$k }
            }
        }
        if ($loaded.head) {
            if ($loaded.head.nozzle_count) { $headCfg.nozzle_count = [Math]::Max(1, [Math]::Min(12, [int]$loaded.head.nozzle_count)) }
            if ($loaded.head.z_pulses_per_mm) { $headCfg.z_pulses_per_mm = [double]$loaded.head.z_pulses_per_mm }
            # z_max_down_mm is NOT read back: this file is rewritten with $headCfg on every sync, so
            # the 15 mm saved before 2026-10-18 would silently override the owner's 42 mm above
            # and refuse every feeder pick (39 mm). The figure above is the one that counts.
            if ($loaded.head.z_down_sign -eq 1 -or $loaded.head.z_down_sign -eq -1) { $headCfg.z_down_sign = [int]$loaded.head.z_down_sign }
            if ($null -ne $loaded.head.pick_depth_mm) { $headCfg.pick_depth_mm = [double]$loaded.head.pick_depth_mm }
        }
        if ($loaded.motion -and $loaded.motion.set_by_operator -eq $true) {
            foreach ($k in 'level', 'x_speed', 'x_accel', 'x_decel', 'y_speed', 'y_accel', 'y_decel', 'sramp_ms', 'z_factor') {
                if ($null -ne $loaded.motion.$k) { $motionCfg[$k] = [double]$loaded.motion.$k }
            }
            $motionCfg.set_by_operator = $true
        }
        if ($loaded.calibration) {
            if ($loaded.calibration.x_sign -eq 1 -or $loaded.calibration.x_sign -eq -1) { $cal.x_sign = [int]$loaded.calibration.x_sign }
            # H2 (2026-11-11): a key the file does not hold keeps the default, like the gantry block above. The casts used to be unguarded, and
            # [double]$null is 0: a parseable file that lacked pulses_per_mm_x loaded 0 pulses per mm, and the stroke and the soft limits with it.
            foreach ($k in 'pulses_per_mm_x', 'pulses_per_mm_y', 'x_total_stroke_mm', 'y_total_stroke_mm', 'safety_margin_mm', 'x_min_safe_mm', 'x_max_safe_mm', 'y_min_safe_mm', 'y_max_safe_mm') {
                if ($null -ne $loaded.calibration.$k) { $cal[$k] = [double]$loaded.calibration.$k }
            }
        }
        $machineStateLoad = $(if ($null -ne $loaded) { "ok" } else { "unreadable: the file is empty or could not be read" })
    } catch { $machineStateLoad = "unreadable: " + $_.Exception.Message }
}

# Nozzle letters mapping: 1..12 -> A, B, C, D, E, F, G, H, I, J, M, N (skipping K, L)
$nozzleLetters = @{
    1 = "A"; 2 = "B"; 3 = "C"; 4 = "D"; 5 = "E"; 6 = "F";
    7 = "G"; 8 = "H"; 9 = "I"; 10 = "J"; 11 = "M"; 12 = "N"
}

# ---------------------------------------------------------------------------
# The factory head table, as a SEED for nozzle offsets (not as a calibration).
#
# Source: the machine's own master config file 贴片机运行参数.txt, lines 12-14 --
# twelve (x, y) pairs in the FLIGHT-camera frame (docs/operating-params.md L11-L13,
# docs/run-parameter-file.md "Lines 12-14"). Below are the X distances of nozzle N
# from nozzle 1, in mm, along the head row.
#
# Why these and not the nominal 20 mm pitch the code used to seed:
#   - the owner jogged heads 1-8 on the vendor panel on 2026-09-09 and the readings
#     match this table to ~0.1 mm on every populated head (docs/head-geometry.md).
#     Two independent sources agreeing to 0.1 mm beats an invented comb.
#   - the real pitch is NOT uniform: 20.60 .. 23.60 mm. A nominal 20 mm seed is
#     already ~2 mm wrong at nozzle 2 and ~35 mm wrong at nozzle 12.
#
# ⚠ Still NOT a calibration, and nothing here sets calibrated = $true:
#   - the file is read, never measured on this machine
#     (smt_contract::migration gap "xzsj.txt:nozzle.offset_reference":
#      "They are the seed and the cross-check; the measurement is the authority").
#   - nozzles 9-12 are nominal IN THE FACTORY FILE ITSELF: they step by exactly
#     22.00 mm and share one Y to two decimals, with an unexplained 70.88 mm jump
#     from nozzle 8. This machine has 8 heads fitted, so they are seeded and marked.
#   - the per-nozzle Y column is seeded too, in $factoryNozzleOffsetsY below, with
#     the sign caveat recorded there.
#   - head 5 carried no nozzle in xzsj.txt and is the one outlier in the 2026-09-09
#     panel readings.
$factoryNozzleOffsetsX = @{
    1 = 0.00; 2 = 22.25; 3 = 44.20; 4 = 66.10; 5 = 86.70; 6 = 109.60;
    7 = 133.20; 8 = 154.80; 9 = 225.68; 10 = 247.68; 11 = 269.68; 12 = 291.68
}

# The Y column of the same factory table, as Y1 - YN, i.e. the SAME convention the X
# column above uses (X1 - XN). Added 2026-10-17 at the owner's instruction: the factory
# figures count as real until he measures his own.
#
# ⚠ The spread is only ±0.25 mm and its SIGN against this console's Y axis is not
# established - it is consistent with the X column, which is the best that can be said.
# If a nozzle lands 0.5 mm off in Y where the file says 0.25, the sign is inverted; the
# bottom-camera wizard measures it properly and overwrites this.
# ⚠ Nozzles 9-12 share one Y in the file (-348.15 against nozzle 1's -351.46), which is
# the same "nominal, untaught" signature as their exact 22.00 mm X pitch.
# ⚠ Head 5 carried no nozzle in xzsj.txt and is the outlier in the 2026-09-09 panel
# readings (-353.01 there against -351.21 in the file).
$factoryNozzleOffsetsY = @{
    1 = 0.00; 2 = -0.05; 3 = 0.20; 4 = 0.15; 5 = -0.25; 6 = -0.05;
    7 = 0.25; 8 = -0.05; 9 = -3.31; 10 = -3.31; 11 = -3.31; 12 = -3.31
}

# What a seeded nozzle's offset_source says. Kept apart from "nominal 20 mm pitch"
# so the operator can see which of the two is in front of them, and apart from
# "imprint" / "bottom camera", which are the only two the UI counts as calibrated.
function Get-FactoryOffsetSource([int]$noz) {
    if ($noz -ge 9) {
        return "factory file 贴片机运行参数.txt L12-14 - and NOMINAL even there (exact 22.00 pitch) - NOT measured"
    }
    return "factory file 贴片机运行参数.txt L12-14 - read, NOT measured"
}

# ---- Which nozzles are still exactly the factory seed (P1, 2026-11-11) --------------------------------------------------------
# /api/calibration/seed-from-factory used to overwrite every nozzle that was not `calibrated` and whose offset_source did not begin
# "imprint" or "bottom camera". That is a list of what a measurement USED to be called, not a test for "this is still the seed": an offset
# measured and applied without a focus depth keeps calibrated false (apply-offsets), and any other source text (a vision record's own, a
# hand edit) was overwritten by the factory table with no word. Taught and measured values must stay (owner, 2026-11-11), so the test is now
# the positive one, and it takes all three facts together: the nozzle's offset_source begins with THIS nozzle's own factory source text
# (Get-FactoryOffsetSource), its stored X and Y equal the factory table's (to the three decimals the seed is written to), and it is not marked
# calibrated. Anything else is KEPT, and the answer says which nozzle and why. Pure: it reads its argument, the two factory tables and
# Get-FactoryOffsetSource, and writes nothing.
# Returns @{ seed; state; why }: seed is true only when all three hold; otherwise state is one of (the field is NOT called `code`: it is a state
# of one nozzle, not a refusal code - the answer's `kept` list carries it as `code`, where the page and the docs read it)
#   no_entry        the file has no entry for the nozzle (there is nothing to overwrite; the first-time seeding of a missing file is /api/calibration/get's)
#   calibrated      marked calibrated: measured with the bottom camera, with its focus depth
#   no_source       no offset_source: where the offset came from is unknown, so it is not taken for the seed
#   other_source    its offset_source is not the factory file's: something else (a measurement, an imprint, a hand edit) set it
#   no_offsets      no usable X or Y offset
#   edited          the source is the factory file's, but X or Y is not the table's: edited by hand, or re-expressed in the nozzle_1 frame, since it was seeded
#   not_in_table    the factory table has no row for it
# ⚠ Not a safety function; it decides what a button may overwrite. Residuals, restated: the E-stop is single-channel and needs a person; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. A factory offset is NOT measured.
function Get-FactorySeedState($n, [int]$noz) {
    $out = @{ seed = $false; state = ""; why = "" }
    if ($null -eq $n) { $out.state = "no_entry"; $out.why = "the file has no entry for this nozzle"; return $out }
    if (-not $factoryNozzleOffsetsX.ContainsKey($noz) -or -not $factoryNozzleOffsetsY.ContainsKey($noz)) { $out.state = "not_in_table"; $out.why = "the factory table has no row for this nozzle"; return $out }
    if ($n.calibrated -eq $true) { $out.state = "calibrated"; $out.why = "it is marked calibrated (measured with the bottom camera)"; return $out }
    $src = [string]$n.offset_source
    if ($src -eq "") { $out.state = "no_source"; $out.why = "its offset has no source, so it is not taken for the factory seed"; return $out }
    if (-not $src.StartsWith((Get-FactoryOffsetSource $noz), [System.StringComparison]::Ordinal)) {
        $shown = $src
        if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 60) + "..." }
        $out.state = "other_source"; $out.why = ("its offset's source is '" + $shown + "', not the factory file's"); return $out
    }
    if (-not ((Test-FiniteNumber $n.offset_x_mm 1000) -and (Test-FiniteNumber $n.offset_y_mm 1000))) { $out.state = "no_offsets"; $out.why = "it has no usable X and Y offset"; return $out }
    $fx = [Math]::Round([double]$factoryNozzleOffsetsX[$noz], 3)
    $fy = [Math]::Round([double]$factoryNozzleOffsetsY[$noz], 3)
    $sx = [Math]::Round([double]$n.offset_x_mm, 3)
    $sy = [Math]::Round([double]$n.offset_y_mm, 3)
    if ($sx -ne $fx -or $sy -ne $fy) {
        $out.state = "edited"
        $out.why = ("its offset X " + (Format-CycleNum $sx) + ", Y " + (Format-CycleNum $sy) + " mm is not the factory table's X " + (Format-CycleNum $fx) + ", Y " + (Format-CycleNum $fy) + " mm (edited by hand, or re-expressed since it was seeded)")
        return $out
    }
    $out.seed = $true
    return $out
}

# A nozzle whose stored offsets are a MEASUREMENT or an operator's own (not the factory seed, not empty): the ones a stale page or a second
# write must not silently turn back into the seed. True for a calibrated nozzle and for one whose source is not the factory file's.
function Test-NozzleOffsetIsKept($n, [int]$noz) {
    $s = Get-FactorySeedState $n $noz
    return ($s.state -eq "calibrated" -or $s.state -eq "other_source")
}

# A nozzle whose stored figures a save or an apply-offsets must NAME when it changes them (P1 fix round, 2026-11-11): the kept ones above, and a nozzle
# that still carries the factory source text but whose X or Y is not the factory table's (state `edited`: typed by the owner, or re-expressed since
# it was seeded). Such a number is the owner's, but it is not protected from a deliberate save: typing the factory figures back is a legitimate
# way to restore the seed, and refusing it would leave no page flow that can. So it is listed (`changed` of the save, `replaced` of apply-offsets),
# never refused.
function Test-NozzleOffsetIsNamed($n, [int]$noz) {
    $s = Get-FactorySeedState $n $noz
    return ($s.state -eq "calibrated" -or $s.state -eq "other_source" -or $s.state -eq "edited")
}

# ---------------------------------------------------------------------------
# nozzle-calibration.json: ONE offset frame, and a file that is never silently replaced.
#
# The frame, offset_frame = "nozzle_1" (2026-10-18):
#   - offset_x_mm / offset_y_mm of nozzle N = (nozzle N axis) - (nozzle 1 axis), so nozzle 1
#     is 0, 0 by definition;
#   - bottom_camera_center = the gantry position with nozzle 1's axis on the bottom camera's
#     image centre, so nozzle N goes over the camera at bottom_camera_center - offset_N
#     (/api/calibration/move-to-bottom-cam, unchanged arithmetic);
#   - top_link = (nozzle 1 axis) - (top-camera centre ray) at board height: the putty imprint,
#     the one vector tying the nozzles to the TOP camera, in its own field.
# Before this the wizard's step 1 wrote the imprint INTO nozzle 1's offset, which put that
# nozzle and every nozzle centred after it relative to the top camera, while the factory seeds
# and set-cam-center were relative to nozzle 1 - two frames in one file, told apart by nothing.
# Such a file ("top_camera_legacy") is re-expressed once, the first time it is read, and the
# old file is kept byte for byte as nozzle-calibration.top_camera_legacy.json - written once,
# never rotated, because .bak holds one generation and the next write replaces it.
#
# ⚠ Re-expressing it changes no position this server computes: bottom_camera_center -
# offset_N is the same before and after, for every nozzle. It does not make a factory-seeded
# offset measured, and a factory-seeded offset in a top_camera_legacy file was already off by
# the imprint (the seeds are relative to nozzle 1); it stays off by the same amount until it
# is re-seeded or measured.

# Which frame a calibration object's offsets are in: its offset_frame when it carries one;
# otherwise "top_camera_legacy" when nozzle 1's offset came from the imprint (the old wizard's
# step 1) and is a nonzero figure, with no top_link; otherwise "nozzle_1".
# vision_session.infer_offset_frame mirrors this.
# ⚠ A converted file keeps nozzle 1's "imprint" source (the page's step 3 still looks for it),
# so the tag alone used to be all that stopped a second conversion: a converted file that lost
# offset_frame (a hand edit, a writer that does not carry it) was converted again, and that
# replaced the measured top_link with nozzle 1's 0, 0. top_link exists only in the nozzle_1
# frame, and an imprint offset of 0, 0 has nothing to move, so either one now means nozzle_1.
function Get-CalibFrame($data) {
    if ($null -eq $data) { return "nozzle_1" }
    if ($data.offset_frame) { return [string]$data.offset_frame }
    if ($null -ne $data.top_link) { return "nozzle_1" }
    $n1 = $null
    if ($data.nozzles) { $n1 = $data.nozzles."1" }
    if (-not $n1 -or -not ([string]$n1.offset_source).StartsWith("imprint")) { return "nozzle_1" }
    $x = $n1.offset_x_mm
    $y = $n1.offset_y_mm
    if ((Test-FiniteNumber $x 1000) -and (Test-FiniteNumber $y 1000) -and -not ((Test-FiniteNumber $x 0) -and (Test-FiniteNumber $y 0))) { return "top_camera_legacy" }
    return "nozzle_1"
}

# True when $v is a JSON number (not a string, not a boolean), finite, and no larger than
# $maxAbs either way. Everything a page sends into the calibration file passes through it.
function Test-FiniteNumber($v, [double]$maxAbs) {
    if ($null -eq $v -or $v -is [bool] -or $v -is [string] -or $v -is [char] -or -not ($v -is [ValueType])) { return $false }
    $d = 0.0
    try { $d = [double]$v } catch { return $false }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $false }
    return ([Math]::Abs($d) -le $maxAbs)
}

# What else of a saved position file is beside it when the file itself is MISSING (H2, 2026-11-11), besides the .bak and the temporary copy the readers
# below have always looked for: @{ unreadable = @(names); history = <versions> }.
#   unreadable  the files named <leaf>.unreadable* beside it (the bytes of an earlier file the server could not read, kept by Write-CalibFile and
#               Read-JobWorking, so a later write cannot take the evidence);
#   history     how many versions data-history/<leaf>/ holds, for the four files whose history is kept (feeders.json, cycle.json, nozzle-calibration.json,
#               job.json); any other file has none. A version is a file named <stamp>-<reason>.json with a stamp that is a real UTC time, the same rule
#               Get-HistoryRows lists by (scripts/test_history_store.ps1 pins that the two count alike): a folder with only foreign files is not a way back.
# Why: with the file and its .bak both gone the readers answered «missing, nothing beside it» and seeded the factory or empty content as a fresh state while
# every taught value sat in the history. This function stands HERE, before its callers, and uses no later function: Read-DataFile runs at start-up (the
# cycle and feeders files are read once before the history module below is defined). Reads the folder only; never throws.
# ⚠ Not a safety function, and it adds none: it decides whether a missing position file may be seeded as new. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
# Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-SavedFileExtraCopies([string]$path) {
    $r = @{ unreadable = @(); history = 0 }
    if ([string]::IsNullOrEmpty($path)) { return $r }
    try {
        $full = [System.IO.Path]::GetFullPath($path)
        $dir = [System.IO.Path]::GetDirectoryName($full)
        $leaf = [System.IO.Path]::GetFileName($full)
        $r.unreadable = @(Get-ChildItem -LiteralPath $dir -File -Force -Filter ($leaf + ".unreadable*") -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name } | Sort-Object)
        if (@('feeders.json', 'cycle.json', 'nozzle-calibration.json', 'job.json') -ccontains $leaf) {
            $hd = Join-Path (Join-Path $dir "data-history") $leaf
            if ([System.IO.Directory]::Exists($hd)) {
                $styles = ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                $n = 0
                foreach ($f in @(Get-ChildItem -LiteralPath $hd -File -Force -ErrorAction SilentlyContinue)) {
                    $m = [regex]::Match($f.Name, '^(?<stamp>[0-9]{8}T[0-9]{9}Z)-[A-Za-z0-9_.\-]{1,60}\.json\z')
                    if (-not $m.Success) { continue }
                    $d = [datetime]::MinValue
                    if ([datetime]::TryParseExact([string]$m.Groups['stamp'].Value, "yyyyMMdd'T'HHmmssfff'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { $n++ }
                }
                $r.history = $n
            }
        }
    } catch { }
    return $r
}

# Reads nozzle-calibration.json. exists: the file is there. data: the parsed object, only when
# it is a calibration this server can interpret (an object with nozzles, in a frame it knows).
# problem: the refusal to send when the file is there and data is not - or when it is missing
# but a .bak or .tmp of it is not - or (H2) a kept .unreadable copy, or a version in data-history, is.
# ⚠ A file that exists and cannot be read is REFUSED, never replaced: until 2026-10-18
# /api/calibration/get wrote the factory seeds over it, so one stray byte cost every measured
# offset. Read as UTF-8 explicitly: the file is written without a BOM, and Windows
# PowerShell 5.1's Get-Content would read it in the ANSI code page.
# ⚠ A MISSING file is seeded only when nothing of it is left. With a .bak or .tmp beside it
# (an operator who deleted a broken file to put the .bak back, a write cut off half-way) the
# seeds would go in, the next write would copy them into .bak, and every measured offset
# would be gone - so that is refused too, and the copy is put back by hand.
# H2 (2026-11-11): a kept .unreadable copy and a non-empty data-history/nozzle-calibration.json/ count as «a copy beside it» too
# (Get-SavedFileExtraCopies): with the file and its .bak both gone the seeds used to be written as a fresh state while the taught offsets sat in the history. The
# refusal then says that History -> restore is the way back. The restore stays exempt (Write-CalibFile, $restore: it must be able to make the file again).
function Read-CalibFile {
    # code: set only for a missing file with a copy beside it (calibration_missing_copy), so a caller can tell that from a torn file.
    $r = @{ exists = $false; data = $null; problem = ""; code = "" }
    if (-not (Test-Path -LiteralPath $calibFile)) {
        $left = @()
        foreach ($ext in @(".bak", ".tmp")) {
            if (Test-Path -LiteralPath ($calibFile + $ext)) { $left += ("nozzle-calibration.json" + $ext) }
        }
        $extra = Get-SavedFileExtraCopies $calibFile
        if ($left.Count -or @($extra.unreadable).Count -or [int]$extra.history -gt 0) {
            $segs = @()
            if ($left.Count) { $segs += (($left -join " and ") + $(if ($left.Count -gt 1) { " are there - copy one" } else { " is there - copy it" }) + " back to nozzle-calibration.json") }
            if (@($extra.unreadable).Count) { $segs += ("the bytes of an earlier file that could not be read are kept as " + (@($extra.unreadable) -join " and ")) }
            if ([int]$extra.history -gt 0) { $segs += ([string][int]$extra.history + " earlier version" + $(if ([int]$extra.history -gt 1) { "s are" } else { " is" }) + " in data-history/nozzle-calibration.json - History -> restore is the way back") }
            $r.problem = "Calibration file missing - not seeded; " + ($segs -join "; ")
            $r.code = "calibration_missing_copy"
        }
        return $r
    }
    $r.exists = $true
    $d = $null
    try { $d = [System.IO.File]::ReadAllText($calibFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $d = $null }
    if ($d -and $d.nozzles -and (@("nozzle_1", "top_camera_legacy") -contains (Get-CalibFrame $d))) {
        $r.data = $d
        return $r
    }
    if (Test-Path -LiteralPath ($calibFile + ".bak")) {
        $r.problem = "Calibration file unreadable - not replaced; the previous copy is nozzle-calibration.json.bak"
    } else {
        $r.problem = "Calibration file unreadable - not replaced; there is no nozzle-calibration.json.bak to go back to"
    }
    return $r
}

# Brings a calibration object read from the file (or sent by the page) into the nozzle_1
# frame, in place. Returns $true when it re-expressed a top_camera_legacy file, which the
# caller then writes; a nozzle_1 object only gets its offset_frame tag.
#   top_link            = old nozzle 1 offset (the imprint)
#   offset_N            = old offset_N - old nozzle 1 offset, for every nozzle (nozzle 1 -> 0, 0)
#   bottom_camera_center = old centre - old nozzle 1 offset, when the operator had set it
# What was subtracted is recorded in offset_frame_migrated, so it can be undone by hand.
function Convert-CalibToNozzle1Frame($data) {
    $frame = Get-CalibFrame $data
    if ($frame -ne "top_camera_legacy") {
        if ($frame -eq "nozzle_1" -and -not $data.offset_frame) {
            Add-Member -InputObject $data -NotePropertyName offset_frame -NotePropertyValue "nozzle_1" -Force
        }
        return $false
    }
    $now = (Get-Date).ToUniversalTime()
    # Invariant: on a Persian-locale PC the current culture writes the Persian calendar.
    $day = $now.ToString("yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture)
    $n1 = $data.nozzles."1"
    $ox = 0.0
    $oy = 0.0
    $imprint = (Test-FiniteNumber $n1.offset_x_mm 1000) -and (Test-FiniteNumber $n1.offset_y_mm 1000)
    if ($imprint) {
        $ox = [double]$n1.offset_x_mm
        $oy = [double]$n1.offset_y_mm
        # Never over a top_link already there: that one was measured.
        if ($null -eq $data.top_link) {
            Add-Member -InputObject $data -NotePropertyName top_link -NotePropertyValue ([ordered]@{ x_mm = $ox; y_mm = $oy; source = [string]$n1.offset_source }) -Force
        }
    }
    foreach ($p in @($data.nozzles.PSObject.Properties)) {
        $n = $p.Value
        if ($null -eq $n) { continue }
        if ($p.Name -eq "1") {
            # The source keeps its "imprint" start: it says where nozzle 1's figure came from,
            # and the figure now lives in top_link.
            Add-Member -InputObject $n -NotePropertyName offset_x_mm -NotePropertyValue 0.0 -Force
            Add-Member -InputObject $n -NotePropertyName offset_y_mm -NotePropertyValue 0.0 -Force
            Add-Member -InputObject $n -NotePropertyName offset_source -NotePropertyValue ([string]$n.offset_source + " - moved to top_link " + $day + "; nozzle 1 is the reference, offset 0 by definition") -Force
            continue
        }
        if (-not ((Test-FiniteNumber $n.offset_x_mm 1e6) -and (Test-FiniteNumber $n.offset_y_mm 1e6))) { continue }
        Add-Member -InputObject $n -NotePropertyName offset_x_mm -NotePropertyValue ([Math]::Round([double]$n.offset_x_mm - $ox, 6)) -Force
        Add-Member -InputObject $n -NotePropertyName offset_y_mm -NotePropertyValue ([Math]::Round([double]$n.offset_y_mm - $oy, 6)) -Force
        if ($ox -ne 0 -or $oy -ne 0) {
            Add-Member -InputObject $n -NotePropertyName offset_source -NotePropertyValue ([string]$n.offset_source + " (re-expressed relative to nozzle 1 " + $day + ")") -Force
        }
    }
    $c = $data.bottom_camera_center
    $shifted = $false
    if ($c -and $c.set_by_operator -eq $true -and (Test-FiniteNumber $c.x_mm 1e6) -and (Test-FiniteNumber $c.y_mm 1e6)) {
        Add-Member -InputObject $c -NotePropertyName x_mm -NotePropertyValue ([Math]::Round([double]$c.x_mm - $ox, 6)) -Force
        Add-Member -InputObject $c -NotePropertyName y_mm -NotePropertyValue ([Math]::Round([double]$c.y_mm - $oy, 6)) -Force
        Add-Member -InputObject $c -NotePropertyName frame -NotePropertyValue "nozzle_1" -Force
        $shifted = $true
    }
    Add-Member -InputObject $data -NotePropertyName offset_frame -NotePropertyValue "nozzle_1" -Force
    Add-Member -InputObject $data -NotePropertyName offset_frame_migrated -NotePropertyValue ([ordered]@{
        from = "top_camera_legacy"; at = $now.ToString("o"); subtracted_x_mm = $ox; subtracted_y_mm = $oy; bottom_camera_center_shifted = $shifted
    }) -Force
    Add-Member -InputObject $data -NotePropertyName last_updated -NotePropertyValue $now.ToString("o") -Force
    return $true
}

# Is this parsed calibration one the server accepts as a saved file? "" when it is, else the refusal sentence /api/calibration/save gives (extracted from that
# route unchanged so that a history restore (P3) is held to the SAME check): it must be JSON with nozzles, in a frame this server knows; and in the nozzle_1 frame
# nozzle 1's offset must be 0 by definition (the imprint goes to top_link). Pure.
function Get-CalibBodyProblem($data) {
    $frame = Get-CalibFrame $data
    if (-not $data -or -not $data.nozzles -or (@("nozzle_1", "top_camera_legacy") -notcontains $frame)) { return "Calibration not saved: not valid calibration JSON" }
    if ($frame -eq "nozzle_1" -and $data.nozzles."1") {
        $n1 = $data.nozzles."1"
        $bad = $false
        foreach ($v in @($n1.offset_x_mm, $n1.offset_y_mm)) {
            if ($null -ne $v -and -not (Test-FiniteNumber $v 0)) { $bad = $true }
        }
        if ($bad) { return "Calibration not saved: nozzle 1 offset must be 0 - the imprint goes to top_link" }
    }
    return ""
}

# The first nozzle a calibration would turn from a MEASURED or operator-set offset (Test-NozzleOffsetIsKept: calibrated, or a source that is not the factory file's) back
# into exactly the FACTORY SEED, or $null when there is none: @{ nozzle; why }, why being what Get-FactorySeedState says the old offset is. P1's refusal
# (nozzle_measured_to_seed), now one function so that /api/calibration/save (the page's body) and a history restore (P3: the version's bytes) are held to the SAME rule: no
# route puts the factory figure back over a measurement on purpose (the seed route never touches such a nozzle). $cur is the calibration on disk and $new the one that would
# replace it, both already in the nozzle_1 frame (Convert-CalibToNozzle1Frame, on objects the caller owns: this function changes neither). A nozzle that is hand-edited
# (the factory source text, other figures) is NOT in the rule: typing the factory figures back is a legitimate way to restore the seed. Pure.
function Get-CalibSeedLoss($cur, $new) {
    if ($null -eq $cur -or $null -eq $new -or -not $cur.nozzles -or -not $new.nozzles) { return $null }
    foreach ($sp in @($new.nozzles.PSObject.Properties)) {
        $sk = [string]$sp.Name
        if ($sk -notmatch '^[0-9]{1,2}$') { continue }
        $si = [int]$sk
        $sOld = $cur.nozzles.$sk
        if ($null -eq $sOld -or -not (Test-NozzleOffsetIsKept $sOld $si)) { continue }
        $sNew = $sp.Value
        if ($null -ne $sNew -and (Get-FactorySeedState $sNew $si).seed) { return @{ nozzle = $si; why = [string](Get-FactorySeedState $sOld $si).why } }
    }
    return $null
}

# Writes nozzle-calibration.json so that a failure at any point leaves a whole file behind:
# the new one is written to .tmp (UTF-8 without BOM, which Python's json reads as it is) and
# swapped in with File.Replace, which keeps the current file as .bak in the same call - the
# Win32 ReplaceFile on Windows, link + rename on .NET Core. Move-Item -Force, used before, deletes
# the file and then renames .tmp onto it, so for that moment there was no file at all.
# Returns "" when written, otherwise why not.
# A current file that is itself unreadable is kept as .unreadable instead, so it never
# replaces the last good .bak. A file still in the top_camera_legacy frame is also copied, once,
# to nozzle-calibration.top_camera_legacy.json, which nothing rotates.
# A missing file with a .bak or .tmp beside it is refused (Read-CalibFile), not written.
# P3 (2026-11-11): the file it replaces is first copied into data-history/nozzle-calibration.json/ (Add-HistoryCopy), BEFORE the swap, and a copy that cannot be made
# refuses the write ("History copy failed: ..."; nothing written). $reason names what wrote (default: the route being served). A history RESTORE passes the version's
# exact bytes ($rawBytes, written as they are) and $restore: it may then go over a missing file that has its .bak or .tmp beside it, which is the very case where an operator
# has to put a saved version back. It writes through its OWN temporary (nozzle-calibration.json.restore.tmp), never the .tmp a cut-off write may have left: that file is a
# complete copy of a newer calibration the operator was told to copy back by hand, and a restore must not overwrite or consume it. The .bak is left as it is when the file
# was missing (when the file exists the swap keeps the file it replaces as .bak, as every write does; that file is in the history too).
# H2 (2026-11-11): the temporary is written as the strong writers write theirs (Write-JsonAtomic, Write-JobBytesAtomic, Write-HistoryBytes): a FileStream opened
# WriteThrough, Flush(), and Flush($true) where the runtime has that overload (looked for, never assumed: $script:fsFlushToDisk), and the swap is tried up to four
# times on an IOException or an UnauthorizedAccessException with 50 ms between the tries (.NET on Windows can report a target another process holds for a moment either
# way, and a file whose delete is pending as an access error; which one it is was NOT verified on the machine PC; a refusal that is permanent costs three waits of 50 ms
# and is then refused with its reason, as before), so the instant at which the journal service's config watcher (Python's open() does not share DELETE) or an
# antivirus scan holds the file no longer fails a save. Before this it was WriteAllBytes / WriteAllText and ONE File.Replace. What did NOT change, on purpose: the
# fixed temporary name (.tmp; .restore.tmp for a restore), because Read-CalibFile treats a .tmp or .bak beside a missing file as «copy it back, do not seed»; the
# .bak, the .unreadable keep and the legacy copy. The four writers of this server are deliberately NOT one primitive (recorded non-goal, docs/CYCLE-DATA.md: their
# temporary names, backups and refusals differ, and a merge would change one of them while claiming to change none).
# Test seams (null here): $script:calibBeforeFlush (a scriptblock called with the temporary and the final path after the bytes are written and before the flush: a
# throw is a flush the disk refused; it is not retried), $script:calibBeforeSwap (the same arguments, before each swap attempt: an IOException or an
# UnauthorizedAccessException is a transient lock) and $script:calibLastFlush, a record and not a switch: "" before a write, "stream" once Flush() returned, "disk" once
# Flush($true) returned as well (only on a runtime that has the overload), so a test can see which flush a write reached.
# ⚠ Not a safety function, and it adds none: it makes a position file more likely to reach the disk whole. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
# Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Write-CalibFile($data, [byte[]]$rawBytes = $null, [bool]$restore = $false, [string]$reason = "") {
    $tmp = $calibFile + ".tmp"
    if ($restore) { $tmp = $calibFile + ".restore.tmp" }
    $cur = Read-CalibFile
    if (-not $cur.exists -and $cur.problem -and -not ($restore -and [string]$cur.code -eq "calibration_missing_copy")) { return $cur.problem }
    $hc = Add-HistoryCopy $calibFile $reason
    if (-not $hc.ok) { return [string]$hc.why }
    try {
        $body = $rawBytes
        if ($null -eq $body) {
            $json = $data | ConvertTo-Json -Depth 8
            $body = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
        }
        if ($null -eq $script:fsFlushToDisk) { $script:fsFlushToDisk = [bool]([System.IO.FileStream].GetMethod('Flush', [type[]]@([bool]))) }
        $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
        $script:calibLastFlush = ""
        try {
            $fs.Write($body, 0, $body.Length)
            if ($null -ne $script:calibBeforeFlush) { & $script:calibBeforeFlush $tmp $calibFile }
            $fs.Flush()
            $script:calibLastFlush = "stream"
            if ($script:fsFlushToDisk) { $fs.Flush($true); $script:calibLastFlush = "disk" }
        } finally { $fs.Dispose() }
        $keep = ""
        if ($cur.exists) {
            $legacy = Join-Path (Split-Path -Parent $calibFile) "nozzle-calibration.top_camera_legacy.json"
            if ($cur.data -and (Get-CalibFrame $cur.data) -eq "top_camera_legacy" -and -not (Test-Path -LiteralPath $legacy)) {
                Copy-Item -LiteralPath $calibFile -Destination $legacy -ErrorAction Stop
            }
            $keep = $(if ($cur.data) { $calibFile + ".bak" } else { $calibFile + ".unreadable" })
        }
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                if ($null -ne $script:calibBeforeSwap) { & $script:calibBeforeSwap $tmp $calibFile }
                if ($cur.exists) { [System.IO.File]::Replace($tmp, $calibFile, $keep) } else { [System.IO.File]::Move($tmp, $calibFile) }
                break
            } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                if ($attempt -ge 4) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
        # Recorded once the file is in place, with the request that wrote it. The content is the
        # journal service's to keep (its config watcher). Write-Journal never throws.
        Write-Journal "calibration.saved" "nozzle-calibration.json written." @{ route = [string]$script:journalRoute; file = "nozzle-calibration.json"; previous_kept_as = $(if (-not $cur.exists) { "" } elseif ($cur.data) { "nozzle-calibration.json.bak" } else { "nozzle-calibration.json.unreadable" }) }
        return ""
    } catch {
        $msg = "could not write nozzle-calibration.json: " + $_.Exception.Message
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        return $msg
    }
}

# ---- Production-cycle data (plan step 15, 2026-10-21): feeders, pick depths, the board surface, tips, packages, the reject station ----
# The server owns this data, in feeders.json and cycle.json beside machine-state.json. Both are machine data and are gitignored.
# docs/CYCLE-DATA.md has the schema, the routes and the refusal codes. The conventions every function below uses:
#  - A depth is millimetres BELOW home, positive down (the head's own convention, /api/head/z-to). It is a COMMANDED depth:
#    the head board acknowledges nothing, so a stored depth is what this server sent, not where a lift is.
#  - A tip delta, delta_n, is the depth nozzle n reaches a contact point at, minus the depth the reference nozzle reaches the
#    same point at: delta_n = D_n - D_ref. A longer tip touches shallower, so its delta is negative. C6's focus depths follow the
#    same definition: delta_n = (focus_n - focus_ref) / z_pulses_per_mm.
#  - A depth referred to the reference nozzle (a feeder's pick depth, the board's surface) is the depth the reference nozzle
#    would reach: ref = D_n - delta_n, and the depth for nozzle n is D_n = ref + delta_n.
#  - A missing or unusable input is a problem code, never a number. A route's text is read with the invariant culture, and a
#    NaN, an infinity or a value outside its bound is refused before anything is written.
# Every pure function returns @{ mm; problem; why }: problem is a code ('' when there is a number), why is the sentence to show.
# ⚠ Residuals, restated where a function records or works out a depth: the E-stop is single-channel and needs a person, and it
# is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected;
# the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z
# lifts (the effect of 106r is unproven). Nothing in this section is a safety function, and no depth here is a measurement of
# a lift. Only the feeder visit moves anything, and it does so through Start-GantryMoveTo, with that function's gates.

# The feeders the machine has (the vendor's 80), the touch points the board surface keeps, and the distance within which two
# touches count as the same spot. $cycleReachMm is the distance within which a nozzle counts as over a feeder's pocket when its
# pick depth is recorded: a stated tolerance on the server's own belief of where the nozzle is (the gantry counter, plus the
# calibration's offsets). It is not a sensor and it sees nothing; it refuses a depth recorded with the nozzle plainly off the pocket.
$cycleFeederCount = 80
$cycleBoardMax = 200
$cycleTouchPairMm = 1.0
$cycleReachMm = 1.0
# The file state the server loaded at start-up (its problem text, '' when cycle.json was read). Read by Get-CycleView.
$script:cycleLoadProblem = ""
$script:feedersLoadProblem = ""

# The nominal thickness of each package, in mm, until the operator measures it (/api/cycle/package).
function Get-CyclePackageNominal {
    return [ordered]@{ '0201' = 0.23; '0402' = 0.35; '0603' = 0.45; '0805' = 0.6; '1206' = 0.6 }
}

# ---- The ONE comparison of two datums (P1, 2026-11-11) -----------------------------------------------------------------------
# Is a point taught under (recId, recSource) in the frame of the datum in force (nowId, nowSource)? Every consumer asks this one
# function: the run check's warnings (Test-RunOtherDatum, cycle.ps1), the visit and tip-preview answers, the board surface, the
# fiducials, the coverage table, the frame check. The page has the same function, datumFrameVerdict, and scripts/fixtures/
# datum_frame_cases.json is the table both are run against (scripts/test_frame_identity.ps1 and scripts/test_frame_page.mjs), so
# the two cannot drift apart without a test failing. The answer is a verdict, never a refusal: a point in another frame is SHOWN,
# not refused and never re-based (docs/SAFETY-RESIDUALS.md, step 15), and nothing here shifts a stored point.
#   no_datum             nothing in force: nothing to compare with (neither same nor other).
#   same_id              the ids are equal: a home-switch frame's stable id, or the very datum event of a mark or a corner reference.
#   same_unsigned        both are home-switch frames and the record's id is NOT a stable one: it was taught before home-switch datums
#                        had a stable id, when every Reset made a random one. Taken as the same frame (what the vendor-era rule said),
#                        and named «unsigned»: nothing vouches that the homing setup was the same then.
#   other_frame_changed  both are home-switch frames, the record's id is a stable one and it differs: the homing setup (a sensor, a gap,
#                        a stroke, x_sign, a scale, the stop position after homing, the creep speed) is not what it was when the point was taught.
#   other_event          the same one-off source (mark / corner_manual) but another datum event: not reproducible.
#   other_source         the sources differ, or the record's is unknown (an id that is not a stable one, with no source), or the
#                        record has no id at all (it cannot be said which frame it was taught in).
# A record with no source but a stable id ("sh-...") is a home-switch record: the id says what the source would. The board's touch
# points and the fiducials store no datum_source, so this is how they are judged.
# ⚠ Not a safety function. It decides what is SHOWN as stale; it makes no position right and refuses no move. Residuals, restated: the
# E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. The homing repeatability
# is NOT MEASURED: «same frame» means the same corner to within a number nobody has measured yet.
function Test-DatumIdStable([string]$id) {
    return $id.StartsWith("sh-", [System.StringComparison]::Ordinal)
}
function Get-DatumFrameVerdict([string]$recId, [string]$recSource, [string]$nowId, [string]$nowSource) {
    $v = @{ how = "other_source"; same = $false; other = $true; unsigned = $false; why = "" }
    if ($nowId -eq "") {
        $v.how = "no_datum"; $v.other = $false
        $v.why = "no datum is in force, so nothing can be compared"
        return $v
    }
    if ($recId -ceq $nowId) {
        $v.how = "same_id"; $v.same = $true; $v.other = $false
        return $v
    }
    # A record with no datum id at all cannot be said to be in any frame (a hand-edited file, or a record that never had one): shown as
    # another source, never as «unsigned», which is for a record that HAS an id from before the ids were stable.
    if ($recId -eq "") {
        $v.why = "it carries no datum id, so it cannot be said which frame it was taught in"
        return $v
    }
    $recSrc = $recSource
    if ($recSrc -eq "" -and (Test-DatumIdStable $recId)) { $recSrc = "switch_home" }
    if ($recSrc -ceq "switch_home" -and $nowSource -ceq "switch_home") {
        if (Test-DatumIdStable $recId) {
            $v.how = "other_frame_changed"
            $v.why = "the homing setup changed since it was taught (the home-switch frame it was taught in has another signature than the one in force)"
            return $v
        }
        $v.how = "same_unsigned"; $v.same = $true; $v.other = $false; $v.unsigned = $true
        $v.why = "it was taught before home-switch datums had a stable id: taken as the same frame, unsigned"
        return $v
    }
    if ($recSrc -ceq $nowSource -and $recSrc -ne "") {
        $v.how = "other_event"
        $v.why = ("it was taught under another datum of the same kind (" + $recSrc + "), and such a datum is not reproducible")
        return $v
    }
    $recSrcText = $(if ($recSrc -eq "") { "unknown" } else { $recSrc })
    $v.why = ("it was taught under a datum from another source (" + $recSrcText + ") than the one in force (" + $(if ($nowSource -eq "") { "unknown" } else { $nowSource }) + ")")
    return $v
}
# True when the record is in the frame in force (same_id or same_unsigned); false for other and for no datum.
function Test-DatumSameFrame([string]$recId, [string]$recSource, [string]$nowId, [string]$nowSource) {
    return [bool](Get-DatumFrameVerdict $recId $recSource $nowId $nowSource).same
}

# ---- The bottom camera's centre carries the frame it was taught in (H3, 2026-11-11: «a position he saved stays until he changes or recalibrates it») ----
# bottom_camera_center is the gantry position with nozzle 1's axis on the bottom camera's image centre. It is a gantry COORDINATE, so it belongs to the
# frame (the datum) it was taught in, and every nozzle's offset is worked out from it (offset_n = centre - where the gantry stood with n centred) and
# move-to-bottom-cam drives to it. Until H3 only set-cam-center and apply-offsets stamped it, and the page's whole-file save (/api/calibration/save,
# which the wizard's step 2b and the hand calibration use) wrote it with no stamp at all, so a centre taught in one frame could be used in another without a
# word, and an offset re-measured against it (centre - gantry now) silently carried the difference into every pick and place of that nozzle.
# The stamp is two fields on the centre, datum_id and datum_source, read ONLY through the ONE shared comparison (Get-DatumFrameVerdict, run against
# scripts/fixtures/datum_frame_cases.json with the page's twin):
#   - set-cam-center stamps the datum in force (id and source); apply-offsets keeps the id the measurement session ran under (its body's datum_id, and its
#     datum_source when the body has one: it is the SESSION's datum, which is not necessarily the one in force now, and that must stay);
#   - /api/calibration/save stamps the datum in force ONLY when the centre's numbers CHANGE against the stored file; when they do not change it keeps the
#     stored stamp. The stamp is therefore the SERVER's decision: a page that omits the field cannot erase a stamp and one that forges it cannot invent one
#     (Update-CalibCentreStamp). A datum is «in force» only while datum_set is true (Get-DatumInForce): the server never clears datum_id, it only sets datum_set to
#     false (a STOP, a Disarm, a ZMC reconnect), so the id alone names the datum that WAS in force, and a coordinate read with no datum is stamped with none.
#     A changed centre that CARRIES a stamp of its own (whatever it says: the stored one, another, or only a source) is a copy of an older centre (a stale tab) or a
#     hand-made request: it cannot be vouched for, so it is stored UNSTAMPED and is never stamped current. Only a changed centre with NO stamp, marked as set by
#     the operator, is a re-teach (what the page always sends) and is stamped. A placeholder (not set by the operator) is never stamped.
#   - A centre with NO stamp (taught before H3) is allowed and called «unsigned»: it is used as it is and SHOWN as unsigned. It is not refused, and it is not
#     treated as «another frame» either, which is what Get-DatumFrameVerdict says of a record with no id (Get-BottomCamFrame handles this case first).
# The verdict is SHOWN, never a refusal and never a re-basing (P1's rule): move-to-bottom-cam still moves, and its answer carries the verdict and a Persian
# sentence; the page asks one question before it moves, and before it writes an offset worked out from a centre of another frame. No motion gate was added or
# removed here, nothing is clamped and no number is shifted.
# ⚠ What it does NOT protect, and must not be read as doing: (1) the stamp is the datum in force when the SERVER received the save, not when the gantry was
# read (the page reads the status and saves a moment later; a Reset between the two, which the page's own routines do not allow, would stamp the new datum on
# a coordinate read under the old one). (2) A stale second tab that saves OLD numbers back over a newer centre carrying NO stamp of its own (a tab that
# loaded a file whose centre was unsigned) is stamped current: the server cannot tell it from a re-teach. A stale tab whose copy carries ANY stamp (the old
# one, or the stored one) is detected: its centre is stored unsigned, not current. (3) «Same frame» means the same Home corner, not the same point: the
# repeatability of Home is NOT MEASURED. (4) None of this says the centre is RIGHT; it says which frame it was taught in. (5) A body with NO usable centre
# object is saved as it is, which drops a taught centre from the file: it is NAMED (centre_dropped in the answer and in the last message), not refused.
# (6) The part-check station (vision_session.py, centre minus the nozzle's seed offset) and the 0201 plans fed from the page's copy of the calibration
# use the centre with no verdict at all: only move-to-bottom-cam and the page's own writers are covered here. Not a safety function. Residuals, restated:
# the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit;
# racking (Y1 against Y2) undetected; each vendor board acknowledges nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
# The datum in force RIGHT NOW as { id, source }: the id and source of machineState only while datum_set is true, and empty strings otherwise. The server never
# clears datum_id (Enter-SafeState, the ZMC reconnect and the homing routes only set datum_set to false), so reading the id alone would call a datum that a STOP or
# a controller reboot has already invalidated «in force»; the page's own bcfNow() reads it the same way. Pure: it changes nothing.
function Get-DatumInForce {
    $r = [ordered]@{ id = ""; source = "" }
    if ([bool]$machineState.datum_set) {
        $r.id = [string]$machineState.datum_id
        $r.source = [string]$machineState.datum_source
    }
    return $r
}
# The two Persian sentences the frame verdict and the page's BCF block both say. Held EQUAL to scripts/fixtures/datum_frame_cases.json (bcf_texts_fa) by both test files,
# so the server's words and the page's words cannot drift apart. The first says how to teach the centre again: the button REPLACES the saved centre with where the gantry
# stands now, so nozzle 1 must be centred first. The second is the Home note, which does not claim Home's repeatability is measured or not (the Feeders card says that).
function Get-BcfReteachFa {
    return 'برای ثبت دوبارهٔ مرکز: اول نوک نازل ۱ را با جوگ دقیقاً وسط تصویر دوربین پایین بیاورید و بعد «⌂ ثبت مرکز دوربین» را بزنید. این دکمه مرکز ذخیره‌شده را با جای فعلی گانتری جایگزین می‌کند، پس وقتی نازل ۱ روی مرکز نیست نزنید.'
}
function Get-BcfHomeNoteFa {
    return 'تکرارپذیری Home را «ثبت انحراف مرجع بعد از ریست» در کارت فیدرها می‌سنجد و وضعیتش (اندازه‌گیری شده یا نه) همان‌جا نوشته است. «همان مرجع» یعنی همان گوشهٔ Home، نه این‌که Home هر بار دقیقاً همان نقطه را بدهد؛ این جمله آن را اندازه‌گیری‌شده فرض نمی‌کند.'
}
# The datum source as a Persian word, the same words as the page's datumSourceFa (held equal by scripts/fixtures/datum_frame_cases.json, source_names_fa).
function Get-DatumSourceFa([string]$source) {
    if ($source -ceq "switch_home") { return 'Home روی سنسورها' }
    if ($source -ceq "mark") { return 'علامت مرجع' }
    if ($source -ceq "corner_manual") { return 'گوشهٔ دستی' }
    if ($source -eq "") { return 'نامعلوم' }
    return $source
}
# One field of a centre's stamp as text, "" when there is none (a missing field, null, or text that is only white space).
function Get-CentreStampText($centre, [string]$field) {
    if ($null -eq $centre) { return "" }
    $v = $null
    try { $v = $centre.$field } catch { $v = $null }
    if ($null -eq $v) { return "" }
    $s = [string]$v
    if ($s.Trim() -eq "") { return "" }
    return $s
}
# True when the centre holds an x_mm and a y_mm that are both finite numbers (what move-to-bottom-cam needs, and what a stamp can be about).
function Test-CentreNumbers($centre) {
    if ($null -eq $centre) { return $false }
    return ((Test-FiniteNumber $centre.x_mm 1e6) -and (Test-FiniteNumber $centre.y_mm 1e6))
}
# The frame verdict of a stored centre against the datum in force: an ordered record that move-to-bottom-cam answers with.
#   frame  same | other | unsigned | no_datum          how  the shared verdict's how, or «unstamped» for a centre with no stamp
#   same   other   unsigned                              booleans; unsigned is true for a centre with no stamp and for a legacy home-switch id
#   why    the English reason          frame_fa  the Persian sentence the page shows
# Pure: it reads $machineState through its arguments only and changes nothing.
function Get-BottomCamFrame($centre, [string]$nowId, [string]$nowSource) {
    $cid = Get-CentreStampText $centre "datum_id"
    $csrc = Get-CentreStampText $centre "datum_source"
    $r = [ordered]@{
        frame = "no_datum"; how = "no_datum"; same = $false; other = $false; unsigned = $false; why = ""
        centre_datum_id = $(if ($cid -eq "") { $null } else { $cid }); centre_datum_source = $(if ($csrc -eq "") { $null } else { $csrc })
        datum_id = $(if ($nowId -eq "") { $null } else { $nowId }); datum_source = $(if ($nowSource -eq "") { $null } else { $nowSource })
        frame_fa = ""
    }
    if ($nowId -eq "") {
        $r.why = "no datum is in force, so the centre cannot be compared with anything"
        $r.frame_fa = 'مرجعی در کار نیست، پس مرکز دوربین پایین با هیچ مرجعی مقایسه نشد.'
        return $r
    }
    if ($cid -eq "") {
        $r.frame = "unsigned"; $r.how = "unstamped"; $r.unsigned = $true
        $r.why = "the centre carries no datum id (it was taught before centres were stamped), so it cannot be said which frame it was taught in; it is used as it is, not refused"
        $r.frame_fa = 'مرکز دوربین پایین «بدون مهر قاب» است (قبل از این‌که مرکز با مرجعش مهر شود ثبت شده)، پس معلوم نیست در کدام مرجع گرفته شده. همان‌طور که هست به کار رفت و رد نشد. ' + (Get-BcfReteachFa)
        return $r
    }
    $v = Get-DatumFrameVerdict $cid $csrc $nowId $nowSource
    $r.how = [string]$v.how; $r.same = [bool]$v.same; $r.other = [bool]$v.other; $r.unsigned = [bool]$v.unsigned; $r.why = [string]$v.why
    $nowSrcFa = Get-DatumSourceFa $nowSource
    if ($v.other) {
        $r.frame = "other"
        $r.frame_fa = 'هشدار: مرکز دوربین پایین با مرجع «' + $cid + '» (' + (Get-DatumSourceFa $csrc) + ') ثبت شده، ولی مرجع گانتری الان «' + $nowId + '» (' + $nowSrcFa + ') است. ' +
            'مختصاتی که در مرجع دیگری ثبت شده ممکن است جای دیگری از دستگاه باشد؛ گانتری به نقطه‌ای که از همین مرکز حساب می‌شود (مرکز منهای آفست نازل) حرکت کرد، و آفستِ هر نازلی که با همین مرکز اندازه بگیرید هم همین جابه‌جایی را به خود می‌گیرد. ' +
            (Get-BcfReteachFa) + ' حرکت رد نشد: این فقط نشان داده می‌شود.'
        return $r
    }
    $r.frame = "same"
    $r.frame_fa = 'مرکز دوربین پایین با همین مرجع فعلی (' + $nowSrcFa + ') ثبت شده است.'
    if ($nowSource -ceq "switch_home") {
        $r.frame_fa += ' ' + (Get-BcfHomeNoteFa)
    }
    if ($v.unsigned) {
        $r.frame_fa += ' این مرکز قبل از شناسهٔ پایدار Home ثبت شده («بدون امضا»: شناسه دارد، ولی شناسهٔ تصادفی قدیمی است؛ این غیر از «بدون مهر قاب» است که هیچ شناسه‌ای ندارد): همان قاب گرفته شد، ولی چیزی تضمین نمی‌کند که تنظیم Home آن روز همین بوده است.'
    }
    return $r
}
# What /api/calibration/save does with the centre's stamp (the rules are in the comment above). $body is the parsed body the page sent (it is changed in place:
# its bottom_camera_center gets datum_id and datum_source set by THIS function, whatever the page put there) and $stored the parsed file on disk, or $null when
# there is none that could be read. Returns an ordered record: action none (the body has no centre object, nothing is stamped), kept (the numbers did not change:
# the stored stamp is written back, the body's own is discarded), stamped (they changed, the centre carries no stamp of its own and a datum is in force: that
# datum), unsigned (they changed and nothing can be claimed: no datum is in force, or the centre is a placeholder not set by the operator: no stamp), cleared (they
# changed and the centre carries a stamp of its own, or its numbers are not numbers: no stamp), plus datum_id, datum_source, why and centre_dropped (true when the
# body holds no usable centre object although the file holds a taught one: the save drops it, and says so). The numbers are compared to $centreSameMm: the page
# sends back the numbers it read, which round-trip, so «the same» is exact to a nanometre and a change of one command step (10 um) or one micron is a change.
function Update-CalibCentreStamp($body, $stored) {
    $centreSameMm = 1e-9
    $res = [ordered]@{ action = "none"; datum_id = $null; datum_source = $null; why = ""; centre_dropped = $false }
    if ($null -eq $body) { return $res }
    $c = $body.bottom_camera_center
    $storedC = $null
    if ($null -ne $stored) { $storedC = $stored.bottom_camera_center }
    if ($null -eq $c -or -not ($c -is [System.Management.Automation.PSCustomObject])) {
        # Nothing to stamp. A taught centre in the file is dropped by this save (the body is written as it is): that is NAMED, never silent.
        if ($storedC -is [System.Management.Automation.PSCustomObject] -and $storedC.set_by_operator -eq $true -and (Test-CentreNumbers $storedC)) {
            $res.centre_dropped = $true
            $res.why = "the request holds no bottom_camera_center object, so the centre the file holds (taught by the operator) is no longer in it after this save"
        }
        return $res
    }
    $sId = Get-CentreStampText $storedC "datum_id"
    $sSrc = Get-CentreStampText $storedC "datum_source"
    $bId = Get-CentreStampText $c "datum_id"
    $bSrc = Get-CentreStampText $c "datum_source"
    $newOk = Test-CentreNumbers $c
    $oldOk = Test-CentreNumbers $storedC
    $unchanged = $false
    if ($newOk -and $oldOk) {
        $unchanged = ([Math]::Abs([double]$c.x_mm - [double]$storedC.x_mm) -lt $centreSameMm -and [Math]::Abs([double]$c.y_mm - [double]$storedC.y_mm) -lt $centreSameMm)
    }
    $id = ""
    $src = ""
    if ($unchanged) {
        $res.action = "kept"
        $id = $sId; $src = $sSrc
    } elseif (-not $newOk) {
        $res.action = "cleared"
        $res.why = "the centre's x_mm and y_mm are not both finite numbers, so no frame is claimed for it"
    } elseif ($bId -ne "" -or $bSrc -ne "") {
        $res.action = "cleared"
        $res.why = "the centre changed and carries a stamp of its own (a copy of an older centre, a stale tab or a hand-made request), which cannot be vouched for: it is stored unsigned and is not stamped current"
    } elseif ($c.set_by_operator -ne $true) {
        $res.action = "unsigned"
        $res.why = "the centre is not marked as set by the operator (a placeholder), so no frame is claimed for it"
    } else {
        $inForce = Get-DatumInForce
        if ($inForce.id -ne "") {
            $res.action = "stamped"
            $id = $inForce.id; $src = $inForce.source
        } else {
            $res.action = "unsigned"
            $res.why = "the centre changed while no datum was in force, so there is no frame to stamp it with"
        }
    }
    Add-Member -InputObject $c -NotePropertyName datum_id -NotePropertyValue $(if ($id -eq "") { $null } else { $id }) -Force
    Add-Member -InputObject $c -NotePropertyName datum_source -NotePropertyValue $(if ($src -eq "") { $null } else { $src }) -Force
    $res.datum_id = $(if ($id -eq "") { $null } else { $id })
    $res.datum_source = $(if ($src -eq "") { $null } else { $src })
    return $res
}

# A feeder record as it is when nothing is known about the feeder yet. Taught fields are null until the operator teaches them.
function New-FeederRecord {
    return [ordered]@{
        x_mm = $null; y_mm = $null; xy_source = $null; datum_source = $null; datum_id = $null; taught_at = $null
        pocket_angle_deg = 0.0; pocket_angle_source = 'assumed'
        pick_depth_mm = $null; depth_source = $null; depth_nozzle = $null; depth_delta_mm = $null; depth_at = $null
        interval_ms = 50; interval_source = 'legacy'
        tape_settle_ms = 50; tape_settle_source = 'assumed'
        kind = 'unknown'
        advance = 'before_pick'; advance_source = 'assumed'
        enabled = $true
    }
}

# cycle.json as it is when the file does not exist yet, and the value every missing field is read as.
function New-CycleDefaults {
    $nominal = Get-CyclePackageNominal
    $pk = [ordered]@{}
    foreach ($k in $nominal.Keys) { $pk[$k] = [ordered]@{ thickness_mm = [double]$nominal[$k]; source = 'nominal' } }
    return [ordered]@{
        version = 1
        z_timing = [ordered]@{ base_ms = 300.0; ms_per_mm = 100.0; source = 'assumed' }
        r_timing = [ordered]@{ base_ms = 300.0; ms_per_deg = 3.0; source = 'assumed' }
        ref_nozzle = 1
        tips = [ordered]@{}
        board = [ordered]@{ margin_mm = 3.0; points = @() }
        packages = $pk
        place_press_mm = [ordered]@{ mm = 0.0; source = 'assumed' }
        pick_bite_mm = [ordered]@{ mm = 0.0; source = 'assumed' }
        hover_mm = [ordered]@{ mm = 5.0; source = 'assumed' }
        dwell = [ordered]@{ pick_ms = 0; place_ms = 0; source = 'vendor' }
        blow = [ordered]@{ enabled = $false; ms = 120; source = 'assumed' }
        reject = $null
        head_reset_keeps_held = $false
        console_presence_pause = $true
        first_run_done = [ordered]@{ air = $false; pick_to_reject = $false; production = $false }
    }
}

# --- reading and checking values -----------------------------------------------------------------------------------------

# True when $obj (a parsed JSON object or an ordered dictionary) has the property or key $name.
function Test-CycleHas($obj, [string]$name) {
    if ($null -eq $obj) { return $false }
    if ($obj -is [System.Collections.IDictionary]) { return $obj.Contains($name) }
    return ($null -ne $obj.PSObject.Properties[$name])
}

# The value of property or key $name of $obj (null when it is not there).
function Get-CycleValue($obj, [string]$name) {
    if (-not (Test-CycleHas $obj $name)) { return $null }
    if ($obj -is [System.Collections.IDictionary]) { return $obj[$name] }
    return $obj.PSObject.Properties[$name].Value
}

# A number a file or a route sent: a JSON number (not text, not a boolean), finite, and within [$min, $max].
function Test-CycleNumber($v, [double]$min, [double]$max) {
    if (-not (Test-FiniteNumber $v 1e9)) { return $false }
    $d = [double]$v
    return ($d -ge $min -and $d -le $max)
}

# A whole number a file sent: a number in range with no fraction.
function Test-CycleInteger($v, [double]$min, [double]$max) {
    if (-not (Test-CycleNumber $v $min $max)) { return $false }
    return ([Math]::Floor([double]$v) -eq [double]$v)
}

# Shows a number in the messages, with the invariant culture (a Persian-locale PC writes 12.5 as 12.5, not 12,5).
function Format-CycleNum($v) {
    if ($null -eq $v) { return "none" }
    return ([double]$v).ToString("0.###", [System.Globalization.CultureInfo]::InvariantCulture)
}

# A text or a time as cycle.json holds it. ConvertFrom-Json turns an ISO-8601 text into a DateTime under PowerShell 7 (and not under
# 5.1), so a time read back can arrive as a DateTime. It is kept as the "o" text this server wrote (UTC, invariant culture), so the
# same file reads the same on both shells, and the text checks see text.
function ConvertTo-CycleStored($v) {
    if ($v -is [datetime]) { return ([datetime]$v).ToUniversalTime().ToString("o", [System.Globalization.CultureInfo]::InvariantCulture) }
    return $v
}

# The key names of a parsed object or an ordered dictionary, as strings. An empty JSON object has none: PSObject.Properties.Name
# gives one $null for it, which read as a key of '' and refused a fresh cycle.json (its "tips": {}).
function Get-CycleKeys($obj) {
    $out = New-Object System.Collections.ArrayList
    if ($obj -is [System.Collections.IDictionary]) { foreach ($k in $obj.Keys) { [void]$out.Add([string]$k) } }
    elseif ($null -ne $obj) { foreach ($p in $obj.PSObject.Properties) { [void]$out.Add([string]$p.Name) } }
    return ,@($out.ToArray())
}

# Echoes a route's text in a message, bounded and without control characters.
function Limit-CycleText($t) {
    $s = ([string]$t) -replace '[\x00-\x1F]', ' '
    if ($s.Length -gt 24) { $s = $s.Substring(0, 24) + "..." }
    return $s
}

# Reads a route's number: finite, within [$min, $max], parsed with the invariant culture. Returns @{ ok; value; why }.
# Text such as NaN, Infinity or -Infinity parses as a number in .NET, so it is refused here by name.
function Read-CycleNumber([string]$text, [double]$min, [double]$max, [string]$name) {
    $r = @{ ok = $false; value = 0.0; why = "" }
    $t = ([string]$text).Trim()
    $d = 0.0
    $parsed = $false
    if ($t -ne "") { $parsed = [double]::TryParse($t, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d) }
    if (-not $parsed) { $r.why = ($name + " must be a number, not '" + (Limit-CycleText $text) + "'"); return $r }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { $r.why = ($name + " must be a finite number, not " + (Format-CycleNum $d)); return $r }
    if ($d -lt $min -or $d -gt $max) { $r.why = ($name + " must be from " + (Format-CycleNum $min) + " to " + (Format-CycleNum $max) + ", not " + (Format-CycleNum $d)); return $r }
    $r.ok = $true
    $r.value = $d
    return $r
}

# Reads a route's whole number, the same way.
function Read-CycleInteger([string]$text, [double]$min, [double]$max, [string]$name) {
    $r = Read-CycleNumber $text $min $max $name
    if ($r.ok -and [Math]::Floor($r.value) -ne $r.value) {
        $r.ok = $false
        $r.why = ($name + " must be a whole number, not " + (Format-CycleNum $r.value))
    }
    return $r
}

# Reads a route's yes or no: true, false, 1 or 0 (any case). Returns @{ ok; value; why }.
function Read-CycleBool([string]$text, [string]$name) {
    $t = ([string]$text).Trim().ToLowerInvariant()
    if ($t -eq "true" -or $t -eq "1") { return @{ ok = $true; value = $true; why = "" } }
    if ($t -eq "false" -or $t -eq "0") { return @{ ok = $true; value = $false; why = "" } }
    return @{ ok = $false; value = $false; why = ($name + " must be true or false, not '" + (Limit-CycleText $text) + "'") }
}

# A feeder or a nozzle key of a file's map: the whole number in [$min, $max] as an int, or $null.
function ConvertTo-CycleIndex([string]$key, [int]$min, [int]$max) {
    $n = 0
    if (-not [int]::TryParse($key, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $null }
    if ($n -lt $min -or $n -gt $max) { return $null }
    return $n
}

# One field of a file's object, when it is there: '' when it is absent (its default applies) or valid, else the sentence.
# $kind is number, integer, bool, text or object. A null is valid only when $nullable.
function Test-CycleField($obj, [string]$name, [string]$kind, [double]$min = 0, [double]$max = 0, [bool]$nullable = $false) {
    if (-not (Test-CycleHas $obj $name)) { return "" }
    $v = Get-CycleValue $obj $name
    if ($null -eq $v) { if ($nullable) { return "" }; return ($name + " is null") }
    $ok = $false
    if ($kind -eq 'number') { $ok = Test-CycleNumber $v $min $max }
    elseif ($kind -eq 'integer') { $ok = Test-CycleInteger $v $min $max }
    elseif ($kind -eq 'bool') { $ok = ($v -is [bool]) }
    elseif ($kind -eq 'text') { $ok = (($v -is [string]) -or ($v -is [datetime])) }
    elseif ($kind -eq 'object') { $ok = (($v -is [System.Collections.IDictionary]) -or ($v -is [System.Management.Automation.PSCustomObject])) }
    if ($ok) { return "" }
    if ($kind -eq 'number' -or $kind -eq 'integer') { return ($name + " is not a " + $kind + " from " + (Format-CycleNum $min) + " to " + (Format-CycleNum $max)) }
    return ($name + " is not a " + $kind)
}

# One field that must be one of a list of words: '' when absent or one of them, else the sentence.
function Test-CycleChoice($obj, [string]$name, [string[]]$allowed, [bool]$nullable = $false) {
    if (-not (Test-CycleHas $obj $name)) { return "" }
    $v = Get-CycleValue $obj $name
    if ($null -eq $v -and $nullable) { return "" }
    # Case-sensitive: "Touch" or "Lift" is not one of the words, as the file must say them (-contains would take them).
    if ($v -is [string] -and ($allowed -ccontains $v)) { return "" }
    return ($name + " must be one of " + ($allowed -join ", "))
}

# A key of a file's map (a feeder, a nozzle) must be written as the server writes it: the number with no sign, no leading zero and
# no space. So "3" and "03" cannot both name feeder 3, and a key that is not the number is refused rather than renamed on write.
function Test-CycleIndexKey([string]$k, [int]$min, [int]$max, [string]$what) {
    $n = ConvertTo-CycleIndex $k $min $max
    if ($null -eq $n) { return ($what + " key '" + $k + "' is not a number from " + $min + " to " + $max) }
    if ([string]$n -cne $k) { return ($what + " key '" + $k + "' is not written as " + $n + " (no sign, zero or space)") }
    return ""
}

# A field the object does not know is refused, not dropped: a hand edit with a misspelt name would otherwise be lost on the next
# write, without a word. $where is the path the sentence names: "" at the top, "tips.2." beneath it.
function Test-CycleKnownKeys($obj, [string[]]$known, [string]$where) {
    foreach ($k in (Get-CycleKeys $obj)) {
        if ($known -cnotcontains $k) { return ($where + $k + " is not a field this server knows") }
    }
    return ""
}

# The fields that have NO default must be present whenever their object is. A value absent from the file is not zero: a reject, a
# touch point or a package with no position, depth or thickness is refused, never read as 0.
function Test-CycleRequired($obj, [string[]]$names, [string]$where) {
    foreach ($n in $names) { if (-not (Test-CycleHas $obj $n)) { return ($where + $n + " is missing") } }
    return ""
}

# What a write would leave on disk, read back by the same checks the reader makes. A change the reader would refuse is refused
# BEFORE anything is written (readback_refused), so no route can leave a file the server refuses to start from. $leaf is the
# file's name ('feeders.json' or 'cycle.json'). Returns '' when the file would read back, else the sentence.
function Get-ReadBackProblem([string]$leaf, $obj) {
    $why = ""
    if ($leaf -eq 'feeders.json') { $why = Test-FeedersShape $obj } else { $why = Test-CycleShape $obj }
    if ($why) { return ("the change would leave " + $leaf + " unreadable (" + $why + ")") }
    return ""
}

# --- the two files: read, check, complete, write ----------------------------------------------------------------------------

# The text of one of the cycle data files -> @{ data; problem }: data is the parsed object only when it is an object of version 1, else problem is the sentence.
# The ONE place that decides it: Read-DataFile reads the file with it, and a history restore (Test-HistoryBytes, P3) checks a version with it, so a restored file
# is judged by exactly what the loader judges.
function Test-DataFileText($text, [string]$label) {
    $r = @{ data = $null; problem = "" }
    $d = $null
    if ($null -ne $text -and ([string]$text).Trim() -ne "") { try { $d = ([string]$text) | ConvertFrom-Json } catch { $d = $null } }
    if ($d -is [System.Management.Automation.PSCustomObject] -and (Test-FiniteNumber $d.version 1000) -and [double]$d.version -eq 1) {
        $r.data = $d
        return $r
    }
    if ($d -is [System.Management.Automation.PSCustomObject]) {
        $r.problem = ($label + " is a version this server does not read - not replaced")
    } else {
        $r.problem = ($label + " is unreadable - not replaced")
    }
    return $r
}

# Reads one of the cycle data files. Returns @{ exists; data; problem }: data is the parsed object only when it is an object of
# version 1; problem is the sentence to refuse with, when the file is there and cannot be read, or when it is MISSING while a
# .bak or a leftover temp file of it is beside it. ⚠ A file that is there and cannot be read is REFUSED and never replaced
# (Read-CalibFile's rule). A missing file with a copy beside it is refused too, so that the defaults never go over the last good
# copy. Read as UTF-8 explicitly, as the rest of this server reads its JSON.
# H2 (2026-11-11): a kept .unreadable copy and a non-empty data-history/<leaf>/ (feeders.json, cycle.json) count as «a copy beside it» too
# (Get-SavedFileExtraCopies), and the refusal then says that History -> restore is the way back: with the file and its .bak both gone the defaults used to be
# shown as a fresh state while the taught positions sat in the history. A restore does not read the file through this function, so it can still make it again.
function Read-DataFile([string]$path, [string]$label) {
    $r = @{ exists = $false; data = $null; problem = "" }
    if (-not (Test-Path -LiteralPath $path)) {
        $left = @()
        if (Test-Path -LiteralPath ($path + ".bak")) { $left += ($label + ".bak") }
        $leaf = Split-Path -Leaf $path
        $dir = Split-Path -Parent $path
        $temps = @()
        try { $temps = @(Get-ChildItem -LiteralPath $dir -Force -Filter ("." + $leaf + ".*.tmp") -ErrorAction SilentlyContinue) } catch { $temps = @() }
        if ($temps.Count -gt 0) { $left += ($label + " temporary copy") }
        $extra = Get-SavedFileExtraCopies $path
        if ($left.Count -gt 0 -or @($extra.unreadable).Count -gt 0 -or [int]$extra.history -gt 0) {
            $segs = @()
            if ($left.Count -gt 0) { $segs += (($left -join " and ") + " is there - copy it back by hand") }
            if (@($extra.unreadable).Count -gt 0) { $segs += ("the bytes of an earlier file that could not be read are kept as " + (@($extra.unreadable) -join " and ")) }
            if ([int]$extra.history -gt 0) { $segs += ([string][int]$extra.history + " earlier version" + $(if ([int]$extra.history -gt 1) { "s are" } else { " is" }) + " in data-history/" + $leaf + " - History -> restore is the way back") }
            $r.problem = ($label + " is missing, but " + ($segs -join "; ") + "; the defaults are not written over it")
        }
        return $r
    }
    $r.exists = $true
    $text = $null
    try { $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch { $text = $null }
    $tr = Test-DataFileText $text $label
    $r.data = $tr.data
    $r.problem = $tr.problem
    return $r
}

# Checks one feeder record's fields. '' when every field present is valid, else the first sentence.
function Test-FeederRecordShape($rec) {
    if (-not (($rec -is [System.Collections.IDictionary]) -or ($rec -is [System.Management.Automation.PSCustomObject]))) { return "the record is not an object" }
    $uk = Test-CycleKnownKeys $rec (Get-CycleKeys (New-FeederRecord)) ""
    if ($uk) { return $uk }
    $checks = @(
        (Test-CycleField $rec 'x_mm' 'number' -2000 2000 $true),
        (Test-CycleField $rec 'y_mm' 'number' -2000 2000 $true),
        (Test-CycleField $rec 'pick_depth_mm' 'number' -50 50 $true),
        (Test-CycleField $rec 'depth_delta_mm' 'number' -50 50 $true),
        (Test-CycleField $rec 'depth_nozzle' 'integer' 1 12 $true),
        (Test-CycleField $rec 'pocket_angle_deg' 'number' -180 180),
        (Test-CycleField $rec 'interval_ms' 'integer' 10 500),
        (Test-CycleField $rec 'tape_settle_ms' 'integer' 0 1000),
        (Test-CycleField $rec 'enabled' 'bool'),
        (Test-CycleChoice $rec 'kind' @('pneumatic', 'unknown')),
        (Test-CycleChoice $rec 'advance' @('before_pick', 'after_pick')),
        (Test-CycleField $rec 'xy_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'datum_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'datum_id' 'text' 0 0 $true),
        (Test-CycleField $rec 'taught_at' 'text' 0 0 $true),
        (Test-CycleField $rec 'depth_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'depth_at' 'text' 0 0 $true),
        (Test-CycleField $rec 'pocket_angle_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'interval_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'tape_settle_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'advance_source' 'text' 0 0 $true)
    )
    foreach ($c in $checks) { if ($c) { return $c } }
    return ""
}

# Checks feeders.json: an object of feeder numbers 1..80, each a record that passes Test-FeederRecordShape.
function Test-FeedersShape($d) {
    $uk = Test-CycleKnownKeys $d @('version', 'feeders') ""
    if ($uk) { return $uk }
    $f = Get-CycleValue $d 'feeders'
    if (-not (($f -is [System.Collections.IDictionary]) -or ($f -is [System.Management.Automation.PSCustomObject]))) { return "feeders is not an object" }
    $names = @()
    $names = Get-CycleKeys $f
    foreach ($k in $names) {
        $why = Test-CycleIndexKey ([string]$k) 1 $cycleFeederCount "feeder"
        if ($why) { return $why }
        $why = Test-FeederRecordShape (Get-CycleValue $f ([string]$k))
        if ($why) { return ("feeder " + $k + ": " + $why) }
    }
    return ""
}

# ---- H1 (2026-11-12): ONE rule for «this feeder is taught» ------------------------------------------------------------------------
# A feeder is TAUGHT when its record holds BOTH x_mm and y_mm as finite numbers. That is the whole rule. xy_source is NOT part of it (a
# record restored from a copy, or written by an older version, can hold a position and no source text, and it is still a position), and
# nothing here relies on a prediction being kept out of the file by this rule: a prediction is never written to feeders.json at all.
# Before H1 the rule was written in nine places and four of them (the visit, the go-to-feeder move, the tip preview and the pick depth)
# tested x_mm ALONE, so a record with an X and no Y was «taught» for them and [double]$null is 0: they would have sent the top camera, or a
# nozzle's tip, to Y = 0, which is OUTSIDE the soft limits (Y from y_min_safe_mm, 20 mm on this machine), so only that limit refused it, by accident. The run plan, the coverage table, the reference check, the history
# warnings, the history summary and the page (fdhTaught) now ask THIS function, so the places cannot drift apart again.
# A record with one half is NOT refused on load or on restore (Test-FeederRecordShape lets x_mm and y_mm be null on purpose, and a half
# record that is refused at load would make the whole file unreadable): it is refused AT USE, by name, with the half that is missing.
# Pure: reads its argument, nothing else.
# ⚠ Not a safety function. It says a number was RECORDED, never that the pocket is where the number says. Residuals, restated: the E-stop is
# single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
# limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of
# 106r on a Z lift is unproven.
function Get-FeederTaughtMissing($rec) {
    if ($null -eq $rec) { return "both" }
    $hasX = (Test-FiniteNumber $rec.x_mm 1e6)
    $hasY = (Test-FiniteNumber $rec.y_mm 1e6)
    if ($hasX -and $hasY) { return "" }
    if ($hasX) { return "y" }
    if ($hasY) { return "x" }
    return "both"
}
function Test-FeederTaught($rec) { return ((Get-FeederTaughtMissing $rec) -eq "") }

# The refusal's English sentence, for a record that is not taught: which half is missing ("x", "y" or "both"). The page has the Persian,
# keyed by the code and by `missing` (REFUSAL_CODE_FA and translateRefusal). $after is the sentence's own tail where a route has one.
function Get-FeederNotTaughtText([int]$fd, [string]$missing, [string]$after = "") {
    if ($missing -ceq "x") { return ("feeder " + $fd + " has a taught Y but no taught X, so it is not taught (half a position is never used) - teach it again" + $after) }
    if ($missing -ceq "y") { return ("feeder " + $fd + " has a taught X but no taught Y, so it is not taught (half a position is never used) - teach it again" + $after) }
    return ("feeder " + $fd + " has no taught position yet - teach it first" + $after)
}

# The refusal of a feeder that is not taught: the code feeder_not_taught, the sentence above, and `missing` ("x", "y" or "both") beside it,
# which the route answers (Get-CycleRefusalExtra) and the page turns into the half that is missing. $asProblem is the "Cycle data refused"
# wording (a refusal of this step's own checks, nothing written); $false is the plain failure of the go-to-feeder move.
function New-FeederNotTaughtRefusal([int]$fd, $rec, [string]$after = "", [bool]$asProblem = $true) {
    $miss = Get-FeederTaughtMissing $rec
    $text = Get-FeederNotTaughtText $fd $miss $after
    $r = $null
    if ($asProblem) { $r = (New-CycleProblem $text "feeder_not_taught") } else { $r = (New-CycleFailure $text "feeder_not_taught") }
    $r.missing = $miss
    return $r
}

# What a route adds to its refusal beside the text and the code: @{ missing } for a feeder that is not taught, $null for every other refusal.
function Get-CycleRefusalExtra($cr) {
    if (($cr -is [System.Collections.IDictionary]) -and $cr.Contains('missing') -and ([string]$cr.missing -ne "")) { return @{ missing = [string]$cr.missing } }
    return $null
}

# What a teach says about the frame it was taught in (H1, 2026-11-12). frame_stable is true ONLY for a datum taken from the home switches
# (source switch_home) that carries a stable id: the id half is the answer of Test-DatumIdStable, the very predicate Get-DatumFrameVerdict
# reads (one predicate, not a copy of its prefix test), and the source half says which kind of datum it was. A point taught under any other
# datum (a mark, a corner reference) can never be recognised as the same frame again: the next Reset from the home switches is another
# frame, and the point is then shown stale (Get-DatumFrameVerdict: other_source). It is a WARNING that the teach carries; it refuses nothing
# and the point is saved as it always was. Pure: reads its two arguments.
function Test-FeederTeachFrameStable([string]$datumSource, [string]$datumId) {
    return (($datumSource -ceq "switch_home") -and (Test-DatumIdStable $datumId))
}
# The English sentence of the warning, "" when the frame is stable. The page has the Persian (fdhTeachFrameFa), keyed by frame_stable.
function Get-FeederTeachFrameNote([string]$datumSource, [string]$datumId) {
    if (Test-FeederTeachFrameStable $datumSource $datumId) { return "" }
    # A home-switch datum whose id is the old random kind (not reachable while every Reset is stamped by New-DatumIdentity, but a predicate that says «not stable» must say what is true of it):
    # Get-DatumFrameVerdict takes such a point as the SAME frame and calls it unsigned (same_unsigned); it is not shown as another frame.
    if ($datumSource -ceq "switch_home") {
        return ("Warning: this point was taught under a home-switch datum whose id (" + $datumId + ") is not a stable signature, so no Reset from the home switches can confirm the frame it was taught in. After the next Reset it is taken as the same frame and shown as unsigned; teach it again after a Reset to sign it. Nothing was refused and nothing was shifted.")
    }
    $src = $(if ($datumSource -eq "") { "unknown source" } else { $datumSource })
    return ("Warning: this point was taught under a datum that cannot recur (" + $src + ", id " + $datumId + "). After the next Reset from the home switches it will be shown as taught in another frame, and it must then be taught again. Nothing was refused and nothing was shifted.")
}

# Checks one board touch point: every field the server writes, present; a finite position, a depth from 0 to 50 mm, a nozzle 1..12,
# and the texts. Nothing is defaulted: a point with no depth or no nozzle would otherwise read as 0.
function Test-CycleBoardPointShape($p) {
    if (-not (($p -is [System.Collections.IDictionary]) -or ($p -is [System.Management.Automation.PSCustomObject]))) { return "the point is not an object" }
    $pointKeys = @('x_mm', 'y_mm', 'depth_mm', 'nozzle', 'at', 'job', 'datum_id', 'offset_measured')
    $uk = Test-CycleKnownKeys $p $pointKeys ""
    if ($uk) { return $uk }
    $rq = Test-CycleRequired $p $pointKeys ""
    if ($rq) { return $rq }
    $checks = @(
        (Test-CycleField $p 'x_mm' 'number' -2000 2000),
        (Test-CycleField $p 'y_mm' 'number' -2000 2000),
        (Test-CycleField $p 'depth_mm' 'number' 0 50),
        (Test-CycleField $p 'nozzle' 'integer' 1 12),
        (Test-CycleField $p 'at' 'text'),
        (Test-CycleField $p 'job' 'text'),
        (Test-CycleField $p 'datum_id' 'text'),
        (Test-CycleField $p 'offset_measured' 'bool')
    )
    foreach ($c in $checks) { if ($c) { return $c } }
    return ""
}

# Checks cycle.json. A section that is absent is read as its default, so only a value that is there and wrong is a problem.
function Test-CycleShape($d) {
    $uk0 = Test-CycleKnownKeys $d (Get-CycleKeys (New-CycleDefaults)) ""
    if ($uk0) { return $uk0 }
    $sec = @(
        @('z_timing', @(@('base_ms', 'number', 0, 5000), @('ms_per_mm', 'number', 1, 1000), @('source', 'text'))),
        @('r_timing', @(@('base_ms', 'number', 0, 5000), @('ms_per_deg', 'number', 0, 100), @('source', 'text'))),
        @('place_press_mm', @(@('mm', 'number', 0, 5), @('source', 'text'))),
        @('pick_bite_mm', @(@('mm', 'number', 0, 5), @('source', 'text'))),
        @('hover_mm', @(@('mm', 'number', 0, 42), @('source', 'text'))),
        @('dwell', @(@('pick_ms', 'integer', 0, 5000), @('place_ms', 'integer', 0, 5000), @('source', 'text'))),
        @('blow', @(@('enabled', 'bool'), @('ms', 'integer', 0, 2000), @('source', 'text'))),
        @('first_run_done', @(@('air', 'bool'), @('pick_to_reject', 'bool'), @('production', 'bool')))
    )
    foreach ($s in $sec) {
        $name = [string]$s[0]
        if (-not (Test-CycleHas $d $name)) { continue }
        $v = Get-CycleValue $d $name
        if (-not (($v -is [System.Collections.IDictionary]) -or ($v -is [System.Management.Automation.PSCustomObject]))) { return ($name + " is not an object") }
        $ukS = Test-CycleKnownKeys $v (Get-CycleKeys ((New-CycleDefaults)[$name])) ($name + ".")
        if ($ukS) { return $ukS }
        foreach ($f in @($s[1])) {
            $why = $(if ($f.Count -eq 2) { Test-CycleField $v ([string]$f[0]) ([string]$f[1]) } else { Test-CycleField $v ([string]$f[0]) ([string]$f[1]) ([double]$f[2]) ([double]$f[3]) })
            if ($why) { return ($name + "." + $why) }
        }
    }
    # Blow cannot be on (its polarity is unproven). A file that says so is refused, not switched off on read: the operator sees why.
    if (Test-CycleHas $d 'blow') {
        $bl = Get-CycleValue $d 'blow'
        if ((Test-CycleHas $bl 'enabled') -and ((Get-CycleValue $bl 'enabled') -eq $true)) { return "blow.enabled is true, but blow cannot be switched on: its polarity is unproven - set it to false by hand" }
    }
    if (Test-CycleHas $d 'ref_nozzle') { $why = Test-CycleField $d 'ref_nozzle' 'integer' 1 12; if ($why) { return $why } }
    foreach ($b in @('head_reset_keeps_held', 'console_presence_pause')) { $why = Test-CycleField $d $b 'bool'; if ($why) { return $why } }
    if (Test-CycleHas $d 'reject') {
        $rj = Get-CycleValue $d 'reject'
        if ($null -ne $rj) {
            if (-not (($rj -is [System.Collections.IDictionary]) -or ($rj -is [System.Management.Automation.PSCustomObject]))) { return "reject is not an object or null" }
            $ukR = Test-CycleKnownKeys $rj @('x_mm', 'y_mm', 'drop_depth_mm', 'datum_id', 'datum_source', 'at') "reject."
            if ($ukR) { return $ukR }
            $rqR = Test-CycleRequired $rj @('x_mm', 'y_mm') "reject."
            if ($rqR) { return $rqR }
            $checks = @(
                (Test-CycleField $rj 'x_mm' 'number' -2000 2000),
                (Test-CycleField $rj 'y_mm' 'number' -2000 2000),
                (Test-CycleField $rj 'drop_depth_mm' 'number' 0 42 $true),
                (Test-CycleField $rj 'datum_id' 'text' 0 0 $true),
                (Test-CycleField $rj 'datum_source' 'text' 0 0 $true),
                (Test-CycleField $rj 'at' 'text' 0 0 $true)
            )
            foreach ($c in $checks) { if ($c) { return ("reject." + $c) } }
        }
    }
    if (Test-CycleHas $d 'tips') {
        $tp = Get-CycleValue $d 'tips'
        if (-not (($tp -is [System.Collections.IDictionary]) -or ($tp -is [System.Management.Automation.PSCustomObject]))) { return "tips is not an object" }
        $tk = @()
        $tk = Get-CycleKeys $tp
        foreach ($k in $tk) {
            $why = Test-CycleIndexKey ([string]$k) 1 12 "tips"
            if ($why) { return $why }
            $t = Get-CycleValue $tp ([string]$k)
            $ukT = Test-CycleKnownKeys $t @('delta_mm', 'source') ("tips." + $k + ".")
            if ($ukT) { return $ukT }
            $why = Test-CycleRequired $t @('delta_mm', 'source') ("tips." + $k + ".")
            if ($why) { return $why }
            $why = Test-CycleField $t 'delta_mm' 'number' -50 50
            if ($why) { return ("tips." + $k + "." + $why) }
            $why = Test-CycleChoice $t 'source' @('bottom_focus', 'touch')
            if ($why) { return ("tips." + $k + "." + $why) }
        }
    }
    if (Test-CycleHas $d 'packages') {
        $pk = Get-CycleValue $d 'packages'
        if (-not (($pk -is [System.Collections.IDictionary]) -or ($pk -is [System.Management.Automation.PSCustomObject]))) { return "packages is not an object" }
        $nominal = Get-CyclePackageNominal
        foreach ($k in (Get-CycleKeys $pk)) {
            if (-not $nominal.Contains([string]$k)) { return ("package '" + $k + "' is not one of " + (@($nominal.Keys) -join ", ")) }
            $t = Get-CycleValue $pk ([string]$k)
            $ukP = Test-CycleKnownKeys $t @('thickness_mm', 'source') ("packages." + $k + ".")
            if ($ukP) { return $ukP }
            $why = Test-CycleRequired $t @('thickness_mm', 'source') ("packages." + $k + ".")
            if ($why) { return $why }
            $why = Test-CycleField $t 'thickness_mm' 'number' 0.01 5
            if ($why) { return ("packages." + $k + "." + $why) }
            $why = Test-CycleField $t 'source' 'text'
            if ($why) { return ("packages." + $k + "." + $why) }
        }
    }
    if (Test-CycleHas $d 'board') {
        $bd = Get-CycleValue $d 'board'
        if (-not (($bd -is [System.Collections.IDictionary]) -or ($bd -is [System.Management.Automation.PSCustomObject]))) { return "board is not an object" }
        $ukB = Test-CycleKnownKeys $bd @('margin_mm', 'points') "board."
        if ($ukB) { return $ukB }
        $why = Test-CycleField $bd 'margin_mm' 'number' 0 50
        if ($why) { return ("board." + $why) }
        if (Test-CycleHas $bd 'points') {
            $pts = Get-CycleValue $bd 'points'
            if ($null -ne $pts) {
                $list = @($pts)
                if ($list.Count -gt $cycleBoardMax) { return ("board.points holds " + $list.Count + ", more than " + $cycleBoardMax) }
                foreach ($p in $list) {
                    if ($null -eq $p) { return "board.points has a null point" }
                    $why = Test-CycleBoardPointShape $p
                    if ($why) { return ("board.points: " + $why) }
                }
            }
        }
    }
    return ""
}

# A feeder record with every field: the defaults, with the values the file gives.
function Complete-FeederRecord($rec) {
    $out = New-FeederRecord
    foreach ($k in @($out.Keys)) {
        if (Test-CycleHas $rec $k) { $out[$k] = ConvertTo-CycleStored (Get-CycleValue $rec $k) }
    }
    return $out
}

# feeders.json with every feeder key as its number, in order, and every record complete.
function Complete-FeedersData($d) {
    $out = [ordered]@{ version = 1; feeders = [ordered]@{} }
    $f = Get-CycleValue $d 'feeders'
    if ($null -eq $f) { return $out }
    $keys = @()
    $keys = Get-CycleKeys $f
    $rows = @()
    foreach ($k in $keys) { $rows += ,([pscustomobject]@{ n = (ConvertTo-CycleIndex ([string]$k) 1 $cycleFeederCount); k = [string]$k }) }
    foreach ($row in @($rows | Sort-Object -Property n)) {
        $out.feeders[[string]$row.n] = Complete-FeederRecord (Get-CycleValue $f $row.k)
    }
    return $out
}

# cycle.json with every field: the defaults, with the values the file gives (a checked file only).
function Complete-CycleData($d) {
    $c = New-CycleDefaults
    if (Test-CycleHas $d 'ref_nozzle') { $c.ref_nozzle = [int](Get-CycleValue $d 'ref_nozzle') }
    foreach ($b in @('head_reset_keeps_held', 'console_presence_pause')) { if (Test-CycleHas $d $b) { $c[$b] = [bool](Get-CycleValue $d $b) } }
    foreach ($sec in @('z_timing', 'r_timing', 'place_press_mm', 'pick_bite_mm', 'hover_mm', 'dwell', 'blow', 'first_run_done')) {
        if (-not (Test-CycleHas $d $sec)) { continue }
        $v = Get-CycleValue $d $sec
        foreach ($sk in @($c[$sec].Keys)) { if (Test-CycleHas $v $sk) { $c[$sec][$sk] = Get-CycleValue $v $sk } }
    }
    if (Test-CycleHas $d 'reject') {
        $rj = Get-CycleValue $d 'reject'
        if ($null -eq $rj) { $c.reject = $null } else {
            $c.reject = [ordered]@{ x_mm = [double](Get-CycleValue $rj 'x_mm'); y_mm = [double](Get-CycleValue $rj 'y_mm') }
            $c.reject.drop_depth_mm = $(if (Test-CycleHas $rj 'drop_depth_mm') { Get-CycleValue $rj 'drop_depth_mm' } else { $null })
            $c.reject.datum_id = $(if (Test-CycleHas $rj 'datum_id') { Get-CycleValue $rj 'datum_id' } else { $null })
            $c.reject.datum_source = $(if (Test-CycleHas $rj 'datum_source') { Get-CycleValue $rj 'datum_source' } else { $null })
            $c.reject.at = $(if (Test-CycleHas $rj 'at') { ConvertTo-CycleStored (Get-CycleValue $rj 'at') } else { $null })
        }
    }
    if (Test-CycleHas $d 'tips') {
        $tp = Get-CycleValue $d 'tips'
        $c.tips = [ordered]@{}
        $tk = @()
        $tk = Get-CycleKeys $tp
        $rows = @()
        foreach ($k in $tk) { $rows += ,([pscustomobject]@{ n = (ConvertTo-CycleIndex ([string]$k) 1 12); k = [string]$k }) }
        foreach ($row in @($rows | Sort-Object -Property n)) {
            $t = Get-CycleValue $tp $row.k
            $c.tips[[string]$row.n] = [ordered]@{ delta_mm = [double](Get-CycleValue $t 'delta_mm'); source = [string](Get-CycleValue $t 'source') }
        }
    }
    if (Test-CycleHas $d 'packages') {
        $pk = Get-CycleValue $d 'packages'
        foreach ($k in (Get-CycleKeys $pk)) {
            $t = Get-CycleValue $pk ([string]$k)
            $c.packages[[string]$k] = [ordered]@{ thickness_mm = [double](Get-CycleValue $t 'thickness_mm'); source = [string](Get-CycleValue $t 'source') }
        }
    }
    if (Test-CycleHas $d 'board') {
        $bd = Get-CycleValue $d 'board'
        if (Test-CycleHas $bd 'margin_mm') { $c.board.margin_mm = [double](Get-CycleValue $bd 'margin_mm') }
        $pts = @()
        if (Test-CycleHas $bd 'points') {
            $src = Get-CycleValue $bd 'points'
            if ($null -ne $src) {
                foreach ($p in @($src)) {
                    $pts += ,([ordered]@{
                        x_mm = [double](Get-CycleValue $p 'x_mm'); y_mm = [double](Get-CycleValue $p 'y_mm')
                        depth_mm = [double](Get-CycleValue $p 'depth_mm'); nozzle = [int](Get-CycleValue $p 'nozzle')
                        at = [string](ConvertTo-CycleStored (Get-CycleValue $p 'at')); job = [string](Get-CycleValue $p 'job')
                        datum_id = $(if (Test-CycleHas $p 'datum_id') { [string](Get-CycleValue $p 'datum_id') } else { "" })
                        offset_measured = ((Get-CycleValue $p 'offset_measured') -eq $true)
                    })
                }
            }
        }
        $c.board.points = $pts
    }
    return $c
}

# feeders.json as the server reads it: data (complete), exists and problem. Nothing is written by reading it.
function Get-FeedersFileState {
    $r = Read-DataFile $feedersFile "feeders.json"
    $out = @{ exists = $r.exists; data = (Complete-FeedersData $null); problem = $r.problem }
    if ($r.problem -ne "" -or $null -eq $r.data) { return $out }
    $why = Test-FeedersShape $r.data
    if ($why) { $out.problem = ("feeders.json is not read: " + $why + " - not replaced"); return $out }
    $out.data = Complete-FeedersData $r.data
    return $out
}

# cycle.json as the server reads it: data (complete, the defaults when the file is missing), exists and problem.
function Get-CycleFileState {
    $r = Read-DataFile $cycleFile "cycle.json"
    $out = @{ exists = $r.exists; data = (New-CycleDefaults); problem = $r.problem }
    if ($r.problem -ne "" -or $null -eq $r.data) { return $out }
    $why = Test-CycleShape $r.data
    if ($why) { $out.problem = ("cycle.json is not read: " + $why + " - not replaced"); return $out }
    $out.data = Complete-CycleData $r.data
    return $out
}

# Writes one of the cycle files atomically, keeping the previous one as .bak (Write-JsonAtomic: an interrupted write leaves the
# old file). Returns '' when written, otherwise why not, and the file is then as it was.
# P3 (2026-11-11): for feeders.json and cycle.json the file it replaces is first copied into data-history/<file>/ (Add-HistoryCopy), BEFORE the swap, and a copy that
# cannot be made refuses the write ("History copy failed: ..."; nothing written). $reason names what wrote (default: the route being served). Any other file this
# function is given (frame-checks.json) has no history kept.
function Save-CycleFile([string]$path, $obj, [string]$reason = "") {
    $hc = Add-HistoryCopy $path $reason
    if (-not $hc.ok) { return [string]$hc.why }
    try {
        Write-JsonAtomic $path $obj -Backup
        return ""
    } catch {
        return ("could not write " + (Split-Path -Leaf $path) + ": " + (($_.Exception.Message -replace '\s+', ' ').Trim()))
    }
}

# --- answers ---------------------------------------------------------------------------------------------------------

function New-CycleFailure([string]$text, [string]$code) { return @{ ok = $false; text = $text; code = $code; message = "" } }
function New-CycleSuccess([string]$message) { return @{ ok = $true; text = ""; code = ""; message = $message } }
# A refusal of this step's own checks. Its text begins "Cycle data refused", which journal_store.REFUSAL_RULES reads as the
# cycle_data cause, and it says nothing was written: no cycle route writes after a refusal.
function New-CycleProblem([string]$why, [string]$code) { return (New-CycleFailure ("Cycle data refused: " + $why + ". Nothing was written.") $code) }

# --- the gantry, the nozzles and the calibration, as the cycle routes read them ---------------------------------------

# The gantry's position in mm from the ZMC's DPOS counters now: X = x_sign * DPOS(0) / pulses_per_mm_x, Y = DPOS(1) / pulses_per_mm_y.
# ⚠ It is a COMMANDED or COUNTED position: the counter the controller keeps, with no encoder behind it, so it is not a measured
# position of the carriage. Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring
# (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-GantryPositionMm {
    $p0 = Read-ZmcInteger "?DPOS(0)"
    $p1 = Read-ZmcInteger "?DPOS(1)"
    if ($null -eq $p0 -or $null -eq $p1) {
        return @{ ok = $false; text = "ZMC not answering: the gantry position (?DPOS) could not be read. Nothing was written."; code = "gantry_position_unread"; x_mm = 0.0; y_mm = 0.0; px = [long]0; py = [long]0 }
    }
    $x = [double]$cal.x_sign * [double]$p0 / [double]$cal.pulses_per_mm_x
    $y = [double]$p1 / [double]$cal.pulses_per_mm_y
    # px, py: the same two counters as read, in pulses (P1 fix round: the reference check compares them with the pulses of the last commanded move).
    return @{ ok = $true; text = ""; code = ""; x_mm = $x; y_mm = $y; px = [long]$p0; py = [long]$p1 }
}

# A refusal sentence when the gantry point is outside the soft limits, or ''. Refuse, never clamp.
function Get-CycleSoftLimitProblem([double]$x, [double]$y) {
    if ($x -lt [double]$cal.x_min_safe_mm -or $x -gt [double]$cal.x_max_safe_mm -or $y -lt [double]$cal.y_min_safe_mm -or $y -gt [double]$cal.y_max_safe_mm) {
        return ("the gantry point X " + (Format-CycleNum $x) + ", Y " + (Format-CycleNum $y) + " mm is outside the soft limits X " + (Format-CycleNum $cal.x_min_safe_mm) + ".." + (Format-CycleNum $cal.x_max_safe_mm) + ", Y " + (Format-CycleNum $cal.y_min_safe_mm) + ".." + (Format-CycleNum $cal.y_max_safe_mm))
    }
    return ""
}

# Is nozzle $n the X/Y REFERENCE of the calibration object $data (nozzle-calibration.json as Read-CalibFile returns it)? In the nozzle_1
# frame every other nozzle's offset is (its axis) - (nozzle 1's axis), so nozzle 1's own offset is 0, 0 BY DEFINITION: it is not
# measured, it is what the others are measured against (the imprint goes to top_link; /api/calibration/save and /apply-offsets refuse a
# nozzle 1 offset that is not 0). True only for nozzle 1, only in the nozzle_1 frame, and only when the stored offset really is exactly
# 0, 0. A hand-edited file that gives nozzle 1 any other offset in that frame is in contradiction with its own frame: the arithmetic would
# be using a number the definition does not allow, so it is NOT called the reference (the caller then falls back to the calibrated flag,
# as before). In the legacy frame (top_camera_legacy) nozzle 1's offset is not 0 and the answer is false.
# ⚠ This is a different fact from `calibrated`, which also stands for the bottom-camera FOCUS having been measured (Invoke-TipSet and
# move-to-bottom-cam read it for that, and it is left as it was). It measures nothing: top_link, the one number nozzle 1's place on the
# board rests on, is a free-text imprint with no measured flag. Reads $data only. Residuals, restated: the E-stop is single-channel and
# needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Test-NozzleXyReference($data, [int]$n) {
    if ($n -ne 1 -or $null -eq $data) { return $false }
    if ((Get-CalibFrame $data) -ne "nozzle_1") { return $false }
    $nz = $null
    if ($data.nozzles) { $nz = $data.nozzles."1" }
    if ($null -eq $nz) { return $false }
    return ((Test-FiniteNumber $nz.offset_x_mm 0) -and (Test-FiniteNumber $nz.offset_y_mm 0))
}

# Nozzle n's tip position on the board, in gantry coordinates: G + top_link + offset_n (nozzle_1 frame). Returns @{ ok; x; y;
# offset_measured; offset_reference; code; why }. A file without a top_link, or without this nozzle's offset, gives a code, never a position.
# offset_reference is true for the reference nozzle (Test-NozzleXyReference: nozzle 1, offset 0, 0 by definition); offset_measured is true for
# it as well, so a reader of offset_measured alone keeps working, and for any other nozzle it is the calibrated flag, as it always was.
function Get-NozzleBoardXy([int]$n, [double]$gx, [double]$gy) {
    $out = @{ ok = $false; x = 0.0; y = 0.0; offset_measured = $false; offset_reference = $false; code = ""; why = "" }
    $rd = Read-CalibFile
    if ($rd.problem) {
        $out.code = "calibration_unreadable"
        if ($rd.code -eq "calibration_missing_copy") { $out.code = "calibration_missing_copy" }
        $out.why = $rd.problem; return $out
    }
    $c = $rd.data
    if ($null -eq $c) { $out.code = "calibration_missing"; $out.why = "there is no nozzle-calibration.json yet, so a nozzle's place on the board is not known"; return $out }
    if ((Get-CalibFrame $c) -ne "nozzle_1") { $out.code = "calibration_frame"; $out.why = "nozzle-calibration.json is still in the old top-camera frame, so a nozzle's place on the board is not known"; return $out }
    $tl = $c.top_link
    if ($null -eq $tl -or -not ((Test-FiniteNumber $tl.x_mm 1000) -and (Test-FiniteNumber $tl.y_mm 1000))) {
        $out.code = "top_link_missing"; $out.why = "nozzle-calibration.json has no top_link (nozzle 1's place over the top camera), so a nozzle's place on the board is not known"; return $out
    }
    $nz = $null
    if ($c.nozzles) { $nz = $c.nozzles."$n" }
    if ($null -eq $nz -or -not ((Test-FiniteNumber $nz.offset_x_mm 1000) -and (Test-FiniteNumber $nz.offset_y_mm 1000))) {
        $out.code = "offset_missing"; $out.why = "nozzle " + $n + " has no offset in nozzle-calibration.json"; return $out
    }
    $out.ok = $true
    $out.x = $gx + [double]$tl.x_mm + [double]$nz.offset_x_mm
    $out.y = $gy + [double]$tl.y_mm + [double]$nz.offset_y_mm
    $out.offset_reference = (Test-NozzleXyReference $c $n)
    $out.offset_measured = ($out.offset_reference -or ($nz.calibrated -eq $true))
    return $out
}

# Nozzle n's commanded depth in mm below home, from the server's belief, or a problem. A nozzle with no known height has none.
function Get-NozzleDepthMm([int]$n) {
    $out = @{ mm = $null; problem = ""; why = "" }
    if (-not $machineState.z_homed -or ($machineState.z_unhomed -and ($machineState.z_unhomed -contains $n))) {
        $out.problem = "nozzle_height_unknown"; $out.why = "nozzle " + $n + " has no known height - press Reset first"; return $out
    }
    $steps = $machineState.z_heights["z_$n"]
    if ($null -eq $steps) { $out.problem = "nozzle_height_unknown"; $out.why = "nozzle " + $n + " has no recorded height"; return $out }
    $out.mm = [Math]::Round([double]$steps / [double]$headCfg.z_pulses_per_mm, 3)
    return $out
}

# The gates a nozzle must pass before a height is recorded from it (a feeder's pick depth, a board touch): the head board has not
# restarted since this session's head reset (its lifts ignore motion until the head reset runs again, so the height is not one the
# lift can be trusted to hold), and the nozzle is neither inside the busy window of a Z move nor holding an unconfirmed one (its
# height is then a belief about a move still under way, or one that never left this PC). Returns a refusal (ok false, text, code)
# or $null. Reads only; sends nothing.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; the effect of 106r on a Z lift is unproven.
function Get-NozzleWorkGate([int]$n) {
    if ($machineState.head_needs_reset) { return (New-CycleFailure (Get-HeadRebootedText) "head_rebooted") }
    $zs = $null
    if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
    if ($null -eq $zs) { return $null }
    if ([bool]$zs.unconfirmed -and -not [bool]$zs.superseded) {
        return (New-CycleProblem ("nozzle " + $n + " has a Z move whose frame did not leave this PC, so its height is held, not known - press Reset first") "nozzle_unconfirmed")
    }
    if ($null -ne $zs.busy_until_ms) {
        $now = 0.0
        try { $now = [double](Get-MonoMs) } catch { $now = 0.0 }
        if ($now -lt [double]$zs.busy_until_ms) {
            return (New-CycleProblem ("nozzle " + $n + " is still moving (its Z move is believed to take " + (Format-CycleNum ([Math]::Ceiling([double]$zs.busy_until_ms - $now))) + " ms more) - wait for it to arrive, then record") "nozzle_busy")
        }
    }
    return $null
}

# The gantry must be standing still, with no move still awaiting its arrival read-back, before its position is read for a record:
# a position read while it moves is a point on the way. Returns a refusal or $null. Sends nothing.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the
# effect of 106r on a Z lift is unproven.
function Get-GantrySettledProblem {
    if (-not (Test-AxesIdle)) { return (New-CycleProblem "the gantry is still moving - wait for it to stop, then record" "gantry_moving") }
    if ($null -ne $script:gantryTarget) { return (New-CycleProblem "a gantry move is still being checked - wait for it to finish, then record" "gantry_moving") }
    return $null
}

# --- the pure arithmetic: tips, pick and place depths, the board surface -----------------------------------------------

# Nozzle n's tip delta in mm: 0 for the reference nozzle, the recorded delta otherwise, or the problem tip_unknown.
function Get-TipDelta([int]$n, $cycle) {
    $out = @{ mm = $null; problem = ""; why = "" }
    if ($n -eq [int]$cycle.ref_nozzle) { $out.mm = 0.0; return $out }
    if (-not $cycle.tips.Contains([string]$n)) { $out.problem = "tip_unknown"; $out.why = "nozzle " + $n + " has no tip delta yet - set its tip first (bottom focus or touch)"; return $out }
    $out.mm = [double]$cycle.tips[[string]$n].delta_mm
    return $out
}

# The depth nozzle n presses to on a feeder's part: the feeder's referred pick depth, plus nozzle n's tip delta, plus the pick
# bite. Nothing for a feeder with no pick depth, for a nozzle with no tip delta, or for a depth outside 0 .. $zMaxMm (never
# more than z_max_down_mm). ⚠ A depth from this function is a commanded depth, not a measurement of a lift. Residuals, restated: the
# E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
# drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Get-PickDepth($feeder, [int]$n, $cycle, [double]$zMaxMm) {
    $out = @{ mm = $null; problem = ""; why = "" }
    if ($null -eq $feeder -or $null -eq $feeder.pick_depth_mm) { $out.problem = "pick_depth_missing"; $out.why = "this feeder has no pick depth yet - jog a nozzle onto its part and record the depth"; return $out }
    $tip = Get-TipDelta $n $cycle
    if ($tip.problem) { $out.problem = $tip.problem; $out.why = $tip.why; return $out }
    $mm = [double]$feeder.pick_depth_mm + [double]$tip.mm + [double]$cycle.pick_bite_mm.mm
    if ($mm -gt $zMaxMm) { $out.problem = "depth_over_max"; $out.why = "the pick depth for nozzle " + $n + " is " + (Format-CycleNum ([Math]::Round($mm, 3))) + " mm, deeper than z_max_down_mm " + (Format-CycleNum $zMaxMm); return $out }
    if ($mm -le 0) { $out.problem = "depth_not_below_home"; $out.why = "the pick depth for nozzle " + $n + " is not below home"; return $out }
    $out.mm = [Math]::Round($mm, 3)
    return $out
}

# The distance from (px, py) to the segment a-b, both points as objects with X and Y.
function Get-SegmentDistance([double]$px, [double]$py, $a, $b) {
    $ax = [double]$a.X; $ay = [double]$a.Y; $bx = [double]$b.X; $by = [double]$b.Y
    $dx = $bx - $ax; $dy = $by - $ay
    $len2 = $dx * $dx + $dy * $dy
    $t = 0.0
    if ($len2 -gt 0) { $t = (($px - $ax) * $dx + ($py - $ay) * $dy) / $len2 }
    if ($t -lt 0) { $t = 0.0 } elseif ($t -gt 1) { $t = 1.0 }
    $qx = $ax + $t * $dx
    $qy = $ay + $t * $dy
    return [Math]::Sqrt(($px - $qx) * ($px - $qx) + ($py - $qy) * ($py - $qy))
}

# The z component of (a - o) x (b - o): positive when o, a, b turn counter-clockwise.
function Get-CrossZ($o, $a, $b) {
    return ([double]$a.X - [double]$o.X) * ([double]$b.Y - [double]$o.Y) - ([double]$a.Y - [double]$o.Y) * ([double]$b.X - [double]$o.X)
}

# The convex hull of the points (objects with X and Y), counter-clockwise, by the monotone chain. Collinear points are left out.
function Get-ConvexHull($pts) {
    $s = @($pts | Sort-Object -Property X, Y)
    if ($s.Count -lt 3) { return @($s) }
    $lower = New-Object System.Collections.ArrayList
    foreach ($p in $s) {
        while ($lower.Count -ge 2 -and (Get-CrossZ $lower[$lower.Count - 2] $lower[$lower.Count - 1] $p) -le 0) { $lower.RemoveAt($lower.Count - 1) }
        [void]$lower.Add($p)
    }
    $upper = New-Object System.Collections.ArrayList
    for ($i = $s.Count - 1; $i -ge 0; $i--) {
        $p = $s[$i]
        while ($upper.Count -ge 2 -and (Get-CrossZ $upper[$upper.Count - 2] $upper[$upper.Count - 1] $p) -le 0) { $upper.RemoveAt($upper.Count - 1) }
        [void]$upper.Add($p)
    }
    $hull = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lower.Count - 1; $i++) { [void]$hull.Add($lower[$i]) }
    for ($i = 0; $i -lt $upper.Count - 1; $i++) { [void]$hull.Add($upper[$i]) }
    return @($hull.ToArray())
}

# The distance from (x, y) to a convex hull: 0 inside it, else the nearest edge. An empty hull is infinitely far.
function Get-HullDistance([double]$x, [double]$y, $hull) {
    $h = @($hull)
    $k = $h.Count
    if ($k -eq 0) { return [double]::PositiveInfinity }
    if ($k -eq 1) { return [Math]::Sqrt(([double]$x - [double]$h[0].X) * ([double]$x - [double]$h[0].X) + ([double]$y - [double]$h[0].Y) * ([double]$y - [double]$h[0].Y)) }
    $inside = $true
    $best = [double]::PositiveInfinity
    for ($i = 0; $i -lt $k; $i++) {
        $a = $h[$i]
        $b = $h[($i + 1) % $k]
        $cross = ([double]$b.X - [double]$a.X) * ($y - [double]$a.Y) - ([double]$b.Y - [double]$a.Y) * ($x - [double]$a.X)
        if ($cross -lt 0) { $inside = $false }
        $d = Get-SegmentDistance $x $y $a $b
        if ($d -lt $best) { $best = $d }
    }
    if ($inside) { return 0.0 }
    return $best
}

# The board surface: a least-squares plane z = a x + b y + c through the touch points, in the reference nozzle's depths. Each
# point's depth is referred with its nozzle's tip delta (ref = depth - delta). A point whose nozzle has no tip delta is left
# out and counted. Three usable points that are not collinear are needed. Returns a, b, c, hull (of the usable points), used,
# untipped (left out for no tip), datum_mismatch (used, but touched under another datum: shown, not refused), problem and why.
function Get-BoardPlane($cycle, [string]$datumId = "", [string]$datumSource = "") {
    $out = @{ a = 0.0; b = 0.0; c = 0.0; hull = @(); used = 0; untipped = 0; datum_mismatch = 0; datum_mismatch_hows = @(); problem = ""; why = "" }
    $rows = New-Object System.Collections.ArrayList
    foreach ($p in @($cycle.board.points)) {
        $tip = Get-TipDelta ([int]$p.nozzle) $cycle
        if ($tip.problem) { $out.untipped++; continue }
        [void]$rows.Add([pscustomobject]@{ X = [double]$p.x_mm; Y = [double]$p.y_mm; Z = ([double]$p.depth_mm - [double]$tip.mm) })
        # P1: the shared comparison. A touch point stores no datum_source (its schema is unchanged), so it is judged by its id: a stable
        # home-switch id says what its source was; an older, random id with no source cannot be told from another frame and is counted.
        if ($datumId -ne "") {
            $bv = Get-DatumFrameVerdict ([string]$p.datum_id) "" $datumId $datumSource
            if ($bv.other) { $out.datum_mismatch++; $out.datum_mismatch_hows += [string]$bv.how }
        }
    }
    $out.used = $rows.Count
    if ($rows.Count -lt 3) {
        $out.problem = "board_points_insufficient"
        $out.why = "the board surface needs 3 touch points with a known tip; it has " + $rows.Count
        return $out
    }
    $n = [double]$rows.Count
    $mx = 0.0; $my = 0.0; $mz = 0.0
    foreach ($r in $rows) { $mx += $r.X; $my += $r.Y; $mz += $r.Z }
    $mx /= $n; $my /= $n; $mz /= $n
    $sxx = 0.0; $sxy = 0.0; $syy = 0.0; $sxz = 0.0; $syz = 0.0
    foreach ($r in $rows) {
        $dx = $r.X - $mx; $dy = $r.Y - $my; $dz = $r.Z - $mz
        $sxx += $dx * $dx; $sxy += $dx * $dy; $syy += $dy * $dy; $sxz += $dx * $dz; $syz += $dy * $dz
    }
    $det = $sxx * $syy - $sxy * $sxy
    if ($sxx -le 0 -or $syy -le 0 -or $det -le (1e-6 * $sxx * $syy)) {
        $out.problem = "board_degenerate"
        $out.why = "the board touch points lie on one line, so no surface can be fitted through them"
        return $out
    }
    $a = ($sxz * $syy - $sxy * $syz) / $det
    $b = ($sxx * $syz - $sxy * $sxz) / $det
    $out.a = $a
    $out.b = $b
    $out.c = $mz - $a * $mx - $b * $my
    $out.hull = Get-ConvexHull $rows.ToArray()
    return $out
}

# The depth nozzle n presses to, to place a part of package $pkg at (x, y): the board surface at (x, y), less the part's thickness
# (the part hangs below the nozzle end), plus the placement press, plus the nozzle's tip delta. Refused, with a code, when a
# target is outside the touched area (the convex hull of the touch points, plus board.margin_mm), when the package has no
# thickness, when the tip is unknown, and when the depth is not below home or is deeper than $zMaxMm. Never a number otherwise.
# ⚠ A depth from this function is a commanded depth, not a measurement of a lift, and the surface it is worked from is a model of
# the touches, not a survey. Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring
# (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
# Step 17 split it in two so that a run plan, which works out the depth of every placement against ONE board surface, fits the
# surface once and not once per placement: this function fits it (Get-BoardPlane, after the checks that come before it, as it
# always did) and Get-PlaceDepthOnPlane does the rest. Same arguments, same answers, same order of refusals.
function Get-PlaceDepth([int]$n, $x, $y, [string]$pkg, $cycle, [double]$zMaxMm, [string]$datumId = "") {
    return (Get-PlaceDepthOnPlane $n $x $y $pkg $cycle $zMaxMm $null $datumId)
}

# Get-PlaceDepth with the board surface given: $plane is a Get-BoardPlane result (fitted once by the caller), or $null, in which
# case it is fitted here, at the point Get-PlaceDepth always fitted it. Pure arithmetic: it moves nothing.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; the effect of 106r on a Z lift is unproven.
function Get-PlaceDepthOnPlane([int]$n, $x, $y, [string]$pkg, $cycle, [double]$zMaxMm, $plane = $null, [string]$datumId = "") {
    $out = @{ mm = $null; problem = ""; why = "" }
    if (-not ((Test-FiniteNumber $x 1e6) -and (Test-FiniteNumber $y 1e6))) { $out.problem = "target_not_number"; $out.why = "the target X and Y must be finite numbers"; return $out }
    $tip = Get-TipDelta $n $cycle
    if ($tip.problem) { $out.problem = $tip.problem; $out.why = $tip.why; return $out }
    $thick = $null
    if ($cycle.packages.Contains($pkg)) { $thick = [double]$cycle.packages[$pkg].thickness_mm }
    if ($null -eq $thick) { $out.problem = "package_unknown"; $out.why = "package " + $pkg + " has no thickness"; return $out }
    if ($null -eq $plane) { $plane = Get-BoardPlane $cycle $datumId }
    if ($plane.problem) { $out.problem = $plane.problem; $out.why = $plane.why; return $out }
    $dist = Get-HullDistance ([double]$x) ([double]$y) $plane.hull
    if ($dist -gt [double]$cycle.board.margin_mm) {
        $out.problem = "place_outside_touched_area"
        $out.why = "the target X " + (Format-CycleNum $x) + ", Y " + (Format-CycleNum $y) + " is " + (Format-CycleNum ([Math]::Round($dist, 3))) + " mm outside the area the board was touched in (margin " + (Format-CycleNum $cycle.board.margin_mm) + " mm)"
        return $out
    }
    $surface = $plane.a * [double]$x + $plane.b * [double]$y + $plane.c
    $mm = $surface - $thick + [double]$cycle.place_press_mm.mm + [double]$tip.mm
    if ($mm -gt $zMaxMm) { $out.problem = "depth_over_max"; $out.why = "the place depth for nozzle " + $n + " is " + (Format-CycleNum ([Math]::Round($mm, 3))) + " mm, deeper than z_max_down_mm " + (Format-CycleNum $zMaxMm); return $out }
    if ($mm -le 0) { $out.problem = "depth_not_below_home"; $out.why = "the place depth for nozzle " + $n + " is not below home"; return $out }
    $out.mm = [Math]::Round($mm, 3)
    return $out
}

# The latest pair of board touches, one by nozzle $n and one by the reference nozzle, at the same spot (within
# $cycleTouchPairMm), or $null. Returns @{ n; ref }: the two points.
function Get-TouchPair($cycle, [int]$n) {
    $ref = [int]$cycle.ref_nozzle
    $pts = @($cycle.board.points)
    $found = $null
    for ($i = $pts.Count - 1; $i -ge 0; $i--) {
        $p = $pts[$i]
        if ([int]$p.nozzle -ne $n) { continue }
        for ($j = $pts.Count - 1; $j -ge 0; $j--) {
            $q = $pts[$j]
            if ([int]$q.nozzle -ne $ref) { continue }
            $d = [Math]::Sqrt(([double]$p.x_mm - [double]$q.x_mm) * ([double]$p.x_mm - [double]$q.x_mm) + ([double]$p.y_mm - [double]$q.y_mm) * ([double]$p.y_mm - [double]$q.y_mm))
            if ($d -le $cycleTouchPairMm) { $found = @{ n = $p; ref = $q }; break }
        }
        if ($null -ne $found) { break }
    }
    return $found
}

# Parses a route's package name against the nominal list. '' when it is one of them, else the sentence.
function Test-CyclePackageName([string]$pkg) {
    $nominal = Get-CyclePackageNominal
    if ($nominal.Contains($pkg)) { return "" }
    return ("package " + (Limit-CycleText $pkg) + " is not one of " + (@($nominal.Keys) -join ", "))
}

# --- the routes' work: each returns @{ ok; text; code; message }; the route answers with Get-CycleAnswer or the refusal ----

# Feeder n's position is taught from the gantry now (the top camera centred on the pocket is the operator's word). Refused
# without a datum, on a corner_manual datum while switch homing is available, when disarmed, when the ZMC cannot be asked, and
# outside the soft limits (Get-GantryReadyProblem, the Test-GantryReady rule), and while a move is judged off target (the
# Get-GantryOffTargetRefusal rule: the carriage's position is not confirmed). The record carries the datum it was taught under.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. Teaching moves nothing.
function Invoke-FeederTeach([string]$idText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $fd = [int]$id.value
    $gate = Get-GantryReadyProblem
    if ($null -ne $gate) { return (New-CycleFailure ([string]$gate.text) ([string]$gate.code)) }
    $off = Get-GantryOffTargetRefusal
    if ($null -ne $off) { return (New-CycleFailure ([string]$off.text) ([string]$off.code)) }
    $pos = Get-GantryPositionMm
    if (-not $pos.ok) { return (New-CycleFailure ([string]$pos.text) ([string]$pos.code)) }
    $sl = Get-CycleSoftLimitProblem $pos.x_mm $pos.y_mm
    if ($sl) { return (New-CycleProblem ("feeder " + $fd + " is not taught: " + $sl) "outside_soft_limits") }
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $key = [string]$fd
    $rec = $st.data.feeders[$key]
    if ($null -eq $rec) { $rec = New-FeederRecord }
    $rec.x_mm = [Math]::Round($pos.x_mm, 3)
    $rec.y_mm = [Math]::Round($pos.y_mm, 3)
    $rec.xy_source = "taught_topcam"
    $rec.datum_source = [string]$machineState.datum_source
    $rec.datum_id = [string]$machineState.datum_id
    $rec.taught_at = (Get-Date).ToUniversalTime().ToString("o")
    $st.data.feeders[$key] = $rec
    $rb = Get-ReadBackProblem "feeders.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { return (New-CycleProblem $why "feeders_write") }
    $msg = "Feeder " + $fd + " taught at X " + (Format-CycleNum $rec.x_mm) + ", Y " + (Format-CycleNum $rec.y_mm) + " mm, datum " + $rec.datum_id
    # H1 (2026-11-12): the frame the point was taught in can or cannot recur. A WARNING in the answer and in the journal, never a refusal: the
    # point is saved as it always was (a teach under a mark or a corner reference is still the way to work when the home switches are not available).
    $frameStable = [bool](Test-FeederTeachFrameStable ([string]$rec.datum_source) ([string]$rec.datum_id))
    $frameNote = Get-FeederTeachFrameNote ([string]$rec.datum_source) ([string]$rec.datum_id)
    Write-Journal "config.changed" $msg @{ what = "feeder_position"; section = "feeders"; file = "feeders.json"; feeder = $fd; x_mm = $rec.x_mm; y_mm = $rec.y_mm; datum_id = $rec.datum_id } "gantry"
    Write-Journal "feeder.taught" $msg @{ feeder = $fd; x_mm = $rec.x_mm; y_mm = $rec.y_mm; datum_id = $rec.datum_id; datum_source = $rec.datum_source; frame_stable = $frameStable } "gantry"
    $ok = New-CycleSuccess $msg
    $ok.frame_stable = $frameStable
    $ok.frame_note = $frameNote
    return $ok
}

# Records a pick depth for feeder n: nozzle k's commanded depth, referred to the reference nozzle through k's tip delta. Refused
# unless the feeder has a taught position, the gantry is standing still and off no target, the nozzle is over that pocket (within
# $cycleReachMm of it, by the server's own belief of the nozzle's place: the gantry counter plus the calibration's offsets), the
# nozzle has a known height, is not in a Z move's busy window or holding an unconfirmed one, and is below home and no deeper than
# z_max_down_mm, and has a tip delta. Moves nothing; reads the gantry counter, and writes only feeders.json.
# ⚠ The pocket check is a tolerance on a belief. It is NOT a sensor: nothing sees the part or the tip. The depth recorded is the
# depth the server had commanded for nozzle k when the operator pressed record. Residuals, restated: the E-stop is single-channel
# and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
# soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is
# a belief; the effect of 106r on a Z lift is unproven.
function Invoke-FeederDepth([string]$idText, [string]$nozText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $nz = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { return (New-CycleProblem $nz.why "nozzle_id") }
    $fd = [int]$id.value
    $noz = [int]$nz.value
    $off = Get-GantryOffTargetRefusal
    if ($null -ne $off) { return (New-CycleFailure ([string]$off.text) ([string]$off.code)) }
    $settled = Get-GantrySettledProblem
    if ($null -ne $settled) { return $settled }
    $pos = Get-GantryPositionMm
    if (-not $pos.ok) { return (New-CycleFailure ([string]$pos.text) ([string]$pos.code)) }
    $wg = Get-NozzleWorkGate $noz
    if ($null -ne $wg) { return $wg }
    $h = Get-NozzleDepthMm $noz
    if ($null -ne $h.problem -and $h.problem -ne "") { return (New-CycleProblem $h.why $h.problem) }
    $zmax = [double]$headCfg.z_max_down_mm
    if ($h.mm -le 0) { return (New-CycleProblem ("nozzle " + $noz + " is not below home (its height is " + (Format-CycleNum $h.mm) + " mm) - jog it down onto the part first") "depth_not_below_home") }
    if ($h.mm -gt $zmax) { return (New-CycleProblem ("nozzle " + $noz + " is " + (Format-CycleNum $h.mm) + " mm down, deeper than z_max_down_mm " + (Format-CycleNum $zmax)) "depth_over_max") }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $key = [string]$fd
    $rec = $st.data.feeders[$key]
    if (-not (Test-FeederTaught $rec)) { return (New-FeederNotTaughtRefusal $fd $rec ", so that the nozzle can be checked over its pocket") }
    $xy = Get-NozzleBoardXy $noz $pos.x_mm $pos.y_mm
    if (-not $xy.ok) { return (New-CycleProblem $xy.why $xy.code) }
    $reach = [Math]::Sqrt(([double]$xy.x - [double]$rec.x_mm) * ([double]$xy.x - [double]$rec.x_mm) + ([double]$xy.y - [double]$rec.y_mm) * ([double]$xy.y - [double]$rec.y_mm))
    if ($reach -gt $cycleReachMm) {
        return (New-CycleProblem ("nozzle " + $noz + " is " + (Format-CycleNum ([Math]::Round($reach, 3))) + " mm from feeder " + $fd + "'s pocket (the tolerance is " + (Format-CycleNum $cycleReachMm) + " mm) - jog it onto the pocket first") "nozzle_not_at_pocket")
    }
    $tip = Get-TipDelta $noz $cs.data
    if ($tip.problem) { return (New-CycleProblem $tip.why $tip.problem) }
    $ref = [Math]::Round($h.mm - [double]$tip.mm, 3)
    $rec.pick_depth_mm = $ref
    $rec.depth_source = "touch"
    $rec.depth_nozzle = $noz
    $rec.depth_delta_mm = [double]$tip.mm
    $rec.depth_at = (Get-Date).ToUniversalTime().ToString("o")
    $st.data.feeders[$key] = $rec
    $rb = Get-ReadBackProblem "feeders.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { return (New-CycleProblem $why "feeders_write") }
    $msg = "Feeder " + $fd + " pick depth recorded: nozzle " + $noz + " at " + (Format-CycleNum $h.mm) + " mm, referred to the reference nozzle as " + (Format-CycleNum $ref) + " mm"
    Write-Journal "config.changed" $msg @{ what = "feeder_pick_depth"; section = "feeders"; file = "feeders.json"; feeder = $fd; nozzle = $noz; pick_depth_mm = $ref; depth_delta_mm = [double]$tip.mm } "gantry"
    return (New-CycleSuccess $msg)
}

# Sets a feeder's pocket angle, interval, settle, kind, advance and enabled. Each value is optional; every value is checked before
# anything is written. A feeder with no record yet is given the defaults first.
function Invoke-FeederSet([string]$idText, $values) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $fd = [int]$id.value
    $given = @{}
    foreach ($k in @('angle', 'interval', 'settle', 'kind', 'advance', 'enabled')) {
        if (Test-CycleHas $values $k) { $t = [string](Get-CycleValue $values $k); if ($t -ne "") { $given[$k] = $t } }
    }
    if ($given.Count -eq 0) { return (New-CycleProblem ("nothing to set for feeder " + $fd + " - give an angle, interval, settle, kind, advance or enabled") "request_empty") }
    $parsed = @{}
    if ($given.ContainsKey('angle')) { $r = Read-CycleNumber $given.angle -180 180 "pocket angle"; if (-not $r.ok) { return (New-CycleProblem $r.why "feeder_value") }; $parsed.angle = [Math]::Round($r.value, 3) }
    if ($given.ContainsKey('interval')) { $r = Read-CycleInteger $given.interval 10 500 "interval"; if (-not $r.ok) { return (New-CycleProblem $r.why "feeder_value") }; $parsed.interval = [int]$r.value }
    if ($given.ContainsKey('settle')) { $r = Read-CycleInteger $given.settle 0 1000 "settle"; if (-not $r.ok) { return (New-CycleProblem $r.why "feeder_value") }; $parsed.settle = [int]$r.value }
    if ($given.ContainsKey('kind')) { if (@('pneumatic', 'unknown') -notcontains $given.kind.ToLowerInvariant()) { return (New-CycleProblem ("kind must be pneumatic or unknown, not '" + (Limit-CycleText $given.kind) + "'") "feeder_value") }; $parsed.kind = $given.kind.ToLowerInvariant() }
    if ($given.ContainsKey('advance')) { if (@('before_pick', 'after_pick') -notcontains $given.advance.ToLowerInvariant()) { return (New-CycleProblem ("advance must be before_pick or after_pick, not '" + (Limit-CycleText $given.advance) + "'") "feeder_value") }; $parsed.advance = $given.advance.ToLowerInvariant() }
    if ($given.ContainsKey('enabled')) { $r = Read-CycleBool $given.enabled "enabled"; if (-not $r.ok) { return (New-CycleProblem $r.why "feeder_value") }; $parsed.enabled = [bool]$r.value }
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $key = [string]$fd
    $rec = $st.data.feeders[$key]
    if ($null -eq $rec) { $rec = New-FeederRecord }
    $changed = @()
    if ($parsed.ContainsKey('angle')) { $rec.pocket_angle_deg = $parsed.angle; $rec.pocket_angle_source = "operator"; $changed += "pocket_angle_deg" }
    if ($parsed.ContainsKey('interval')) { $rec.interval_ms = $parsed.interval; $rec.interval_source = "operator"; $changed += "interval_ms" }
    if ($parsed.ContainsKey('settle')) { $rec.tape_settle_ms = $parsed.settle; $rec.tape_settle_source = "operator"; $changed += "tape_settle_ms" }
    if ($parsed.ContainsKey('kind')) { $rec.kind = $parsed.kind; $changed += "kind" }
    if ($parsed.ContainsKey('advance')) { $rec.advance = $parsed.advance; $rec.advance_source = "operator"; $changed += "advance" }
    if ($parsed.ContainsKey('enabled')) { $rec.enabled = $parsed.enabled; $changed += "enabled" }
    $st.data.feeders[$key] = $rec
    $rb = Get-ReadBackProblem "feeders.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { return (New-CycleProblem $why "feeders_write") }
    $msg = "Feeder " + $fd + " set: " + ($changed -join ", ")
    Write-Journal "config.changed" $msg @{ what = "feeder_settings"; section = "feeders"; file = "feeders.json"; feeder = $fd; changed = $changed } "gantry"
    return (New-CycleSuccess $msg)
}

# The top camera over feeder n's pocket, through Start-GantryMoveTo (its gates, its texts and its arrival read-back). Refused
# when the feeder has no taught position. The datum it was taught under is shown in the message when it is not the current one.
# ⚠ This is the ONLY motion in the cycle data. It moves the top camera under the host's own soft limits, which no controller or
# drive enforces, and it is a move like any other, so the E-stop is the only stop known to reach all three controllers. Residuals,
# restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; racking
# (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Invoke-FeederVisit([string]$idText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $fd = [int]$id.value
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $rec = $st.data.feeders[[string]$fd]
    if (-not (Test-FeederTaught $rec)) { return (New-FeederNotTaughtRefusal $fd $rec) }
    $refusal = Start-GantryMoveTo ([double]$rec.x_mm) ([double]$rec.y_mm) 0
    if ($null -ne $refusal) { return (New-CycleFailure ([string]$refusal.text) ([string]$refusal.code)) }
    # P1: the shared comparison (Get-DatumFrameVerdict). A record taught under a datum that is not the one in force is named, with why; one
    # taught before home-switch datums had a stable id is accepted as the same frame and named «unsigned». Nothing is refused or shifted.
    $note = ""
    $fv = Get-DatumFrameVerdict ([string]$rec.datum_id) ([string]$rec.datum_source) ([string]$machineState.datum_id) ([string]$machineState.datum_source)
    if ($fv.other) { $note = " (taught under datum " + [string]$rec.datum_id + ", the current datum is " + [string]$machineState.datum_id + ": " + $fv.why + ")" }
    elseif ($fv.unsigned) { $note = " (" + $fv.why + ")" }
    return (New-CycleSuccess ("Feeder " + $fd + ": the top camera is moving to the pocket at X " + (Format-CycleNum $rec.x_mm) + ", Y " + (Format-CycleNum $rec.y_mm) + " mm" + $note))
}

# ---- The reference check (P1, 2026-11-11): what turns «the frame stays the same» into a measured number ------------------------------
# After a Reset the home-switch datum is the SAME FRAME as before (New-DatumIdentity), but nobody has measured how closely it is the same PLACE:
# the homing repeatability (the switch's edge, the creep, the belt) is NOT MEASURED. This check measures it, one Reset at a time. The operator
# centres the top camera on the pocket of a feeder that was taught BEFORE this Reset and presses the button; the server reads the gantry
# counter, as the teach does, and records (dx, dy) = the counter now less the taught point, in mm. That number is the sum of three things it
# cannot tell apart, and the page says so: how far this Reset's origin is from the one the point was taught under, the operator's eye-centring
# error TWICE (once when the point was taught, once now), and the counter's scale on a small figure (mm = pulses / pulses_per_mm).
# It is READ-ONLY on the machine and on every stored point. It moves nothing, sends nothing, writes no counter, and NO taught point is shifted,
# re-based or corrected by it, ever: the only things it writes are frame-checks.json (its own series) and a frame.check journal event. What to do
# about a number it shows is the owner's decision. It needs what a teach needs (armed, the gantry live, a datum, axes idle, no off-target move)
# and one thing more: the datum must come from the home switches (a mark or a hand-pushed corner is not the homing the check is about).
# It is refused, with nothing recorded, when:
#   - the feeder has no taught position;
#   - the feeder was taught in another FRAME than the one in force (the shared comparison, Get-DatumFrameVerdict): the number would be the
#     change of frame, not the repeatability of a Reset;
#   - no Reset lies between the teach and now (the feeder's taught_at is not before this datum's datum_at): the counter would be compared with
#     the very reading that taught it;
#   - the counter is more than $max_mm from the point: that is not a repeatability figure (the camera is on another pocket, or the frame is far
#     out). The refusal states the figures, so a real fault is shown, but nothing is recorded.
# "Measured" is claimed only once the checks cover enough DISTINCT Resets (measured_min_resets): several checks after one Reset share that Reset's
# offset, so they are averaged into one value per Reset before the minimum, the maximum and the spread are taken, and they never count as
# independent samples. Below that the numbers are shown as preliminary and the label stays «not measured».
# The figure is the spread of (this Reset's offset less the offset of the Reset the feeder was taught in). It is the repeatability only when the
# checks are made against points taught in one Reset; checks against feeders taught in different Resets add the spread of the teaching Resets.
# frame-checks.json keeps the newest `keep` checks (the oldest drops off a full file); it is a measurement series, machine data, not configuration.
# ⚠ Not a safety function, and it adds none: a small number here does not make any position right and a large one stops nothing. Residuals,
# restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Get-FrameCheckLimits {
    return [ordered]@{ max_mm = 5.0; keep = 200; list = 20; measured_min_resets = 5 }
}

function Get-FrameCheckKeys {
    return @('at', 'feeder', 'dx_mm', 'dy_mm', 'r_mm', 'feeder_x_mm', 'feeder_y_mm', 'gantry_x_mm', 'gantry_y_mm', 'taught_at', 'datum_id', 'datum_event_id', 'datum_source', 'datum_stable', 'datum_at', 'frame_verdict')
}

# One check of frame-checks.json, every field present (nothing is defaulted: a check with no Reset id cannot be counted) and valid.
function Test-FrameCheckRecordShape($rec) {
    if (-not (($rec -is [System.Collections.IDictionary]) -or ($rec -is [System.Management.Automation.PSCustomObject]))) { return "the check is not an object" }
    $keys = Get-FrameCheckKeys
    $uk = Test-CycleKnownKeys $rec $keys ""
    if ($uk) { return $uk }
    $rq = Test-CycleRequired $rec $keys ""
    if ($rq) { return $rq }
    $checks = @(
        (Test-CycleField $rec 'at' 'text'),
        (Test-CycleField $rec 'feeder' 'integer' 1 $cycleFeederCount),
        (Test-CycleField $rec 'dx_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'dy_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'r_mm' 'number' 0 4000),
        (Test-CycleField $rec 'feeder_x_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'feeder_y_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'gantry_x_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'gantry_y_mm' 'number' -2000 2000),
        (Test-CycleField $rec 'taught_at' 'text'),
        (Test-CycleField $rec 'datum_id' 'text'),
        (Test-CycleField $rec 'datum_event_id' 'text'),
        (Test-CycleField $rec 'datum_source' 'text'),
        (Test-CycleField $rec 'datum_stable' 'bool'),
        (Test-CycleField $rec 'datum_at' 'text'),
        (Test-CycleChoice $rec 'frame_verdict' @('same_id', 'same_unsigned'))
    )
    foreach ($c in $checks) { if ($c) { return $c } }
    return ""
}

# Checks frame-checks.json: an object of version 1 with a list of checks, each passing Test-FrameCheckRecordShape. A list that is absent, or
# empty (a one-element list comes back from the JSON reader as the element itself, an empty one as nothing: both are read as lists).
function Test-FrameChecksShape($d) {
    $uk = Test-CycleKnownKeys $d @('version', 'checks') ""
    if ($uk) { return $uk }
    if (-not (Test-CycleHas $d 'checks')) { return "" }
    # Read straight from the object, not through Get-CycleValue: a function's return unrolls a list, so a list holding one null came back as
    # nothing, and was read as an empty series instead of refused.
    if ($d -is [System.Collections.IDictionary]) { $c = $d['checks'] } else { $c = $d.PSObject.Properties['checks'].Value }
    if ($null -eq $c) { return "" }
    $list = @($c)
    $lim = Get-FrameCheckLimits
    if ($list.Count -gt [int]$lim.keep) { return ("checks holds " + $list.Count + ", more than " + $lim.keep) }
    $i = 0
    foreach ($r in $list) {
        $i++
        if ($null -eq $r) { return ("check " + $i + " is null") }
        $why = Test-FrameCheckRecordShape $r
        if ($why) { return ("check " + $i + ": " + $why) }
    }
    return ""
}

# A check with every field, as the server writes it (numbers as numbers, the times as the text it wrote).
function Complete-FrameCheckRecord($rec) {
    $out = [ordered]@{}
    foreach ($k in (Get-FrameCheckKeys)) {
        $v = ConvertTo-CycleStored (Get-CycleValue $rec $k)
        if ($k -in @('dx_mm', 'dy_mm', 'r_mm', 'feeder_x_mm', 'feeder_y_mm', 'gantry_x_mm', 'gantry_y_mm')) { $v = [double]$v }
        elseif ($k -eq 'feeder') { $v = [int]$v }
        elseif ($k -eq 'datum_stable') { $v = [bool]$v }
        else { $v = [string]$v }
        $out[$k] = $v
    }
    return $out
}

# frame-checks.json with every check complete, oldest first. $d is a checked file's data, or $null for the empty series.
function Complete-FrameChecksData($d) {
    $list = @()
    if ($null -ne $d) {
        $src = Get-CycleValue $d 'checks'
        if ($null -ne $src) { foreach ($r in @($src)) { $list += ,(Complete-FrameCheckRecord $r) } }
    }
    return [ordered]@{ version = 1; checks = $list }
}

# frame-checks.json as the server reads it: data (complete), exists and problem. Nothing is written by reading it. A file that is there and
# cannot be read is REFUSED and never replaced (Read-DataFile's rule), so a check is never written over a series the server cannot read.
function Get-FrameChecksState {
    $r = Read-DataFile $frameChecksFile "frame-checks.json"
    $out = @{ exists = $r.exists; data = (Complete-FrameChecksData $null); problem = $r.problem }
    if ($r.problem -ne "" -or $null -eq $r.data) { return $out }
    $why = Test-FrameChecksShape $r.data
    if ($why) { $out.problem = ("frame-checks.json is not read: " + $why + " - not replaced"); return $out }
    $out.data = Complete-FrameChecksData $r.data
    return $out
}

# A time the files hold ("o" text, or a DateTime the JSON reader made of it) as a UTC DateTime, or $null when it is not a time.
function ConvertTo-FrameCheckTime($t) {
    if ($null -eq $t) { return $null }
    if ($t -is [datetime]) { return ([datetime]$t).ToUniversalTime() }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse([string]$t, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$d)) { return $d.ToUniversalTime() }
    return $null
}

# A signed figure for a message, three decimals, the invariant culture.
function Format-FrameCheckNum([double]$v) {
    return $v.ToString("+0.000;-0.000;0.000", [System.Globalization.CultureInfo]::InvariantCulture)
}

# The minimum, maximum, mean and sample standard deviation (n - 1) of a list of numbers, rounded to three decimals; the spread is $null
# for fewer than two numbers (one number has none), and the whole answer is $null for none.
function Get-FrameCheckStats($values) {
    $v = @($values | ForEach-Object { [double]$_ })
    if ($v.Count -eq 0) { return $null }
    $min = $v[0]; $max = $v[0]; $sum = 0.0
    foreach ($x in $v) { if ($x -lt $min) { $min = $x }; if ($x -gt $max) { $max = $x }; $sum += $x }
    $mean = $sum / $v.Count
    $std = $null
    if ($v.Count -ge 2) {
        $ss = 0.0
        foreach ($x in $v) { $ss += ($x - $mean) * ($x - $mean) }
        $std = [Math]::Round([Math]::Sqrt($ss / ($v.Count - 1)), 3)
    }
    return [ordered]@{ n = $v.Count; min = [Math]::Round($min, 3); max = [Math]::Round($max, 3); mean = [Math]::Round($mean, 3); std = $std }
}

# What the series says. Only checks made under a datum from the home switches AND against a point taught in this frame (verdict same_id) count (they
# are all that Invoke-FrameCheck writes; a hand-edited file with another source or verdict is kept and shown, counted in `excluded`, never pooled).
# One value per distinct Reset (datum_event_id): the mean of that Reset's checks.
# measured is true only when those Resets number at least measured_min_resets; below that dx, dy and worst_mm are preliminary.
function Get-FrameCheckSummary($checks) {
    $lim = Get-FrameCheckLimits
    $byReset = [ordered]@{}
    $total = 0
    $excluded = 0
    foreach ($c in @($checks)) {
        $total++
        # P1 fix round: only a check made against a point taught IN THIS FRAME (same_id: its own stable id is the one in force) is a sample
        # of what a Reset does. A check with another verdict (same_unsigned, which this server no longer writes but a file may hold) cannot
        # show that the homing setup was the same at the teach, so it is listed and counted in `excluded`, never pooled.
        if ([string]$c.datum_source -cne "switch_home" -or [string]$c.frame_verdict -cne "same_id") { $excluded++; continue }
        $e = [string]$c.datum_event_id
        if (-not $byReset.Contains($e)) { $byReset[$e] = @{ sx = 0.0; sy = 0.0; k = 0 } }
        $g = $byReset[$e]
        $g.sx = $g.sx + [double]$c.dx_mm
        $g.sy = $g.sy + [double]$c.dy_mm
        $g.k = $g.k + 1
    }
    $resets = $byReset.Count
    $out = [ordered]@{
        checks = $total; excluded = $excluded; resets = $resets; min_resets = [int]$lim.measured_min_resets
        measured = ($resets -ge [int]$lim.measured_min_resets)
        dx = $null; dy = $null; worst_mm = $null
    }
    if ($resets -ge 1) {
        $xs = @(); $ys = @(); $worst = 0.0
        foreach ($e in $byReset.Keys) {
            $g = $byReset[$e]
            $mx = $g.sx / $g.k
            $my = $g.sy / $g.k
            $xs += $mx; $ys += $my
            $r = [Math]::Sqrt($mx * $mx + $my * $my)
            if ($r -gt $worst) { $worst = $r }
        }
        $out.dx = Get-FrameCheckStats $xs
        $out.dy = Get-FrameCheckStats $ys
        $out.worst_mm = [Math]::Round($worst, 3)
    }
    return $out
}

# The identity of the frame in force, as the page and the answers show it. kind: none (no datum), home_switch (a stable signature) or one_off.
function Get-FrameIdentityView {
    $kind = "none"
    if ([bool]$machineState.datum_set) { $kind = $(if ([bool]$machineState.datum_stable) { "home_switch" } else { "one_off" }) }
    return [ordered]@{
        kind = $kind; datum_set = [bool]$machineState.datum_set
        datum_id = [string]$machineState.datum_id; datum_event_id = [string]$machineState.datum_event_id
        datum_source = [string]$machineState.datum_source; datum_stable = [bool]$machineState.datum_stable
        datum_at = $machineState.datum_at; signature = $script:datumSignature
    }
}

# GET /api/frame/checks: the frame in force, the limits, the newest checks (newest first) and what the series says. A read: no ZMC call, no write.
function Get-FrameChecksView {
    $st = Get-FrameChecksState
    $lim = Get-FrameCheckLimits
    $all = @($st.data.checks)
    $listed = @()
    $stop = [Math]::Max(0, $all.Count - [int]$lim.list)
    for ($i = $all.Count - 1; $i -ge $stop; $i--) { $listed += ,$all[$i] }
    return [ordered]@{
        file = "frame-checks.json"; exists = [bool]$st.exists; problem = [string]$st.problem
        frame = (Get-FrameIdentityView)
        limits = $lim
        count = $all.Count
        checks = $listed
        summary = (Get-FrameCheckSummary $all)
        shifts_nothing = $true
    }
}

# The reference check of feeder n (POST /api/frame/check?feeder=n). See the block above for what it measures and when it is refused. Returns
# @{ ok; text; code; message; check } like the other cycle work; a refusal says nothing was recorded, and records nothing.
function Invoke-FrameCheck([string]$idText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $fd = [int]$id.value
    $gate = Get-GantryReadyProblem
    if ($null -ne $gate) { return (New-CycleFailure ([string]$gate.text) ([string]$gate.code)) }
    $off = Get-GantryOffTargetRefusal
    if ($null -ne $off) { return (New-CycleFailure ([string]$off.text) ([string]$off.code)) }
    if ([string]$machineState.datum_source -cne "switch_home") {
        return (New-CycleProblem ("the datum in force did not come from the home switches (it is " + [string]$machineState.datum_source + "), and the reference check measures the repeatability of a Reset - press Reset first") "frame_check_not_home_switch")
    }
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $rec = $st.data.feeders[[string]$fd]
    if (-not (Test-FeederTaught $rec)) { return (New-FeederNotTaughtRefusal $fd $rec ", then Reset, then check it") }
    $fv = Get-DatumFrameVerdict ([string]$rec.datum_id) ([string]$rec.datum_source) ([string]$machineState.datum_id) ([string]$machineState.datum_source)
    if (-not $fv.same) {
        return (New-CycleProblem ("feeder " + $fd + " was taught in another frame than the one in force (" + $fv.why + "), so a check against it would measure the change of frame, not the repeatability of a Reset - teach it again in this frame") "frame_check_other_frame")
    }
    # P1 fix round (review, 2026-11-11): a feeder taught under a legacy random id is «the same frame» for the pages and the run check (what the
    # vendor-era rule said), but for THIS check that is not enough: nothing shows that the gap, the stroke, the direction, the scale or the stop
    # position were what they are now when it was taught, so a change of setup would sit in the figure as if it were the home switch's. The
    # figure is refused for such a point, and the way out is the one the page already offers for a point taught in another frame: teach it
    # again (it then carries a stable id), Reset, check.
    if ($fv.unsigned) {
        return (New-CycleProblem ("feeder " + $fd + " was taught before frames were signed (it carries a random datum id from the time every Reset made a new one), so nothing shows that the homing setup was the same when it was taught, and a check against it would mix a possible change of setup into the repeatability of a Reset - teach it again, then Reset, then check") "frame_check_unsigned")
    }
    $taughtAt = ConvertTo-FrameCheckTime $rec.taught_at
    $datumAt = ConvertTo-FrameCheckTime $machineState.datum_at
    if ($null -eq $taughtAt) { return (New-CycleProblem ("feeder " + $fd + " has no taught time, so it cannot be told whether a Reset lies between its teach and now - teach it again") "frame_check_no_taught_time") }
    if ($null -eq $datumAt) { return (New-CycleProblem "the datum in force has no time, so it cannot be told whether a Reset lies after the feeder's teach - press Reset" "frame_check_no_datum_time") }
    if ($taughtAt -ge $datumAt) {
        return (New-CycleProblem ("feeder " + $fd + " was taught at or after the datum in force was taken: no Reset lies between its teach and now, and the check would compare the counter with the reading that taught it - press Reset, then check") "frame_check_same_reset")
    }
    $pos = Get-GantryPositionMm
    if (-not $pos.ok) { return (New-CycleFailure ([string]$pos.text) ([string]$pos.code)) }
    # P1 fix round (review, 2026-11-11), F2: the counter is a COMMANDED position (no encoder behind it). Right after a «go and look» (or any
    # absolute move) it holds exactly the pulses the move was told to end on, so a check pressed without centring the camera would read
    # dx = dy = 0.000 and count as a perfect Reset. A reading that is exactly the place the last commanded move ended is refused. A jog since
    # (the operator centred by hand) clears that place (the /api/jog route), and so does every datum. This catches the one mistake the server
    # can see; that the operator really centred by eye is the operator's word, and the page says so.
    $lg = $script:gantryLastGoto
    if ($null -ne $lg -and [long]$pos.px -eq [long]$lg.px -and [long]$pos.py -eq [long]$lg.py) {
        return (New-CycleProblem ("the counter reads exactly the place the last commanded move ended (X " + (Format-CycleNum $pos.x_mm) + ", Y " + (Format-CycleNum $pos.y_mm) + " mm): that is where the gantry was told to go, not where the camera was centred on the pad, and it would be recorded as a perfect 0.000 - centre the camera on the centre of the pocket by eye (jog), then check") "frame_check_not_centred")
    }
    $lim = Get-FrameCheckLimits
    $dx = [Math]::Round([double]$pos.x_mm - [double]$rec.x_mm, 3)
    $dy = [Math]::Round([double]$pos.y_mm - [double]$rec.y_mm, 3)
    $r = [Math]::Round([Math]::Sqrt($dx * $dx + $dy * $dy), 3)
    if ($r -gt [double]$lim.max_mm) {
        return (New-CycleProblem ("the counter reads " + (Format-FrameCheckNum $dx) + ", " + (Format-FrameCheckNum $dy) + " mm (" + (Format-CycleNum $r) + " mm) from feeder " + $fd + "'s taught point, more than the " + (Format-CycleNum $lim.max_mm) + " mm a repeatability figure can be - centre the camera on that pocket and check again; if it IS centred, the frame is far out (shown here, not recorded, and nothing was shifted)") "frame_check_too_far")
    }
    $cs = Get-FrameChecksState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "frame_checks_file") }
    $check = [ordered]@{
        at = (Get-Date).ToUniversalTime().ToString("o"); feeder = $fd
        dx_mm = $dx; dy_mm = $dy; r_mm = $r
        feeder_x_mm = [double]$rec.x_mm; feeder_y_mm = [double]$rec.y_mm
        gantry_x_mm = [Math]::Round([double]$pos.x_mm, 3); gantry_y_mm = [Math]::Round([double]$pos.y_mm, 3)
        taught_at = [string](ConvertTo-CycleStored $rec.taught_at)
        datum_id = [string]$machineState.datum_id; datum_event_id = [string]$machineState.datum_event_id
        datum_source = [string]$machineState.datum_source; datum_stable = [bool]$machineState.datum_stable
        datum_at = [string](ConvertTo-CycleStored $machineState.datum_at)
        frame_verdict = [string]$fv.how
    }
    $list = @($cs.data.checks)
    $list += ,$check
    while ($list.Count -gt [int]$lim.keep) { $list = @($list | Select-Object -Skip 1) }
    $cs.data.checks = $list
    $rb = Test-FrameChecksShape $cs.data
    if ($rb) { return (New-CycleProblem ("the change would leave frame-checks.json unreadable (" + $rb + ")") "readback_refused") }
    $why = Save-CycleFile $frameChecksFile $cs.data
    if ($why) { return (New-CycleProblem $why "frame_checks_write") }
    $sum = Get-FrameCheckSummary $list
    $msg = "Reference check, feeder " + $fd + ": the counter reads dx " + (Format-FrameCheckNum $dx) + ", dy " + (Format-FrameCheckNum $dy) + " mm from the taught point (frame " + [string]$machineState.datum_id + ", " + [string]$machineState.datum_source + "). " + $sum.resets + " Reset(s) checked; homing repeatability " + $(if ($sum.measured) { "measured" } else { "NOT MEASURED (it needs " + $sum.min_resets + ")" }) + ". Nothing was moved and no taught point was shifted."
    Write-Journal "frame.check" $msg @{ feeder = $fd; dx_mm = $dx; dy_mm = $dy; r_mm = $r; datum_id = [string]$machineState.datum_id; datum_event_id = [string]$machineState.datum_event_id; datum_source = [string]$machineState.datum_source; datum_stable = [bool]$machineState.datum_stable; frame_verdict = [string]$fv.how; resets = [int]$sum.resets; measured = [bool]$sum.measured } "gantry"
    $ok = New-CycleSuccess $msg
    $ok.check = $check
    return $ok
}

# Moves the gantry so that nozzle n's TIP is over the given point, in gantry coordinates (the same frame as a feeder's pocket and a
# board touch): the gantry target is the point less nozzle n's place over the top camera (top_link + its offset). The move goes
# through Start-GantryMoveTo, so every check of a gantry move applies, including the nozzle travel check: a nozzle believed down
# refuses any move longer than travel_jog_mm. Nothing raises or lowers a nozzle here, and nothing is written.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief. The tip's place rests on the calibration's top_link and offset.
function Invoke-NozzleGoTo([string]$nozText, [double]$tipX, [double]$tipY, [string]$what) {
    $nz = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { return (New-CycleFailure $nz.why "nozzle_id") }
    if (-not ((Test-FiniteNumber $tipX 1e6) -and (Test-FiniteNumber $tipY 1e6))) { return (New-CycleFailure "the target is not a number" "bad_target") }
    $place = Get-NozzleBoardXy ([int]$nz.value) 0.0 0.0
    if (-not $place.ok) { return (New-CycleFailure $place.why $place.code) }
    $gx = $tipX - [double]$place.x
    $gy = $tipY - [double]$place.y
    $refusal = Start-GantryMoveTo $gx $gy 0
    if ($null -ne $refusal) { return (New-CycleFailure ([string]$refusal.text) ([string]$refusal.code)) }
    return (New-CycleSuccess ("Nozzle " + $nz.value + ": the tip is moving over " + $what + " (gantry target X " + (Format-CycleNum $gx) + ", Y " + (Format-CycleNum $gy) + " mm)"))
}

# The tip preview (GET /api/nozzle/tip-preview): where the gantry would have to go for nozzle n's TIP to be over a point, and whether
# that gantry target is inside the soft limits. The point is a taught feeder pocket (id=) or a given point (x= and y=), both in the
# gantry frame, the frame a feeder pocket and a board touch use. The gantry target is the point less nozzle n's place over the top
# camera (top_link + its offset), worked out as Invoke-NozzleGoTo works it out. That place is PREDICTED from nozzle-calibration.json:
# offset_measured says whether this nozzle's offset is measured (calibrated, or the reference nozzle) or not, offset_reference says that it is
# the reference nozzle (nozzle 1 in the nozzle_1 frame: its offset is 0 by definition, so there is nothing to measure and its place rests on
# top_link alone), and the answer names the tip's place as a prediction, never as a measurement. It MOVES NOTHING and WRITES NOTHING: no gantry or Z move, no ZMC read, no Sync-Hardware-State, and
# no write to any data file. A soft-limit problem is reported, never refused and never clamped. A refusal is answered by the route itself,
# not by Send-Refusal: it is neither journalled nor set as the last message, because a read records nothing.
# A feeder's pocket was taught under a datum (feeders.json, datum_id). When the current datum is not that one, the frame has moved and
# the target may be off by the shift: the answer says so (datum_current false) and is not shown as clear.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit (the soft limits live only in this host, and this preview only reports them); racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Invoke-TipPreview([string]$nozText, $idText, $xText, $yText) {
    $hasId = ($null -ne $idText)
    $hasX = ($null -ne $xText)
    $hasY = ($null -ne $yText)
    $hasXY = ($hasX -or $hasY)
    if (($hasId -eq $hasXY) -or ($hasXY -and -not ($hasX -and $hasY))) {
        return (New-CycleProblem "the tip preview takes EXACTLY ONE of id (a taught feeder) or x and y (mm, gantry frame), with the nozzle - not both and not neither" "preview_form")
    }
    $nz = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { return (New-CycleProblem $nz.why "nozzle_id") }
    $noz = [int]$nz.value
    $kind = "point"
    $fd = $null
    # The datum the current frame is under, and the datum the pocket was taught under (a feeder only). Nothing to compare for a point.
    $curDatum = [string]$machineState.datum_id
    $feederDatum = $null
    $feederDatumSource = $null
    $frameHow = ""
    $frameWhy = ""
    $datumCurrent = $true
    if ($hasId) {
        $id = Read-CycleInteger ([string]$idText) 1 $cycleFeederCount "feeder"
        if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
        $fd = [int]$id.value
        $st = Get-FeedersFileState
        if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
        $rec = $st.data.feeders[[string]$fd]
        if (-not (Test-FeederTaught $rec)) { return (New-FeederNotTaughtRefusal $fd $rec) }
        $px = [double]$rec.x_mm
        $py = [double]$rec.y_mm
        $kind = "feeder"
        $feederDatum = [string]$rec.datum_id
        $feederDatumSource = [string]$rec.datum_source
        # Not current when no datum is set now, or when the pocket was taught in another FRAME (the test the feeder's visit note makes too: the one
        # shared comparison, Get-DatumFrameVerdict - two Resets from the home switches are one frame; one taught before the stable id is «unsigned»).
        $fv = Get-DatumFrameVerdict $feederDatum $feederDatumSource $curDatum ([string]$machineState.datum_source)
        $frameHow = [string]$fv.how
        $frameWhy = [string]$fv.why
        $datumCurrent = ($curDatum -ne "" -and [bool]$fv.same)
    } else {
        $rx = Read-CycleNumber ([string]$xText) (-1000000.0) 1000000.0 "x"
        $ry = Read-CycleNumber ([string]$yText) (-1000000.0) 1000000.0 "y"
        if (-not ($rx.ok -and $ry.ok)) {
            $why = $(if (-not $rx.ok) { $rx.why } else { $ry.why })
            return (New-CycleProblem ("x and y must be numbers (mm, gantry frame): " + $why) "bad_target")
        }
        $px = [double]$rx.value
        $py = [double]$ry.value
    }
    $place = Get-NozzleBoardXy $noz 0.0 0.0
    if (-not $place.ok) { return (New-CycleProblem $place.why $place.code) }
    $gx = $px - [double]$place.x
    $gy = $py - [double]$place.y
    $sl = Get-CycleSoftLimitProblem $gx $gy
    $where = "the given point"
    if ($kind -eq "feeder") { $where = "feeder " + $fd + "'s pocket" }
    $msg = "Preview only: nothing moved and nothing was written. Nozzle " + $noz + "'s tip would be over " + $where + " with the gantry at X " + (Format-CycleNum $gx) + ", Y " + (Format-CycleNum $gy) + " mm"
    # The tip's place is a prediction from the calibration file on every answer; it is named as one whether or not the offset is measured.
    $msg += ". The tip's place is predicted from nozzle-calibration.json"
    if ($place.offset_reference) { $msg += ": nozzle " + $noz + " is the reference nozzle, so its X/Y offset is 0 by definition and its place rests on top_link alone" }
    elseif (-not $place.offset_measured) { $msg += ": nozzle " + $noz + "'s offset is not measured" }
    if (-not $datumCurrent) {
        $msg += ". Feeder " + $fd + " was taught under datum " + $feederDatum + ", and the current datum is " + $(if ($curDatum -eq "") { "not set" } else { $curDatum }) + ": the pocket's place in this frame may have moved, so this gantry target may be off by the datum shift"
        if ($frameWhy -ne "" -and $frameHow -ne "no_datum") { $msg += " (" + $frameWhy + ")" }
    } elseif ($frameHow -eq "same_unsigned") {
        $msg += ". Feeder " + $fd + " " + $frameWhy
    }
    $preview = [ordered]@{
        ok = $true; nozzle = $noz; point_kind = $kind; feeder = $fd
        point = [ordered]@{ x = [Math]::Round($px, 3); y = [Math]::Round($py, 3) }
        gantry_target = [ordered]@{ x = [Math]::Round($gx, 3); y = [Math]::Round($gy, 3) }
        tip_offset_mm = [ordered]@{ x = [Math]::Round([double]$place.x, 3); y = [Math]::Round([double]$place.y, 3) }
        tip_predicted = $true; offset_measured = [bool]$place.offset_measured; offset_reference = [bool]$place.offset_reference; soft_limit_problem = [string]$sl
        feeder_datum_id = $feederDatum; feeder_datum_source = $feederDatumSource; datum_id = $curDatum; datum_source = [string]$machineState.datum_source; datum_current = [bool]$datumCurrent
        frame_verdict = $frameHow; frame_why = $frameWhy
        motion = $false; written = $false; message = $msg
    }
    return @{ ok = $true; text = ""; code = ""; message = $msg; preview = $preview }
}

# The nozzle and feeder pairs the owner declared physically unreachable (2026-10-28), refused whatever the arithmetic says. The head
# carries the eight nozzles side by side, so the nozzles at either end of it cannot get over the feeders at the end of the bank on their
# side: nozzle 8 cannot reach feeders 1 to 6 and 41 to 46, nozzle 1 cannot reach 34 to 40 and 74 to 80 (the feeders stand in two rows,
# 1 to 40 and 41 to 80, 41 facing 1 and 80 facing 40, both running the same way along X). `side` is the END OF THE X TRAVEL a declaration
# describes ('min' for nozzle 8, 'max' for nozzle 1), not a row of feeders; the rows are told apart by the feeder numbers.
# ONE LIST IN THREE PLACES, held equal by scripts/test_reach_page.mjs: this one, REACH_DECLARED in webui/index.html and
# DeclaredReach::owner_2026_10_28 in smt-planner/src/reach.rs. A limit the owner states later goes into all three as its own entry.
# The run-plan check (cycle.ps1, code nozzle_cannot_reach_feeder) and the nozzle-to-feeder move (Invoke-NozzleGoFeeder) refuse by it.
# ⚠ A planning refusal, not a safety function: a statement of the owner's, held by this host and nothing else. The E-stop is
# single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. Only the numbers a nozzle reaches are declared here;
# a mechanical obstacle the owner has not named is not known to this list.
function Get-DeclaredReach {
    return @(
        @{ nozzle = 8; first = 1; last = 6; side = 'min'; by = 'the owner'; on = '2026-10-28' },
        @{ nozzle = 8; first = 41; last = 46; side = 'min'; by = 'the owner'; on = '2026-10-28' },
        @{ nozzle = 1; first = 34; last = 40; side = 'max'; by = 'the owner'; on = '2026-10-28' },
        @{ nozzle = 1; first = 74; last = 80; side = 'max'; by = 'the owner'; on = '2026-10-28' }
    )
}

# The declaration that covers nozzle $n at feeder $f, or $null when none does. Pure: it reads the list and nothing else.
function Find-DeclaredReach([int]$n, [int]$f) {
    foreach ($d in @(Get-DeclaredReach)) {
        if ([int]$d.nozzle -eq $n -and $f -ge [int]$d.first -and $f -le [int]$d.last) { return $d }
    }
    return $null
}

# Moves nozzle n's tip over feeder f's taught pocket. A pair the owner declared unreachable (Get-DeclaredReach) is refused first, taught
# or not and whatever the arithmetic would say: nothing is read from the feeders file and nothing is sent. An unreadable nozzle number is
# left to Invoke-NozzleGoTo, which refuses it with its own code, as before.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor
# boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Invoke-NozzleGoFeeder([string]$nozText, [string]$idText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleFailure $id.why "feeder_id") }
    $fd = [int]$id.value
    $nzDecl = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if ($nzDecl.ok) {
        $dc = Find-DeclaredReach ([int]$nzDecl.value) $fd
        if ($null -ne $dc) {
            return (New-CycleFailure ("nozzle " + [int]$nzDecl.value + " cannot physically reach feeder " + $fd + " (declared by " + [string]$dc.by + " on " + [string]$dc.on + "), so no move was sent") "nozzle_cannot_reach_feeder")
        }
    }
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleFailure $st.problem "feeders_file") }
    $rec = $st.data.feeders[[string]$fd]
    if (-not (Test-FeederTaught $rec)) { return (New-FeederNotTaughtRefusal $fd $rec "" $false) }
    return (Invoke-NozzleGoTo $nozText ([double]$rec.x_mm) ([double]$rec.y_mm) ("feeder " + $fd + "'s pocket"))
}

# Records a board touch: nozzle n is down on the board, and its place in gantry coordinates (G + top_link + offset_n) and its
# commanded depth are kept. The depth is referred with the nozzle's tip delta when the surface is worked out, not here. Refused
# when the gantry is moving or not ready, the nozzle has no known height or is at home or deeper than z_max_down_mm, the
# calibration does not give the nozzle's place, or the board is full. Moves nothing.
# ⚠ The touch is the operator's word that the nozzle is on the board, and its depth is the depth the server had commanded. Residuals,
# restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Invoke-BoardTouch([string]$nozText, [string]$job) {
    $nz = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { return (New-CycleProblem $nz.why "nozzle_id") }
    $noz = [int]$nz.value
    $gate = Get-GantryReadyProblem
    if ($null -ne $gate) { return (New-CycleFailure ([string]$gate.text) ([string]$gate.code)) }
    $off = Get-GantryOffTargetRefusal
    if ($null -ne $off) { return (New-CycleFailure ([string]$off.text) ([string]$off.code)) }
    $pos = Get-GantryPositionMm
    if (-not $pos.ok) { return (New-CycleFailure ([string]$pos.text) ([string]$pos.code)) }
    $wg = Get-NozzleWorkGate $noz
    if ($null -ne $wg) { return $wg }
    $h = Get-NozzleDepthMm $noz
    if ($null -ne $h.problem -and $h.problem -ne "") { return (New-CycleProblem $h.why $h.problem) }
    $zmax = [double]$headCfg.z_max_down_mm
    if ($h.mm -le 0) { return (New-CycleProblem ("nozzle " + $noz + " is not below home (its height is " + (Format-CycleNum $h.mm) + " mm) - jog it down onto the board first") "depth_not_below_home") }
    if ($h.mm -gt $zmax) { return (New-CycleProblem ("nozzle " + $noz + " is " + (Format-CycleNum $h.mm) + " mm down, deeper than z_max_down_mm " + (Format-CycleNum $zmax)) "depth_over_max") }
    $xy = Get-NozzleBoardXy $noz $pos.x_mm $pos.y_mm
    if (-not $xy.ok) { return (New-CycleProblem $xy.why $xy.code) }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    if (@($cs.data.board.points).Count -ge $cycleBoardMax) { return (New-CycleProblem ("the board holds " + $cycleBoardMax + " touch points - clear it first") "board_full") }
    $point = [ordered]@{
        x_mm = [Math]::Round($xy.x, 3); y_mm = [Math]::Round($xy.y, 3); depth_mm = [Math]::Round($h.mm, 3); nozzle = $noz
        at = (Get-Date).ToUniversalTime().ToString("o"); job = (Limit-CycleText $job); datum_id = [string]$machineState.datum_id
        # true for a calibrated nozzle and for the reference nozzle (nozzle 1 in the nozzle_1 frame, Test-NozzleXyReference); the stored fields are unchanged
        offset_measured = [bool]$xy.offset_measured
    }
    $cs.data.board.points = @($cs.data.board.points) + @($point)
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Board touch recorded: nozzle " + $noz + " at X " + (Format-CycleNum $point.x_mm) + ", Y " + (Format-CycleNum $point.y_mm) + " mm, depth " + (Format-CycleNum $point.depth_mm) + " mm (" + @($cs.data.board.points).Count + " touch points)"
    Write-Journal "config.changed" $msg @{ what = "board_touch"; section = "cycle"; file = "cycle.json"; nozzle = $noz; x_mm = $point.x_mm; y_mm = $point.y_mm; depth_mm = $point.depth_mm; points = @($cs.data.board.points).Count } "gantry"
    return (New-CycleSuccess $msg)
}

# Clears the board surface's touch points. The tip deltas, packages and reject station are kept.
function Invoke-BoardClear {
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $n = @($cs.data.board.points).Count
    $cs.data.board.points = @()
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Board surface cleared: " + $n + " touch points removed"
    Write-Journal "config.changed" $msg @{ what = "board_clear"; section = "cycle"; file = "cycle.json"; removed = $n } "gantry"
    return (New-CycleSuccess $msg)
}

# Sets nozzle n's tip delta, from bottom focus (C6's focus depths, both nozzles measured) or from a touch (the latest pair of
# board touches of nozzle n and the reference nozzle at the same spot). The reference nozzle's tip is zero by definition. A tip moves
# every depth computed for that nozzle, so it is a commanded-depth input; it moves nothing itself. ⚠ Residuals, restated: the
# E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
# drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Invoke-TipSet([string]$nozText, [string]$source) {
    $nz = Read-CycleInteger $nozText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { return (New-CycleProblem $nz.why "nozzle_id") }
    $noz = [int]$nz.value
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $ref = [int]$cs.data.ref_nozzle
    if ($noz -eq $ref) { return (New-CycleProblem ("nozzle " + $noz + " is the reference nozzle, so its tip is the zero") "tip_is_reference") }
    $src = ([string]$source).Trim().ToLowerInvariant()
    $delta = 0.0
    if ($src -eq "bottom_focus") {
        $rd = Read-CalibFile
        if ($rd.problem) { return (New-CycleProblem $rd.problem "calibration_unreadable") }
        if ($null -eq $rd.data) { return (New-CycleProblem "there is no nozzle-calibration.json yet, so there is no bottom-camera focus" "tip_focus_not_measured") }
        if ((Get-CalibFrame $rd.data) -ne "nozzle_1") { return (New-CycleProblem "nozzle-calibration.json is still in the old top-camera frame" "calibration_frame") }
        $a = $rd.data.nozzles."$noz"
        $b = $rd.data.nozzles."$ref"
        foreach ($pair in @(@($a, $noz), @($b, $ref))) {
            $nzr = $pair[0]
            if ($null -eq $nzr -or $nzr.calibrated -ne $true -or -not (Test-FiniteNumber $nzr.focus_z_steps 1e6)) {
                return (New-CycleProblem ("nozzle " + $pair[1] + " has no measured bottom-camera focus (calibrated is not true in nozzle-calibration.json), so its tip cannot be taken from focus") "tip_focus_not_measured")
            }
        }
        $delta = [Math]::Round(([double]$a.focus_z_steps - [double]$b.focus_z_steps) / [double]$headCfg.z_pulses_per_mm, 3)
    } elseif ($src -eq "touch") {
        $pair = Get-TouchPair $cs.data $noz
        if ($null -eq $pair) { return (New-CycleProblem ("no board touch of nozzle " + $noz + " and of the reference nozzle " + $ref + " at the same spot (within " + (Format-CycleNum $cycleTouchPairMm) + " mm) - touch the board with both first") "tip_touch_pair_missing") }
        $delta = [Math]::Round([double]$pair.n.depth_mm - [double]$pair.ref.depth_mm, 3)
    } else {
        return (New-CycleProblem ("the tip source must be bottom_focus or touch, not '" + (Limit-CycleText $source) + "'") "tip_source")
    }
    $cs.data.tips[[string]$noz] = [ordered]@{ delta_mm = [double]$delta; source = $src }
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Tip of nozzle " + $noz + " set to " + (Format-CycleNum $delta) + " mm against the reference nozzle " + $ref + " (" + $src + ")"
    Write-Journal "config.changed" $msg @{ what = "tip"; section = "cycle"; file = "cycle.json"; nozzle = $noz; delta_mm = [double]$delta; source = $src } "gantry"
    return (New-CycleSuccess $msg)
}

# Sets a package's measured thickness, in mm, from 0.01 to 5. The thickness is taken off every place depth for that package, so it is
# a commanded-depth input; it moves nothing. ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Invoke-PackageSet([string]$pkgText, [string]$mmText) {
    $pkg = ([string]$pkgText).Trim()
    $why = Test-CyclePackageName $pkg
    if ($why) { return (New-CycleProblem $why "package_unknown") }
    $r = Read-CycleNumber $mmText 0.01 5 "package thickness"
    if (-not $r.ok) { return (New-CycleProblem $r.why "package_value") }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $mm = [Math]::Round($r.value, 3)
    $cs.data.packages[$pkg] = [ordered]@{ thickness_mm = [double]$mm; source = "measured" }
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Package " + $pkg + " thickness set to " + (Format-CycleNum $mm) + " mm (measured)"
    Write-Journal "config.changed" $msg @{ what = "package_thickness"; section = "cycle"; file = "cycle.json"; package = $pkg; thickness_mm = [double]$mm } "gantry"
    return (New-CycleSuccess $msg)
}

# Records the reject station as the TOP-CAMERA point the gantry is at now: the gantry point at which the top camera is over the reject
# bin, in the same frame as a feeder's position (the reject is a point on the board model's top-camera frame, not a nozzle's place).
# It is kept with the datum it was recorded under. The drop depth is kept if one was set, and is set by /api/cycle/reject/drop-depth.
# Refused as a teach is (the Test-GantryReady rule), while a move is judged off target, and outside the soft limits.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. Nothing checks that a bin is under the point.
function Invoke-RejectSetHere {
    $gate = Get-GantryReadyProblem
    if ($null -ne $gate) { return (New-CycleFailure ([string]$gate.text) ([string]$gate.code)) }
    $off = Get-GantryOffTargetRefusal
    if ($null -ne $off) { return (New-CycleFailure ([string]$off.text) ([string]$off.code)) }
    $pos = Get-GantryPositionMm
    if (-not $pos.ok) { return (New-CycleFailure ([string]$pos.text) ([string]$pos.code)) }
    $sl = Get-CycleSoftLimitProblem $pos.x_mm $pos.y_mm
    if ($sl) { return (New-CycleProblem ("the reject station is not recorded: " + $sl) "outside_soft_limits") }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $drop = $null
    if ($null -ne $cs.data.reject) { $drop = $cs.data.reject.drop_depth_mm }
    $cs.data.reject = [ordered]@{
        x_mm = [Math]::Round($pos.x_mm, 3); y_mm = [Math]::Round($pos.y_mm, 3); drop_depth_mm = $drop
        datum_id = [string]$machineState.datum_id; datum_source = [string]$machineState.datum_source
        at = (Get-Date).ToUniversalTime().ToString("o")
    }
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Reject station set at X " + (Format-CycleNum $cs.data.reject.x_mm) + ", Y " + (Format-CycleNum $cs.data.reject.y_mm) + " mm"
    if ($null -eq $drop) { $msg += " - its drop depth is not set yet" }
    Write-Journal "config.changed" $msg @{ what = "reject_station"; section = "cycle"; file = "cycle.json"; x_mm = $cs.data.reject.x_mm; y_mm = $cs.data.reject.y_mm; datum_id = $cs.data.reject.datum_id } "gantry"
    return (New-CycleSuccess $msg)
}

# Sets the reject station's drop depth, in mm below home, from 0.01 to z_max_down_mm. Refused until the station is recorded.
function Invoke-RejectDropDepth([string]$mmText) {
    $zmax = [double]$headCfg.z_max_down_mm
    $r = Read-CycleNumber $mmText 0.01 $zmax "drop depth"
    if (-not $r.ok) { return (New-CycleProblem $r.why "drop_depth") }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    if ($null -eq $cs.data.reject) { return (New-CycleProblem "there is no reject station yet - record it first" "reject_station_missing") }
    $mm = [Math]::Round($r.value, 3)
    $cs.data.reject.drop_depth_mm = [double]$mm
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Reject drop depth set to " + (Format-CycleNum $mm) + " mm"
    Write-Journal "config.changed" $msg @{ what = "reject_drop_depth"; section = "cycle"; file = "cycle.json"; drop_depth_mm = [double]$mm } "gantry"
    return (New-CycleSuccess $msg)
}

# The Z timing model from a measurement (hamed's decision, as step 13 says): base ms and ms per mm, source 'measured'. Written to
# cycle.json, and then used by Move-NozzleZ's busy windows and the travel allowance from the next Z move on. ⚠ This changes the
# model every Z move's busy window is computed from, so a too-small figure lets a nozzle be counted as up sooner than it is.
# It is the operator's figure, not one this server measured. The head board acknowledges nothing, so the timing is a belief.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Nothing checks the
# figure against the step-13 measurement that produced it.
function Invoke-ZTimingSet([string]$baseText, [string]$msText) {
    $b = Read-CycleNumber $baseText 0 5000 "base_ms"
    if (-not $b.ok) { return (New-CycleProblem $b.why "z_timing_value") }
    $m = Read-CycleNumber $msText 1 1000 "ms_per_mm"
    if (-not $m.ok) { return (New-CycleProblem $m.why "z_timing_value") }
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $base = [Math]::Round($b.value, 3)
    $per = [Math]::Round($m.value, 3)
    $cs.data.z_timing = [ordered]@{ base_ms = [double]$base; ms_per_mm = [double]$per; source = "measured" }
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $zTimingCfg.base_ms = [double]$base
    $zTimingCfg.ms_per_mm = [double]$per
    $zTimingCfg.source = "measured"
    $msg = "Z timing model set from a measurement: " + (Format-CycleNum $base) + " ms + " + (Format-CycleNum $per) + " ms per mm (measured)"
    Write-Journal "config.changed" $msg @{ what = "z_timing_model"; section = "cycle"; file = "cycle.json"; base_ms = [double]$base; ms_per_mm = [double]$per; source = "measured" } "head"
    return (New-CycleSuccess $msg)
}

# The cycle's settings the page sends: blow time, dwell, hover, place press, pick bite and the console flag. Each is optional and
# checked before anything is written. Blow cannot be switched on: its polarity is unproven (docs/CYCLE-DATA.md). The hover, press and
# bite are depths the executor will command, and nothing here moves a lift. ⚠ Residuals, restated: the E-stop is single-channel and
# needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking
# (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is
# unproven.
function Invoke-CycleSet($values) {
    $parsed = [ordered]@{}
    $changed = @()
    $cs = Get-CycleFileState
    if ($cs.problem) { return (New-CycleProblem $cs.problem "cycle_file") }
    $fields = @(
        @('blow_enabled', 'bool'), @('blow_ms', 'integer', 0, 2000), @('dwell_pick_ms', 'integer', 0, 5000), @('dwell_place_ms', 'integer', 0, 5000),
        @('hover_mm', 'number', 0, 42), @('place_press_mm', 'number', 0, 5), @('pick_bite_mm', 'number', 0, 5), @('console_presence_pause', 'bool')
    )
    foreach ($f in $fields) {
        $k = [string]$f[0]
        if (-not (Test-CycleHas $values $k)) { continue }
        $t = [string](Get-CycleValue $values $k)
        if ($t.Trim() -eq "") { continue }
        if ($f[1] -eq 'bool') {
            $r = Read-CycleBool $t $k
            if (-not $r.ok) { return (New-CycleProblem $r.why "cycle_value") }
            $parsed[$k] = [bool]$r.value
        } elseif ($f[1] -eq 'integer') {
            $r = Read-CycleInteger $t ([double]$f[2]) ([double]$f[3]) $k
            if (-not $r.ok) { return (New-CycleProblem $r.why "cycle_value") }
            $parsed[$k] = [int]$r.value
        } else {
            $r = Read-CycleNumber $t ([double]$f[2]) ([double]$f[3]) $k
            if (-not $r.ok) { return (New-CycleProblem $r.why "cycle_value") }
            $parsed[$k] = [Math]::Round($r.value, 3)
        }
    }
    if ($parsed.Count -eq 0) { return (New-CycleProblem "nothing to set - give a blow time, a dwell, a hover, a press, a bite or the console flag" "request_empty") }
    if ($parsed.Contains('blow_enabled') -and $parsed['blow_enabled']) {
        return (New-CycleProblem "blow cannot be switched on - the blow valve's polarity is unproven (use Purge)" "blow_polarity_unproven")
    }
    if ($parsed.Contains('blow_ms')) { $cs.data.blow.ms = [int]$parsed['blow_ms']; $cs.data.blow.source = "operator"; $changed += "blow_ms" }
    if ($parsed.Contains('blow_enabled')) { $cs.data.blow.enabled = $false; $changed += "blow_enabled" }
    if ($parsed.Contains('dwell_pick_ms')) { $cs.data.dwell.pick_ms = [int]$parsed['dwell_pick_ms']; $cs.data.dwell.source = "operator"; $changed += "dwell_pick_ms" }
    if ($parsed.Contains('dwell_place_ms')) { $cs.data.dwell.place_ms = [int]$parsed['dwell_place_ms']; $cs.data.dwell.source = "operator"; $changed += "dwell_place_ms" }
    if ($parsed.Contains('hover_mm')) { $cs.data.hover_mm.mm = [double]$parsed['hover_mm']; $cs.data.hover_mm.source = "operator"; $changed += "hover_mm" }
    if ($parsed.Contains('place_press_mm')) { $cs.data.place_press_mm.mm = [double]$parsed['place_press_mm']; $cs.data.place_press_mm.source = "operator"; $changed += "place_press_mm" }
    if ($parsed.Contains('pick_bite_mm')) { $cs.data.pick_bite_mm.mm = [double]$parsed['pick_bite_mm']; $cs.data.pick_bite_mm.source = "operator"; $changed += "pick_bite_mm" }
    if ($parsed.Contains('console_presence_pause')) { $cs.data.console_presence_pause = [bool]$parsed['console_presence_pause']; $changed += "console_presence_pause" }
    $rb = Get-ReadBackProblem "cycle.json" $cs.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $cycleFile $cs.data
    if ($why) { return (New-CycleProblem $why "cycle_write") }
    $msg = "Cycle settings changed: " + ($changed -join ", ")
    Write-Journal "config.changed" $msg @{ what = "cycle_settings"; section = "cycle"; file = "cycle.json"; changed = $changed } "gantry"
    return (New-CycleSuccess $msg)
}

# --- what the pages read -------------------------------------------------------------------------------------------------

# The feeders the file holds, and the state of the file.
function Get-FeedersView {
    $st = Get-FeedersFileState
    $list = [ordered]@{}
    if ($st.problem -eq "") { foreach ($k in $st.data.feeders.Keys) { $list[$k] = $st.data.feeders[$k] } }
    return [ordered]@{ feeder_count = $cycleFeederCount; file = "feeders.json"; exists = $st.exists; problem = $st.problem; feeders = $list }
}

# The park position: the code's default, the PC's machine-state.json value read at load (when it had one), and the value in use.
# They are shown side by side and nothing here decides between them: the file's value is the one in use, as it always was.
function Get-ParkReport {
    $codeDef = [ordered]@{ x_mm = [double]$parkCodeDefault.x_mm; y_mm = [double]$parkCodeDefault.y_mm }
    $fromFile = $null
    if ($null -ne $parkFileValue) { $fromFile = [ordered]@{ x_mm = [double]$parkFileValue.x_mm; y_mm = [double]$parkFileValue.y_mm } }
    $disagrees = $false
    if ($null -ne $fromFile) { $disagrees = ($fromFile.x_mm -ne $codeDef.x_mm -or $fromFile.y_mm -ne $codeDef.y_mm) }
    $note = "The park position in use is " + (Format-CycleNum $gantryCfg.park_x_mm) + ", " + (Format-CycleNum $gantryCfg.park_y_mm) + " mm, read from " + $(if ($null -ne $fromFile) { "machine-state.json" } else { "the code default" }) + " at start-up."
    if ($disagrees) { $note += " The code default (" + (Format-CycleNum $codeDef.x_mm) + ", " + (Format-CycleNum $codeDef.y_mm) + " mm) disagrees with it. Shown, not resolved: the owner decides which one stands." }
    return [ordered]@{ code_default = $codeDef; machine_state_json = $fromFile; in_use = [ordered]@{ x_mm = [double]$gantryCfg.park_x_mm; y_mm = [double]$gantryCfg.park_y_mm }; disagrees = $disagrees; note = $note }
}

# The cycle data as the page reads it: cycle.json, the feeders, the datum, the Z timing in use and the park report.
function Get-CycleView {
    $cs = Get-CycleFileState
    $fv = Get-FeedersView
    $boardCount = @($cs.data.board.points).Count
    $plane = @{ problem = ""; used = 0; untipped = 0; datum_mismatch = 0 }
    if ($boardCount -gt 0) { $p = Get-BoardPlane $cs.data ([string]$machineState.datum_id) ([string]$machineState.datum_source); $plane = @{ problem = $p.problem; used = $p.used; untipped = $p.untipped; datum_mismatch = $p.datum_mismatch; why = $p.why } }
    return [ordered]@{
        file = "cycle.json"; exists = $cs.exists; problem = $cs.problem; cycle = $cs.data
        board = [ordered]@{ points = $boardCount; surface = $plane }
        feeders = $fv
        datum_id = [string]$machineState.datum_id; datum_source = [string]$machineState.datum_source
        datum_event_id = [string]$machineState.datum_event_id; datum_stable = [bool]$machineState.datum_stable
        z_timing_in_use = [ordered]@{ base_ms = [double]$zTimingCfg.base_ms; ms_per_mm = [double]$zTimingCfg.ms_per_mm; source = [string]$zTimingCfg.source }
        z_max_down_mm = [double]$headCfg.z_max_down_mm; z_pulses_per_mm = [double]$headCfg.z_pulses_per_mm; nozzle_count = [int]$headCfg.nozzle_count
        park = (Get-ParkReport)
        load_problems = [ordered]@{ cycle = [string]$script:cycleLoadProblem; feeders = [string]$script:feedersLoadProblem; machine_state = [string]$script:machineStateLoadProblem; machine_state_kept = [bool]$script:machineStateKeepOk }
    }
}

# The answer to a cycle route that wrote: the cycle view, with the message the change made.
function Get-CycleAnswer([string]$message) {
    $v = Get-CycleView
    $v.success = $true
    $v.message = $message
    return $v
}

# A route's query string as a hashtable of its names and texts: the fields Invoke-FeederSet and Invoke-CycleSet read. The
# request's NameValueCollection is not a dictionary the Test-CycleHas reader understands, so it is copied here.
function Get-CycleQueryValues($qs) {
    $h = @{}
    if ($null -eq $qs) { return $h }
    foreach ($k in @($qs.AllKeys)) { if ($null -ne $k) { $h[[string]$k] = [string]$qs[$k] } }
    return $h
}

# Start-up: cycle.json is read once, and its Z timing model is the one Move-NozzleZ uses (step 13 says so). A file that cannot be
# read leaves the built-in model (assumed) in use, says so in the journal, and is not written over. The feeders file is read by
# each route that needs it, and its start-up state is recorded the same way.
$script:cycleLoadProblem = ""
$script:feedersLoadProblem = ""
$cycleAtStart = Get-CycleFileState
if ($cycleAtStart.problem -ne "") {
    $script:cycleLoadProblem = [string]$cycleAtStart.problem
    Write-Journal "config.file_unreadable" ("cycle.json: " + $cycleAtStart.problem + ". The Z timing model is the built-in one (assumed).") @{ file = "cycle.json"; load = $cycleAtStart.problem }
} else {
    $zTimingCfg.base_ms = [double]$cycleAtStart.data.z_timing.base_ms
    $zTimingCfg.ms_per_mm = [double]$cycleAtStart.data.z_timing.ms_per_mm
    $zTimingCfg.source = [string]$cycleAtStart.data.z_timing.source
}
$feedersAtStart = Get-FeedersFileState
if ($feedersAtStart.problem -ne "") {
    $script:feedersLoadProblem = [string]$feedersAtStart.problem
    Write-Journal "config.file_unreadable" ("feeders.json: " + $feedersAtStart.problem + ". No feeder is used until the file is readable.") @{ file = "feeders.json"; load = $feedersAtStart.problem }
}

# Shared Live Machine State
# The signature text of the home-switch frame the datum in force names (Get-HomeFrameSignature), $null for any other datum. Memory only.
$script:datumSignature = $null
$machineState = [hashtable]::Synchronized(@{
    armed = $false
    armed_by = ""
    datum_set = $false
    datum_source = $null
    # Which FRAME the current gantry coordinates belong to (datum_id), and when this datum was taken (UTC). A position stored in
    # feeders.json, cycle.json or a calibration carries datum_id (and datum_source), and Test-DatumSameFrame decides whether
    # a stored point is in the frame in force. P1 (2026-11-11): a datum from the HOME SWITCHES has a STABLE id, a signature of
    # what places the counter's zero (New-DatumIdentity), so a Reset lands in the SAME frame and a point taught before it keeps
    # its meaning; every other source (mark, corner_manual) is new at every Set-Datum. Nothing refuses on it.
    datum_id = $null
    # What is new at EVERY Set-Datum, a Reset included: one id per datum EVENT. Memory only (and the datum.set journal event).
    # A session that must notice that the machine was re-homed under it (the bottom-camera sessions) compares this one.
    datum_event_id = $null
    # True when datum_id is the stable signature of the home-switch frame (datum_source switch_home), false for a one-off id.
    datum_stable = $false
    datum_at = $null
    moving = $false
    # "armed" = the operator authorised motion (head, feeders, conveyor). The gantry drives are
    # a separate, stricter state: ZMC connected and Y2 direction verified.
    gantry_enabled = $false
    y2_locked = $false
    gantry_cfg = $gantryCfg
    homing_cfg = $homingCfg
    homing_blockers = @()
    # ⚠⚠ Must be in the LIVE state. It used to be written only into machine-state.json, so
    # /api/status never carried it, the page read it as false forever, and the Reset button
    # stayed disabled even after both sensors had been confirmed - the automatic path could
    # never have turned on. Refreshed with the blockers in Sync-Hardware-State.
    switch_home_available = $false
    # True while a homing cycle runs; the page shows it and only STOP is served meanwhile.
    homing_active = $false
    gantry_board_init = $false
    following_error_mm = @{}
    racking_mm = $null
    lock_note = ""
    nozzle_count = $headCfg.nozzle_count
    z_cfg = $headCfg
    motion_cfg = $motionCfg
    motion_levels = $motionLevels
    motion_limits = $motionLimits
    # False until a head reset (101w) or the operator's Z zero in this session: before that,
    # Z positions are unknown.
    z_homed = $false
    z_unhomed = @()
    # Lets an open UI page notice that the server restarted and reload itself.
    server_started = (Get-Date).ToString("o")
    x = 0.0
    y = 0.0
    board_x = 0.0
    board_y = 0.0
    telemetry_frames = 0
    telemetry_age_ms = -1
    last = "Ready - DISARMED (drives not enabled, no datum set)"
    z_pulses = 0
    z_zeroed = @()
    words = @()
    reset_ok_ms = 0
    # UDP boards send no acknowledgement this server reads, so their link state is unknown.
    link_up = @(
        @{ board = "Gantry board (Feeders + Conveyor + Pump)"; ip = $GantryIp; port = 1000; status = "Unknown (UDP, unacknowledged)" },
        @{ board = "Head board (12-Z + 12-R + 24-Valves)"; ip = $HeadIp; port = 2000; status = "Unknown (UDP, unacknowledged)" },
        @{ board = "ZMC (Axis 0 X + Axis 1/2 Y1/Y2)"; ip = $ZmcIp; port = 0; status = $(if ($controllerConnected) { "Connected" } else { "Not connected" }) }
    )
    limits = $cal
    pump = $false
    clamp = $false
    valves = @{}
    rotations = @{}
    # R steps commanded per nozzle since this server started (integer, cumulative). R has no
    # home and reports nothing back, so this count - not the rounded angle - is what a
    # measured R angle is referred to. ⚠ What was SENT, not what the board did.
    r_steps = @{}
    z_heights = @{}
    # Plan step 13: the belief about each nozzle's Z, per nozzle as z_<n> = {cmd_steps, cmd_ms, busy_until_ms,
    # from_steps, source 'commanded', left, superseded}: what was COMMANDED and when, never a head report. left says
    # whether the move's frame left this PC; a move that did not leave holds its nozzle at from_steps until the operator's
    # zero or a head reset that homed it supersedes that (Set-NozzleZBeliefSuperseded). gantry travel
    # counted since a nozzle went below clear (Add-GantryTravelSinceClear); z_belief is the status label
    # (Get-ZBeliefStatus) and z_timing_last the last /api/head/z-timing result. None is written to a file.
    z_state = @{}
    gantry_travel_since_clear_mm = 0.0
    z_belief = $null
    z_timing_last = $null
    # Plan step 18: the run executor's status block (Get-RunStatus: {uid, mode, state, why, total, done, current, beliefs, warnings,
    # ms_per_part, ...}), copied here by Update-RunBlock and refreshed by the status answer. $null when there has been no run. Never
    # written to a file; run-state.json is the checkpoint.
    run = $null
    lights = @{ upper = $false; lower = $false }
    # Plan step 8: the listener on UDP 6666 and what each board last said, filled at every pass of
    # the main loop by Update-BoardReports. What a board SAID, never proof that anything moved.
    boards = $null
    # Plan step 9: the snapshot /api/status answers from (ms since the last full Sync-Hardware-State;
    # -1 before the first), and the board facts Update-BoardLiveness keeps. head_needs_reset refuses
    # head motion (head_rebooted), and gantry_board_restarted refuses the gantry board's feeders, pump
    # on, conveyor, clamp and rail (gantry_board_restarted), each until its own init succeeds.
    # gantry_stream_silent is a page chip only. board_alerts lists the chips, by code.
    snapshot_age_ms = -1
    head_needs_reset = $false
    head_restarted_at = $null
    gantry_board_restarted = $false
    gantry_restarted_at = $null
    gantry_stream_silent = $false
    gantry_stream_age_ms = $null
    board_alerts = @()
})

# Initialize nozzle states
for ($i = 1; $i -le $headCfg.nozzle_count; $i++) {
    $machineState.valves["v_$i"] = $false       # Vacuum (Bank A)
    $machineState.valves["b_$i"] = $false       # Blow-off (Bank B)
    $machineState.rotations["r_$i"] = 0.0       # Angle deg
    $machineState.r_steps["r_$i"] = 0           # Steps sent, cumulative
    $machineState.z_heights["z_$i"] = 0         # Steps
}

# Production counters: route tests and real production are kept apart (/api/production/*).
# "since" is written as plain text, not ISO 8601, so neither PowerShell edition turns it into a
# DateTime on the way back in.
function New-ProductionCounters {
    return @{
        route_test = @{ boards = 0; panels = 0; placements = 0 }
        production = @{ boards = 0; panels = 0; placements = 0 }
        since = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm 'UTC'")
    }
}
function Get-ProductionCounters {
    $c = New-ProductionCounters
    if (Test-Path $prodCountFile) {
        try {
            $d = Get-Content $prodCountFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @("route_test", "production")) {
                if ($d.$k) { foreach ($f in @("boards", "panels", "placements")) { $c[$k][$f] = [int]$d.$k.$f } }
            }
            if ($d.since) { $c.since = [string]$d.since }
        } catch {}
    }
    return $c
}

# Appends ONE finished run to production-log.jsonl and adds it to the counters (plan step 21: the one writer). The route
# /api/production/record calls it with the record the page built (a parsed JSON object), and the cycle executor calls it with its own
# record when a run completes (cycle.ps1: Write-RunProductionRecord). kind 'production' is real production and anything else is a route test
# (an air run, a pick-to-reject run, the page's camera runner): a record that says anything but 'production' is never counted as production,
# so the board counter never counts a board that was not placed. The file format is unchanged: one compact JSON line per record. Returns
# @{ ok; error; counters }; a record with no boards or no placements, and a file that cannot be written, answer ok = $false with the reason
# and change no counter. Tolerates unset file paths (a test of another part of the server): it then writes nothing and says so.
# Touches only production-log.jsonl and production-counters.json. Sends nothing.
function Add-ProductionRecord($rec) {
    $res = @{ ok = $false; error = ""; counters = $null }
    try {
        if ($null -eq $rec) { $res.error = "Production record is empty"; return $res }
        $kind = "route_test"
        if ([string]$rec.kind -eq "production") { $kind = "production" }
        $boards = 0; $placements = 0
        try { $boards = [int]$rec.boards; $placements = [int]$rec.placements } catch { $boards = 0; $placements = 0 }
        if ($boards -lt 1 -or $placements -lt 1) { $res.error = "Production record has no boards or placements"; return $res }
        if ([string]$prodLogFile -eq "" -or [string]$prodCountFile -eq "") { $res.error = "No production log file is set"; return $res }
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($prodLogFile, ($rec | ConvertTo-Json -Compress -Depth 6) + "`n", $utf8)
        $c = Get-ProductionCounters
        $c[$kind].boards += $boards
        $c[$kind].panels += 1
        $c[$kind].placements += $placements
        [System.IO.File]::WriteAllText($prodCountFile, ($c | ConvertTo-Json -Depth 4), $utf8)
        $res.ok = $true
        $res.counters = $c
        return $res
    } catch {
        $res.error = "Production record was not written: " + (($_.Exception.Message -replace '\s+', ' ').Trim())
        return $res
    }
}

# ---- Production-cycle plan step 13: Z as a labelled belief, and the command-trust holes closed ------------------
# A nozzle's height is what this server COMMANDED. The head board's z,<pulses>,s reports arrive on their own
# schedule and are not read back into the belief. Each Z move also records when it was sent and how long it is
# believed to take (busy_until_ms = now + base_ms + ms_per_mm x |mm|, $zTimingCfg). A nozzle still inside that
# window counts as down: a Z-up that starts below clear is not finished when its frame has left. Before this step
# the travel check trusted the height at the instant of the check, so a Z-up followed at once by a gantry move
# was let through.
#
# Believed down, for one nozzle at time $now: commanded more than z_travel_clear_mm down, OR held unconfirmed (a move whose
# frame did not leave this PC, and no superseding zero or head reset since: Set-NozzleZBelief), OR inside the busy window of
# a move that started below clear (from_steps null, an unknown start, counts as below clear). Pure reads.
#
# A move whose frame did not leave is a belief that cannot be confirmed, so it holds the nozzle at the height it was at before
# that move, for as long as nothing supersedes it. It is not a time window: a timed window would let the gantry move again while
# the nozzle may still be down. A later move that LEAVES this PC does not lift the hold, because it starts from a height that
# the unsent move may have left wrong: the earliest unconfirmed height is kept (held_from_steps). Review of 2026-10-21 found the
# first version of this step replaced the record on any later move, so an unsent Z up from 33 mm and a sent 1 mm Z down read
# as 1 mm, up, with the nozzle still at 33 mm. Only the operator's zero (Set-NozzleZBeliefSuperseded) or a head reset that homes
# the nozzle (Invoke-HeadInit) supersedes the hold.
#
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring
# (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and
# the effect of 106r on a Z lift is unproven. A nozzle whose height is unknown (not homed) is believed up here, as
# before this step: that is an open decision, not a closed hole (docs/SAFETY-RESIDUALS.md, 2026-10-21, step 13).
function Test-NozzleBelievedDown([int]$noz, [double]$now) {
    $lim = [int][Math]::Round($motionCfg.z_travel_clear_mm * $headCfg.z_pulses_per_mm)
    if ([int]$machineState.z_heights["z_$noz"] -gt $lim) { return $true }
    if ($null -eq $machineState.z_state) { return $false }
    $zs = $machineState.z_state["z_$noz"]
    if ($null -eq $zs) { return $false }
    if ([bool]$zs.unconfirmed -and -not [bool]$zs.superseded) { return ($null -eq $zs.held_from_steps -or [int]$zs.held_from_steps -gt $lim) }
    if ($null -eq $zs.busy_until_ms) { return $false }
    if ($now -ge [double]$zs.busy_until_ms) { return $false }
    return ($null -eq $zs.from_steps -or [int]$zs.from_steps -gt $lim)
}

# Whether any nozzle is believed down at $now (Test-NozzleBelievedDown). Pure.
function Test-AnyNozzleBelievedDown([double]$now) {
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
        if (Test-NozzleBelievedDown $n $now) { return $true }
    }
    return $false
}

# The nozzles believed down at $now, as the texts the refusals name: "3 (33 mm)" when commanded below clear, "3 (moving, 0 mm)"
# when only its busy window holds it down, and "3 (raise not sent, last height 33 mm)" when an unconfirmed move holds it (the
# height shown is the earliest one before such a move, which the nozzle may still be at; a sent move after it does not change
# that). Pure.
function Get-BelievedDownNozzles([double]$now) {
    $lim = [int][Math]::Round($motionCfg.z_travel_clear_mm * $headCfg.z_pulses_per_mm)
    $out = New-Object System.Collections.ArrayList
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
        if (-not (Test-NozzleBelievedDown $n $now)) { continue }
        $h = [int]$machineState.z_heights["z_$n"]
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        $mmText = [string][Math]::Round($h / $headCfg.z_pulses_per_mm, 1)
        if ($h -gt $lim) { [void]$out.Add("$n (" + $mmText + " mm)") }
        elseif ($null -ne $zs -and [bool]$zs.unconfirmed -and -not [bool]$zs.superseded) {
            $lastText = "unknown height"
            if ($null -ne $zs.held_from_steps) { $lastText = [string][Math]::Round([int]$zs.held_from_steps / $headCfg.z_pulses_per_mm, 1) + " mm" }
            [void]$out.Add("$n (raise not sent, last height " + $lastText + ")")
        }
        else { [void]$out.Add("$n (moving, " + $mmText + " mm)") }
    }
    return @($out.ToArray())
}

# The gantry travel counted since any nozzle went below clear. It starts again at 0 when every nozzle is believed up:
# called before a Z move that may take a nozzle down, and by the status answer, so it never counts a previous episode.
function Reset-GantryTravelIfClear([double]$now) {
    if (-not (Test-AnyNozzleBelievedDown $now)) { $machineState.gantry_travel_since_clear_mm = 0.0 }
}

# A gantry move that has been sent (or is about to be) while a nozzle is believed down adds its length, so the
# travel_jog_mm allowance is a total since the nozzle went down, not a per-move figure. Nothing is counted while
# every nozzle is believed up. The callers add the move they are sending, after their own checks and before the MOVE.
function Add-GantryTravelSinceClear([double]$mm) {
    $now = [double](Get-MonoMs)
    if (-not (Test-AnyNozzleBelievedDown $now)) { return }
    $machineState.gantry_travel_since_clear_mm = [double]$machineState.gantry_travel_since_clear_mm + [Math]::Abs($mm)
}

# The length of a gantry move in mm, from its two axis distances in mm: the straight line between its two positions. That is the
# least travel between them, and the travel counted against the allowance is this Euclidean length. It was max(|dx|, |dy|)
# before plan step 13's review: a 2 mm diagonal (2.83 mm of straight line) counted as 2 mm. It is a LOWER BOUND, not the path:
# Start-GantryMoveTo issues the X and Y MOVEs separately, on their own profiles, and does not interpolate them, so the nozzle's
# path can be longer (docs/SAFETY-RESIDUALS.md, 2026-10-21, step 13). Pure arithmetic.
function Get-GantryMoveLengthMm([double]$dxMm, [double]$dyMm) {
    return [Math]::Sqrt($dxMm * $dxMm + $dyMm * $dyMm)
}

# Why a gantry move of $moveMm may not run now, or "" when it may: a nozzle believed down would be dragged through
# whatever is under it (a feeder, the board). A move that keeps the travel counted since a nozzle went down within
# travel_jog_mm is allowed, for centring a nozzle that is down on purpose; step 13 makes that allowance a total,
# where it was per move (a series of 2 mm jogs dragged a nozzle any distance). The texts keep their step-12 words:
# the page and the journal match "Nozzle down: ... - raise it".
# ⚠ It knows only what was COMMANDED and its busy windows: the head board reports no height, and a stalled Z stepper
# that did not come up is recorded as up. Residuals as at Test-NozzleBelievedDown.
function Get-NozzleTravelProblem([double]$moveMm) {
    $now = [double](Get-MonoMs)
    $down = @(Get-BelievedDownNozzles $now)
    if ($down.Count -eq 0) { return "" }
    $used = [double]$machineState.gantry_travel_since_clear_mm
    $jog = [double]$motionCfg.travel_jog_mm
    if (($used + [Math]::Abs($moveMm)) -le ($jog + 0.000001)) { return "" }
    $text = "Nozzle down: " + ($down -join ", ") + " - raise it before moving the gantry more than " + $motionCfg.travel_jog_mm + " mm"
    if ($used -gt 0) { $text += " in total (" + [Math]::Round($used, 2) + " mm already moved since then)" }
    return $text
}

# Records the Z move Move-NozzleZ has just commanded: the commanded height, when it was sent, and the busy window it
# is believed to hold. The window is set whether or not the frame left this PC, because z_heights is set in that case
# too (the open decision at Move-NozzleZ): the travel check then errs on the side of refusing. left says whether the
# frame left, for the timing measurement. A frame that did not leave makes an unconfirmed hold (unconfirmed, held_from_steps): the
# nozzle is held at the height it was at before that move (Test-NozzleBelievedDown) until the operator's zero or a head reset
# supersedes it. A later move that leaves does not lift the hold: it keeps the earliest unconfirmed height (review of 2026-10-21;
# the first version replaced the record and released the nozzle). ⚠ Residuals, unchanged (see Test-NozzleBelievedDown).
function Set-NozzleZBelief([int]$noz, [int]$steps, [int]$fromSteps, [bool]$fromKnown, [int]$newSteps, [bool]$left) {
    $now = [double](Get-MonoMs)
    $mm = [Math]::Abs($steps) / [double]$headCfg.z_pulses_per_mm
    $dur = 0.0
    if ($null -ne $zTimingCfg) { $dur = [double]$zTimingCfg.base_ms + [double]$zTimingCfg.ms_per_mm * $mm }
    $from = $null
    if ($fromKnown) { $from = $fromSteps }
    if ($null -eq $machineState.z_state) { $machineState.z_state = @{} }
    $prev = $machineState.z_state["z_$noz"]
    $held = [bool]($null -ne $prev -and [bool]$prev.unconfirmed -and -not [bool]$prev.superseded)
    $unconfirmed = [bool]($held -or -not $left)
    $holdFrom = $from
    if ($held) { $holdFrom = $prev.held_from_steps }
    $machineState.z_state["z_$noz"] = @{ cmd_steps = $newSteps; cmd_ms = $now; busy_until_ms = ($now + $dur); from_steps = $from; source = 'commanded'; left = $left; unconfirmed = $unconfirmed; held_from_steps = $holdFrom; superseded = $false }
}

# The operator's zero (/api/head/z-zero-here) and a head reset that homed a nozzle (Invoke-HeadInit) say where the nozzle is:
# the top stop. They supersede the hold an unsent move put on that nozzle (Test-NozzleBelievedDown). The busy window of that
# move is kept, so nothing is shortened: a timed hold is the timing model's, and only the unconfirmed hold is the operator's
# or the home sensor's to lift. Null-safe; sends nothing.
function Set-NozzleZBeliefSuperseded([int]$noz) {
    if ($null -eq $machineState.z_state) { return }
    $zs = $machineState.z_state["z_$noz"]
    if ($null -ne $zs) { $zs.superseded = $true }
}

# The Z-down gate (plan step 13): a Z DOWN is refused while the gantry is moving, because the nozzle would go down
# into a board that is still travelling, and while a feeder stroke has frames still queued (the planner's overlap rule,
# smt-planner/src/overlap.rs, is symmetric: no nozzle may enter a feeder while it is being pulsed). A Z UP is never
# refused by these rules. Null when the move may go on. A refusal sends nothing. Test-AxesIdle reads the ZMC; a machine
# with no ZMC connection cannot read the gantry, so it refuses too.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing;
# the effect of 106r on a Z lift is unproven. Open: a conveyor, clamp or rail command still moving the board is not
# seen here (no completion is reported; docs/SAFETY-RESIDUALS.md, 2026-10-21, step 13).
function Get-NozzleZDownRefusal([int]$steps) {
    if ($steps -le 0) { return $null }
    if (-not $controllerConnected) { return (New-ActuatorRefusal "ZMC not connected - Z down waits until the gantry's state can be read. Nothing was sent." "z_down_no_gantry_state") }
    if (-not (Test-AxesIdle)) { return (New-ActuatorRefusal "Gantry moving - Z down waits for it to stop. Nothing was sent." "z_down_gantry_moving") }
    $feederBusy = $false
    if ($null -ne $feederSync -and $null -ne $feederSync.queue) {
        [System.Threading.Monitor]::Enter($feederSync.queue.SyncRoot)
        try { $feederBusy = ($feederSync.queue.Count -gt 0) } finally { [System.Threading.Monitor]::Exit($feederSync.queue.SyncRoot) }
    }
    if ($feederBusy) { return (New-ActuatorRefusal "Feeder stroke still running - Z down waits until it has finished. Nothing was sent." "z_down_feeder_stroke") }
    return $null
}

# The gate of every Z move (plan step 13, review of 2026-10-21): the STOP gate first, in BOTH directions, as step 12's
# actuator rule has it (Get-StopRefusal: a STOP the second door accepted and not yet carried out, or a machine halted by a
# STOP until ARM), then the Z-down gate for a move down. Null for a zero move (nothing to send). A refusal sends nothing.
# A Z UP is refused under a STOP, which is a decision (docs/SAFETY-RESIDUALS.md, 2026-10-21, step 13): the operator arms
# again before a nozzle is raised after a STOP. The STOP's own frames are unchanged.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of
# 106r on a Z lift is unproven, and a lift already moving when a STOP comes is not stopped by this gate (only its next move is refused).
function Get-NozzleZMoveRefusal([int]$steps) {
    if ($steps -eq 0) { return $null }
    $sr = Get-StopRefusal
    if ($null -ne $sr) { return $sr }
    return (Get-NozzleZDownRefusal $steps)
}

# The feeders', conveyor's, clamp's and rail's gate (plan step 13): none of them moves while a nozzle is believed
# down, because a feeder, the board or the rail can take the nozzle with it. Null when none is down. A refusal sends nothing.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing;
# the effect of 106r on a Z lift is unproven.
function Get-NozzleDownBoardRefusal {
    $down = @(Get-BelievedDownNozzles ([double](Get-MonoMs)))
    if ($down.Count -eq 0) { return $null }
    return (New-ActuatorRefusal ("Nozzle down: " + ($down -join ", ") + " - the feeders, the conveyor, the clamp and the rail wait until every nozzle is raised. Nothing was sent.") "nozzle_down_board")
}

# The Z belief for the status answer (plan step 13): the label the page shows, and each nozzle's commanded height,
# busy time left and whether it is believed down. The label carries the timing model's source, so it reads
# 'timed belief (assumed)' until hamed sets a measured value. Reads only. Also resets the travel count when every
# nozzle is believed up.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing,
# so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Get-ZBeliefStatus {
    $now = [double](Get-MonoMs)
    Reset-GantryTravelIfClear $now
    $src = 'unknown'
    if ($null -ne $zTimingCfg -and $zTimingCfg.source) { $src = [string]$zTimingCfg.source }
    $rows = New-Object System.Collections.ArrayList
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
        $left = 0
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        if ($null -ne $zs -and $null -ne $zs.busy_until_ms -and $now -lt [double]$zs.busy_until_ms) { $left = [int][Math]::Ceiling([double]$zs.busy_until_ms - $now) }
        # frame_left: the last Z move's frame left this PC (false when none was recorded, or it did not leave). held: an unconfirmed
        # move (one whose frame did not leave, since the last superseding zero or head reset) still holds this nozzle
        # (Test-NozzleBelievedDown). A later move that leaves does not clear it.
        $frameLeft = [bool]($null -ne $zs -and [bool]$zs.left)
        $held = [bool]($null -ne $zs -and [bool]$zs.unconfirmed -and -not [bool]$zs.superseded)
        [void]$rows.Add(@{ nozzle = $n; cmd_steps = [int]$machineState.z_heights["z_$n"]; busy_ms_left = $left; believed_down = [bool](Test-NozzleBelievedDown $n $now); frame_left = $frameLeft; held = $held; source = 'commanded' })
    }
    return @{
        label = ("timed belief (" + $src + ")"); text = ("Z: timed belief (" + $src + ")")
        source = 'commanded'; timing_source = $src; homed = [bool]$machineState.z_homed; pulses_per_mm = [double]$headCfg.z_pulses_per_mm
        gantry_travel_since_clear_mm = [double]$machineState.gantry_travel_since_clear_mm
        nozzles = @($rows.ToArray())
    }
}

# Move one nozzle's Z by a relative step count (positive = DOWN), inside 0 (top) .. z_max_down_mm.
# Returns "" when sent, otherwise the reason it was refused.
# Plan step 9 (review, blocking): a head board that restarted refuses this for every caller, the bottom-camera
# route included, and sends nothing (head_needs_reset; the same text as Test-HeadReachable's refusal).
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live
# only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; and the effect of 106r on a Z lift is unproven.
# Plan step 13: every Z move waits for a STOP to be carried out and for the machine to be armed again (Get-NozzleZMoveRefusal:
# Get-StopRefusal in both directions), and a Z DOWN also waits while the gantry is moving or a feeder stroke is queued
# (Get-NozzleZDownRefusal: z_down_gantry_moving, z_down_no_gantry_state or z_down_feeder_stroke; the routes /api/head/z and
# /api/head/z-to send the same record with its code). After the height is recorded, the move's busy window is set
# (Set-NozzleZBelief): a nozzle is believed down for it while the window lasts, if the move started below clear, and a move
# whose frame did not leave holds the nozzle at its earlier height. A Z UP is never refused by the gantry or feeder rules.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; and the effect of 106r on a Z lift is unproven.
function Move-NozzleZ([int]$noz, [int]$steps) {
    if (-not $nozzleLetters.ContainsKey($noz) -or $noz -gt $headCfg.nozzle_count) { return "Nozzle $noz is not fitted" }
    if ($steps -eq 0) { return "" }
    if ($machineState.head_needs_reset) { return (Get-HeadRebootedText) }
    # A nozzle that did not report its home sensor in the last head reset has no known height,
    # exactly like every nozzle before any home: up only, with no top bound to check against.
    $unhomed = [bool]($machineState.z_unhomed -and ($machineState.z_unhomed -contains $noz))
    $known = $machineState.z_homed -and -not $unhomed
    $cur = [int]$machineState.z_heights["z_$noz"]
    $target = $cur + $steps
    $maxSteps = [int][Math]::Round($headCfg.z_max_down_mm * $headCfg.z_pulses_per_mm)
    if (-not $known) {
        # Position unknown: allow moving up only (towards the home stop), never down.
        if ($steps -gt 0 -and $unhomed) { return "Nozzle $noz did not reach its home sensor in the last head reset, so its height is unknown - only up moves until it homes" }
        if ($steps -gt 0) { return "Z position unknown - raise the nozzles to the top, then press 'nozzles are at the top (Z zero)'" }
    } else {
        if ($target -gt $maxSteps) {
            return ("Nozzle $noz Z limit: " + [Math]::Round($target / $headCfg.z_pulses_per_mm, 2) + " mm requested, max " + $headCfg.z_max_down_mm + " mm down")
        }
        if ($target -lt 0) { return ("Nozzle $noz would go above Z home (top): it is " + [Math]::Round($cur / $headCfg.z_pulses_per_mm, 2) + " mm down, move up at most that much") }
    }
    # Checked here, not only in /api/head/z: on 2026-10-18 the bottom-camera move lowered
    # nozzles 2, 5 and 8 "to 6 mm" with the head board's port down, and the cards showed them
    # down while they had not moved. A height the board never received is not recorded. That holds for the check
    # above; it does NOT hold for a frame that fails in the send itself (the ⚠ after the send below).
    $why = Get-HeadBoardProblem
    if ($why) { return ("Head board command not delivered: " + $why + ".") }
    # Plan step 13: every Z move waits for a STOP to be carried out (Get-StopRefusal, both directions), and a Z DOWN waits for
    # the gantry and the feeders (Get-NozzleZDownRefusal). Nothing is sent and no height is recorded when it refuses. Checked
    # here, not only in the routes: the bottom-camera route and the measurement's strokes call this function directly.
    $zRefusal = Get-NozzleZMoveRefusal $steps
    if ($null -ne $zRefusal) { return [string]$zRefusal.text }
    # Plan step 18 (the STOP sweep of scripts/test_cycle_sweeps.ps1, 2026-10-22): the gate above reads the ZMC for a Z DOWN
    # (Test-AxesIdle: two ?IDLE reads, up to a second each when the ZMC does not answer), and the second stop door runs on its own
    # thread, so a STOP it accepted during those reads has already sent the head board its 106r by the time this function reaches the
    # send - and the Z frame followed it. The STOP gate is asked again, last, as Start-GantryMoveTo asks it again before its first MOVE.
    # Only the instant between this check and the send is left open, and only the E-stop closes that.
    # ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
    # no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect
    # of 106r on a Z lift is unproven, and a lift already moving when a STOP comes is not stopped by this gate.
    $zLate = Get-StopRefusal
    if ($null -ne $zLate) { return [string]$zLate.text }
    $letter = $nozzleLetters[$noz].ToUpper()
    $zFrame = "00" + ($steps * $headCfg.z_down_sign) + $letter
    # The Z log's stamp, read before the frame is handed to the network (Get-ZLogStamp).
    $zStamp = $null
    try { $zStamp = Get-ZLogStamp } catch { $zStamp = $null }
    $zSent = Send-Head-Udp $zFrame
    # ⚠ NOT YET TRUE for a frame that did not leave this PC: the height is recorded below and the call still answers
    # "" (as before this step), so a lift the board was never sent for can read as moved, and an unsent up-move
    # lets the travel check pass a gantry move while the nozzle is down. Pre-existing at HEAD 23e5263. Changing it
    # changes the answer that scripts/test_event_log.ps1 locks, which is hamed's decision. Open:
    # docs/SAFETY-RESIDUALS.md, 2026-10-20 (step 8, review 3), "Decisions for hamed".
    $newHeight = $(if ($known) { $target } else { 0 })
    # Plan step 13: the travel count starts again only when no nozzle is believed down before this move (Reset-GantryTravelIfClear
    # reads the beliefs before they change), and the move's busy window is recorded (Set-NozzleZBelief).
    Reset-GantryTravelIfClear ([double](Get-MonoMs))
    $machineState.z_heights["z_$noz"] = $newHeight
    Set-NozzleZBelief $noz $steps $cur $known $newHeight $zSent
    # The Z log (plan step 8): the frame that was handed to the network, for /api/head/z-log to pair the head
    # board's z,<pulses>,s reports with. A record only; Move-NozzleZ still answers one string.
    if ($zSent) { try { Add-ZLogCommand $noz $steps $(if ($known) { $target } else { $null }) $zFrame $zStamp } catch { } }
    # Counted for the journal: a Z-down COMMAND that went out, never a move seen (the head
    # board reports no height).
    if ($zSent -and $steps -gt 0) { Add-JournalCount ("nozzle:" + $noz) "z_down_cmd" }
    return ""
}

# ---- Production-cycle plan step 13: measuring Z timing (/api/head/z-timing) --------------------------------
# A measurement makes two strokes through Move-NozzleZ, down to the depth and back up to the height the nozzle had. For
# each stroke, every head report that arrives within window_ms of its command is timed from the command: the head
# board's z,<pulses>,s after it, and whether that report equals the commanded height in pulses. Nothing here changes
# the timing model ($zTimingCfg). The two Z moves do update the nozzle's belief (its busy window), as any Z move does, and
# the nozzle ends where it started. It is a measurement of what the head board says, not a proof of where the lift is.
# A STOP served during a wait ends the measurement: the stop has answered, and no up stroke is sent, so a nozzle is left
# where the stop found it (a stop does not raise Z).
#
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking
# (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief, and a report is what the
# head board said; and the effect of 106r on a Z lift is unproven. Z stays open loop: a lost datagram makes the belief wrong,
# and in timed mode nothing detects it.

# The measurement's own refusals, after the in-route ARM and head gates: a nozzle that is not fitted or not homed, a depth
# outside 0 .. z_max_down_mm, a listener that does not hear UDP 6666, a STOP pending or halted, and a gantry that is moving
# or whose state cannot be read. Null when the measurement may run. Sends nothing.
function Get-ZTimingRefusal([int]$noz, [string]$mmText) {
    if ($noz -lt 1 -or $noz -gt $headCfg.nozzle_count -or -not $nozzleLetters.ContainsKey($noz)) { return (New-ActuatorRefusal "Z timing refused: nozzle $noz is not fitted. Nothing was sent." "z_timing_nozzle") }
    $unhomed = [bool]($machineState.z_unhomed -and ($machineState.z_unhomed -contains $noz))
    if (-not $machineState.z_homed -or $unhomed) { return (New-ActuatorRefusal "Z timing refused: nozzle $noz has no known height, because it has not been homed. Reset first. Nothing was sent." "z_timing_not_homed") }
    $mm = 0.0
    $okMm = [double]::TryParse($mmText, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$mm)
    if (-not $okMm -or [double]::IsNaN($mm) -or $mm -le 0 -or $mm -gt [double]$headCfg.z_max_down_mm) { return (New-ActuatorRefusal ("Z timing refused: the depth must be above 0 and no deeper than " + $headCfg.z_max_down_mm + " mm. Nothing was sent.") "z_timing_depth") }
    # The down stroke must go DOWN from where the nozzle is now, to a depth that rounds to at least one pulse: a depth at or
    # above the nozzle's height would make the "down" stroke an up move, or no move at all, and the timing would not be of a down stroke.
    $ppmT = [double]$headCfg.z_pulses_per_mm
    $depthT = [int][Math]::Round($mm * $ppmT)
    $homeT = [int]$machineState.z_heights["z_$noz"]
    if ($depthT -lt 1 -or $depthT -le $homeT) { return (New-ActuatorRefusal ("Z timing refused: the depth must be deeper than the nozzle's height now (" + [Math]::Round($homeT / $ppmT, 2) + " mm). Nothing was sent.") "z_timing_depth") }
    if ((Get-BoardRxProblemCode) -ne "") { return (New-ActuatorRefusal "Z timing refused: this PC does not hear the boards' reports on UDP 6666, so the head board's answers would not be seen. Nothing was sent." "z_timing_not_heard") }
    $sg = Get-StopRefusal
    if ($null -ne $sg) { return $sg }
    if (-not $controllerConnected -or -not (Test-AxesIdle)) { return (New-ActuatorRefusal "Z timing refused: the gantry is moving, or its state cannot be read. Nothing was sent." "z_timing_gantry_busy") }
    return $null
}

# One stroke of a measurement: the command through Move-NozzleZ, then up to window_ms of head reports timed from it. The
# reports are those the listener queued after the newest datagram number read before the send, and stamped inside the
# window. Returns the stroke: sent and left (the frame left this PC), refusal (a record, when it did not go), stopped (a
# STOP was served and answered), the reports (at most 64), and the first z,<pulses>,s with whether its SIZE equals the commanded
# pulses (the sign is reported and not compared). Waits serve STOP first, in 10 ms slices, and use the listener's clock, which is Get-MonoMs's.
function Invoke-ZTimingStroke([int]$noz, [int]$steps, [int]$commandedPulses) {
    $st = @{ steps = $steps; commanded_pulses = $commandedPulses; sent = $false; left = $false; refusal = $null; stopped = $false
             predicted_ms = $null; window_ms = $null; reports = @(); first_after_ms = $null; first_pulses = $null; matches = $false; sign_checked = $false }
    $lastSeq = [long](Get-BoardRxSeq)
    # The Z gate with its code, read before anything is sent (a STOP, the gantry, the feeders). Move-NozzleZ checks the same again,
    # and answers only its text; the code is kept here so the measurement's refusal names it (plan step 13, review).
    $gate = Get-NozzleZMoveRefusal $steps
    if ($null -ne $gate) { $st.refusal = $gate; return $st }
    $cmdMs = [double](Get-MonoMs)
    $why = Move-NozzleZ $noz $steps
    if ($why) { $st.refusal = (New-ActuatorRefusal ([string]$why) ""); return $st }
    $zs = $null
    if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$noz"] }
    if ($null -eq $zs -or -not [bool]$zs.left) {
        $st.refusal = (New-ActuatorRefusal "Z timing stopped: the Z frame did not leave this PC, so nothing was timed. Nothing more was sent." "z_timing_not_sent")
        return $st
    }
    $st.sent = $true
    $st.left = $true
    $st.predicted_ms = [Math]::Round([double]$zTimingCfg.base_ms + [double]$zTimingCfg.ms_per_mm * ([Math]::Abs($steps) / [double]$headCfg.z_pulses_per_mm), 1)
    # Plan step 13 (review, should-fix): a stroke is timed for at least its predicted time plus margin_ms, and never less than
    # window_ms. A window shorter than the predicted time let the up stroke start while the belief still held the down move
    # busy, and the late down report was then read as the up stroke's answer. The up stroke is sent only after this window.
    $windowMs = [Math]::Max([double]$zTimingCfg.window_ms, [double]$st.predicted_ms + [double]$zTimingCfg.margin_ms)
    $st.window_ms = $windowMs
    $deadline = $cmdMs + $windowMs
    $reports = New-Object System.Collections.ArrayList
    $prevBusy = $script:busyWhat
    $script:busyWhat = 'measuring Z timing'
    try {
        while ($true) {
            $tick = [double](Get-MonoMs)
            if (Test-StopRequested) { $st.stopped = $true; break }
            [void](Receive-BoardReports)
            $fresh = New-Object System.Collections.ArrayList
            $ring = $script:boardHeadRing
            if ($null -ne $ring) {
                for ($i = $ring.Count - 1; $i -ge 0; $i--) {
                    if ([long]$ring[$i].seq -le $lastSeq) { break }
                    [void]$fresh.Insert(0, $ring[$i])
                }
            }
            foreach ($r in $fresh) {
                $lastSeq = [long]$r.seq
                $m = [double]$r.mono_ms
                if ($m -lt $cmdMs -or $m -gt $deadline) { continue }
                if ($reports.Count -lt 64) { [void]$reports.Add(@{ after_ms = [Math]::Round($m - $cmdMs, 1); kind = [string]$r.kind; text = [string]$r.text; pulses = $r.pulses }) }
            }
            if ($tick -ge $deadline) { break }
            Start-Sleep -Milliseconds 10
        }
    } finally { $script:busyWhat = $prevBusy }
    $st.reports = @($reports.ToArray())
    if (-not $st.stopped) {
        foreach ($rep in $st.reports) {
            if ([string]$rep.kind -eq 'z_pos') {
                $st.first_after_ms = $rep.after_ms
                $st.first_pulses = $rep.pulses
                # The SIZE of the report is compared with the commanded size. The sign is not: the frame's sign is z_down_sign,
                # and the sign the head board reports its counter in is recorded nowhere in this repository (unverified).
                $st.matches = ([Math]::Abs([long]$rep.pulses) -eq [Math]::Abs([long]$commandedPulses))
                break
            }
        }
    }
    return $st
}

# The measurement: a stroke down to the depth (mm below home), then back up to the height the nozzle had. Returns
# @{ result } with the timeline and a summary, or @{ refusal } when a stroke did not go (nothing more is sent, except that
# an up stroke refused after a down stroke says the nozzle was left down), or @{ stopped = $true } when a STOP was served
# (a STOP that refuses the up stroke, stop_pending or stop_halted, counts as served: the up stroke is not sent).
# Changes no value of $zTimingCfg. ⚠ Residuals: see the block above.
function Invoke-ZTimingMeasure([int]$noz, [double]$mm) {
    $ppm = [double]$headCfg.z_pulses_per_mm
    $homePulses = [int]$machineState.z_heights["z_$noz"]
    $depth = [int][Math]::Round($mm * $ppm)
    $down = Invoke-ZTimingStroke $noz ($depth - $homePulses) $depth
    if ($down.stopped) { return @{ stopped = $true } }
    if ($null -ne $down.refusal) { return @{ refusal = $down.refusal } }
    $up = Invoke-ZTimingStroke $noz ($homePulses - $depth) $homePulses
    if ($up.stopped) { return @{ stopped = $true } }
    if ($null -ne $up.refusal) {
        # A STOP that refuses the up stroke ends the measurement as a STOP does (its answer is the state, and the nozzle is left
        # where the stop found it). Any other refusal is a measurement stopped half-way, which says so.
        $upCode = [string]$up.refusal.code
        if ($upCode -eq 'stop_pending' -or $upCode -eq 'stop_halted') { return @{ stopped = $true } }
        return @{ refusal = (New-ActuatorRefusal ("Z timing stopped half-way: the nozzle was left at " + [Math]::Round($depth / $ppm, 2) + " mm, not raised. " + [string]$up.refusal.text) $upCode) }
    }
    $result = @{
        nozzle = $noz; mm = [Math]::Round($mm, 2); home_pulses = $homePulses; depth_pulses = $depth
        window_ms = [double]$zTimingCfg.window_ms
        timing = @{ base_ms = [double]$zTimingCfg.base_ms; ms_per_mm = [double]$zTimingCfg.ms_per_mm; source = [string]$zTimingCfg.source }
        down = $down; up = $up
        summary = (Get-ZTimingSummary $noz $mm $down $up)
        at_utc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    return @{ result = $result }
}

# One stroke's words for the summary and the journal. The size of the first report is compared with the commanded size; its
# sign is reported as the head board sent it, and is not compared (the sign convention is unverified).
function Get-ZTimingStrokeText([string]$label, $st) {
    $secs = [Math]::Round([double]$st.window_ms / 1000, 1)
    if ($null -eq $st.first_after_ms) { return ($label + " stroke: no head report in " + $secs + " s") }
    $size = $(if ($st.matches) { "its size is the commanded " } else { "its size is not the commanded " })
    return ($label + " stroke: first report after " + $st.first_after_ms + " ms (z," + $st.first_pulses + ",s: " + $size + $st.commanded_pulses + " pulses)")
}

function Get-ZTimingSummary([int]$noz, [double]$mm, $down, $up) {
    return ("Z timing, nozzle " + $noz + " to " + [Math]::Round($mm, 2) + " mm: " + (Get-ZTimingStrokeText 'down' $down) + "; " + (Get-ZTimingStrokeText 'up' $up) + ". The sign of the head board's report is not checked: its convention is unverified. The timing model (" + [string]$zTimingCfg.source + ") is unchanged.")
}

# ---- Production-cycle plan step 12: the actuators as top-level functions ------------------------------
# The gantry moves, the vacuum valves, the R rotations, the blow pairs, the purge and the camera lamps were
# written inline in their routes, and the return of their sends was thrown away: a vacuum "ON" into a dead
# port showed as on. Each is a function now. A function answers a refusal record @{ text; code } when it did
# not do what was asked, and $null when it did. Nothing is clamped, retried or re-aimed here. The routes send
# a refusal with Send-Refusal (its text and its code), and the in-loop Test-* wrappers keep their texts.
#
# What a success means: a frame LEFT this PC (Send-Head-Udp / Send-Gantry-Udp returned true), or the ZMC
# answered 0 to a MOVE. The vendor boards acknowledge nothing, so a valve, a lamp or a rotation is a command
# sent, not a state the hardware is known to be in. A gantry move is read back by Test-GantryArrived from the
# controller's own IDLE and position counters; no encoder is wired, so the carriage's position is a belief.
#
# ⚠ Residuals, unchanged, and restated on each function below: the E-stop is single-channel and needs a
# person, and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a
# Z height is a belief; and no software stop is proven to reach the head board's Z lifts (the effect of 106r
# on a lift is unproven).
#
# ⚠⚠ UNVERIFIED: whether ZMC_Execute answers 0 for an ordinary MOVE on this controller. Nothing in this repo
# records a MOVE's return code from the live machine (the journal's zmc.execute_error rows were not available
# when this was written). Start-GantryMoveTo treats any non-zero code, and the absence of one, as a refused
# move, so if ordinary MOVEs answer non-zero this refuses every move. That is the precondition for shipping
# this step (docs/SAFETY-RESIDUALS.md, 2026-10-21).

# A refusal record: the text the page shows, and the stable code it is keyed by ('' when the text says it alone).
# It is a record only: it sends nothing and changes nothing.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function New-ActuatorRefusal([string]$text, [string]$code = "") { return @{ text = $text; code = $code } }

# The ARM gate, first of every output and every motion (Test-Armed's check).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven. A refusal sends nothing.
function Get-ArmedRefusal {
    if (-not $machineState.armed) { return (New-ActuatorRefusal "Machine is DISARMED - arm first") }
    return $null
}

# True while a STOP holds the machine: the feeder queue's halt (Clear-FeederQueue), the second stop door's
# (plan step 10) or Invoke-Stop's. Each is cleared only by Invoke-Arm.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Test-ActuatorsHalted {
    try { if ($null -ne $feederSync -and [bool]$feederSync.halt) { return $true } } catch { }
    try { if ($null -ne $script:stopSync -and [bool]$script:stopSync.halt) { return $true } } catch { }
    return $false
}

# The STOP gate of every output that is switched ON and every motion that starts: a STOP the second door
# accepted that the main thread has not carried out yet (stop_pending), or a machine that a STOP has halted
# until it is armed again (stop_halted). Closes always go: a vacuum OFF, a blow's closing frame and a lamp's
# OFF are never refused here.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven. This gate is a refusal, not a stop: it changes nothing on the machine.
function Get-StopRefusal {
    if (Test-StopFlag) { return (New-ActuatorRefusal "A STOP is being carried out - nothing was sent." "stop_pending") }
    if (Test-ActuatorsHalted) { return (New-ActuatorRefusal "A STOP halted the machine - arm again before anything is switched on or moved. Nothing was sent." "stop_halted") }
    return $null
}

# The head board's gate for one head command: the restart refusal (head_rebooted, plan step 9), then the
# ping check (Get-HeadBoardProblem). Test-HeadReachable's checks, with its texts.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing (a head command that
# passes this is one that left this PC, not one the board took); the effect of 106r on a Z lift is unproven.
function Get-HeadReachableRefusal {
    if ($machineState.head_needs_reset) { return (New-ActuatorRefusal (Get-HeadRebootedText) "head_rebooted") }
    $why = Get-HeadBoardProblem
    if ($why) { return (New-ActuatorRefusal ("Head board command not delivered: " + $why + ".")) }
    return $null
}

# The gate of every head output that is switched ON and every head motion: ARM, the head board, and no stop.
# Closes do not pass it. ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard
# interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge
# nothing; the effect of 106r on a Z lift is unproven.
function Get-HeadOutputGate {
    $r = Get-ArmedRefusal
    if ($null -ne $r) { return $r }
    $r = Get-HeadReachableRefusal
    if ($null -ne $r) { return $r }
    return (Get-StopRefusal)
}

# The gate of a nozzle rotation: /api/head/r, /api/nozzle/rotate-deg (a fitted nozzle is required) and
# /api/nozzle/align-component (an unfitted nozzle is a silent no-op there, as before this step).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Get-NozzleRGate([int]$noz, [bool]$requireFitted) {
    $r = Get-HeadOutputGate
    if ($null -ne $r) { return $r }
    if ($requireFitted -and -not ($noz -ge 1 -and $noz -le $headCfg.nozzle_count -and $nozzleLetters.ContainsKey($noz))) {
        return (New-ActuatorRefusal "Nozzle $noz is not fitted")
    }
    return $null
}

# The gantry board's and ZMC's gate of a motion that is not a move to a target (Test-GantryReady's checks, with
# its texts): the ZMC, the drives, the datum, the corner-datum refusal, and the axes idle. Start-GantryMoveTo
# runs ARM and the STOP gate before it, so that no ZMC call is made while a STOP is pending.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit (the soft limits live only in this host); racking undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-GantryReadyProblem {
    $r = Get-ArmedRefusal
    if ($null -ne $r) { return $r }
    if (-not $controllerConnected) { return (New-ActuatorRefusal "ZMC not connected") }
    if (-not $machineState.gantry_enabled) { return (New-ActuatorRefusal "Gantry drives are not enabled (see the message shown when arming)") }
    if (-not $machineState.datum_set) { return (New-ActuatorRefusal "No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.") }
    # ⚠⚠ Once a real homing cycle is available, a hand-pushed corner reference is no
    # longer good enough to move from. It is repeatable only as far as the end stops
    # are, and the X stroke it assumes is unmeasured. The owner's point on 2026-10-17
    # was exactly this: the manual confirmations were a workaround for not knowing
    # the sensors existed. So this refuses rather than quietly running from the worse
    # reference, and it names the one press that fixes it.
    if ($machineState.datum_source -eq "corner_manual" -and (Test-SwitchHomeAvailable)) {
        return (New-ActuatorRefusal "This datum came from the gantry being pushed into the corner by hand, and this machine can now home on its own sensors. Press Reset once before moving.")
    }
    if (-not (Test-AxesIdle)) { return (New-ActuatorRefusal "Axes still moving - wait for the previous move to finish") }
    # A move the arrival read-back still awaits (Start-GantryMoveTo) has not been judged, and an axis can read idle before its
    # move has begun (Test-GantryArrived). A second motion now would be judged against the first one's target, so it is
    # refused until the read-back has judged the first move (review of 2026-10-21).
    # A STOP that is pending or has halted the machine is named first: it is the reason to wait, not the awaited move.
    if ($null -ne $script:gantryTarget) {
        $sr = Get-StopRefusal
        if ($null -ne $sr) { return $sr }
        return (New-ActuatorRefusal "A gantry move is still being checked - wait for it to finish")
    }
    return $null
}

# The motion gate after an off-target arrival (production-cycle plan step 12, review of 2026-10-21). Test-GantryArrived has
# judged a move idle and off its target after the predicted time, so the carriage's position is not confirmed. Every motion
# that starts a MOVE is refused until Set-Datum sets the datum again (Reset, the datum routes or the mark). It is not part of
# Get-GantryReadyProblem: the datum-from-mark route uses that check, and it is the way out of this state, not a motion.
# Nothing is stopped by this refusal: the machine stays armed, and nothing says the carriage moved.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced
# travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing; the effect of 106r on a Z lift is unproven. Whether an off-target arrival should also stop the machine is an
# owner decision (docs/SAFETY-RESIDUALS.md, 2026-10-21, step 12, third review).
function Get-GantryOffTargetRefusal {
    if ($null -eq $script:gantryOffTarget) { return $null }
    return (New-ActuatorRefusal ("The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: " + [string]$script:gantryOffTarget))
}

# One integer read from the ZMC (?IDLE, ?DPOS), or $null when the answer is not a whole number (no answer, the call
# threw, or text that is not a number). A whole number written with a zero fraction ("-150000.0") is read as that whole
# number, as the server's other position readers accept it; any other fraction is refused, never rounded. Never throws.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Read-ZmcInteger([string]$cmd) {
    $t = ([string](Zmc-Exec $cmd)).Trim()
    $m = [regex]::Match($t, '^([+-]?[0-9]+)(\.0+)?$')
    if (-not $m.Success) { return $null }
    $v = [long]0
    if ([long]::TryParse($m.Groups[1].Value, [System.Globalization.NumberStyles]::AllowLeadingSign, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

# The speed and the ramps a gantry axis moves with (Set-GantryProfile's figures, in mm/s and mm/s^2): the
# speed capped by the caller's cap and by the drive's maximum pulse rate. Pure arithmetic: sends nothing.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-AxisProfileMmS([int]$axis, [double]$capMmS = 0) {
    $isX = ($axis -eq 0)
    $ppm = $(if ($isX) { [double]$cal.pulses_per_mm_x } else { [double]$cal.pulses_per_mm_y })
    $v = $(if ($isX) { [double]$motionCfg.x_speed } else { [double]$motionCfg.y_speed })
    if ($capMmS -gt 0) { $v = [Math]::Min($v, $capMmS) }
    $v = [Math]::Min($v, ([double]$motionLimits.max_pps / $ppm))
    $acc = $(if ($isX) { [double]$motionCfg.x_accel } else { [double]$motionCfg.y_accel })
    $dec = $(if ($isX) { [double]$motionCfg.x_decel } else { [double]$motionCfg.y_decel })
    return @{ v = $v; acc = $acc; dec = $dec }
}

# The time in ms a trapezoidal move of $mm takes at speed $vMmS with ramps $accMmS2 and $decMmS2, or a triangle
# when the distance is too short to reach the speed. This is the PREDICTION the arrival read-back waits by; it is
# not a measurement of the drive. Pure arithmetic; sends nothing.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-TrapezoidMs([double]$mm, [double]$vMmS, [double]$accMmS2, [double]$decMmS2) {
    $d = [Math]::Abs($mm)
    if ($d -le 0.0 -or $vMmS -le 0.0 -or $accMmS2 -le 0.0 -or $decMmS2 -le 0.0) { return 0.0 }
    $dAcc = $vMmS * $vMmS / (2.0 * $accMmS2)
    $dDec = $vMmS * $vMmS / (2.0 * $decMmS2)
    if (($dAcc + $dDec) -le $d) {
        $t = $vMmS / $accMmS2 + $vMmS / $decMmS2 + ($d - $dAcc - $dDec) / $vMmS
    } else {
        $vp = [Math]::Sqrt(2.0 * $d / (1.0 / $accMmS2 + 1.0 / $decMmS2))
        $t = $vp / $accMmS2 + $vp / $decMmS2
    }
    return (1000.0 * $t)
}

# One MOVE on one axis, and the return code Zmc-Exec kept for it ($script:zmcLastRc). $null when the ZMC answered
# 0. Otherwise a refusal: 'ZMC not answering' when no code came back (no answer, or the call threw), or
# 'ZMC refused MOVE (rc N)'. The caller cancels both axes on a refusal.
# ⚠ UNVERIFIED on this controller: that an ordinary MOVE answers 0 (see the note above this block).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
# A refused MOVE is not proof that the axis stayed still: the controller may have started it before it answered, and the
# CANCEL sent after the refusal is the only thing that stops it. The text says so, and says the target was not recorded.
function Invoke-GantryMoveCommand([int]$axis, [long]$pulses) {
    Zmc-Exec ("MOVE(" + $pulses + ")") | Out-Null
    $rc = $script:zmcLastRc
    $after = " CANCEL was sent to both axes, and its answer is not read. The axis may already have moved before that CANCEL, so its position was not confirmed and must be read back before the next command. The target was not recorded."
    if ($null -eq $rc) { return (New-ActuatorRefusal ("ZMC not answering: the MOVE on axis $axis got no return code." + $after)) }
    if ([int]$rc -ne 0) { return (New-ActuatorRefusal ("ZMC refused MOVE (rc " + [int]$rc + ") on axis $axis." + $after)) }
    return $null
}

# CANCEL on one axis after a refused MOVE. Its own return code is not read: the refusal is the answer.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Cancel-GantryAxis([int]$axis) {
    try { Zmc-Exec ("CANCEL(" + $axis + ")") | Out-Null } catch { }
}

# Moves the gantry to the absolute point (x, y) in mm (production-cycle plan step 12). Returns $null when both
# MOVEs were accepted by the ZMC and the target is recorded for the arrival read-back, else the refusal.
# Nothing is clamped: a point outside the soft limits, a non-number, or a move past the nozzle travel check is
# refused and sends nothing. The targets are absolute: px = round(x_sign * x * pulses_per_mm_x) and
# py = round(y * pulses_per_mm_y), and each MOVE is the difference from the position the ZMC reports
# (?DPOS, read fresh here). An axis whose difference rounds to 0 pulses is not moved, as before this step.
#
# Order: ARM, the STOP gate, the gantry gate, the off-target gate, finite, soft limits, the position read, the travel check
# on the real move length (so the travel check is made from the controller's position, not the status poll's copy), then
# every profile write, checked, and only then the MOVEs. The profile writes all come before the first MOVE, so a write the
# ZMC refused sends no MOVE and records no target. Y is written first and X last, so that BASE is left on X for the X MOVE;
# between the two MOVEs there is one checked call, BASE(1). The STOP gate is checked after the profile writes and before the
# first MOVE, and again before the Y MOVE. A MOVE refused by the ZMC cancels both axes, records no target and returns the refusal.
#
# The target is cleared by the arrival read-back (Test-GantryArrived), by a STOP (Invoke-Stop) and by a late move's stop
# (Stop-GantryMoveLate). A second move is refused while one is awaited (Get-GantryReadyProblem).
#
# ⚠ A MOVE that the ZMC accepts is a command: it is read back by Test-GantryArrived, and the carriage is a belief.
# ⚠ Residuals: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
# controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive
# enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing; and the effect of 106r on a Z lift is unproven.
function Start-GantryMoveTo([double]$x, [double]$y, [double]$capMmS = 0) {
    $r = Get-ArmedRefusal
    if ($null -ne $r) { return $r }
    $r = Get-StopRefusal
    if ($null -ne $r) { return $r }
    $r = Get-GantryReadyProblem
    if ($null -ne $r) { return $r }
    $r = Get-GantryOffTargetRefusal
    if ($null -ne $r) { return $r }
    # Not a number is refused by name: NaN passes every comparison below, and its pulse count then threw.
    if (-not ((Test-FiniteNumber $x 1e6) -and (Test-FiniteNumber $y 1e6))) { return (New-ActuatorRefusal "Target X=$x Y=$y is not a number") }
    # Refuse, never clamp: a clamped target is a different position than the one asked for.
    if ($x -lt $cal.x_min_safe_mm -or $x -gt $cal.x_max_safe_mm -or $y -lt $cal.y_min_safe_mm -or $y -gt $cal.y_max_safe_mm) {
        return (New-ActuatorRefusal ("Target X=$x Y=$y is outside the soft limits X " + $cal.x_min_safe_mm + ".." + $cal.x_max_safe_mm + ", Y " + $cal.y_min_safe_mm + ".." + $cal.y_max_safe_mm))
    }
    $ppmX = [double]$cal.pulses_per_mm_x
    $ppmY = [double]$cal.pulses_per_mm_y
    $p0 = Read-ZmcInteger "?DPOS(0)"
    $p1 = Read-ZmcInteger "?DPOS(1)"
    if ($null -eq $p0 -or $null -eq $p1) { return (New-ActuatorRefusal "ZMC not answering: the gantry position (?DPOS) could not be read. Nothing was sent.") }
    $tx = [long][Math]::Round($cal.x_sign * $x * $ppmX)
    $ty = [long][Math]::Round($y * $ppmY)
    $dx = $tx - [long]$p0
    $dy = $ty - [long]$p1
    # The travel of this move, in mm, along the straight line between the two positions (Get-GantryMoveLengthMm).
    $lenMm = Get-GantryMoveLengthMm ([Math]::Abs($dx) / $ppmX) ([Math]::Abs($dy) / $ppmY)
    $why = Get-NozzleTravelProblem $lenMm
    if ($why) { return (New-ActuatorRefusal $why) }
    $vX = Get-AxisProfileMmS 0 $capMmS
    $vY = Get-AxisProfileMmS 1 $capMmS
    # Every profile write is a ZMC call, and each is checked before the first MOVE. Y is written first, so BASE is left on X
    # for the X MOVE. A write the ZMC refused returns its refusal here: no MOVE has been sent, so nothing is cancelled.
    # (Review of 2026-10-21: the Y profile used to be written after the X MOVE, with its writes unchecked, so a refused BASE(0)
    # sent the X MOVE to whatever axis BASE had been left on.)
    if ($dy -ne 0) {
        $w = Set-GantryProfileChecked 1 $capMmS
        if ($null -ne $w) { return $w }
    }
    if ($dx -ne 0) {
        $w = Set-GantryProfileChecked 0 $capMmS
        if ($null -ne $w) { return $w }
    }
    # The STOP gate after the profile's writes and before the first MOVE. Those writes are ZMC calls, and a STOP that the second
    # door accepts while they run must not be followed by a MOVE (review of 2026-10-21: a STOP raised during BASE(0) was
    # followed by both MOVEs). Nothing has been sent yet, so the refusal cancels nothing.
    $r = Get-StopRefusal
    if ($null -ne $r) { return $r }
    # Plan step 13: the travel counted since a nozzle went below clear. Counted before the first MOVE, so a move that is refused
    # part-way is counted as well (it may have moved). Counts nothing while every nozzle is believed up (Add-GantryTravelSinceClear).
    Add-GantryTravelSinceClear $lenMm
    $xStarted = $false
    if ($dx -ne 0) {
        $m = Invoke-GantryMoveCommand 0 $dx
        if ($null -ne $m) { Cancel-GantryAxis 1; Cancel-GantryAxis 0; return $m }
        $xStarted = $true
    }
    if ($dy -ne 0) {
        if ($xStarted) {
            # The one call between the two MOVEs: BASE back to Y1, checked. A refusal of it, or a STOP accepted after it, cancels
            # the X MOVE on both axes, as a refused MOVE does. The Y MOVE is not sent.
            $bw = Set-GantryBaseChecked 1
            if ($null -ne $bw) {
                Cancel-GantryAxis 0; Cancel-GantryAxis 1
                return (New-ActuatorRefusal ("The Y MOVE was not sent: " + $bw + ". Both axes were cancelled, and CANCEL's answer is not read. The X axis may have moved before that CANCEL, so its position was not confirmed. The target was not recorded."))
            }
            $r = Get-StopRefusal
            if ($null -ne $r) { Cancel-GantryAxis 0; Cancel-GantryAxis 1; return $r }
        }
        $m = Invoke-GantryMoveCommand 1 $dy
        if ($null -ne $m) { Cancel-GantryAxis 0; Cancel-GantryAxis 1; return $m }
    }
    $t0 = [double](Get-MonoMs)
    $predX = 0.0
    if ($dx -ne 0) { $predX = Get-TrapezoidMs ([Math]::Abs($dx) / $ppmX) $vX.v $vX.acc $vX.dec }
    $predY = 0.0
    if ($dy -ne 0) { $predY = Get-TrapezoidMs ([Math]::Abs($dy) / $ppmY) $vY.v $vY.acc $vY.dec }
    $pred = [Math]::Max($predX, $predY)
    $script:gantryTarget = @{ px = $tx; py = $ty; t0 = $t0; predictedMs = $pred; deadlineMs = ($t0 + 1000.0 + 2.0 * $pred) }
    # Where this COMMANDED move ends, in pulses (P1 fix round, 2026-11-11). The reference check (Invoke-FrameCheck) refuses a reading that is
    # exactly this place: the counter then holds what was commanded, not where the operator centred the camera. Memory only; cleared by a jog
    # (the operator moved the gantry by hand since) and by every datum.
    $script:gantryLastGoto = @{ px = $tx; py = $ty }
    $machineState.last = "Moved to absolute X=$x mm, Y=$y mm"
    return $null
}

# Stops a gantry move that did not arrive by its deadline (Test-GantryArrived). The target is forgotten first, so
# a stop that throws leaves none awaited.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven. The stop is the stop core's, which sends what it can and is not acknowledged.
function Stop-GantryMoveLate($t, [double]$now) {
    $script:gantryTarget = $null
    $stopReason = "Gantry move did not arrive within " + [int]($now - [double]$t.t0) + " ms (predicted " + [int]$t.predictedMs + " ms), so a STOP was carried out"
    Invoke-Stop $stopReason 'move_timeout' | Out-Null
    return $stopReason
}

# Reads back the awaited gantry move (production-cycle plan step 12). Returns:
#   'moving'  - not arrived yet, and not yet due to be judged;
#   ''        - arrived: both axes report idle (-1) and both counters are exactly on the target;
#   a reason  - 'ZMC not answering' (a read failed, before the deadline); 'Gantry move ended off target by N
#               pulses ...' (both axes idle past the predicted time, off the target: journaled as gantry.move_error,
#               the move is then not awaited, and every motion is refused until a datum is set again, which is
#               Get-GantryOffTargetRefusal's; nothing is stopped); or the reason of the STOP taken at the deadline (move_timeout).
# Arrival is a fact about the controller (its IDLE and counters) and a belief about the carriage: no encoder is
# wired, so the carriage may be elsewhere than the counters say, and a counter that reads the target is not a
# measurement of where the nozzles are. The IDLE read is not trusted before the predicted time, because an axis
# can read idle before its move has begun. Emits nothing to the pipeline.
# ⚠ Residuals: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
# controllers; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Test-GantryArrived {
    $t = $script:gantryTarget
    if ($null -eq $t) { return '' }
    $now = [double](Get-MonoMs)
    $i0 = Read-ZmcInteger "?IDLE(0)"
    $i1 = Read-ZmcInteger "?IDLE(1)"
    $p0 = Read-ZmcInteger "?DPOS(0)"
    $p1 = Read-ZmcInteger "?DPOS(1)"
    $late = ($now -ge [double]$t.deadlineMs)
    if ($null -eq $i0 -or $null -eq $i1 -or $null -eq $p0 -or $null -eq $p1) {
        if ($late) { return (Stop-GantryMoveLate $t $now) }
        return 'ZMC not answering'
    }
    $idle = ($i0 -eq -1 -and $i1 -eq -1)
    $offX = [long]$p0 - [long]$t.px
    $offY = [long]$p1 - [long]$t.py
    if ($idle -and $offX -eq 0 -and $offY -eq 0) { $script:gantryTarget = $null; return '' }
    if ($idle) {
        if ($now -lt ([double]$t.t0 + [double]$t.predictedMs)) { return 'moving' }
        $script:gantryTarget = $null
        $n = [Math]::Max([Math]::Abs($offX), [Math]::Abs($offY))
        $text = "Gantry move ended off target by $n pulses (X $offX, Y $offY pulses from the target)."
        Write-Journal "gantry.move_error" $text @{ off_x = $offX; off_y = $offY; target_x = $t.px; target_y = $t.py; predicted_ms = [int]$t.predictedMs; elapsed_ms = [int]($now - [double]$t.t0) } "gantry"
        # The carriage's position is not confirmed from here on, so every motion is refused until a datum is set again
        # (Get-GantryOffTargetRefusal). Nothing is stopped: the machine stays armed. The page sees the last line.
        $script:gantryOffTarget = $text
        $machineState.last = $text + " Motion is refused until the datum is set again."
        return $text
    }
    if ($late) { return (Stop-GantryMoveLate $t $now) }
    return 'moving'
}

# The tick's read-back (Invoke-MachineTick). Records the outcome in $script:gantryLastOutcome. Nothing when no
# move is awaited. Emits nothing to the pipeline.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Invoke-GantryArrivalCheck {
    if ($null -eq $script:gantryTarget) { return }
    $r = [string](Test-GantryArrived)
    if ($r -eq 'moving') { return }
    if ($r -eq '') { $script:gantryLastOutcome = 'arrived'; return }
    $script:gantryLastOutcome = $r
}

# One vacuum valve's frame and the belief it moves (Bank A: 00<n>k open, 00<n>q close, as /api/head/valve). The belief
# changes only when the frame left this PC. An OPEN is refused, with nothing sent and no belief changed, while a STOP is
# pending or the machine is halted; a CLOSE always goes. The journal's count for an open (vacuum_open_cmd) is made by the
# caller that asked for it (Set-NozzleVacuum, and the all-valves route), so each command is counted once, where it is asked
# for. Returns whether the frame left (false also for a refused open).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Send-VacuumFrame([int]$noz, [bool]$on) {
    if ($on -and $null -ne (Get-StopRefusal)) { return $false }
    $cmd = "00" + $noz + $(if ($on) { "k" } else { "q" })
    $sent = [bool](Send-Head-Udp $cmd)
    if ($sent) { $machineState.valves["v_$noz"] = $on }
    return $sent
}

# One nozzle's vacuum valve, as /api/head/valve. ON needs the head output gate (ARM, the head board, no STOP);
# OFF always goes out. A nozzle outside 1..nozzle_count is a silent no-op, as before. Returns $null when the frame
# left (or none was due), else the refusal. Pick is a vacuum COMMAND: nothing senses the vacuum.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Set-NozzleVacuum([int]$noz, [bool]$on) {
    if ($on) {
        $r = Get-HeadOutputGate
        if ($null -ne $r) { return $r }
    }
    if (-not ($noz -ge 1 -and $noz -le $headCfg.nozzle_count)) { return $null }
    $cmd = "00" + $noz + $(if ($on) { "k" } else { "q" })
    if (-not (Send-VacuumFrame $noz $on)) {
        # A STOP accepted after the gate above is the refusal: Send-VacuumFrame refuses an open under it, and the
        # answer must name the STOP, not a link fault. Nothing was sent in this call, so the text says so.
        if ($on) {
            $sr = Get-StopRefusal
            if ($null -ne $sr) { return $sr }
        }
        return (New-ActuatorRefusal "Head board command not delivered: the vacuum datagram for nozzle $noz could not be sent.")
    }
    if ($on) { [void](Add-JournalCount ("nozzle:" + $noz) "vacuum_open_cmd") }
    $machineState.last = "Vacuum Nozzle ${noz}: " + $(if ($on) { "ON (Pick)" } else { "OFF" }) + " (Cmd: $cmd)"
    return $null
}

# One R rotation: the frame 00<steps><letter> to the head board and the R state it moves. Mode 'step' is /api/head/r:
# the steps are added to the nozzle's R state, and its degrees by steps / 17.778. Mode 'absolute' is the degree
# routes: the state is set to $deg, and no frame goes for zero steps. Returns @{ refusal; cmd; letter }; refusal is
# $null when the frame left or none was due. The state changes only when the frame left.
# ⚠ 17.778 steps per degree is an ASSUMPTION carried from the rotate-deg route (6400 steps per 360 degrees). It is not
# measured on this machine.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Move-NozzleR([int]$noz, [int]$steps, [string]$mode = 'step', [double]$deg = 0.0) {
    if (-not $nozzleLetters.ContainsKey($noz)) { return @{ refusal = (New-ActuatorRefusal "Nozzle $noz is not fitted"); cmd = ""; letter = "" } }
    $letter = $nozzleLetters[$noz].ToLower()
    if ($mode -eq 'absolute' -and $steps -eq 0) { return @{ refusal = $null; cmd = ""; letter = $letter } }
    # A rotation is a motion, so the STOP gate is checked here as well as by its routes (Get-NozzleRGate): a STOP pending or a
    # halted machine sends no R frame and changes no R state.
    $stopRefusal = Get-StopRefusal
    if ($null -ne $stopRefusal) { return @{ refusal = $stopRefusal; cmd = ""; letter = $letter } }
    $cmd = "00" + $steps + $letter
    if (-not (Send-Head-Udp $cmd)) {
        return @{ refusal = (New-ActuatorRefusal ("Head board command not delivered: the R datagram for nozzle $noz could not be sent.")); cmd = $cmd; letter = $letter }
    }
    if ($mode -eq 'absolute') {
        $machineState.rotations["r_$noz"] = [Math]::Round($deg, 1)
    } else {
        $machineState.rotations["r_$noz"] = [double]($machineState.rotations["r_$noz"]) + ($steps / 17.778)
    }
    $machineState.r_steps["r_$noz"] = [int]$machineState.r_steps["r_$noz"] + $steps
    return @{ refusal = $null; cmd = $cmd; letter = $letter }
}

# A blow pair's opening frame, 00<n+12>k, the vendor's pair verbatim. The nozzle is registered in $script:blowOpen
# BEFORE the frame leaves, so a STOP from here on sends its closing frame. Returns whether the opening frame left.
# A STOP pending or a halted machine opens nothing: it is refused before the nozzle is registered. The belief is set to
# open only when the opening frame left. If the stop core closed this blow while that frame was being sent (it forgets a
# nozzle only once its closing frame has left), the blow would be open with nothing registered, so the closing frame is
# sent again and the nozzle stays registered until one has left. The blow's polarity is unproven (no on/off is offered
# for a blow valve; see /api/head/valve).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function Start-BlowPair([int]$noz) {
    if ($null -eq $script:blowOpen) { $script:blowOpen = [hashtable]::Synchronized(@{}) }
    if ($null -ne (Get-StopRefusal)) { return $false }
    $script:blowOpen[$noz] = $true
    $opened = [bool](Send-Head-Udp ("00" + ($noz + 12) + "k"))
    if ($opened) {
        $machineState.valves["b_$noz"] = $true
        if (-not $script:blowOpen.Contains($noz)) {
            $script:blowOpen[$noz] = $true
            if (Send-Head-Udp ("00" + ($noz + 12) + "q")) {
                [void]$script:blowOpen.Remove($noz)
                $machineState.valves["b_$noz"] = $false
            }
        }
    }
    return $opened
}

# A blow pair's closing frame, 00<n+12>q. The nozzle is forgotten (removed from $script:blowOpen) only once that frame
# has left; otherwise it stays registered for the next STOP to close. Returns whether the closing frame left.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven.
function End-BlowPair([int]$noz) {
    $closed = [bool](Send-Head-Udp ("00" + ($noz + 12) + "q"))
    if ($closed) {
        [void]$script:blowOpen.Remove($noz)
        $machineState.valves["b_$noz"] = $false
    } else {
        $machineState.valves["b_$noz"] = $true
    }
    return $closed
}

# The camera lamps (as /api/camera/light): upper and top on the head board (1025q on, 1025k off), lower and bottom on the
# gantry board (10190q on, 10190k off), both for 'both'. Each board's port is checked before anything is sent, as
# before: a board whose port is down refuses the whole request, and the upper lamp is checked first. An ON is refused by
# a STOP (the gate); an OFF is not. An unknown name sends nothing and is not refused. Returns $null when every frame
# left, else the refusal (a lamp whose frame did not leave keeps its state).
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven. A lamp is not a safety device.
function Set-Lamp([string]$cam, [bool]$on) {
    $wantHead = ($cam -eq "upper" -or $cam -eq "top" -or $cam -eq "both")
    $wantGantry = ($cam -eq "lower" -or $cam -eq "bottom" -or $cam -eq "both")
    if (-not ($wantHead -or $wantGantry)) { return $null }
    if ($on) {
        $r = Get-StopRefusal
        if ($null -ne $r) { return $r }
    }
    $portProblem = ""
    if ($wantHead) { $portProblem = Get-BoardPortProblem $HeadIp }
    if (-not $portProblem -and $wantGantry) { $portProblem = Get-BoardPortProblem $GantryIp }
    if ($portProblem) { return (New-ActuatorRefusal ("Camera lamp command not delivered: " + $portProblem + ".")) }
    if ($wantHead) {
        $cmd = $(if ($on) { "1025q" } else { "1025k" })
        if (-not (Send-Head-Udp $cmd)) { return (New-ActuatorRefusal "Camera lamp command not delivered: the upper lamp's datagram did not leave this PC.") }
        $machineState.lights.upper = $on
    }
    if ($wantGantry) {
        $cmd = $(if ($on) { "10190q" } else { "10190k" })
        if (-not (Send-Gantry-Udp $cmd)) { return (New-ActuatorRefusal "Camera lamp command not delivered: the lower lamp's datagram did not leave this PC.") }
        $machineState.lights.lower = $on
    }
    return $null
}

# The purge pulse (/api/head/purge, production-cycle plan step 6): the vacuum off, a 20 ms gap, then the blow pair open for
# $msText milliseconds (20..300, default 120) and closed. Gated by the head output gate, then the pulse's own range, then
# the nozzle range (silent when outside, as before). The vacuum-off frame is sent first and the blow opens only if it left
# this PC (a refusal otherwise: no blow is sent). The waits are served slices (Wait-SlicesServingStop), so a STOP is
# answered in the pulse, and the stop core sends the closing frame. A blow whose closing frame did not leave stays
# registered for the next STOP. Returns $null when the purge ran (or was not due), else the refusal. A STOP that refuses the
# opening frame after the vacuum-off frame has left returns $null too, with the STOP's text in the last line: the vacuum-off
# frame was sent, so this is not a refusal of the whole purge, and no blow was registered or sent (review of 2026-10-21).
# ⚠ A pulse is a belief about the blow valve: the head board acknowledges nothing, and the blow's polarity is unproven.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or
# drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a
# Z lift is unproven.
function Invoke-PurgePulse([int]$noz, [string]$msText) {
    $r = Get-HeadOutputGate
    if ($null -ne $r) { return $r }
    $ms = 120
    $msOk = $true
    if ($msText) {
        $msParsed = 0
        if ([int]::TryParse($msText, [ref]$msParsed)) { $ms = $msParsed } else { $msOk = $false }
    }
    if (-not $msOk -or $ms -lt 20 -or $ms -gt 300) { return (New-ActuatorRefusal "Purge ms must be a whole number from 20 to 300 - nothing was sent.") }
    if (-not ($noz -ge 1 -and $noz -le $headCfg.nozzle_count)) { return $null }
    $prevBusy = $script:busyWhat
    $script:busyWhat = "purging"
    # Set once the blow's closing has been decided below. A handler that throws before then leaves a blow open, which
    # the finally closes (production-cycle plan step 7, review).
    $purgeDecided = $false
    try {
        if (-not (Send-VacuumFrame $noz $false)) {
            $purgeDecided = $true
            return (New-ActuatorRefusal "Head board command not delivered: the vacuum datagram for nozzle $noz could not be sent, so no blow was sent.")
        }
        # The gap before the blow (20 ms, as before), served in slices.
        $purgeStopped = Wait-SlicesServingStop 20
        $opened = $false
        $openRefused = $null
        if (-not $purgeStopped) {
            # Registered before the opening frame leaves (Start-BlowPair): a STOP from here on sends this blow's closing frame.
            $opened = Start-BlowPair $noz
            # A STOP that the gate refused the opening for (it arrived after the gap's last slice) left nothing registered and
            # nothing open, so the purge neither waits the blow time nor sends a closing frame, and it names the STOP
            # (review of 2026-10-21). An opening frame that did not leave for any other reason is handled as before.
            if (-not $opened) { $openRefused = Get-StopRefusal }
            if ($null -eq $openRefused) { $purgeStopped = Wait-SlicesServingStop $ms }
        }
        if ($null -ne $openRefused) {
            $machineState.valves["b_$noz"] = [bool]($null -ne $script:blowOpen -and $script:blowOpen.Contains($noz))
            $machineState.last = "Purge on nozzle ${noz} was refused, and no blow was sent: " + $openRefused.text
        } elseif ($purgeStopped) {
            # A STOP was served and answered. The stop core sent the closing frame, and forgot the nozzle only if that frame
            # left this PC; the valve belief follows the registration.
            $machineState.valves["b_$noz"] = [bool]($null -ne $script:blowOpen -and $script:blowOpen.Contains($noz))
        } else {
            $closed = End-BlowPair $noz
            if ($closed) {
                # Sent, not confirmed: the head board acknowledges nothing.
                if ($opened) {
                    $machineState.last = "Purge sent on nozzle $noz ($ms ms pulse); the head board acknowledges nothing."
                } else {
                    $machineState.last = "Purge on nozzle ${noz}: its opening frame did not leave this PC; no blow was sent."
                }
            } else {
                $machineState.last = "Purge on nozzle ${noz}: its closing frame did not leave this PC, so the blow may still be open. It stays registered, and the next STOP sends its closing frame."
            }
        }
        $purgeDecided = $true
    } finally {
        # Closes a blow that an exception left open, once, through the stop core's own send. A STOP that closed it has
        # forgotten it, and a blow whose closing frame did not leave stays registered; neither is sent a second time here.
        if (-not $purgeDecided) {
            try {
                if ($null -ne $script:blowOpen -and $script:blowOpen.Contains($noz) -and (Send-StopFrame $null "head" ("00" + ($noz + 12) + "q"))) {
                    [void]$script:blowOpen.Remove($noz)
                    $machineState.valves["b_$noz"] = $false
                }
            } catch { }
        }
        $script:busyWhat = $prevBusy
    }
    return $null
}

# Set the position counters so the gantry reads (xMm, yMm) where it stands now.
# X on the wire: xMm = x_sign * DPOS(0) / pulses_per_mm_x. Y: yMm = DPOS(1) / pulses_per_mm_y.
# $source records HOW this datum was obtained, and it is not decoration: a job may run off
# a switch home and may not run off a hand-push once a switch home is available. Values:
#   "switch_home"   - the controller found both home switches. The only self-sufficient one.
#   "mark"          - recovered from the reference mark by the top camera, no motion.
#   "corner_manual" - the gantry was pushed into the rear-right corner by hand.
# ---- The identity of a datum (P1, 2026-11-11) ------------------------------------------------------------------------------
# A datum has two ids, and they answer two different questions.
#   datum_id       WHICH FRAME the counters are in: what a stored point is compared with (Test-DatumSameFrame).
#   datum_event_id WHICH SET-DATUM CALL made them: new every time, a Reset included.
# Until P1 both were one random id, new at every Set-Datum. That made every Reset a new "datum", so every taught point (80 feeders, the
# reject station, the board touches) was called «another datum» after each Reset or restart, a warning that fires every day and is
# read by nobody. A Reset from the home switches does not land on the same PULSE (its repeatability has never been measured: the
# reference check, POST /api/frame/check, is what measures it), but it lands in the same FRAME: the same switch edges name the same
# corner. So a home-switch datum's datum_id is a SIGNATURE of what places the counter's origin, and two Resets with the same setup
# are the same frame. mark and corner_manual datums are not reproducible, so each keeps a one-off id.
#
# WHAT PLACES THE ORIGIN, read off the homing cycle (the Reset route, Invoke-GantryHome, Get-HomedCoordinate): the counter is written
# so that the point where the home input CLEARS on the creep reads the homed coordinate (Get-HomedCoordinate: the stroke less the gap
# at the end the switch is, or the gap), in the corner frame, through x_sign and the pulses per mm. So the signature holds: which
# input each home switch is on, the raw level each reads while triggered (the home search compares the input with it to tell which EDGE of the
# switch it is on, so a flipped level lands the origin on the other edge: added by the P1 review round, which is why the text starts v=2),
# which end each is at, each gap, each stroke, x_sign, the pulses per mm, the stop position after the homing (see below) and the creep speed
# (the edge is found while creeping, so its place leans on that speed). Change any and the frame is taken to have moved, and every point
# taught under the old value is STALE (a different id, so Test-DatumSameFrame says «other»). A v=1 id, if one was ever stored, therefore reads
# as another frame: the safe direction.
# THE STOP POSITION after the homing (homing.x_stop_from_home_mm / y_stop_from_home_mm) IS in the signature, because the owner's rule for
# this change is that a changed stop position MUST make the taught points stale. ⚠ Read honestly, the homing code does not say it moves them:
# the counters are named at the sensor's corner (Reset, step 4) before the gantry goes out to the stop position (step 5), so on that reading
# the stop position only decides where the gantry WAITS. It is kept in anyway, on purpose: a stale flag raised for a figure that did not
# move the frame costs one re-teach, and a flag NOT raised for one that did would leave a mis-placed part with nothing said. Nobody has
# measured which it is (the reference check measures what a Reset does to a point, not what a changed stop position does). If the owner
# decides the stop position is not a frame input, it is two lines here, one test and a new signature version.
# WHAT DOES NOT: the soft limits (a limit is not where the origin is) and the park position (a station, taught on its own).
# What it cannot see: a switch moved, a flag bent, a belt that slipped, a counter that lost pulses. The reference check measures the
# sum of those after a Reset; nothing here detects them.
# ⚠ Not a safety function, and it adds none: it makes a Reset's frame comparable, it does not make a position right. Residuals,
# restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host);
# racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift
# is unproven. The homing repeatability is NOT MEASURED.
# The values of the signature as text, "key=value;...", in the invariant culture, starting "v=2": a signature that gains or loses a
# field is a new version and every id changes (documented, deliberate). Pure: it reads its two arguments ($cal and $homingCfg).
function Get-HomeFrameSignature($calCfg, $homeCfg) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $fmt = {
        param($v)
        if ($null -eq $v) { return "null" }
        if ($v -is [bool]) { return $(if ($v) { "true" } else { "false" }) }
        if ($v -is [ValueType] -and -not ($v -is [char])) {
            try { $d = [double]$v } catch { return "nan" }
            if ($d -eq 0) { return "0" }
            return $d.ToString("R", $inv)
        }
        return [string]$v
    }
    $pairs = @(
        @('x_sensor_in', $homeCfg.x_datum_in), @('y_sensor_in', $homeCfg.y1_datum_in),
        @('x_sensor_level', $homeCfg.x_home_active_level), @('y_sensor_level', $homeCfg.y1_home_active_level),
        @('x_home_dir', $homeCfg.x_home_dir), @('y_home_dir', $homeCfg.y_home_dir),
        @('x_home_gap_mm', $homeCfg.x_home_gap_mm), @('y_home_gap_mm', $homeCfg.y_home_gap_mm),
        @('x_stroke_mm', $calCfg.x_total_stroke_mm), @('y_stroke_mm', $calCfg.y_total_stroke_mm),
        @('x_sign', $calCfg.x_sign),
        @('x_pulses_per_mm', $calCfg.pulses_per_mm_x), @('y_pulses_per_mm', $calCfg.pulses_per_mm_y),
        @('x_stop_from_home_mm', $homeCfg.x_stop_from_home_mm), @('y_stop_from_home_mm', $homeCfg.y_stop_from_home_mm),
        @('creep_speed', $homeCfg.creep_speed)
    )
    $parts = @('v=2')
    foreach ($p in $pairs) { $parts += ($p[0] + "=" + (& $fmt $p[1])) }
    return ($parts -join ";")
}

# The identity a datum taken now from `source` gets: @{ id; event_id; stable; signature }. event_id is new every call. id is the
# home-switch frame's signature hash ("sh-" and ten hex digits of the SHA-256 of Get-HomeFrameSignature) for source switch_home, and
# the event id itself for any other source. Reads its three arguments, writes nothing, sends nothing.
function New-DatumIdentity([string]$source, $calCfg, $homeCfg) {
    $event = [guid]::NewGuid().ToString("N").Substring(0, 12)
    $out = @{ id = $event; event_id = $event; stable = $false; signature = $null }
    if ($source -ceq "switch_home") {
        $sig = Get-HomeFrameSignature $calCfg $homeCfg
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sig)) } finally { $sha.Dispose() }
        $out.id = "sh-" + ([System.BitConverter]::ToString($hash)).Replace("-", "").ToLowerInvariant().Substring(0, 10)
        $out.stable = $true
        $out.signature = $sig
    }
    return $out
}

function Set-Datum([double]$xMm, [double]$yMm, [string]$source = "corner_manual") {
    Zmc-Exec "STOPTASK 0" | Out-Null
    foreach ($ax in 0, 1, 2) { Zmc-Exec "BASE($ax)" | Out-Null; Zmc-Exec "UNITS=1" | Out-Null }
    $px = [int][Math]::Round($cal.x_sign * $xMm * $cal.pulses_per_mm_x)
    $py = [int][Math]::Round($yMm * $cal.pulses_per_mm_y)
    [void](Set-GantryCounters $px $py)
    $machineState.datum_set = $true
    $machineState.datum_source = $source
    # A datum sets the carriage's position again, so it lifts the refusal of an off-target move (Get-GantryOffTargetRefusal;
    # production-cycle plan step 12, review of 2026-10-21). Every datum route comes through here.
    $script:gantryOffTarget = $null
    $script:gantryLastGoto = $null
    # The identity (New-DatumIdentity, P1 2026-11-11). It used to be a new random id for every datum, "because a Reset lands within the
    # homing repeatability, not on the same pulse, so a position from before it is not one from after it". That REVERSAL is recorded
    # in docs/SAFETY-RESIDUALS.md (2026-11-11): a Reset from the home switches is the same FRAME, within a repeatability nobody has
    # measured (the reference check measures it), so its datum_id is the frame's stable signature; the per-event uniqueness this
    # comment used to speak of is datum_event_id, new at every call, in memory and in the datum.set journal event.
    $ident = New-DatumIdentity $source $cal $homingCfg
    $machineState.datum_id = [string]$ident.id
    $machineState.datum_event_id = [string]$ident.event_id
    $machineState.datum_stable = [bool]$ident.stable
    $script:datumSignature = $ident.signature
    $machineState.datum_at = (Get-Date).ToUniversalTime().ToString("o")
    # How many limit reports the gantry board had made when this datum was set (step 21 review): a stop recovery forgives the reports made before
    # the datum of its Reset, which re-homed the gantry, and none after it. Memory only.
    $dlt = [long]0
    if ($null -ne $script:boardLimitTokens) { $dlt = [long]$script:boardLimitTokens }
    $script:datumLimitTokens = $dlt
    Write-Journal "datum.set" $source @{ source = $source; id = $machineState.datum_id; event_id = $machineState.datum_event_id; stable = [bool]$machineState.datum_stable; signature = $ident.signature; x_mm = $xMm; y_mm = $yMm } "gantry"
}

# Write the three gantry position counters, in pulses, with the Y2 link OUT of the way: the
# link is cancelled, the counters written, the link taken again. Only counters change and the
# axes are idle, so nothing moves. Returns $true when Y2 is linked again afterwards.
#
# ⚠⚠ Never written with the link in place: whether this controller's CONNECT treats a
# REDEFINITION of Y1's position as motion for Y2 is not documented in this repo, and since
# 2026-10-18 it is not measured either (the arm-time probe was removed by the owner's
# decision once nothing redefined a linked axis - docs/SAFETY-RESIDUALS.md). This is the only
# place the server writes a gantry counter; anything that needs to must come through here.
function Set-GantryCounters([int]$px, [int]$py) {
    Zmc-Exec "BASE(2)" | Out-Null
    Zmc-Exec "CANCEL(2)" | Out-Null
    foreach ($pair in @(@(0, $px), @(1, $py), @(2, -$py))) {
        Zmc-Exec ("BASE(" + $pair[0] + ")") | Out-Null
        Zmc-Exec ("DPOS=" + $pair[1]) | Out-Null
        Zmc-Exec ("MPOS=" + $pair[1]) | Out-Null
    }
    return (Lock-Gantry)
}

# The coordinate of the point where an axis's home search ends, in the corner frame this
# server has always used (rear-right corner = X at full stroke, Y at 0). Derived from which
# end the sensor is at, so a switch home lands in the SAME frame as the corner reference it
# replaces, and every taught position (mark, park, feeders) keeps its meaning.
function Get-HomedCoordinate([string]$axis) {
    if ($axis -eq "x") {
        if ($homingCfg.x_home_dir -gt 0) { return ($cal.x_total_stroke_mm - $homingCfg.x_home_gap_mm) }
        return $homingCfg.x_home_gap_mm
    }
    if ($homingCfg.y_home_dir -gt 0) { return ($cal.y_total_stroke_mm - $homingCfg.y_home_gap_mm) }
    return $homingCfg.y_home_gap_mm
}

function Get-MachineOriginView {
    # Configuration only, from the repo / machine-state defaults. Does not set datum, write
    # DPOS, or move. Rear-right corner is X = full stroke, Y = 0. Vendor origin is the
    # machine origin (no frame offset). HARDWARE-FINDINGS.md sections 17.8d-17.8g.
    $homeX = Get-HomedCoordinate "x"
    $homeY = Get-HomedCoordinate "y"
    $stopX = $homeX - $homingCfg.x_home_dir * $homingCfg.x_stop_from_home_mm
    $stopY = $homeY - $homingCfg.y_home_dir * $homingCfg.y_stop_from_home_mm
    return [ordered]@{
        frame = "rear-right corner: X at full stroke, Y at 0. Vendor origin is the machine origin (no frame offset)."
        source = "HARDWARE-FINDINGS.md sections 17.8d-17.8g; machine-state.json calibration, homing and gantry; webui-server defaults. No coordinates were invented."
        controller = "ZMotion ZMC303X"
        x_sign = [int]$cal.x_sign
        x_home_dir = [int]$homingCfg.x_home_dir
        y_home_dir = [int]$homingCfg.y_home_dir
        x_total_stroke_mm = [double]$cal.x_total_stroke_mm
        y_total_stroke_mm = [double]$cal.y_total_stroke_mm
        home_mm = [ordered]@{ x = [double]$homeX; y = [double]$homeY; x_end = "right"; y_end = "rear"; x_gap_mm = [double]$homingCfg.x_home_gap_mm; y_gap_mm = [double]$homingCfg.y_home_gap_mm }
        sensor_stop_mm = [ordered]@{ x = [Math]::Round([double]$stopX, 2); y = [Math]::Round([double]$stopY, 2); x_from_home_mm = [double]$homingCfg.x_stop_from_home_mm; y_from_home_mm = [double]$homingCfg.y_stop_from_home_mm }
        park_mm = [ordered]@{ x = [double]$gantryCfg.park_x_mm; y = [double]$gantryCfg.park_y_mm }
        soft_limits_mm = [ordered]@{ x_min = [double]$cal.x_min_safe_mm; x_max = [double]$cal.x_max_safe_mm; y_min = [double]$cal.y_min_safe_mm; y_max = [double]$cal.y_max_safe_mm }
        live_datum_set = [bool]$machineState.datum_set
        reset_home_plan = [ordered]@{
            home_sensors_mm = [ordered]@{ x = [double]$homeX; y = [double]$homeY }
            after_home_stop_mm = [ordered]@{ x = [Math]::Round([double]$stopX, 2); y = [Math]::Round([double]$stopY, 2) }
            park_mm = [ordered]@{ x = [double]$gantryCfg.park_x_mm; y = [double]$gantryCfg.park_y_mm }
            note = "A successful Reset Home names the rear-right sensors as (680, 0) in this frame, then moves to the after-home stop (566.67, 135). Park remains (567.7, 132.6). This plan is what Reset uses; the live datum is not written until that Reset completes."
        }
        note = "These are the configured origin, stop-from-home and park figures stored in this checkout and used by Reset Home. The live datum is not set until the operator presses Reset / Home. This object does not move the machine or write DPOS."
    }
}


# Everything that stops /api/datum/home from being a real homing cycle, as a list of
# sentences. Empty list = it can run. This is what the UI shows instead of a button that
# would refuse, so it has to name the missing thing, not just say "not configured".
function Get-HomingBlockers {
    $why = @()
    # Reset Home is not locked on the prior sensor-check flags (method, x_input_confirmed,
    # y1_input_confirmed) or on a polarity that has not yet been recorded. The sensor check
    # remains available as an optional confirmation. Inputs and the search bound are still
    # required: without them there is no switch to search for.
    if ($null -eq $homingCfg.x_datum_in) { $why += "homing.x_datum_in is not set: no ZMC input is named for the X home switch." }
    if ($null -eq $homingCfg.y1_datum_in) { $why += "homing.y1_datum_in is not set: no ZMC input is named for the Y home switch." }
    if ($homingCfg.search_max_mm -le 0) { $why += "homing.search_max_mm must be positive: it is the only bound on a search that never finds its switch." }
    return $why
}

# Raw ?IN() level treated as "sensor triggered". Recorded by the sensor check when it has run;
# otherwise the dark-ON default of the fitted EE-SX672 (ON / -1 when the flag is in the slot).
function Get-HomeActiveLevel([string]$axis) {
    if ($axis -eq "x") {
        if ($null -ne $homingCfg.x_home_active_level) { return [int]$homingCfg.x_home_active_level }
        return -1
    }
    if ($null -ne $homingCfg.y1_home_active_level) { return [int]$homingCfg.y1_home_active_level }
    return -1
}

# Configured origin and the documented end-stop map, for /api/status. Values come from
# this checkout only. Neither call moves the machine or sets the live datum.
$machineState.machine_origin = Get-MachineOriginView
$machineState.end_stops = Get-EndStopsStatus

# -----------------------------------------------------------------------------
# Admin Teach session and operator teaching routes (ported onto this Studio).
# The session is NOT machine ARM. Motion endpoints still require the machine
# to be armed / gantry-ready where they move, and they never arm it themselves.
# Hardware E-Stop is unchanged.
# -----------------------------------------------------------------------------
if ($null -eq $script:adminTeach) {
    $script:adminTeach = @{ armed = $false; operator = ""; ack = $false; armed_at = $null; last = $null }
}

function Test-AdminTeachFresh {
    if (-not $script:adminTeach.armed) { return $false }
    if ($null -eq $script:adminTeach.last) { return $false }
    return (([datetime]::UtcNow - [datetime]$script:adminTeach.last).TotalMinutes -lt 15)
}

function Touch-AdminTeach { if ($script:adminTeach.armed) { $script:adminTeach.last = [datetime]::UtcNow } }

function Get-AdminTeachView {
    $alive = [bool](Test-AdminTeachFresh)
    if ($script:adminTeach.armed -and -not $alive) {
        $script:adminTeach.armed = $false
        $script:adminTeach.ack = $false
    }
    return @{
        armed = [bool]$script:adminTeach.armed
        operator = [string]$script:adminTeach.operator
        ack = [bool]$script:adminTeach.ack
        expires_min = 15
        alive = [bool](Test-AdminTeachFresh)
    }
}

function Read-JsonRequestBody {
    $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Close() }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

function Get-AdminCamScale {
    # Top-camera mm-per-pixel / affine, if the 0201 plate calibration has set it.
    $xx = $gantryCfg.cam_xx; $xy = $gantryCfg.cam_xy; $yx = $gantryCfg.cam_yx; $yy = $gantryCfg.cam_yy
    if ($null -eq $xx -or $null -eq $yy) { return $null }
    return @{ xx = [double]$xx; xy = [double]($(if ($null -eq $xy) { 0 } else { $xy })); yx = [double]($(if ($null -eq $yx) { 0 } else { $yx })); yy = [double]$yy }
}

function Get-CameraFocusScore([string]$cam) {
    if ($cam -ne "top" -and $cam -ne "bottom") { $cam = "bottom" }
    try {
        $req = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:8082/api/camera/" + $cam + "/focus-score")
        $req.Method = "GET"
        $req.Timeout = 3000
        $resp = $req.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $txt = $sr.ReadToEnd()
            $sr.Close()
            return $txt | ConvertFrom-Json
        } finally { $resp.Close() }
    } catch {
        return $null
    }
}

function Send-AdminError([string]$msg, [string]$code = "admin_refused") {
    Send-Refusal $msg $code
}

function Require-AdminTeachSession {
    if (-not (Test-AdminTeachFresh)) {
        Send-AdminError "Admin Teach session is not armed, or it expired after 15 minutes idle. Arm the teach session first (this does not ARM the machine)." "admin_session"
        return $false
    }
    Touch-AdminTeach
    return $true
}


# Whether a real homing cycle is available right now. When it is, a job no longer starts
# off a hand-pushed corner reference: the owner's point on 2026-10-17 was that the manual
# confirmations were a workaround for not knowing the sensors existed, and they should
# retire once the sensors are proven.
function Test-SwitchHomeAvailable {
    return (@(Get-HomingBlockers).Count -eq 0)
}

# Controller direction of each axis's home search, from where the sensor physically is.
# X: cal.x_sign maps operator X+ to the wire (-1 on this machine: right = negative DPOS(0)).
# Y: operator Y+ (front) is positive DPOS(1).
function Get-HomeCtrlDir([string]$axis) {
    if ($axis -eq "x") { return [int]($cal.x_sign * $homingCfg.x_home_dir) }
    return [int]$homingCfg.y_home_dir
}

# ---------------------------------------------------------------------------------------
# ⚠⚠ Serving STOP while a homing cycle is watched.
#
# This server answers one request at a time, and a homing cycle holds that one thread for up
# to a minute per axis. Until 2026-10-18 nothing else was answered in that minute - /api/stop
# included - so the page's STOP button did nothing while the gantry searched for its sensor.
# While a homing move is watched, the NEXT request is now taken asynchronously: STOP (or
# disarm) is carried out at once and answered, a status poll gets the current state, and
# anything else is refused as busy. The main loop picks up a request taken this way.
#
# Production-cycle plan step 6 (2026-10-19): park, the move to the bottom camera and the purge
# watch the same way, through Wait-IdleServingStop and Wait-SlicesServingStop. The absolute move
# (/api/moveto) does not wait at all: it sends its MOVE and answers, so there is nothing to watch.
# $script:busyWhat names what holds the thread for the busy answer ('homing' by default).
#
# ⚠ Only the waits named above watch like this. The E-stop is single-channel and needs a person;
# it remains the only stop that reaches all three controllers. There is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the
# soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the
# head board's Z lifts (the effect of 106r is unproven).
$script:pendingCtx = $null
# The requests the main loop has taken and not yet served, in the order it serves them: a STOP or
# disarm first, and a state-changing request that arrived before a STOP is refused, not kept
# (Add-WaitingRequest). Test-StopRequested takes the listener's completed request into it first, so a
# request that queued behind a long handler is answered as busy in a wait, not served after it.
$script:readyRest = New-Object System.Collections.ArrayList
# The most requests one pass takes, and how long a pass waits for the first. The wait is what
# makes the tick run about every 50 ms while the server is idle.
$script:readyMax = 32
$script:requestWaitMs = 50
# Whether a run holds the machine (running, pausing or paused). Set by the executor in cycle.ps1 (Start-Run, and cleared by
# Stop-ActiveRun, Complete-Run and Abandon-Run); Start-Run is called by POST /api/run/start and by nothing else (plan step 19).
$script:runActive = $false
# The monotonic time of the newest /api/status (or /api/run/status) request that reached the server, stamped when the request is QUEUED
# (Add-WaitingRequest), so a poll waiting behind a long handler still counts as the console being there. $null until the first. Read by
# the executor's console-presence check (Update-RunPresence, cycle.ps1), which pauses a running run when it is 10 s old.
$script:consolePollMs = $null
# The run (plan step 18): the executor's state, or $null when there has been no run. $script:runOpHook is the tests' seam: a
# scriptblock called after each op that completed (scripts/test_cycle_sim.ps1). Nothing in the server sets it.
$script:run = $null
$script:runOpHook = $null
# Limit tokens (x+, x-, y+, y-) the gantry board has reported since the server started, and the last one: counted by
# Add-BoardReportRecord, read by the executor's watch (Get-RunWatchProblem). A count, not a state: nothing here clears it.
$script:boardLimitTokens = [long]0
# The count above at the moment the current datum was set (Set-Datum): a stop recovery's baseline for the limit watch. Memory only.
$script:datumLimitTokens = [long]0
$script:boardLimitLast = ""
$script:busyWhat = "homing"
# How the last Wait-IdleServingStop ended: 'idle', 'stopped' (a STOP was served and answered, so
# the caller ends its request) or 'timeout' (Stop-HomingSearch has been sent; the caller enters
# its safe state with its own cause).
$script:idleWaitOutcome = "idle"
# The nozzles whose blow pair this server has opened and not yet closed: nozzle -> $true. The
# stop core sends each one's closing frame, 00<n+12>q, and removes it once that frame has left
# (Send-StopBoardFrames). The purge sets it before its opening frame leaves. Synchronized since
# production-cycle plan step 10: the second stop door's runspace reads it too, and copies its keys
# under its lock (Send-StopBoardFrames, and the door's own copy in $stopSentinelWorker).
$script:blowOpen = [hashtable]::Synchronized(@{})
# The gantry move the arrival read-back awaits (Start-GantryMoveTo): { px, py, t0, predictedMs, deadlineMs }, or $null.
# Forgotten by Invoke-Stop (before its first stage), by the read-back once the move has arrived or been judged off target, and
# by a move that was refused. Its outcome is kept in $script:gantryLastOutcome (production-cycle plan step 12).
$script:gantryTarget = $null
$script:gantryLastOutcome = $null
# The text of the last gantry move that ended off target, or $null. While it is set, every motion that starts a MOVE is
# refused (Get-GantryOffTargetRefusal) until Set-Datum sets the datum again (production-cycle plan step 12, review of
# 2026-10-21). Nothing is stopped by it.
$script:gantryOffTarget = $null
# The pulses at which the last COMMANDED move to a point (Start-GantryMoveTo) ended, @{ px; py }, or $null (P1 fix round, 2026-11-11). Read only by the
# reference check, which refuses a counter that is exactly there. Cleared by a jog and by every Set-Datum. It decides no motion.
$script:gantryLastGoto = $null
# The first refusal of a ZMC write in the current profile or base write (Note-ZmcWrite), or $null. Read and cleared by
# Set-GantryProfileChecked and Set-GantryBaseChecked, which refuse the move.
$script:axisWriteRefusal = $null

# ---- The second stop door: its state (production-cycle plan step 10) ----------------------------
# A second way in for a STOP that does not wait for this server's main thread: an HttpListener on
# Port+1 (8081, or 8086 after the 8085 fallback), in a runspace of its own ($stopSentinelWorker,
# started by the top-level statements below the main listener). On a POST /stop from an allowed
# origin it halts the feeder queue and sends the queued feeders' rest frames, 106r to the head
# board, the closing frame of every open blow pair, and 101n, 102n and 106r to the gantry board,
# each on a socket of its own, and then answers 202. It never calls zmotion.dll, never touches
# $machineState and never reaches the ZMC. The main thread carries the rest of the stop out
# (Invoke-SentinelStopIfRequested): the stop core again, so that the last frame on each link is a
# stop frame, and then RAPIDSTOP(2) and WDOG=0 on the ZMC.
#
# ⚠⚠ This is NOT a safety function. It sends the same frames as the stop core does, none of them is
# acknowledged, and it reaches the ZMC only through the main thread, a little later. Any process on
# this PC that can reach localhost can stop the machine through it: that is accepted, because a stop
# is the harmless direction. The standing residuals are unchanged: the E-stop is single-channel and
# needs a person, and it is the only stop known to reach all three controllers; there is no external
# device monitoring (EDM); no guard interlock; no controller or drive enforces a travel limit (the
# soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head
# board's Z lifts (the effect of 106r is unproven). Until production-cycle plan step 12 the actuator
# routes do not refuse while a STOP from this door waits for the main thread, so a command served in
# that interval still runs.
#
# The state both threads share. Every field either thread writes is written under $stopSync.lock,
# except the listener's own status (bound, bindCode, bindError, boundUtc, bindTries), which only the
# runspace writes and the main thread reads:
#   requested, handled: STOPs the door has accepted, and how many the main thread has carried out.
#     requested > handled (Test-StopFlag) is a STOP the main thread has not yet served.
#   pending: the frames the door has sent since the main thread last took them, in a record shaped
#     like the stop core's (t0, frames, cancelled, req), so the journal's stop.software lists them.
#   refusals, refused: POSTs refused for their origin or site, counted and kept for the journal
#     (at most 64 kept between two ticks, and the rest counted in refusedDropped).
#   blowOpen: the open blow pairs, shared with the purge. The door sends each one's closing frame and
#     leaves it registered. A pair the door forgot after its frame left would be lost if the purge
#     opened it again just after: the stop would then never close that blow. The main thread's own
#     stop sends the closing frame again and forgets the nozzle once it has left.
#   halt, at, source: informational. halt is set by every stop and cleared by Invoke-Arm, as the feeders' halt is, but
#     the feeder worker reads $feederSync.halt, which the door sets too. at and source are the last accepted STOP's time
#     and origin. Nothing reads them yet; the journal's record of the STOP is the pending record above.
$stopSync = [hashtable]::Synchronized(@{
    lock = New-Object System.Object
    run = $true
    bound = $false
    bindError = ""
    bindCode = ""
    bindTries = [long]0
    boundUtc = ""
    # The port the door listens on (Port+1, set below once the main listener's port is known) and the
    # main server's port, whose origins it accepts.
    port = 0
    mainPort = 0
    # Send-Head-Udp's and Send-Gantry-Udp's destinations, as the stop core's: the server's own $headPort (Send-Head-Udp
    # reads that variable, and a test that points it at loopback is followed here; a literal would not be) and $GantryIp.
    # The gantry port is $feederSync.gantryPort, which both threads read.
    headIp = [string]$HeadIp
    headPort = [int]$headPort
    gantryIp = [string]$GantryIp
    feeder = $feederSync
    clock = $monoClock
    blowOpen = $script:blowOpen
    requested = [long]0
    handled = [long]0
    halt = $false
    at = $null
    source = ""
    pending = $null
    refused = [long]0
    # Refusals that were not kept, because 64 were already waiting for the tick. Reported as sentinel_refused_dropped.
    refusedDropped = [long]0
    refusals = (New-Object System.Collections.ArrayList)
    # The text of Send-Head-Udp and Send-Gantry-Udp, which the door's runspace defines for itself (below).
    senderText = ""
})
# The text of the two board senders, handed to the door's runspace. A failure leaves it empty, and the
# door then does not listen rather than accept a STOP it cannot send.
$stopSync.senderText = $(try { "function Send-Head-Udp {`n" + ${function:Send-Head-Udp}.ToString() + "`n}`nfunction Send-Gantry-Udp {`n" + ${function:Send-Gantry-Udp}.ToString() + "`n}" } catch { "" })

function Write-JsonTo($resp, $obj) {
    $resp.AddHeader("Cache-Control", "no-store, max-age=0")
    $resp.ContentType = "application/json; charset=utf-8"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 5))
    $resp.ContentLength64 = $bytes.Length
    $resp.OutputStream.Write($bytes, 0, $bytes.Length)
    $resp.Close()
}

# The software stop, shared by /api/stop and by the homing watch below. $via and $path are for
# the journal only (which stop this was, and the request that asked for it); empty means the
# request being served, /api/stop. They change nothing the stop does.
# Production-cycle plan step 5: the stop itself is the stop core's (Invoke-Stop), the same as
# every other cause's: the vendor boards' frames first (the feeders to rest, 106r to the head
# board, 101n/102n/106r to the gantry board: the vendor's X / Y jog stops, udp-protocol.md
# §10.21, and its limit-alarm stop, smt_link::udp SOFT_STOP_BOTH_BOARDS), then the ZMC. 106r is
# read from context, not from a capture, so it is sent alongside the jog stops, never instead of
# them. Vacuum is left as it is, so held parts are not dropped onto the board.
# $cause is the safe state's cause for the journal (production-cycle plan step 10): 'software_stop' for every STOP
# the page's button sends, and 'sentinel_stop' for a STOP the second stop door took (Invoke-SentinelStopIfRequested).
# It changes nothing the stop does.
function Invoke-SoftwareStop([string]$via = "", [string]$path = "", [string]$cause = 'software_stop') {
    $stopVia = $(if ($via) { $via } else { ([string]$script:journalRoute).TrimStart("/") })
    $script:lastStop = $null
    Invoke-Stop "Software STOP" $cause $stopVia
    $machineState.homing_active = $false
    $frames = @(); $notSent = @(); $zmcSent = $false
    if ($null -ne $script:lastStop) {
        foreach ($fr in @($script:lastStop.frames)) {
            if ($fr.ok -eq $false) { $notSent += [string]$fr.f } else { $frames += [string]$fr.f }
            if ($fr.f -eq "RAPIDSTOP(2)") { $zmcSent = $true }
        }
    }
    $machineState.last = "SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), " +
        $(if ($zmcSent) { "then RAPIDSTOP(2) and WDOG=0 to the ZMC. " } else { "and nothing to the ZMC, which is not connected. " }) +
        $(if ($notSent.Count) { "NOT SENT (this PC could not send them): " + ($notSent -join ", ") + ". " } else { "" }) +
        "WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving."
    # Recorded after the stop, never before it. frames_sent are the commands this stop SENT, in
    # the order sent (the stop core's record, $script:lastStop): the board frames first, the
    # feeders' rest frames among them, then the ZMC's only while it was connected
    # (Disable-Drives sends nothing otherwise), and after WDOG=0 the Y2 relink Lock-Gantry sends
    # when it sends one (BASE(2), AXIS_MODE=0, CLUTCH_RATE, CONNECT), which gears Y2 to Y1 again
    # with the drives off. A board frame this PC could not send is listed apart (frames_not_sent).
    # The read-only queries (?...) are not listed.
    # Nothing acknowledges any of them, so the record says sent, and keeps what the page was
    # shown apart (shown). journalStopReq marks this request as one that took a stop.
    # ⚠ A record of the request, not a safety function: this stop reaches no head Z lift or
    # rotation (not_reached), and the single-channel E-stop, which needs a person, remains the
    # only stop that reaches all three controllers. The other residuals: the journal block.
    $script:journalStopReq = $script:journalReq
    $journalData = @{
        via = $stopVia
        path = $(if ($path) { $path } else { [string]$script:journalRoute })
        frames_sent = $frames
        not_reached = "head Z lifts and rotations"
        zmc_connected = [bool]$controllerConnected
        shown = [string]$machineState.last
    }
    if ($notSent.Count) { $journalData.frames_not_sent = $notSent }
    Write-Journal "stop.software" "Software STOP: stop frames sent, none acknowledged." $journalData "machine"
}

# Whether a request is STOP-class, which the server serves ahead of the requests queued after it: /api/stop,
# and /api/arm unless it arms (on=1). A state-changing request queued before it is refused as superseded
# (Add-WaitingRequest). Shared by Test-StopRequested and by the main loop's drain (production-
# cycle plan step 7), so both agree on what a STOP is. Returns $true or $false, nothing else.
function Test-IsStopRequest($ctx) {
    $path = $ctx.Request.Url.AbsolutePath
    return (($path -eq "/api/stop") -or ($path -eq "/api/arm" -and $ctx.Request.QueryString["on"] -ne "1"))
}

# Whether a path is under /api/. The test ignores case, because every route below compares its path with -eq, which does: a request for
# /API/run/start reaches the same handler as /api/run/start, so a check that took only the lower-case spelling for an API request would
# let the upper-case one past it (the cross-origin check, the read-only test, the busy allowlist). Ordinal, so no culture can change what
# a letter is. Pure: reads the string only. Returns $true or $false, nothing else.
# ⚠ Not a safety function: it names which requests the origin check and the queue's STOP rules apply to. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
# drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift
# is unproven.
function Test-IsApiPath([string]$path) {
    if ([string]::IsNullOrEmpty($path)) { return $false }
    return $path.StartsWith("/api/", [System.StringComparison]::OrdinalIgnoreCase)
}

# Whether a request changes nothing when it is served: a GET of a page (anything outside /api/), and a
# status poll (the machine's, and the run's: GET /api/run/status, plan step 19). A state-changing request that arrived before a STOP is
# refused; these are not. A path under /api/ is recognised whatever the case of its letters (Test-IsApiPath), so /API/jog is not
# mistaken for a page.
function Test-IsReadOnlyRequest($ctx) {
    if ([string]$ctx.Request.HttpMethod -ne "GET") { return $false }
    $path = [string]$ctx.Request.Url.AbsolutePath
    return ((-not (Test-IsApiPath $path)) -or ($path -eq "/api/status") -or ($path -eq "/api/run/status"))
}

# Whether a request is the console looking at the machine: a poll of /api/status or of /api/run/status, by any method (the page
# POSTs some of its refreshes). The server stamps the time of the newest one when it is queued (Add-WaitingRequest), and the executor
# pauses a running run when the stamp is 10 s old (Update-RunPresence, cycle.ps1: the console-presence pause, plan step 19).
# Reads nothing but the request's path. Returns $true or $false, nothing else.
function Test-IsConsolePoll($ctx) {
    $path = [string]$ctx.Request.Url.AbsolutePath
    return (($path -eq "/api/status") -or ($path -eq "/api/run/status"))
}

# Whether a request is refused for coming from another site: an /api/ request from an origin other than this
# server's, one a browser marks as cross-site, and every OPTIONS. The same test as the drain's (Main loop,
# "Same-origin only"), applied when a request is queued, so that a foreign request is answered before it can
# wait behind others. The /api/ prefix is recognised whatever the case of its letters (Test-IsApiPath): the routes ignore case, so a
# check that did not would let /API/run/start past the origin test and into the same handler (review of plan step 19, 2026-10-22).
function Test-IsForbiddenRequest($ctx) {
    $request = $ctx.Request
    $path = [string]$request.Url.AbsolutePath
    if (-not (Test-IsApiPath $path)) { return $false }
    $headers = $request.Headers
    if ($null -eq $headers) { return $false }
    $origin = $headers["Origin"]
    $fetchSite = $headers["Sec-Fetch-Site"]
    $allowedOrigins = @("http://localhost:$Port", "http://127.0.0.1:$Port")
    $badOrigin = ($origin -and ($allowedOrigins -notcontains $origin))
    $badSite = ($fetchSite -and ($fetchSite -ne "same-origin") -and ($fetchSite -ne "none"))
    return [bool]($request.HttpMethod -eq "OPTIONS" -or $badOrigin -or $badSite)
}

# The cross-origin refusal, answered when a request is queued: the same 403 and body the drain sends.
# Its journal record carries the request's path (Write-JournalOutsideRequest).
function Send-ForbiddenRequest($ctx) {
    $request = $ctx.Request
    $response = $ctx.Response
    $path = [string]$request.Url.AbsolutePath
    $origin = [string]$request.Headers["Origin"]
    $fetchSite = [string]$request.Headers["Sec-Fetch-Site"]
    $method = [string]$request.HttpMethod
    Write-JournalOutsideRequest $path { Write-JournalForbidden $origin $fetchSite $path $method }
    try {
        $response.StatusCode = 403
        $msg = [System.Text.Encoding]::UTF8.GetBytes("Forbidden: cross-origin request")
        $response.OutputStream.Write($msg, 0, $msg.Length)
        $response.Close()
    } catch {
        try { $response.Close() } catch {}
    }
}

# The refusal of a state-changing request that a STOP arrived after (production-cycle plan step 7, review
# of 2026-10-19). Nothing is run. Its record is written before the answer goes out, as Send-Refusal's is.
function Send-SupersededRequest($ctx) {
    $response = $ctx.Response
    $path = [string]$ctx.Request.Url.AbsolutePath
    $msg = "Superseded by a STOP that arrived after it - nothing was done."
    Write-JournalOutsideRequest $path { Write-Journal "refusal" $msg }
    try {
        $machineState.last = "REFUSED: $msg"
        $obj = @{}
        foreach ($k in $machineState.Keys) { $obj[$k] = $machineState[$k] }
        $obj.error = $msg
        Write-JsonTo $response $obj
    } catch {
        try { $response.Close() } catch {}
    }
}

# Journal records made for a request that is answered outside the drain: at intake, or in a wait's queue.
# They carry that request's path and request number 0, as the tick's and the listener's failures do. The
# route and number of the request being served are put back afterwards. Never throws.
function Write-JournalOutsideRequest([string]$path, [scriptblock]$record) {
    $savedRoute = [string]$script:journalRoute
    $savedReq = $script:journalReq
    try {
        $script:journalRoute = $path
        $script:journalReq = [long]0
        & $record
    } catch { }
    finally {
        $script:journalRoute = $savedRoute
        $script:journalReq = $savedReq
    }
}

# Queues one request the listener has handed over (production-cycle plan step 7, review). A cross-origin
# request is answered 403 and not queued. A STOP or a disarm goes ahead of the requests already queued, behind
# the STOPs that are; each state-changing request already queued arrived before it, so it is refused as
# superseded and is not run. Read-only requests stay queued. Any other request joins the end of the queue.
# ⚠ A STOP that arrives after this is served when the next queue check takes it: the drain checks before each
# request, a wait before each poll. The residual is in docs/SAFETY-RESIDUALS.md (step 7).
function Add-WaitingRequest($ctx) {
    if ($null -eq $script:readyRest) { $script:readyRest = New-Object System.Collections.ArrayList }
    if (Test-IsForbiddenRequest $ctx) { Send-ForbiddenRequest $ctx; return }
    # The console-presence stamp (plan step 19): a status poll that reaches the server counts as the console being there from the moment
    # it is queued, not the moment it is served, so a poll waiting behind a long handler is not mistaken for silence. A cross-origin
    # request was answered above and counts for nothing. Memory only.
    if (Test-IsConsolePoll $ctx) { $script:consolePollMs = [double](Get-MonoMs) }
    if (-not (Test-IsStopRequest $ctx)) { [void]$script:readyRest.Add($ctx); return }
    for ($i = $script:readyRest.Count - 1; $i -ge 0; $i--) {
        $waiting = $script:readyRest[$i]
        if (-not (Test-IsStopRequest $waiting) -and -not (Test-IsReadOnlyRequest $waiting)) {
            $script:readyRest.RemoveAt($i)
            Send-SupersededRequest $waiting
        }
    }
    $pos = 0
    while ($pos -lt $script:readyRest.Count -and (Test-IsStopRequest $script:readyRest[$pos])) { $pos++ }
    $script:readyRest.Insert($pos, $ctx)
}

# Takes the listener's request if one has arrived, without waiting for it, and queues it (Add-WaitingRequest).
# At most one per call, so a fake or busy listener cannot hold a call. Returns $true when one was taken.
function Take-OneCompletedRequest {
    # A listener that has been stopped (the server is shutting down) has nothing to take.
    if ($listener.IsListening -eq $false) { return $false }
    if ($null -eq $script:pendingCtx) { $script:pendingCtx = $listener.BeginGetContext($null, $null) }
    if (-not $script:pendingCtx.IsCompleted) { return $false }
    $taken = $script:pendingCtx
    $script:pendingCtx = $null
    $ctx = $listener.EndGetContext($taken)
    Add-WaitingRequest $ctx
    return $true
}

# Whether a request is queued for the drain. First the listener's completed requests are taken in, up to the
# queue's limit, so that a STOP which has arrived is queued ahead of the requests it supersedes before any of
# them is served.
function Test-QueuedRequest {
    try {
        while ($script:readyRest.Count -lt $script:readyMax -and (Take-OneCompletedRequest)) { }
    } catch {
        # The listener failed while a request was taken in. That is no request's error: it is recorded as the
        # listener's, as the pass's own catch records it, and the requests already queued are still served.
        $listenerError = $_
        Write-JournalOutsideRequest "listener" { Write-JournalException $listenerError "" "" }
    }
    return ($script:readyRest.Count -gt 0)
}

# Takes every request that is waiting, in one pass (production-cycle plan step 7). It waits up to $waitMs for
# the first request, then takes each one that has already arrived, up to $script:readyMax, and queues them in
# arrival order (Add-WaitingRequest). One BeginGetContext stays pending afterwards, for Test-StopRequested and
# the drain to take up as they go.
# ⚠ Not a safety function. A STOP that arrives after the batch was taken is served by the next queue check,
# which is before each request the drain serves and before each wait poll; the standing residuals (the E-stop
# is single-channel and needs a person; no external device monitoring; no guard interlock; racking undetected)
# are in docs/SAFETY-RESIDUALS.md.
function Get-ReadyRequests([int]$waitMs) {
    $batch = New-Object System.Collections.ArrayList
    try {
        if ($null -eq $script:pendingCtx) { $script:pendingCtx = $listener.BeginGetContext($null, $null) }
        $wait = $waitMs
        while ($batch.Count -lt $script:readyMax) {
            if (-not $script:pendingCtx.AsyncWaitHandle.WaitOne($wait)) { break }
            $taken = $script:pendingCtx
            $script:pendingCtx = $null
            [void]$batch.Add($listener.EndGetContext($taken))
            $script:pendingCtx = $listener.BeginGetContext($null, $null)
            $wait = 0
        }
    } finally {
        # A request already taken is queued even when the listener fails part way: the loop answers it.
        foreach ($ctx in $batch) {
            try { Add-WaitingRequest $ctx } catch { try { $ctx.Response.Close() } catch {} }
        }
    }
}

# Called from the homing watch loops, and from the waits of park, the bottom-camera move and the purge
# (production-cycle plan step 6). Returns $true when a STOP arrived (it has already been carried out and
# answered), $false otherwise. A request that is not a STOP is refused as busy with $script:busyWhat, which
# names what holds the thread, except a status poll, which is answered. The listener is looked at first
# (Take-OneCompletedRequest), so a STOP that has arrived is served ahead of the requests queued before it,
# and the state-changing requests that arrived before it are refused as superseded. A request the main loop
# took earlier and has not served yet is answered here, in its turn: it was waiting before this wait began.
function Test-StopRequested {
    # The second stop door first (production-cycle plan step 10): a STOP it accepted is carried out here, and the wait
    # ends with $true, so the caller answers the request it is waiting for. Looked up on the function drive, so that a
    # test which loads only some functions still runs this one. ⚠ Not a safety function. The standing residuals: the
    # E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there
    # is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the
    # soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing,
    # so a Z height is a belief; and no software stop is proven to reach the head board's Z lifts (the effect of 106r is
    # unproven).
    if ($null -ne ${function:Invoke-SentinelStopIfRequested} -and (Invoke-SentinelStopIfRequested)) { return $true }
    # A listener failure in the take is the listener's, not the waiting request's: it is recorded as route
    # listener with request number 0, as the drain's and the tick's are, and the wait goes on. While the
    # listener keeps failing no STOP can be taken; each check records the failure again, and the wait ends at
    # its own timeout or, for the purge, its pulse. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
    try { [void](Take-OneCompletedRequest) } catch {
        $listenerError = $_
        Write-JournalOutsideRequest "listener" { Write-JournalException $listenerError "" "" }
    }
    if ($null -eq $script:readyRest -or $script:readyRest.Count -eq 0) { return $false }
    $ctx = $script:readyRest[0]
    $script:readyRest.RemoveAt(0)
    $path = $ctx.Request.Url.AbsolutePath
    $isStop = Test-IsStopRequest $ctx
    $busyFor = [string]$script:busyWhat
    if (-not $busyFor) { $busyFor = "homing" }
    $busyText = "Busy: the gantry is " + $busyFor + ". Only STOP is served until it finishes."
    if ($isStop) {
        # Stop first, answer after: a stop is never refused and is carried out at once, but its answer
        # follows the stop core's own 300 ms WDOG wait (Disable-Drives). Until
        # production-cycle plan step 5 a RAPIDSTOP(2) went out here ahead of the stop; the stop
        # core now sends it after the board frames, as every other stop does. ⚠ Not a safety
        # function. The standing residuals: the E-stop is single-channel and needs a person, and
        # it is the only stop known to reach all three controllers; there is no external device
        # monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit
        # (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the
        # vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is
        # proven to reach the head board's Z lifts (the effect of 106r is unproven).
        Invoke-SoftwareStop $(if ($path -eq "/api/stop") { "homing_watch_stop" } else { "homing_watch_disarm" }) $path
    }
    try {
        $obj = @{}
        foreach ($k in $machineState.Keys) { $obj[$k] = $machineState[$k] }
        if (-not $isStop -and $path -ne "/api/status") {
            $obj.error = $busyText
        }
        Write-JsonTo $ctx.Response $obj
    } catch {
        try { $ctx.Response.Close() } catch {}
    }
    # The busy answer is a refusal like any other; a status poll is not recorded. This watch
    # also serves /api/head/z-home's head reset (Invoke-HeadInit), where the answer still says
    # "homing": during names what was really running, and the record's route the request.
    if (-not $isStop -and $path -ne "/api/status") {
        Write-Journal "refusal" "Busy: the gantry is $busyFor. Only STOP is served until it finishes." @{ during = $(if ([string]$script:journalRoute -eq "/api/head/z-home") { "head_reset" } else { $busyFor }); path = [string]$path }
    }
    return $isStop
}

# The stop poll the run-plan check hands to Test-RunPlan (production-cycle plan step 17, review of 2026-10-22). It is
# Test-StopRequested with its answer reduced to one boolean: $true when a STOP was carried out (by either stop door), $false
# otherwise. Test-StopRequested serves the second stop door first, takes what the listener holds, carries out a STOP at once,
# and answers every other waiting request as busy with $script:busyWhat (a status poll is answered with the state), so a
# STOP sent during a long check is served at the next poll rather than after the check. Nothing here may emit to the
# pipeline: the stop path under Test-StopRequested (Invoke-SoftwareStop, Invoke-Stop) writes things, so every output is
# captured and only the last boolean counts. A throw is not a stop: it is recorded as the listener's and the check goes on.
# The poll cannot interrupt the work between two polls (the JSON parse, the file reads, the two ZMC ?IDLE reads of up to
# 1000 ms each), so the latency of a STOP is bounded by the longest of those, not by zero (docs/CYCLE.md, docs/SAFETY-RESIDUALS.md).
# ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only stop
# known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller
# or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z
# lifts (the effect of 106r is unproven).
function Test-RunPlanStopPoll {
    $taken = @()
    try { $taken = @(Test-StopRequested) } catch {
        $pollError = $_
        try { Write-JournalOutsideRequest "listener" { Write-JournalException $pollError "" "" } } catch { }
        return $false
    }
    if ($taken.Count -eq 0) { return $false }
    $last = $taken[$taken.Count - 1]
    return (($last -is [bool]) -and $last)
}

# Wait for both gantry axes to stop, serving STOP meanwhile. Returns "" when idle, otherwise
# why not. $script:idleWaitOutcome says which: 'stopped' when a STOP was served (its answer is
# already sent), 'timeout' when the wait ran out. On a timeout the homing callers' search has
# already failed, so $stopOnTimeout (the default) sends the board frames and RAPIDSTOP(2) at once
# (Stop-HomingSearch). The park and bottom-camera waits pass $false: their caller enters the safe
# state at once, and that one stop sends everything, as it did before they served STOP.
# ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person,
# and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft
# limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head
# board's Z lifts (the effect of 106r is unproven).
function Wait-IdleServingStop([int]$timeoutMs, [string]$what, [bool]$stopOnTimeout = $true) {
    $script:idleWaitOutcome = "idle"
    # The homing waits keep the text the journal files as a homing failure. A park, a camera move or a purge
    # is not a homing search, and the word 'homing' would be wrong for it.
    $stoppedText = $(if ($stopOnTimeout) { "Stopped by the operator during homing ($what)." } else { "The operator's STOP ended the wait for $what." })
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        # The queue is looked at before the axes are polled, so a ZMC that does not answer cannot hold back a
        # STOP that has arrived (production-cycle plan step 7, review).
        if (Test-StopRequested) { $script:idleWaitOutcome = "stopped"; return $stoppedText }
        # The poll gets 100 ms, not the 1000 ms of an ordinary ZMC call (Zmc-Exec reads $script:zmcCallTimeoutMs).
        $script:zmcCallTimeoutMs = 100
        try { $idle = Test-AxesIdle } finally { $script:zmcCallTimeoutMs = $null }
        if ($idle) {
            # A STOP that arrived while the axes were polled is served before the caller moves anything.
            if (Test-StopRequested) { $script:idleWaitOutcome = "stopped"; return $stoppedText }
            return ""
        }
        Start-Sleep -Milliseconds 10
    }
    # Ran out of time.
    $script:idleWaitOutcome = "timeout"
    if ($stopOnTimeout) { Stop-HomingSearch }
    return ("$what did not finish within " + [Math]::Round($timeoutMs / 1000) + " s - stopped.")
}

# Wait-IdleServingStop with $script:busyWhat set to $busy for the wait, so a request refused
# meanwhile says what holds the thread. Returns what Wait-IdleServingStop returns, and leaves the
# outcome in $script:idleWaitOutcome. Its caller enters the safe state on a timeout.
function Wait-GantryServingStop([int]$timeoutMs, [string]$busy, [string]$what) {
    $prevBusy = $script:busyWhat
    $script:busyWhat = $busy
    try { return (Wait-IdleServingStop $timeoutMs $what $false) }
    finally { $script:busyWhat = $prevBusy }
}

# Waits $ms in 10 ms slices, calling Test-StopRequested after each one, so that a STOP is served
# during a wait that is not about the axes (the purge's gap and its blow time, production-cycle
# plan step 6). Returns $true when a STOP was served and answered, $false when the time ran out.
# The clock is Get-MonoMs; the slices are the only sleeps.
function Wait-SlicesServingStop([int]$ms) {
    $end = [double](Get-MonoMs) + $ms
    do {
        Start-Sleep -Milliseconds 10
        if (Test-StopRequested) { return $true }
    } while ([double](Get-MonoMs) -lt $end)
    return $false
}

# The axis starts ON its home sensor: it was left at home, or pushed there by hand. Move it
# off - away from its end stop, so inward - until the input clears; the search then runs from
# just outside. Returns "" when the sensor is clear, otherwise why not.
function Exit-HomeSensor([int]$axis, [int]$datumIn, [int]$ctrlDir, [int]$activeLevel, [double]$pulsesPerMm) {
    $maxMm = [Math]::Abs($homingCfg.sensor_escape_max_mm)
    $maxPulses = [int][Math]::Round($maxMm * $pulsesPerMm)
    Zmc-Exec "BASE($axis)" | Out-Null
    Zmc-Exec ("MOVE(" + (-$ctrlDir * $maxPulses) + ")") | Out-Null
    $timeoutMs = [int](($maxPulses / [Math]::Max(1, $homingCfg.search_speed)) * 1000) + 5000
    $r = Wait-HomeEdge $axis $datumIn $activeLevel $timeoutMs
    switch ($r.how) {
        "edge" { }
        "stopped" { return "Stopped by the operator during homing." }
        "ended" { return ("Axis $axis is still on its home sensor after moving " + $maxMm + " mm off it. Either its flag is longer than that, or the sensor is stuck on. Nothing else was moved.") }
        "lost" { return "Axis ${axis}: the controller stopped answering while moving off the home sensor - RAPIDSTOP sent." }
        default { return ("Axis $axis did not leave its home sensor within " + [Math]::Round($timeoutMs / 1000) + " s - stopped.") }
    }
    return (Wait-IdleServingStop 5000 "moving off the home sensor")
}

# Watch one home input while a MOVE runs its axis OFF the sensor, as fast as the link answers -
# no sleep. The moment the input reads clear, the axis position is read (on the creep that
# reading IS the home, so it comes before anything else) and the move is cancelled. STOP from
# the page is served throughout. Returns @{ how = "edge"; pos = DPOS at the edge } or how =
# "ended" (the move ran out first), "stopped", "lost" (the controller stopped answering) or
# "timeout".
function Wait-HomeEdge([int]$axis, [int]$datumIn, [int]$activeLevel, [int]$timeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $polls = 0
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $v = Read-ZmcInputAsRaw $datumIn
        # A search that cannot see its sensor must not keep moving.
        if (-not ($v -match '^-?\d+$')) { Stop-HomingSearch; return @{ how = "lost" } }
        if ([int]$v -ne $activeLevel) {
            $p = Zmc-Exec "?DPOS($axis)"
            Zmc-Exec "BASE($axis)" | Out-Null
            Zmc-Exec "CANCEL(2)" | Out-Null
            if (-not ($p -match '^-?[\d.]+$')) { Stop-HomingSearch; return @{ how = "lost" } }
            return @{ how = "edge"; pos = [double]$p }
        }
        # IDLE only catches a move that ran out without leaving the sensor, so it is read every
        # fourth poll: each read is another round trip between two looks at the sensor.
        $polls++
        if (($polls % 4) -eq 0 -and (Zmc-Exec "?IDLE($axis)") -eq "-1") { return @{ how = "ended" } }
        if (Test-StopRequested) { return @{ how = "stopped" } }
    }
    Stop-HomingSearch
    return @{ how = "timeout" }
}

# The fast approach, for X and Y at once. Each searching axis's input is read in turn, as fast
# as the link answers - no sleep: at 50 mm/s every 5 ms of delay is another 0.25 mm past a
# sensor that sits at the end stop. The moment one reads blocked, that axis is cancelled (it
# decelerates; Y2 follows Y1 through it) and the other keeps going. Every round trip between
# seeing a sensor and cancelling its axis is travel past it, so BASE is moved to the axis still
# searching between looks, not after it is seen; $base is the axis BASE points at on entry.
# STOP from the page is served throughout. Returns @{ how = "edge"; ms_per_read } once every
# axis has met its sensor, otherwise how = "ended" (a move ran out first), "stopped", "lost"
# (the controller stopped answering) or "timeout", with the axis concerned.
function Wait-HomeEdges([object[]]$axes, [int]$base, [int]$timeoutMs) {
    $left = New-Object System.Collections.ArrayList
    foreach ($a in $axes) { [void]$left.Add($a) }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $polls = 0; $reads = 0
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        foreach ($a in @($left)) {
            $v = Read-ZmcInputAsRaw $a.input
            $reads++
            # A search that cannot see its sensor must not keep moving.
            if (-not ($v -match '^-?\d+$')) { Stop-HomingSearch; return @{ how = "lost"; axis = $a.axis } }
            if ([int]$v -eq $a.level) {
                if ($base -ne $a.axis) { Zmc-Exec ("BASE(" + $a.axis + ")") | Out-Null; $base = $a.axis }
                Zmc-Exec "CANCEL(2)" | Out-Null
                $left.Remove($a)
            }
        }
        if ($left.Count -eq 0) { return @{ how = "edge"; ms_per_read = [Math]::Round($sw.ElapsedMilliseconds / [Math]::Max(1, $reads), 1) } }
        if ($left.Count -eq 1 -and $base -ne $left[0].axis) { Zmc-Exec ("BASE(" + $left[0].axis + ")") | Out-Null; $base = $left[0].axis }
        # IDLE only catches a move that ran out without meeting its sensor, so it is read every
        # fourth pass: each read is another round trip between two looks at a sensor.
        $polls++
        if (($polls % 4) -eq 0) {
            foreach ($a in @($left)) {
                if ((Zmc-Exec ("?IDLE(" + $a.axis + ")")) -eq "-1") { Stop-HomingSearch; return @{ how = "ended"; axis = $a.axis } }
            }
        }
        if (Test-StopRequested) { return @{ how = "stopped" } }
    }
    Stop-HomingSearch
    return @{ how = "timeout"; axis = $left[0].axis }
}

# Home X and Y on their sensors: toward them at search speed until each input reads blocked,
# then back out at creep speed until it reads clear. The point where it clears is that axis's
# home. Both fast approaches run AT ONCE - the two sensors are independent: X's is fixed on
# the beam and sees the head, Y's is fixed at the rear and sees the gantry (HARDWARE-FINDINGS
# 17.8c) - and the creeps run one axis at a time, so each edge is watched on its own and is as
# precise as before. $axes lists @{ name; axis; input; dir; level; maxMm; ppm }, X first.
# Returns @{ err = ""; ms_per_read; <name> = @{ edge = <DPOS pulses>; past_mm } per axis }, or
# @{ err = <why not> }. Nothing is redefined here; the caller names the corner afterwards,
# with the Y2 link out of the way (Set-Datum).
#
# Why not DATUM(): it needed three controller behaviours this repo could not confirm - which
# way mode 4 searches, which input level it takes as "home", and whether Y2 follows its
# zeroing of Y1. This uses only MOVE, ?IN, ?DPOS and CANCEL, each already used on this
# machine, the direction from x_sign and the end each sensor is at, and the level the sensor
# check recorded. docs/SAFETY-RESIDUALS.md 2026-10-18 (second entry).
#
# ⚠⚠ SAFETY. Neither axis has a travel limit the controller enforces or a limit the drive
# enforces (P2-15..17), and the E-stop is single-channel and needs a person. What bounds these
# moves is software in this host: the travel bounds and the timeouts below, and a search that
# stops everything the moment it cannot read a sensor. Edges are found by polling over the
# LAN, so a stalled link stalls the stop too. Run the first home with a hand on the E-stop.
# Racking between Y1 and Y2 is not detected by anything while this runs.
function Invoke-GantryHome([object[]]$axes) {
    foreach ($a in $axes) {
        if ($null -eq $a.level) { return @{ err = ("Axis " + $a.axis + ": the home sensor's polarity was never recorded - run the sensor check for this axis again.") } }
        $a.level = [int]$a.level
    }

    # This routine changes each axis's SPEED, ACCEL, DECEL and SRAMP; they are put back
    # afterwards, or the next jog would crawl at the search speed. Y2 gets every figure Y1 gets
    # (Set-AxisParams), so it is saved and put back too.
    $saved = @{}
    $touched = @($axes | ForEach-Object { [int]$_.axis })
    if ($touched -contains 1) { $touched += 2 }
    foreach ($ax in $touched) {
        $saved[$ax] = [ordered]@{}
        foreach ($p in 'SPEED', 'ACCEL', 'DECEL', 'SRAMP') {
            $v = Zmc-Exec ("?" + $p + "(" + $ax + ")")
            if ($v -match '^\d+(\.\d+)?$') { $saved[$ax][$p] = $v }
        }
    }

    try {
        foreach ($a in $axes) {
            # Physical level, without changing INVERT_IN: hardware end stops stay armed.
            $raw = Read-ZmcInputAsRaw $a.input
            if (-not ($raw -match '^-?\d+$')) { return @{ err = ("Axis " + $a.axis + ": could not read home input " + $a.input + " (answer: '$raw').") } }
            # DECEL explicit, so the stop past a sensor that sits at the mechanical extreme is
            # set here and not by whatever the last jog left behind: 5000 mm/s^2 stops 50 mm/s
            # in 0.25 mm. No S-curve: arming sets SRAMP=50, which would stretch that stop by
            # ~v*SRAMP/2 (another 1.25 mm at 50 mm/s) if CANCEL honours it.
            Set-AxisParams $a.axis ([ordered]@{ SPEED = $homingCfg.search_speed; ACCEL = 1000000; DECEL = 2500000; SRAMP = 0 })

            # Starting on the sensor ("wherever the gantry is", the owner's words): move off first.
            if ([int]$raw -eq $a.level) {
                $err = Exit-HomeSensor $a.axis $a.input $a.dir $a.level $a.ppm
                if ($err) { return @{ err = $err } }
            }
        }

        # 1. Both toward their sensors, fast and together. The bound is each axis's stroke: a
        #    search that has not met its sensor by then is not moving toward it. The MOVEs go
        #    out last axis first, so BASE is left on X, which from the stop position meets
        #    its sensor first and so is cancelled with no BASE round trip in between.
        $timeoutMs = 0
        for ($i = $axes.Count - 1; $i -ge 0; $i--) {
            $a = $axes[$i]
            $pulses = [int][Math]::Round([Math]::Abs($a.maxMm) * $a.ppm)
            Zmc-Exec ("BASE(" + $a.axis + ")") | Out-Null
            Zmc-Exec ("MOVE(" + ($a.dir * $pulses) + ")") | Out-Null
            $timeoutMs = [Math]::Max($timeoutMs, [int](($pulses / [Math]::Max(1, $homingCfg.search_speed)) * 1000) + 5000)
        }
        $r = Wait-HomeEdges $axes $axes[0].axis $timeoutMs
        $failed = @($axes | Where-Object { $_.axis -eq $r.axis }) | Select-Object -First 1
        switch ($r.how) {
            "edge" { }
            "stopped" { return @{ err = "Stopped by the operator during homing." } }
            "ended" { return @{ err = ("Axis " + $r.axis + " travelled " + [Math]::Round($failed.maxMm) + " mm without reaching its home sensor - stopped.") } }
            "lost" { return @{ err = ("Axis " + $r.axis + ": the controller stopped answering during the home search - RAPIDSTOP sent. Use the E-stop if anything is still moving.") } }
            default { return @{ err = ("Axis " + $r.axis + " did not reach its home sensor within " + [Math]::Round($timeoutMs / 1000) + " s - stopped.") } }
        }
        $err = Wait-IdleServingStop 5000 "stopping on the home sensors"
        if ($err) { return @{ err = $err } }

        # 2. Back off each sensor, slowly, one axis at a time. Where the input reads clear
        #    again is home: at 2 mm/s one poll of the link is a few micrometres.
        $out = @{ err = ""; ms_per_read = $r.ms_per_read }
        foreach ($a in $axes) {
            # Where it came to rest: against the edge found below, how far it slid past the sensor.
            $stopPos = Zmc-Exec ("?DPOS(" + $a.axis + ")")
            $escPulses = [int][Math]::Round([Math]::Abs($homingCfg.sensor_escape_max_mm) * $a.ppm)
            # A STOP that arrived during the wait before this move ends the search before the move (production-cycle plan step 7).
            if (Test-StopRequested) { return @{ err = "Stopped by the operator during homing." } }
            Set-AxisParams $a.axis ([ordered]@{ SPEED = $homingCfg.creep_speed })
            Zmc-Exec ("MOVE(" + (-$a.dir * $escPulses) + ")") | Out-Null
            $creepMs = [int](($escPulses / [Math]::Max(1, $homingCfg.creep_speed)) * 1000) + 5000
            $e = Wait-HomeEdge $a.axis $a.input $a.level $creepMs
            switch ($e.how) {
                "edge" { }
                "stopped" { return @{ err = "Stopped by the operator during homing." } }
                "ended" { return @{ err = ("Axis " + $a.axis + " is still on its home sensor after creeping " + $homingCfg.sensor_escape_max_mm + " mm off it. Either its flag is longer than that, or the sensor is stuck on.") } }
                "lost" { return @{ err = ("Axis " + $a.axis + ": the controller stopped answering while creeping off the home sensor - RAPIDSTOP sent.") } }
                default { return @{ err = ("Axis " + $a.axis + " did not leave its home sensor within " + [Math]::Round($creepMs / 1000) + " s - stopped.") } }
            }
            $err = Wait-IdleServingStop 5000 "stopping off the home sensor"
            if ($err) { return @{ err = $err } }
            # The same alarm bits that disarm the machine anywhere else end a home as a failure.
            $st = Zmc-Exec ("?AXISSTATUS(" + $a.axis + ")")
            if ($st -match '^\d+$' -and ([int]$st -band $axisDisarmMask) -ne 0) {
                return @{ err = ("Axis " + $a.axis + " ended the home search with AXISSTATUS=$st (" + (Get-AxisStatusText $st) + "): an axis error, not a completed home.") }
            }
            $past = $null
            if ($stopPos -match '^-?[\d.]+$') { $past = [Math]::Round([Math]::Abs([double]$stopPos - $e.pos) / $a.ppm, 2) }
            $out[$a.name] = @{ edge = $e.pos; past_mm = $past }
        }
        return $out
    } finally {
        # Given up at the first call that takes 500 ms or more: that is a ZMC that does not
        # answer, whose every call runs to its 1000 ms timeout, and the restore's fifteen calls
        # would hold this thread about 15 s, and the safe state the homing route enters next with
        # it (review of production-cycle plan step 5). Nothing depends on them then: every move
        # this server makes sets its own profile first (Set-GantryProfile), and arming again
        # sets all three axes' (Enable-Drives). ⚠ Not a safety function: the standing residuals
        # are the E-stop, single-channel and needing a person, the only stop known to reach all
        # three controllers; no external device monitoring (EDM) and no guard interlock; no
        # controller- or drive-enforced travel limit (the soft limits live only in this host);
        # racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height
        # is a belief; and no software stop proven to reach the head board's Z lifts (the effect
        # of 106r is unproven).
        $slowRestore = $false
        foreach ($ax in @($saved.Keys | Sort-Object -Descending)) {
            $writes = @("BASE(" + $ax + ")")
            foreach ($p in $saved[$ax].Keys) { $writes += ($p + "=" + $saved[$ax][$p]) }
            foreach ($w in $writes) {
                $t = $null
                try { $t = [double](Get-MonoMs) } catch { $t = $null }
                Zmc-Exec $w | Out-Null
                if ($null -ne $t) { try { if (([double](Get-MonoMs) - $t) -ge 500) { $slowRestore = $true } } catch { } }
                if ($slowRestore) { break }
            }
            if ($slowRestore) { break }
        }
    }
}

# With encoders wired: per-axis following error and Y1/Y2 racking. Returns $false (after
# entering the safe state) when a limit is exceeded. A wrong encoder sign shows up as a
# following error that grows with the first move, so it stops the machine rather than hiding.
function Test-EncoderLimits {
    $machineState.following_error_mm = @{}
    $axes = @()
    if ($gantryCfg.x_encoder_wired) { $axes += 0 }
    if ($gantryCfg.y_encoders_wired) { $axes += 1, 2 }
    if ($axes.Count -eq 0) { return $true }
    $fe = @{}
    foreach ($ax in $axes) {
        $d = Zmc-Exec "?DPOS($ax)"; $m = Zmc-Exec "?MPOS($ax)"
        if (-not ($d -match '^-?[\d.]+$' -and $m -match '^-?[\d.]+$')) { continue }
        $ppm = $(if ($ax -eq 0) { $cal.pulses_per_mm_x } else { $cal.pulses_per_mm_y })
        $fe[$ax] = ([double]$d - [double]$m) / $ppm
        $machineState.following_error_mm["axis_$ax"] = [Math]::Round($fe[$ax], 3)
        if ([Math]::Abs($fe[$ax]) -gt $gantryCfg.following_error_limit_mm) {
            Enter-SafeState ("Axis $ax following error " + [Math]::Round($fe[$ax], 2) + " mm (limit " + $gantryCfg.following_error_limit_mm + " mm)") "following_error"
            return $false
        }
    }
    if ($fe.ContainsKey(1) -and $fe.ContainsKey(2)) {
        # Axis 2 is commanded at ratio * axis 1, so its error is expected to be ratio * axis 1's.
        $rack = $fe[1] - ($fe[2] / $gantryCfg.y2_connect_ratio)
        $machineState.racking_mm = [Math]::Round($rack, 3)
        if ([Math]::Abs($rack) -gt $gantryCfg.racking_limit_mm) {
            Enter-SafeState ("RACKING: Y1 and Y2 disagree by " + [Math]::Round($rack, 2) + " mm (limit " + $gantryCfg.racking_limit_mm + " mm)") "racking"
            return $false
        }
    }
    return $true
}

# ---------------------------------------------------------------------------------------
# ⚠⚠ The stop core (production-cycle plan step 5, 2026-10-19). Every way this server stops the
# machine comes through Invoke-Stop: /api/stop and the homing watch's STOP and disarm
# (Invoke-SoftwareStop), and every Enter-SafeState caller - the operator's disarm, an axis alarm,
# Y2 found unlinked, a following error or racking (encoders only), a park, bottom-camera or
# homing move that did not finish or was stopped, and, while gantry.zmc_lost_stops is true, the
# three ZMC losses Sync-Hardware-State finds (the connection lost, not answering, or its program
# running again, while the machine is armed or the gantry enabled). Until then only
# Invoke-SoftwareStop sent the vendor boards their stop frames (106r, 101n, 102n), and only
# after the whole ZMC sequence: about 412 ms after the press with a ZMC that answers in 1 ms,
# about 7.3 s with one whose every call runs to its 1000 ms timeout; a
# disarm, an axis alarm, a timeout or a ZMC loss sent them none (only the queued feeders' rest
# frames).
#
# The stages, each in its own try/catch so that one that throws cannot keep back the rest, and
# each board frame in its own, so that one send that throws cannot keep back the next:
#   0. memory only: the feeder worker halts ($feederSync.halt, set again by Clear-FeederQueue
#      under its lock), and so do the second stop door ($stopSync, step 10) and a run
#      (Stop-ActiveRun, step 18) when they exist;
#   1. the vendor boards, through Send-Gantry-Udp and Send-Head-Udp only: Clear-FeederQueue (the
#      feeders halt until the next arm and every feeder with a frame queued gets 01<n>k), 106r to
#      the head board, the vendor's closing frame 00<n+12>q for each blow pair this server opened
#      and has not closed ($script:blowOpen: the nozzles 1..12, a list or a table keyed by
#      nozzle; step 12 fills it), then 101n, 102n and 106r to the gantry board;
#   2. the ZMC, only while it is connected (Disable-Drives): RAPIDSTOP(2), 300 ms, WDOG=0, and the
#      Y2 relink unless WDOG=0 took 500 ms or more;
#   3. this server's state: armed, armed_by, gantry_enabled and datum_set cleared, last set, the
#      console lines, $script:lastStop = { cause, via, reason, frames: [{ f, ms, ok }] }, and the
#      safe_state record, last. f is the frame and its board, or the ZMC command; ms is when its
#      call returned, from the start of the stop on Get-MonoMs, except the Y2 relink's four
#      commands, which Disable-Drives lists together once Lock-Gantry has returned, so they share
#      the ms at which the relink finished; ok is whether a board frame left this PC (null for a
#      ZMC command, whose answer is not checked here). A board frame whose send failed is sent
#      once more (Send-StopFrame) and listed once.
# Boards first because that costs RAPIDSTOP the board frames' own time, about 2 ms on a
# simulated clock, plus any wait for the feeder worker's queue lock (Clear-FeederQueue: measured
# with pwsh 7 in the feeder block's comment, not yet in Windows PowerShell 5.1 x86 on the machine
# PC), while RAPIDSTOP first can hold the board frames for a whole ZMC timeout. $stopOrder below
# flips it.
#
# A homing search's own failures (a sensor that cannot be read, a fast approach that runs out
# with the other axis still moving, a search, creep or settle that runs out of time) do not wait
# for the safe state: Stop-HomingSearch sends stages 0 and 1 and RAPIDSTOP(2) at the failure, in
# $stopOrder's order, where the search used to send RAPIDSTOP(2) alone, and the safe state the
# homing route enters next continues its record (review of production-cycle plan step 5).
#
# What a stop deliberately does not do: raise a nozzle, close a vacuum, switch the pump or move
# the conveyor. A held part is not dropped, and a stop is not motion.
#
# ⚠⚠ None of this is a safety function, and nothing it sends is acknowledged: a board frame
# "sent" LEFT this PC, nothing more. 106r now goes out on every safe state, and its effect is
# unproven, so nothing here is known to stop a Z lift: after a STOP a lift may finish its
# commanded move and rest on a part, the board or a feeder. 101n and 102n are the vendor board's
# own X / Y jog stops, and that board no longer drives the gantry. What a safe state is KNOWN to
# reach is still the ZMC (while it answers) and the feeder queue. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z
# height is a belief; and no software stop is proven to reach the head board's Z lifts (the
# effect of 106r is unproven). This runs on the request thread: a stop waits for the request
# being served, and a frozen server sends nothing at all.

# The order of the stop's stages 1 and 2: one constant, flipped in this one line. A default
# taken for the owner, which he may change; it is not his decision yet (production-cycle plan,
# owner decision 3).
#   'boards_first' (the default): the vendor boards' frames, then the ZMC. RAPIDSTOP waits for
#       the board frames (about 2 ms simulated, plus any wait for the feeder queue's lock), and
#       the board frames never wait for the ZMC.
#   'zmc_first': RAPIDSTOP(2) at once, then the board frames, then the ZMC's own sequence (a
#       second RAPIDSTOP(2), 300 ms, WDOG=0, the relink). The board frames then wait for one ZMC
#       call, up to its 1000 ms timeout.
# Any other value is 'boards_first'.
$stopOrder = 'boards_first'

# One entry in the stop core's record (Invoke-Stop's $rec). Never throws, and does nothing
# without a record.
function Add-StopFrame($rec, [string]$f, $ok) {
    if ($null -eq $rec) { return }
    try { [void]$rec.frames.Add([ordered]@{ f = $f; ms = [Math]::Round([double](Get-MonoMs) - [double]$rec.t0, 2); ok = $ok }) } catch { }
}

# One of the stop's board frames, through Send-Head-Udp or Send-Gantry-Udp and nothing else, so
# every recorder sees it; listed in the record once, with whether it left this PC. Returns that,
# as one bool, and never throws. A frame whose send failed is sent once more: a stop frame is
# idempotent, and the failure has dropped that board's kept socket, so the second try goes out
# through a new one (the UDP helpers' comment). ok is true when either try left this PC.
function Send-StopFrame($rec, [string]$board, [string]$f) {
    $ok = $false
    foreach ($try in 1, 2) {
        try {
            if ($board -eq "head") { $ok = [bool](Send-Head-Udp $f) } else { $ok = [bool](Send-Gantry-Udp $f) }
        } catch { $ok = $false }
        if ($ok) { break }
    }
    Add-StopFrame $rec ($f + " " + $board) $ok
    return $ok
}

# A new record for the stop core: t0 on Get-MonoMs, the frames in the order sent, the feeders
# whose queued frames the stop dropped, and whether the relink was left out.
function New-StopRecord {
    $rec = @{ t0 = [double]0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null }
    try { $rec.t0 = [double](Get-MonoMs) } catch { }
    return $rec
}

# The stop core's stage 0, memory only: the feeder worker halts ($feederSync.halt, set again by
# Clear-FeederQueue under its lock), and so do the second stop door ($stopSync, step 10) and a
# run (Stop-ActiveRun, step 18) when they exist. Each in its own try; returns nothing.
function Set-StopHalts([string]$cause) {
    try { if ($null -ne $feederSync) { $feederSync.halt = $true } } catch { }
    try { if ($null -ne $script:stopSync) { $script:stopSync.halt = $true } } catch { }
    # Looked up on the function drive, not with Get-Command: a Get-Command that finds nothing
    # searches the modules first, about 10 ms here, and this is ahead of every board frame.
    try { if ($null -ne ${function:Stop-ActiveRun}) { $null = Stop-ActiveRun $cause } } catch { }
}

# The stop core's RAPIDSTOP(2) ahead of its own ZMC sequence ('zmc_first', and a homing search's
# failure, Stop-HomingSearch): only while the ZMC is connected. Returns nothing.
function Send-StopRapid($rec) {
    try {
        if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
            Zmc-Exec "RAPIDSTOP(2)" | Out-Null
            Add-StopFrame $rec "RAPIDSTOP(2)" $null
        }
    } catch { }
}

# The stop core's stage 1, the vendor boards, through Send-Gantry-Udp and Send-Head-Udp only,
# each frame in its own try, so that one send that throws cannot keep back the next. The feeders
# whose queued frames were dropped are added to $rec.cancelled. Returns nothing.
function Send-StopBoardFrames($rec) {
    # WARNING First, before the drives: a queued feeder frame is a solenoid that would
    # energise AFTER the stop. Clear-FeederQueue drops the queue and sends the off frame
    # for every feeder in it.
    try {
        $restFailed = New-Object System.Collections.ArrayList
        $dropped = @(Clear-FeederQueue $restFailed)
        foreach ($fd in $dropped) {
            try { [void]$rec.cancelled.Add($fd) } catch { }
            Add-StopFrame $rec ("01" + $fd + "k gantry") (-not ($restFailed -contains $fd))
        }
    } catch { }
    $headStop = $false
    # The Z log's stamp of the head's 106r, read just before that frame is handed to the network, for the
    # record written after the last frame below (Get-ZLogStamp). Looked up on the function drive, as
    # Set-StopHalts does: a test that loads the stop alone has no Z log, and a failed command lookup costs
    # about 10 ms ahead of the gantry's frames. Two reads and no send, so no frame is delayed by them.
    $headStopAt = $null
    if ($null -ne ${function:Get-ZLogStamp}) { try { $headStopAt = Get-ZLogStamp } catch { $headStopAt = $null } }
    try { $headStop = [bool](Send-StopFrame $rec "head" "106r") } catch { $headStop = $false }
    # A 106r that did not leave is not logged.
    if (-not $headStop) { $headStopAt = $null }
    # A blow pair's closing frame: the nozzle stays in $script:blowOpen until one has left.
    try {
        $open = $script:blowOpen
        if ($null -ne $open) {
            # The keys are copied under the table's lock: the second stop door's runspace reads this table too
            # (production-cycle plan step 10).
            $nozzles = @()
            [System.Threading.Monitor]::Enter($open.SyncRoot)
            try { $nozzles = @($(if ($open -is [System.Collections.IDictionary]) { $open.Keys } else { $open })) }
            finally { [System.Threading.Monitor]::Exit($open.SyncRoot) }
            foreach ($n in $nozzles) {
                $k = 0
                if (-not [int]::TryParse([string]$n, [ref]$k) -or $k -lt 1 -or $k -gt 12) { continue }
                $closed = $false
                try { $closed = Send-StopFrame $rec "head" ("00" + ($k + 12) + "q") } catch { $closed = $false }
                if ($closed) { try { [void]$open.Remove($n) } catch { } }
            }
        }
    } catch { }
    try { $null = Send-StopFrame $rec "gantry" "101n" } catch { }
    try { $null = Send-StopFrame $rec "gantry" "102n" } catch { }
    try { $null = Send-StopFrame $rec "gantry" "106r" } catch { }
    # The Z log (plan step 8, review): the head's 106r, stamped with a time read just before it was handed to
    # the network, but written only after every board frame, so that it delays none of them. A lift's z,<pulses>,s after a STOP is
    # then paired with the 106r and timed from it, not from the Z move before it. A record only, and
    # nothing is decided from it: the effect of 106r on a Z lift is unproven. Emits nothing.
    if ($null -ne $headStopAt -and $null -ne ${function:Add-ZLogCommand}) { try { Add-ZLogCommand $null $null $null "106r" $headStopAt } catch { } }
}

# A homing search's own failure, where the search used to send RAPIDSTOP(2) alone (review of
# production-cycle plan step 5): the ZMC stopped answering while a search or creep watched its
# sensor (Wait-HomeEdge, Wait-HomeEdges), a fast approach ran out with the other axis still
# moving, or a search or a settle ran out of time (Wait-IdleServingStop). Until then the vendor
# boards' stop frames followed only when the homing route reached Enter-SafeState: one ZMC call
# later after a settle timeout, and about 16 s later when the ZMC had stopped answering, because
# Invoke-GantryHome first wrote its saved parameters back to the dead ZMC one 1000 ms timeout at
# a time. Now the stop core's stages 0 and 1 and RAPIDSTOP(2) go here, at the failure, in
# $stopOrder's order, and their record is kept in $script:preStop for this request: the safe
# state the homing route enters next (Invoke-Stop) continues that record, so its data.frames
# start with them and their ms count from the failure. That safe state is still the whole stop:
# it sends the board frames again (stop frames, idempotent) and the ZMC its own sequence.
#
# ⚠⚠ Not a safety function. A homing search is bounded by software in this host and nothing
# else, and none of this changes that. The standing residuals: the E-stop is single-channel and
# needs a person, and it is the only stop known to reach all three controllers; there is no
# external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
# travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software
# stop is proven to reach the head board's Z lifts (the effect of 106r is unproven). A ZMC that
# has stopped answering gets a RAPIDSTOP(2) it may never receive.
function Stop-HomingSearch {
    $rec = New-StopRecord
    $rec.req = $script:journalReq
    Set-StopHalts 'homing_failed'
    $zmcFirst = ([string]$script:stopOrder -eq 'zmc_first')
    if ($zmcFirst) { Send-StopRapid $rec }
    Send-StopBoardFrames $rec
    if (-not $zmcFirst) { Send-StopRapid $rec }
    $script:preStop = $rec
}
$script:preStop = $null

# The stop core. Returns nothing, whatever happens: a PowerShell function's pipeline output IS
# its return value, and its callers' returns are read (Test-EncoderLimits, Test-StopRequested).
function Invoke-Stop([string]$reason, [string]$cause = 'other', [string]$via = '') {
    $rec = $null
    # Production-cycle plan step 12: a gantry move awaited by the arrival read-back is forgotten first, before any stage
    # that could throw, so that no later tick judges that move once a stop has been taken.
    $script:gantryTarget = $null
    # A homing search that failed in this request has already sent stages 0 and 1 and
    # RAPIDSTOP(2) (Stop-HomingSearch): this stop continues its record. Taken once, whatever
    # the request.
    try {
        $pre = $script:preStop
        $script:preStop = $null
        if ($null -ne $pre -and $null -ne $pre.req -and $pre.req -eq $script:journalReq) { $rec = $pre }
    } catch { }
    if ($null -eq $rec) { $rec = New-StopRecord }

    # 0. Memory only.
    Set-StopHalts $cause

    $zmcFirst = ([string]$script:stopOrder -eq 'zmc_first')
    if ($zmcFirst) { Send-StopRapid $rec }

    # 1. The vendor boards.
    Send-StopBoardFrames $rec

    # 2. The ZMC (Disable-Drives sends nothing while it is not connected).
    try { Disable-Drives $rec } catch { }

    # 3. This server's state, then the record.
    $cancelled = @()
    try { $cancelled = @($rec.cancelled) } catch { }
    try {
        $machineState.armed = $false
        $machineState.armed_by = ""
        $machineState.gantry_enabled = $false
        $machineState.datum_set = $false
        $machineState.last = "SAFE STATE: $reason"
    } catch { }
    # Plan step 18: the run block the answer to this STOP carries (/api/stop and a disarm send $machineState as it stands) is refreshed
    # now that the run has been marked stopped (Stop-ActiveRun, stage 0), so the page is not told 'running' by the very answer to the
    # STOP that stopped it. Memory only; looked up on the function drive, as stage 0 looks up Stop-ActiveRun; a test that loads the stop
    # alone has no run. ⚠ Not a safety function: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no
    # controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; 106r's effect is unproven.
    try { if ($null -ne ${function:Update-RunBlock}) { Update-RunBlock } } catch { }
    if ($cancelled.Count -gt 0) {
        try { [Console]::Out.WriteLine("Stop cancelled queued feeder strokes: " + ($cancelled -join ", ")) } catch { }
    }
    try { [Console]::Out.WriteLine("SAFE STATE: $reason") } catch { }
    try { $script:lastStop = @{ cause = $cause; via = $via; reason = $reason; frames = @($rec.frames); relink_skipped = [bool]$rec.relink_skipped } } catch { }
    # What was ASKED of the drives, after it was asked: nothing confirms they switched off.
    # follows_stop: this request already took a software stop (Invoke-SoftwareStop), so this
    # is the homing route ending on it ("Stopped by the operator ..."), the same press entering
    # the safe state a second time. The store counts it once. cause is the caller's, which the
    # store prefers to its own reading of the reason; frames is the stop's record.
    Write-Journal "safe_state" $reason @{ feeders_cancelled = @($cancelled); zmc_connected = [bool]$controllerConnected; follows_stop = ($script:journalStopReq -eq $script:journalReq); cause = $cause; frames = @($rec.frames); relink_skipped = [bool]$rec.relink_skipped } "machine"
}

# Force the machine to a safe state: stop the ZMC axes, remove drive enable, forget the datum.
#
# ⚠⚠ SAFETY RESIDUALS (CLAUDE.md "Non-negotiable", docs/SAFETY-RESIDUALS.md). This is the
# software's stop, and it reaches the ZMC and the feeder queue only. The E-stop is
# single-channel and needs a person, and it is the only stop that reaches all three
# controllers. There is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected, because
# the check in Test-EncoderLimits runs only with encoders wired and none is; and no software
# stop reaches the head board's Z lifts or rotations. Nothing sent here is acknowledged:
# Disable-Drives sends nothing while the ZMC is not connected and keeps no answer when it is.
#
# Its two lines go to [Console]::Out, which the launcher redirects to logs\server.log, and
# never to the pipeline. A PowerShell function's pipeline output IS its return value, so the
# Write-Output used here until 2026-10-19 joined the return of every function that called
# this one: Test-EncoderLimits returned @("SAFE STATE: ...", $false), which made
# -not (Test-EncoderLimits) in Sync-Hardware-State false, so the AXISSTATUS checks still ran
# after the safe state had been entered (dormant while the encoders are unwired); and the
# SAFE STATE line of a STOP taken by Test-StopRequested was consumed by its caller's if and
# never reached the log. Here only where the text goes changed: the same actions run in the
# same order. The callers now get the return they were written for (Test-EncoderLimits exactly
# $false, Test-StopRequested exactly $true), so Sync-Hardware-State reads no AXISSTATUS after a
# following-error or racking safe state. A print that fails is dropped, so it can never keep
# the rest of the stop from running.
#
# Production-cycle plan step 5 (2026-10-19): Enter-SafeState is the stop core, Invoke-Stop
# above, given a cause the journal stores as data.cause, so every safe state now also sends the
# vendor boards' stop frames, before the ZMC. Those frames are unacknowledged and 106r's effect is
# unproven, so what a safe state is KNOWN to reach is still the ZMC and the feeder queue, as
# stated above. Its console lines are Invoke-Stop's, and go where they went.
function Enter-SafeState([string]$reason, [string]$cause = 'other') {
    Invoke-Stop $reason $cause
}

# ---- The second stop door: the listener's runspace and the main thread's side (production-cycle plan step 10) ----
# The door's loop, in its own runspace. Started by the top-level statements below the main listener, never by a
# function. It takes what it needs from its parameter $s (the $stopSync table) and defines its own copies of the two
# board senders (senderText), so every board frame leaves through Send-Head-Udp or Send-Gantry-Udp, on sockets of this
# runspace's own. It never touches $machineState, zmotion.dll or the ZMC, and it writes the feeder queue only under that
# queue's lock (the feeder worker's rule). A bind that fails is tried again once a second until $s.run is cleared.
#
# ⚠⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only
# stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
$stopSentinelWorker = {
    param($s)
    $HeadIp = [string]$s.headIp
    $GantryIp = [string]$s.gantryIp
    $feederSync = $s.feeder
    $script:headPort = [int]$s.headPort
    $script:headUdp = $null
    $script:gantryUdp = $null
    $script:headUdpError = ""
    $script:gantryUdpError = ""
    # The frames the current request's STOP sent, and how many of them did not leave this PC (Invoke-SentinelRequest's answer).
    $script:doorFrameCount = 0
    $script:doorNotSentCount = 0
    $sendersLoaded = $false
    try {
        if ([string]$s.senderText) { . ([scriptblock]::Create([string]$s.senderText)); $sendersLoaded = $true }
    } catch { $sendersLoaded = $false }
    if (-not $sendersLoaded) {
        $s.bound = $false
        $s.bindCode = "not_started"
        $s.bindError = "the second stop door's board senders did not load, so it does not listen"
        return
    }

    # One board frame, through Send-Head-Udp or Send-Gantry-Udp, and once more when the first try failed, as the stop
    # core's Send-StopFrame does. Returns whether it left this PC.
    function Send-SentinelFrame([string]$board, [string]$cmd) {
        $ok = $false
        foreach ($try in 1, 2) {
            try {
                if ($board -eq "head") { $ok = [bool](Send-Head-Udp $cmd) } else { $ok = [bool](Send-Gantry-Udp $cmd) }
            } catch { $ok = $false }
            if ($ok) { break }
        }
        return $ok
    }
    # One entry in the record of the frames this door sent: the frame and its board, when (ms since the record's t0,
    # on the server's clock) and whether it left this PC. The shape of the stop core's entries (Add-StopFrame).
    function Add-SentinelFrame($rec, [string]$f, [bool]$ok) {
        $ms = [Math]::Round([double]$s.clock.Elapsed.TotalMilliseconds - [double]$rec.t0, 2)
        [void]$rec.frames.Add([ordered]@{ f = $f; ms = $ms; ok = $ok })
        $script:doorFrameCount = [int]$script:doorFrameCount + 1
        if (-not $ok) { $script:doorNotSentCount = [int]$script:doorNotSentCount + 1 }
    }
    function Limit-SentinelText([string]$t) {
        if ($t.Length -gt 200) { return $t.Substring(0, 200) }
        return $t
    }
    # A STOP the door accepts. Under the state's lock: the request is counted, the feeder queue is halted and cleared, and
    # every feeder that had a queued frame gets its rest frame, as Clear-FeederQueue does; then the frames go in the stop
    # core's order (the feeders, 106r to the head board, the closing frame of every open blow pair, then 101n, 102n and
    # 106r to the gantry board). The lock is held while they go, so the main thread never takes the record half written.
    function Invoke-SentinelDoor([string]$source) {
        $t0 = [double]$s.clock.Elapsed.TotalMilliseconds
        [System.Threading.Monitor]::Enter($s.lock)
        try {
            $s.requested = [long]$s.requested + 1
            $s.at = $t0
            $s.source = $source
            if ($null -eq $s.pending) {
                $s.pending = @{ t0 = $t0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null }
            }
            $rec = $s.pending
            $s.halt = $true
            $queue = $feederSync.queue
            $fds = New-Object System.Collections.ArrayList
            [System.Threading.Monitor]::Enter($queue.SyncRoot)
            try {
                $feederSync.halt = $true
                foreach ($e in $queue) { if (-not $fds.Contains([int]$e.feeder)) { [void]$fds.Add([int]$e.feeder) } }
                $queue.Clear()
            } finally { [System.Threading.Monitor]::Exit($queue.SyncRoot) }
            foreach ($fd in $fds) {
                [void]$rec.cancelled.Add($fd)
                $f = "01" + $fd + "k"
                $ok = Send-SentinelFrame "gantry" $f
                Add-SentinelFrame $rec ($f + " gantry") $ok
            }
            $ok = Send-SentinelFrame "head" "106r"
            Add-SentinelFrame $rec "106r head" $ok
            $open = $s.blowOpen
            $nozzles = @()
            if ($null -ne $open) {
                [System.Threading.Monitor]::Enter($open.SyncRoot)
                try { $nozzles = @($open.Keys) } finally { [System.Threading.Monitor]::Exit($open.SyncRoot) }
            }
            foreach ($n in $nozzles) {
                $k = 0
                if (-not [int]::TryParse([string]$n, [ref]$k) -or $k -lt 1 -or $k -gt 12) { continue }
                $f = "00" + ($k + 12) + "q"
                $ok = Send-SentinelFrame "head" $f
                Add-SentinelFrame $rec ($f + " head") $ok
            }
            foreach ($f in "101n", "102n", "106r") {
                $ok = Send-SentinelFrame "gantry" $f
                Add-SentinelFrame $rec ($f + " gantry") $ok
            }
        } finally {
            [System.Threading.Monitor]::Exit($s.lock)
        }
    }
    # A POST the door refuses for its origin or site: counted, and kept for the journal (at most 64 between two ticks).
    function Add-SentinelRefusal($req, [string]$origin, [string]$site) {
        [System.Threading.Monitor]::Enter($s.lock)
        try {
            $s.refused = [long]$s.refused + 1
            [void]$s.refusals.Add(@{ origin = (Limit-SentinelText $origin); fetch_site = (Limit-SentinelText $site); path = (Limit-SentinelText ([string]$req.Url.AbsolutePath)); method = (Limit-SentinelText ([string]$req.HttpMethod)) })
            while ($s.refusals.Count -gt 64) { $s.refusals.RemoveAt(0); $s.refusedDropped = [long]$s.refusedDropped + 1 }
        } finally { [System.Threading.Monitor]::Exit($s.lock) }
    }
    function Send-SentinelAnswer($resp, [int]$code, [string]$text, [string]$allow) {
        try {
            $resp.StatusCode = $code
            $resp.AddHeader("Cache-Control", "no-store, max-age=0")
            if ($allow) { $resp.AddHeader("Allow", $allow) }
            $resp.ContentType = "text/plain; charset=utf-8"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
            $resp.ContentLength64 = $bytes.Length
            $resp.OutputStream.Write($bytes, 0, $bytes.Length)
        } catch { }
        try { $resp.Close() } catch { }
    }
    # One request. The origin check is the main server's (Test-IsForbiddenRequest): an Origin other than this server's two
    # is refused with 403 and nothing is sent. The site check is that test's too, with one difference: same-site is
    # accepted here, as plan step 10 specifies, where Test-IsForbiddenRequest refuses it. That is harmless because a
    # browser sends its page's Origin with a POST, and a page on another localhost port is same-site with an Origin the
    # origin check above refuses. A request with no Origin (the launcher's, or a program's) is accepted, as the plan
    # specifies. Then POST /stop only.
    # ⚠ Not a safety function. Any local process can reach this door, and that is accepted, because a stop is the harmless
    # direction; the origin and site checks do not stop a local program. The standing residuals are unchanged: the E-stop
    # is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no
    # external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking
    # (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop
    # is proven to reach the head board's Z lifts (the effect of 106r is unproven).
    function Invoke-SentinelRequest($ctx) {
        $req = $ctx.Request
        $resp = $ctx.Response
        $origin = [string]$req.Headers["Origin"]
        $site = [string]$req.Headers["Sec-Fetch-Site"]
        $allowed = @(("http://localhost:" + [int]$s.mainPort), ("http://127.0.0.1:" + [int]$s.mainPort))
        $badOrigin = ($origin -ne "" -and ($allowed -notcontains $origin))
        $badSite = ($site -ne "" -and $site -ne "same-origin" -and $site -ne "same-site" -and $site -ne "none")
        if ($badOrigin -or $badSite) {
            Add-SentinelRefusal $req $origin $site
            Send-SentinelAnswer $resp 403 "Forbidden: cross-origin request" ""
            return
        }
        if ([string]$req.Url.AbsolutePath -ne "/stop") { Send-SentinelAnswer $resp 404 "Not Found" ""; return }
        if ([string]$req.HttpMethod -ne "POST") { Send-SentinelAnswer $resp 405 "Method Not Allowed: POST /stop only" "POST"; return }
        $source = "no Origin header"
        if ($origin -ne "") { $source = Limit-SentinelText $origin }
        $script:doorFrameCount = 0
        $script:doorNotSentCount = 0
        Invoke-SentinelDoor $source
        # The answer says how many of the frames left this PC: a frame whose send failed is not reported as sent.
        $total = [int]$script:doorFrameCount
        $notLeft = [int]$script:doorNotSentCount
        $answer = "STOP accepted by the second stop door: its $total frames left this PC, and the server carries the stop out."
        if ($notLeft -gt 0) { $answer = "STOP accepted by the second stop door: $notLeft of its $total frames did not leave this PC, and the server carries the stop out." }
        Send-SentinelAnswer $resp 202 $answer ""
    }
    # What a failed bind says, as the page's code: another program holds the port, Windows refused it, or anything else.
    # The same codes as the board listener's (Get-BoardRxProblemCode), so the page has one Persian table for both.
    # PowerShell wraps the failed call's exception (MethodInvocationException), so the HttpListenerException is looked for
    # inside it. A prefix another listener holds fails with "conflicts with an existing registration" on Windows and on
    # Linux alike.
    function Get-SentinelBindCode($err) {
        $problem = "bind_failed"
        $inner = $err
        try { if ($null -ne $inner.InnerException) { $inner = $inner.InnerException } } catch { }
        $ec = 0
        try { if ($inner -is [System.Net.HttpListenerException]) { $ec = [int]$inner.ErrorCode } } catch { }
        $m = [string]$err.Message
        if ((@(32, 98, 183, 10048) -contains $ec) -or $m -match 'in use|already exists|sharing violation|Only one usage|conflicts with an existing registration') { $problem = "port_held" }
        elseif ((@(5, 13, 10013) -contains $ec) -or $m -match 'Access is denied|access denied') { $problem = "port_denied" }
        return $problem
    }
    function Wait-SentinelMs([int]$ms) {
        $waited = 0
        while ($s.run -and $waited -lt $ms) { Start-Sleep -Milliseconds 50; $waited += 50 }
    }

    $port = [int]$s.port
    $ls = $null
    $pending = $null
    while ($s.run) {
        if ($null -eq $ls) {
            $candidate = $null
            try {
                $candidate = New-Object System.Net.HttpListener
                $candidate.Prefixes.Add("http://localhost:" + $port + "/")
                $candidate.Start()
                $ls = $candidate
                $s.bindError = ""
                $s.bindCode = ""
                $s.boundUtc = [DateTime]::UtcNow.ToString("o")
                $s.bound = $true
            } catch {
                try { if ($null -ne $candidate) { $candidate.Close() } } catch { }
                $s.bound = $false
                $s.bindCode = Get-SentinelBindCode $_.Exception
                $s.bindError = ([string]$_.Exception.Message -replace '\s+', ' ').Trim()
                $s.bindTries = [long]$s.bindTries + 1
                Wait-SentinelMs 1000
                continue
            }
        }
        try {
            if ($null -eq $pending) { $pending = $ls.BeginGetContext($null, $null) }
            if (-not $pending.AsyncWaitHandle.WaitOne(50)) { continue }
            $ctx = $ls.EndGetContext($pending)
            $pending = $null
            try { Invoke-SentinelRequest $ctx } catch { try { $ctx.Response.Close() } catch { } }
        } catch {
            # The listener itself failed: it is closed, and bound again after a second.
            $pending = $null
            try { $ls.Close() } catch { }
            $ls = $null
            $s.bound = $false
            $s.bindCode = "bind_failed"
            $s.bindError = ([string]$_.Exception.Message -replace '\s+', ' ').Trim()
            Wait-SentinelMs 1000
        }
    }
    try { if ($null -ne $ls) { $ls.Close() } } catch { }
    $s.bound = $false
    try { if ($null -ne $script:headUdp) { $script:headUdp.Close() } } catch { }
    try { if ($null -ne $script:gantryUdp) { $script:gantryUdp.Close() } } catch { }
}

# Test-StopFlag: whether the second stop door has accepted a STOP that the main thread has not carried out yet
# (requested > handled). Read under the door's lock. Returns exactly $true or $false, and $false when the door was
# never made. Does no I/O.
function Test-StopFlag {
    $s = $script:stopSync
    if ($null -eq $s -or $null -eq $s.lock) { return $false }
    [System.Threading.Monitor]::Enter($s.lock)
    try { return ([long]$s.requested -gt [long]$s.handled) }
    finally { [System.Threading.Monitor]::Exit($s.lock) }
}

# The queued requests a STOP from the second stop door refuses: the state-changing ones (not a STOP and not read-only),
# as Add-WaitingRequest refuses them when a STOP queues behind them. Each gets Send-SupersededRequest's answer, and
# nothing is run. Returns nothing.
function Remove-QueuedBySentinelStop {
    if ($null -eq $script:readyRest) { return }
    for ($i = $script:readyRest.Count - 1; $i -ge 0; $i--) {
        $waiting = $script:readyRest[$i]
        if (-not (Test-IsStopRequest $waiting) -and -not (Test-IsReadOnlyRequest $waiting)) {
            $script:readyRest.RemoveAt($i)
            # The refusal is taken off the queue before its answer is sent, so one answer that fails cannot leave the
            # request queued behind the STOP (Send-SupersededRequest's own writes are in try blocks as well).
            try { Send-SupersededRequest $waiting } catch { }
        }
    }
}

# Carries out a STOP the second stop door accepted (production-cycle plan step 10), and returns $true, or returns $false
# when there is none. The door's frames are already out. Its record of them (the pending frames, and the feeders it
# cancelled) is handed to the stop core as a continued record, through $script:preStop as Stop-HomingSearch does, so the
# journal's stop.software lists the door's frames before the stop core's own. Then the stop core runs under the cause
# sentinel_stop: it re-sends the board frames after the main thread's last command, so the last datagram on each link is
# a stop frame, and RAPIDSTOP(2) and WDOG=0 follow on the ZMC. The queued state-changing requests are refused first
# (Remove-QueuedBySentinelStop). Returns exactly $true or $false and nothing else.
#
# Failures (production-cycle plan step 10, review of 2026-10-20). A STOP the door accepted is never refused, and never
# left unserved, because of a failure in this function's own steps. (1) The queued state-changing requests are refused
# first; a failure there is recorded as server.exception with route /stop, and the stop still runs. (2) The stop core's
# stages are each in their own try, so a throw that escapes Invoke-SoftwareStop comes after its board frames and its
# ZMC calls. It is recorded the same way, and the STOP is marked handled all the same: it is not retried, because a
# retry would repeat the board frames, the safe_state record and the console lines every 50 ms. The journal is then the
# only record that this stop ended with an exception.
# ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only
# stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
function Invoke-SentinelStopIfRequested {
    if (-not (Test-StopFlag)) { return $false }
    $s = $script:stopSync
    $upTo = [long]0
    $rec = $null
    [System.Threading.Monitor]::Enter($s.lock)
    try {
        $upTo = [long]$s.requested
        $rec = $s.pending
        $s.pending = $null
    } finally { [System.Threading.Monitor]::Exit($s.lock) }
    if ($null -eq $rec) {
        $rec = @{ t0 = [double](Get-MonoMs); frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null }
    }
    $rec.req = $script:journalReq
    $script:preStop = $rec
    try {
        try { Remove-QueuedBySentinelStop }
        catch {
            $queueError = $_
            try { Write-JournalException $queueError "/stop" "" } catch { }
        }
        $null = Invoke-SoftwareStop 'sentinel' '/stop' 'sentinel_stop'
    } catch {
        $stopError = $_
        try { Write-JournalException $stopError "/stop" "" } catch { }
    } finally {
        $script:preStop = $null
        [System.Threading.Monitor]::Enter($s.lock)
        try { if ($upTo -gt [long]$s.handled) { $s.handled = $upTo } }
        finally { [System.Threading.Monitor]::Exit($s.lock) }
    }
    return $true
}

# Invoke-SentinelStopIfRequested between requests: at the top of a pass, and before each queued request is served. Its
# journal record carries the path /stop and request number 0, as the tick's and the listener's do. Returns nothing and
# never throws.
function Invoke-SentinelStopOutside {
    if (-not (Test-StopFlag)) { return }
    $savedRoute = [string]$script:journalRoute
    $savedReq = $script:journalReq
    try {
        $script:journalRoute = "/stop"
        $script:journalReq = [long]0
        $null = Invoke-SentinelStopIfRequested
    } catch {
        $stopError = $_
        try { Write-JournalException $stopError "/stop" "" } catch { }
    } finally {
        $script:journalRoute = $savedRoute
        $script:journalReq = $savedReq
    }
}

# The refusals the second stop door kept since the last tick, written to the journal as request.forbidden: the same
# record and rate limit as a cross-origin request to this server, with the path /stop. Runs on the tick. Returns nothing.
function Write-StopSentinelRefusals {
    $s = $script:stopSync
    if ($null -eq $s -or $null -eq $s.lock) { return }
    $batch = @()
    [System.Threading.Monitor]::Enter($s.lock)
    try {
        if ($s.refusals.Count -gt 0) { $batch = @($s.refusals.ToArray()); $s.refusals.Clear() }
    } finally { [System.Threading.Monitor]::Exit($s.lock) }
    foreach ($r in $batch) {
        $o = [string]$r.origin
        $site = [string]$r.fetch_site
        $p = [string]$r.path
        $m = [string]$r.method
        Write-JournalOutsideRequest "/stop" { Write-JournalForbidden $o $site $p $m }
    }
}

# The second door's status for /api/status: stop_port (the port it listens on, or would listen on), sentinel_ok (whether it
# is listening now), sentinel_code (why it is not, when it is not), sentinel_refused (POSTs it refused) and
# sentinel_refused_dropped (refusals not kept for the journal, because 64 were waiting for the tick). Reads only.
function Set-StopDoorStatus {
    if ($null -eq $machineState) { return }
    $s = $script:stopSync
    if ($null -eq $s) {
        $machineState.stop_port = 0
        $machineState.sentinel_ok = $false
        $machineState.sentinel_code = "not_started"
        $machineState.sentinel_refused = 0
        $machineState.sentinel_refused_dropped = 0
        return
    }
    $machineState.stop_port = [int]$s.port
    $machineState.sentinel_ok = [bool]$s.bound
    $machineState.sentinel_code = [string]$s.bindCode
    $machineState.sentinel_refused = [long]$s.refused
    $machineState.sentinel_refused_dropped = [long]$s.refusedDropped
}

# ---- Atomic JSON writes and the state file (production-cycle plan step 9) -----------------------
# $script:jsonAtomicBeforeSwap is a test's seam, run before each swap attempt (inside the retry); it is null here.
$script:jsonAtomicBeforeSwap = $null
# Whether this runtime's FileStream has Flush(bool). Found at the first write.
$script:fsFlushToDisk = $null
# H2 (2026-11-11): the test seams of Write-CalibFile (described there), null here: a scriptblock before the flush and one before each swap attempt.
$script:calibBeforeFlush = $null
$script:calibBeforeSwap = $null
$script:calibLastFlush = ""
# Write-JsonAtomic writes $obj to a temp file in the same folder as $path, UTF-8 with a byte order mark
# (as before), then swaps it in: [IO.File]::Replace when $path exists (keeping $path.bak with -Backup),
# otherwise a move. A failure before the swap leaves $path as it was; the temp file is removed either way.
# The swap is tried up to four times, 50 ms apart, but only when it throws an IOException: another program
# may hold $path open, and journal_service.py opens machine-state.json without FILE_SHARE_DELETE, so a
# replace can meet a sharing violation while it reads. Any other exception is not retried.
# The temp file is opened WriteThrough and flushed. Where the runtime has FileStream.Flush(bool) (.NET Core
# 3.0+, .NET Standard 2.1) that is called too, to flush to the disk. Windows PowerShell 5.1 runs on .NET
# Framework, where that overload is not known to exist: there the write goes through to the device by
# WriteThrough and nothing more is claimed. Neither path is verified on the machine PC (docs/SAFETY-RESIDUALS.md,
# 2026-10-21, step 9).
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
# monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live
# only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and the
# effect of 106r on a Z lift is unproven. The file says what the server believes, not what the machine does.
function Write-JsonAtomic([string]$path, $obj, [switch]$Backup) {
    $full = [System.IO.Path]::GetFullPath($path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    $tmp = Join-Path $dir ("." + [System.IO.Path]::GetFileName($full) + "." + [guid]::NewGuid().ToString("N") + ".tmp")
    $text = [string]($obj | ConvertTo-Json -Depth 5) + "`r`n"
    if ($null -eq $script:fsFlushToDisk) { $script:fsFlushToDisk = [bool]([System.IO.FileStream].GetMethod('Flush', [type[]]@([bool]))) }
    try {
        $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
        try {
            $pre = (New-Object System.Text.UTF8Encoding($true)).GetPreamble()
            $fs.Write($pre, 0, $pre.Length)
            $body = (New-Object System.Text.UTF8Encoding($false)).GetBytes($text)
            $fs.Write($body, 0, $body.Length)
            $fs.Flush()
            if ($script:fsFlushToDisk) { $fs.Flush($true) }
        } finally { $fs.Dispose() }
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                if ($null -ne $script:jsonAtomicBeforeSwap) { & $script:jsonAtomicBeforeSwap $tmp $full }
                if ([System.IO.File]::Exists($full)) {
                    # A real null, not $null: PowerShell passes $null to a .NET string parameter as "", and File.Replace
                    # throws on "" (found by scripts/test_state_file.ps1, which replaces without -Backup on an existing file).
                    $bak = [System.Management.Automation.Language.NullString]::Value
                    if ($Backup) { $bak = $full + ".bak" }
                    [System.IO.File]::Replace($tmp, $full, $bak)
                } else {
                    [System.IO.File]::Move($tmp, $full)
                }
                break
            } catch [System.IO.IOException] {
                if ($attempt -ge 4) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } finally {
        if ([System.IO.File]::Exists($tmp)) { try { [System.IO.File]::Delete($tmp) } catch { } }
    }
}

# Keeps the bytes of a data file the server could not read under a name of their own, once, and returns the full path of that copy
# ("" when there is no file or it could not be copied). The name is <file>.unreadable-<the first 12 hex digits of the bytes' sha256>, so
# the same bytes are kept once however often the server starts, and a later write over the file (a checkpoint, an abandon) cannot take
# the evidence with it: <file>.bak holds one generation only. Reads the file and writes one new file beside it; never overwrites a copy;
# never throws; defining it does no I/O. Used by Initialize-RunState (cycle.ps1) for an unreadable run-state.json (plan step 18).
function Save-UnreadableDataCopy([string]$path) {
    $hasher = $null
    try {
        if ($path -eq "" -or -not (Test-Path -LiteralPath $path)) { return "" }
        $hasher = [System.Security.Cryptography.SHA256]::Create()
        $hex = ([System.BitConverter]::ToString($hasher.ComputeHash([System.IO.File]::ReadAllBytes($path)))).Replace("-", "").ToLowerInvariant()
        $dest = $path + ".unreadable-" + $hex.Substring(0, 12)
        if (-not (Test-Path -LiteralPath $dest)) { Copy-Item -LiteralPath $path -Destination $dest -ErrorAction Stop }
        return $dest
    } catch {
        return ""
    } finally {
        if ($null -ne $hasher) { $hasher.Dispose() }
    }
}

# ---- History of the saved position files: a copy before every replace, a list, a difference, a restore, an export (P3, 2026-11-11) ------
# hamed (2026-11-11): a saved position stays until the user changes or recalibrates it. Each writer below used to keep ONE .bak, so the second write after
# a bad one pushed the good file out. Now every server writer of feeders.json, cycle.json, nozzle-calibration.json, job.json and the named jobs
# (jobs/<name>.json) first copies the file it is about to replace into
#     data-history/<file>/<UTC stamp>-<reason>.json          (named jobs: data-history/jobs/<name>.json/...)
# beside the folder the file lives in (the history of a file is never inside the file's own folder listing: jobs/ stays a list of jobs). The stamp is
# yyyyMMddTHHmmssfffZ (UTC, strictly increasing within a file); the reason is the route that wrote (or what changed), reduced to [a-z0-9_.-] and 60
# characters. The bytes copied are the file's own, exactly (a byte-order mark included), so a version can be put back byte for byte.
#   * THE COPY COMES FIRST. Add-HistoryCopy runs before the replace, inside each writer, and a copy that cannot be made REFUSES the write (code
#     history_copy_failed, nothing written, the file as it was). The write itself keeps its atomic swap and its own validation, unchanged.
#   * A copy equal to the newest copy already there is not made again (no information is lost: the bytes are in the history).
#   * PRUNING keeps the newest 100 copies of a file and, besides them, the newest AND the oldest copy of each of the last 60 UTC days (the oldest copy of a day holds
#     the file as the day before ended: after more than 100 autosaves in a day the newest-100 rule alone dropped exactly that one, H2 2026-11-11) and every copy whose
#     reason is not a routine one (before-restore-*, restore-*, deleted, and any other reason the routine list below does not name: those are never pruned); the only copy is never pruned.
#     Pruning runs after a successful copy and never refuses a write.
#   * RESTORE (Invoke-HistoryRestore) puts one version back, byte for byte. It passes the SAME validators as a normal write of that file (the loader's own
#     checks: Test-DataFileText + Get-ReadBackProblem for feeders.json and cycle.json, Get-CalibBodyProblem for the calibration, Read-JobText for a job),
#     is refused while a production run holds the machine or an armed motion is in progress, is bound to the revision the operator was shown (expect: the
#     SHA-256 of the current file, or «none»), snapshots the current file into the history FIRST (reason before-restore-<stamp>), is journalled as
#     config.changed (what = history_restore) and is verified after the swap: if the file does not read back as the version, it is put back as it was.
#   * EXPORT (Get-HistoryExportView) is the four files and what the server knows about the frame in force, with the SHA-256 of each part. Import is not built.
# ⚠ WHAT HISTORY CANNOT DO. It keeps what was written; it cannot say that a number was RIGHT. A position TAUGHT by eye with the top camera, a MEASURED offset
# and a FACTORY figure are kept with the same care and are not told apart by being kept, and a restored version is only as good as it was: nothing here
# re-measures anything, moves the gantry, or sends a datagram. A restore of a cycle.json also refreshes the Z timing model this server holds in memory
# from the restored file (the one number read at start-up); nothing else is read at start-up. Not a safety function, and it adds none. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
# Test seams (null here): $script:historyBeforeSwap and $script:historyAfterSwap (scriptblocks, run around the swap of a history write / a restore) and
# $script:historyNowUtc (a clock for the stamps and the pruning).
$script:historyBeforeSwap = $null
$script:historyAfterSwap = $null
$script:historyNowUtc = $null

# The limits of history. keep_newest / keep_days: pruning (the newest 100 copies of a file and the newest and the oldest of each of the last 60 UTC days; see Get-HistoryPrunePlan). max_listed: versions in one list.
# The READ routes (files, list, diff) run on the server's one thread, where the tick, STOP and the status wait behind them, so each is bounded by work, not only by size (the
# figures are measurements under PowerShell 7: ConvertFrom-Json of a 56 KB job 11 ms, flattening its 4500 values 130 ms; Windows PowerShell 5.1 parses JSON several times slower
# and was NOT available to measure, so these are chosen to leave a wide margin, not proven on the machine PC):
#   read_max_bytes          a file (a version or the file now) larger than this is never parsed by files / list / diff: it is shown by its size and time only
#   list_read_budget_bytes  one list call reads and parses at most this many bytes of versions not read before (the newest first; the newest is always read when it is under
#                           read_max_bytes; a version read once is remembered, so a reload reads the next ones); the rest are listed as «not counted»
#   max_diff_bytes          two files together larger than this are not compared value by value (too_large)
#   max_diff_leaves         a file with more values than this is not compared value by value (too_large)
#   max_changes / max_warnings   what one answer carries
function Get-HistoryLimits {
    return @{ keep_newest = 100; keep_days = 60; max_listed = 200; max_changes = 400; max_warnings = 100; max_diff_bytes = 262144; max_diff_leaves = 6000; read_max_bytes = 524288; list_read_budget_bytes = 524288; reason_max = 60 }
}

# The files whose history is kept, by the name the routes and the page use for them.
function Get-HistoryFixedKeys { return @('feeders.json', 'cycle.json', 'nozzle-calibration.json', 'job.json') }

# A file's key (feeders.json, cycle.json, nozzle-calibration.json, job.json, or jobs/<name>) -> @{ ok; code; why; key; kind; live; dir; label; name }.
# live is the file's full path, dir the folder of its history. kind is feeders | cycle | calibration | job | named_job. A name that is not a valid job name (Test-JobName)
# is no key. Pure: it touches no file.
function Resolve-HistoryTarget([string]$key) {
    if ($null -eq $key) { $key = "" }
    $r = @{ ok = $false; code = "history_file_unknown"; why = ""; key = $key; kind = ""; live = ""; dir = ""; label = ""; name = "" }
    $live = ""
    if ($key -ceq "feeders.json") { $r.kind = "feeders"; $live = [string]$feedersFile }
    elseif ($key -ceq "cycle.json") { $r.kind = "cycle"; $live = [string]$cycleFile }
    elseif ($key -ceq "nozzle-calibration.json") { $r.kind = "calibration"; $live = [string]$calibFile }
    elseif ($key -ceq "job.json") { $r.kind = "job"; $live = [string]$jobFile }
    if ($r.kind -ne "") {
        if ($live -eq "") { $r.kind = ""; $r.why = "The path of " + $key + " is not known to this server"; return $r }
        try {
            $full = [System.IO.Path]::GetFullPath($live)
            $r.live = $full
            $r.dir = Join-Path (Join-Path ([System.IO.Path]::GetDirectoryName($full)) "data-history") $key
        } catch { $r.kind = ""; $r.why = "The path of " + $key + " could not be resolved"; return $r }
        $r.label = $key; $r.ok = $true; $r.code = ""
        return $r
    }
    if ($key.StartsWith("jobs/", [System.StringComparison]::Ordinal)) {
        $name = $key.Substring(5)
        $nm = Test-JobName $name
        if (-not $nm.ok) { $r.why = "Not a job name: " + $nm.why; return $r }
        $path = Get-JobPath $name
        if ($null -eq $path) { $r.why = "The job name does not make a path inside the jobs folder"; return $r }
        try {
            $root = [System.IO.Path]::GetFullPath([string]$jobsDir).TrimEnd([char]'\', [char]'/')
            $r.dir = Join-Path (Join-Path (Join-Path ([System.IO.Path]::GetDirectoryName($root)) "data-history") "jobs") ($name + ".json")
        } catch { $r.why = "The jobs folder could not be resolved"; return $r }
        $r.kind = "named_job"; $r.name = $name; $r.live = [string]$path; $r.label = $key; $r.ok = $true; $r.code = ""
        return $r
    }
    $r.why = "History is kept for feeders.json, cycle.json, nozzle-calibration.json, job.json and the named jobs (jobs/<name>) only"
    return $r
}

# The key of the file at `path`, or "" when its history is not kept (frame-checks.json, run-state.json, anything else). Paths compare ignoring case, as Windows does.
function Get-HistoryKeyForPath([string]$path) {
    if ([string]::IsNullOrEmpty($path)) { return "" }
    $cmp = [System.StringComparison]::OrdinalIgnoreCase
    $full = ""
    try { $full = [System.IO.Path]::GetFullPath($path) } catch { return "" }
    foreach ($k in @(Get-HistoryFixedKeys)) {
        $t = Resolve-HistoryTarget $k
        if ($t.ok -and [string]::Equals([string]$t.live, $full, $cmp)) { return $k }
    }
    try {
        $jroot = [System.IO.Path]::GetFullPath([string]$jobsDir).TrimEnd([char]'\', [char]'/')
        if ([string]::Equals([System.IO.Path]::GetDirectoryName($full), $jroot, $cmp)) {
            $leaf = [System.IO.Path]::GetFileName($full)
            if ($leaf.Length -gt 5 -and $leaf.EndsWith(".json", $cmp)) {
                $n = $leaf.Substring(0, $leaf.Length - 5)
                if ((Test-JobName $n).ok) { return ("jobs/" + $n) }
            }
        }
    } catch { }
    return ""
}

function Get-HistoryNow {
    if ($null -ne $script:historyNowUtc) { return ([datetime]$script:historyNowUtc).ToUniversalTime() }
    return [DateTime]::UtcNow
}
function ConvertTo-HistoryStamp([datetime]$utc) {
    return $utc.ToUniversalTime().ToString("yyyyMMdd'T'HHmmssfff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}
# The time a stamp names (UTC), or $null when it is not a stamp.
function ConvertFrom-HistoryStamp([string]$s) {
    $d = [datetime]::MinValue
    $styles = ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    if ([datetime]::TryParseExact($s, "yyyyMMdd'T'HHmmssfff'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { return $d }
    return $null
}

# A reason as it goes into a file name: the route or the change, lower case, only a-z 0-9 _ . - (anything else becomes -), at most 60 characters, never empty.
function ConvertTo-HistoryReason([string]$s) {
    if ($null -eq $s) { $s = "" }
    $trim = [char[]]@('-', '.')
    $t = [regex]::Replace($s.Trim().ToLowerInvariant(), '[^a-z0-9_.\-]+', '-')
    $t = [regex]::Replace($t, '-{2,}', '-').Trim($trim)
    $max = [int](Get-HistoryLimits).reason_max
    if ($t.Length -gt $max) { $t = $t.Substring(0, $max).TrimEnd($trim) }
    if ($t -eq "") { $t = "write" }
    return $t
}
# The reason of a copy: the one the writer gave, else the route being served (the journal's), else «write».
function Get-HistoryReasonFor([string]$explicit) {
    $s = $explicit
    if ($null -eq $s -or $s.Trim() -eq "") { $s = [string]$script:journalRoute }
    return (ConvertTo-HistoryReason $s)
}

function Get-HistoryBytesSha256([byte[]]$bytes) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant() } finally { $h.Dispose() }
}

# The copies in one history folder, NEWEST FIRST: @( [pscustomobject]@{ id; stamp; reason; path; bytes; at; ticks } ) (ticks: the file's last write, which with its path and size identifies it for the list's cache). id is the file name without .json. A file whose name is not
# <stamp>-<reason>.json (a temporary copy, something somebody dropped in) is not a version and is never listed, never pruned, never restored.
function Get-HistoryRows([string]$dir) {
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrEmpty($dir) -or -not [System.IO.Directory]::Exists($dir)) { return @() }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue)) {
        $m = [regex]::Match($f.Name, '^(?<stamp>[0-9]{8}T[0-9]{9}Z)-(?<reason>[A-Za-z0-9_.\-]{1,60})\.json\z')
        if (-not $m.Success) { continue }
        $at = ConvertFrom-HistoryStamp ([string]$m.Groups['stamp'].Value)
        if ($null -eq $at) { continue }
        [void]$out.Add([pscustomobject]@{ id = [string]$f.Name.Substring(0, $f.Name.Length - 5); stamp = [string]$m.Groups['stamp'].Value; reason = [string]$m.Groups['reason'].Value; path = [string]$f.FullName; bytes = [long]$f.Length; at = $at; ticks = [long]$f.LastWriteTimeUtc.Ticks })
    }
    if ($out.Count -eq 0) { return @() }
    # NEWEST FIRST. Sort-Object on the stamp and then the id, descending: the stamp is 19 characters of digits with a fixed T and Z, which every culture orders the same way, and the id
    # (the stamp and the reason) settles a tie. It is not [Array]::Sort with a comparer: that overload had never been used by this server and Windows PowerShell 5.1, which runs it, was
    # not available to try it (an ambiguous overload there would have made every write fail with «History copy failed»).
    return @($out.ToArray() | Sort-Object -Property stamp, id -Descending)
}

# The version of `target` called `id`, found by listing the folder (never by building a path from the id), or $null.
function Find-HistoryRow($target, [string]$id) {
    if ([string]::IsNullOrEmpty($id)) { return $null }
    foreach ($row in @(Get-HistoryRows ([string]$target.dir))) {
        if ([string]::Equals([string]$row.id, $id, [System.StringComparison]::Ordinal)) { return $row }
    }
    return $null
}

# What pruning keeps and drops. $rows is newest first (Get-HistoryRows). Kept:
#   * the first $keepNewest;
#   * the newest copy of each UTC day of the last $keepDays days (today counts as one);
#   * H2 (2026-11-11): the OLDEST copy of each of those days too. A copy holds the file as it was BEFORE the write that replaced it, so the oldest copy of a day holds the
#     file as the previous day ended, which is what «put it back as I left it yesterday» asks for. After more than $keepNewest autosaves in one UTC day the first rule alone
#     pruned exactly that copy;
#   * H2: every copy whose reason is not a ROUTINE one. A routine reason is one the server writes by itself on every ordinary save (api-<route>, run-first-done, write, and tick / stop, the two internal routes the journal names);
#     before-restore-<stamp>, restore-<stamp>, deleted (the copies made by a decision a person took: a restore, a delete) and any other reason this list does not name (the SERVER always writes the reason: a route, or one of these words; a reason nobody has listed as routine is kept until somebody decides it is) are never pruned. A row with no
#     reason is treated as routine (Get-HistoryRows always gives one).
# When that keeps nothing and there are copies, the newest is kept: the only copy is never pruned. Pure.
# Returns @{ keep = @(rows); drop = @(rows) }.
function Get-HistoryPrunePlan($rows, [datetime]$nowUtc, [int]$keepNewest, [int]$keepDays) {
    $all = @($rows)
    $keepIdx = New-Object 'System.Collections.Generic.HashSet[int]'
    for ($i = 0; $i -lt $all.Count -and $i -lt $keepNewest; $i++) { [void]$keepIdx.Add($i) }
    $cut = $nowUtc.ToUniversalTime().Date.AddDays(-([Math]::Max(1, $keepDays) - 1))
    $seen = @{}
    $oldestOfDay = @{}
    for ($i = 0; $i -lt $all.Count; $i++) {
        $day = ([datetime]$all[$i].at).ToUniversalTime().Date
        if ($day -lt $cut) { continue }
        $dk = $day.ToString("yyyyMMdd", [System.Globalization.CultureInfo]::InvariantCulture)
        if (-not $seen.ContainsKey($dk)) { $seen[$dk] = $true; [void]$keepIdx.Add($i) }
        # Newest first, so the last row seen for a day is its oldest.
        $oldestOfDay[$dk] = $i
    }
    foreach ($dk in @($oldestOfDay.Keys)) { [void]$keepIdx.Add([int]$oldestOfDay[$dk]) }
    for ($i = 0; $i -lt $all.Count; $i++) {
        $rs = ""
        if ($null -ne $all[$i].PSObject.Properties['reason']) { $rs = [string]$all[$i].reason }
        if ($rs -ne "" -and $rs -cnotmatch '^(api-.+|run-first-done|write|tick|stop)\z') { [void]$keepIdx.Add($i) }
    }
    if ($keepIdx.Count -eq 0 -and $all.Count -gt 0) { [void]$keepIdx.Add(0) }
    $keep = New-Object System.Collections.ArrayList
    $drop = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $all.Count; $i++) { if ($keepIdx.Contains($i)) { [void]$keep.Add($all[$i]) } else { [void]$drop.Add($all[$i]) } }
    return @{ keep = @($keep.ToArray()); drop = @($drop.ToArray()) }
}

# Prunes one history folder by the plan above. Returns how many copies it deleted. Never throws; a copy that cannot be deleted stays.
function Invoke-HistoryPrune([string]$dir) {
    $n = 0
    try {
        $lim = Get-HistoryLimits
        $rows = @(Get-HistoryRows $dir)
        if ($rows.Count -le 1) { return 0 }
        $plan = Get-HistoryPrunePlan $rows (Get-HistoryNow) ([int]$lim.keep_newest) ([int]$lim.keep_days)
        if (@($plan.keep).Count -eq 0) { return 0 }
        foreach ($row in @($plan.drop)) {
            try { [System.IO.File]::Delete([string]$row.path); $n++ } catch { }
        }
    } catch { }
    return $n
}

# Writes bytes as a file, atomically (the pattern of Write-JobBytesAtomic: a dotted temporary beside it, flushed to the disk, then the file is replaced - the previous
# content kept as <file>.bak when $backup - or, when there is none yet, moved into place). Throws on failure, the temporary removed. $script:historyBeforeSwap is
# the test seam, called with the temporary and the final path before each swap attempt. With $create the file is NEW and is never put over an existing one: the
# swap is a move that refuses a taken name, and the function answers $true (made) or $false (the name was taken meanwhile, nothing written).
function Write-HistoryBytes([string]$path, [byte[]]$bytes, [bool]$backup, [bool]$create = $false) {
    $full = [System.IO.Path]::GetFullPath($path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    $tmp = Join-Path $dir ("." + [System.IO.Path]::GetFileName($full) + "." + [guid]::NewGuid().ToString("N") + ".tmp")
    if ($null -eq $script:fsFlushToDisk) { $script:fsFlushToDisk = [bool]([System.IO.FileStream].GetMethod('Flush', [type[]]@([bool]))) }
    $taken = $false
    try {
        $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
        try {
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            if ($script:fsFlushToDisk) { $fs.Flush($true) }
        } finally { $fs.Dispose() }
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                if ($null -ne $script:historyBeforeSwap) { & $script:historyBeforeSwap $tmp $full }
                if ($create) {
                    # A NEW file, never over one: the move refuses a name that is taken (another writer made it between the check and now), and that is an answer, not an error.
                    [System.IO.File]::Move($tmp, $full)
                } elseif ([System.IO.File]::Exists($full)) {
                    $bak = [System.Management.Automation.Language.NullString]::Value
                    if ($backup) { $bak = $full + ".bak" }
                    [System.IO.File]::Replace($tmp, $full, $bak)
                } else {
                    [System.IO.File]::Move($tmp, $full)
                }
                break
            } catch [System.IO.IOException] {
                if ($create -and [System.IO.File]::Exists($full)) { $taken = $true; break }
                if ($attempt -ge 4) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } finally {
        if ([System.IO.File]::Exists($tmp)) { try { [System.IO.File]::Delete($tmp) } catch { } }
    }
    if ($create) { return (-not $taken) }
}

# The stamp after `stamp` in a history folder: one millisecond later, and later than the newest copy listed now (a copy another writer made meanwhile).
function Get-HistoryNextStamp([string]$dir, [string]$stamp) {
    $next = (ConvertFrom-HistoryStamp $stamp).AddMilliseconds(1)
    $rows = @(Get-HistoryRows $dir)
    if ($rows.Count -gt 0) {
        $n = (ConvertFrom-HistoryStamp ([string]$rows[0].stamp)).AddMilliseconds(1)
        if ($n -gt $next) { $next = $n }
    }
    return (ConvertTo-HistoryStamp $next)
}

# THE COPY BEFORE THE REPLACE. Every writer of a file whose history is kept calls this with the path it is about to replace (or delete), BEFORE it does.
# Returns @{ ok; tracked; copied; skipped; id; code; why }:
#   ok false           the copy could not be made: the writer refuses (code history_copy_failed, `why` is the sentence) and writes nothing
#   tracked false      the file's history is not kept (any other file): nothing to do, ok
#   skipped no_file    there is no file to copy (the first write); same_as_newest: the newest copy already holds these bytes
# The copy is the file's own bytes, written atomically into the history folder under a stamp strictly later than every copy there, and read back for its size.
# Pruning runs afterwards and cannot make this fail.
function Add-HistoryCopy([string]$path, [string]$reason = "") {
    $r = @{ ok = $true; tracked = $false; copied = $false; skipped = ""; id = ""; code = ""; why = "" }
    $key = Get-HistoryKeyForPath $path
    if ($key -eq "") { return $r }
    $t = Resolve-HistoryTarget $key
    if (-not $t.ok) { return $r }
    $r.tracked = $true
    $leaf = [System.IO.Path]::GetFileName([string]$t.live)
    if (-not [System.IO.File]::Exists([string]$t.live)) { $r.skipped = "no_file"; return $r }
    try {
        $bytes = [System.IO.File]::ReadAllBytes([string]$t.live)
        [void][System.IO.Directory]::CreateDirectory([string]$t.dir)
        $rows = @(Get-HistoryRows ([string]$t.dir))
        $sha = Get-HistoryBytesSha256 $bytes
        if ($rows.Count -gt 0 -and [long]$rows[0].bytes -eq [long]$bytes.Length) {
            if ((Get-HistoryBytesSha256 ([System.IO.File]::ReadAllBytes([string]$rows[0].path))) -ceq $sha) { $r.skipped = "same_as_newest"; $r.id = [string]$rows[0].id; return $r }
        }
        $stamp = ConvertTo-HistoryStamp (Get-HistoryNow)
        if ($rows.Count -gt 0 -and [string]::CompareOrdinal($stamp, [string]$rows[0].stamp) -le 0) {
            $stamp = ConvertTo-HistoryStamp ((ConvertFrom-HistoryStamp ([string]$rows[0].stamp)).AddMilliseconds(1))
        }
        $why = Get-HistoryReasonFor $reason
        # Never over an existing copy, whoever else is writing this folder: the name is claimed by a move that refuses a taken name (Write-HistoryBytes with $create). A name
        # that is taken (a file that is not listed, a clock that stood still, another writer) moves the stamp past the newest copy listed NOW, and the copy tries again.
        $made = $false
        $dest = ""
        for ($guard = 0; $guard -lt 200; $guard++) {
            $dest = Join-Path ([string]$t.dir) ($stamp + "-" + $why + ".json")
            if (-not [System.IO.File]::Exists($dest)) {
                if (Write-HistoryBytes $dest $bytes $false $true) { $made = $true; break }
            }
            $stamp = Get-HistoryNextStamp ([string]$t.dir) $stamp
        }
        if (-not $made) { throw "no free name for the copy" }
        if (([System.IO.FileInfo]$dest).Length -ne [long]$bytes.Length) {
            try { [System.IO.File]::Delete($dest) } catch { }
            throw "the copy does not have the size of the file"
        }
        $r.copied = $true
        $r.id = $stamp + "-" + $why
    } catch {
        $r.ok = $false; $r.copied = $false; $r.code = "history_copy_failed"
        $r.why = "History copy failed: the previous " + $leaf + " could not be kept in data-history (" + (($_.Exception.Message -replace '\s+', ' ').Trim()) + ") - nothing was written"
        return $r
    }
    [void](Invoke-HistoryPrune ([string]$t.dir))
    return $r
}

# A file's bytes as text and an object: @{ ok; text; obj; bom; why }. The text has no byte-order mark; the bytes must be strict UTF-8; the JSON must be an object.
function ConvertFrom-HistoryBytes([byte[]]$bytes) {
    $r = @{ ok = $false; text = ""; obj = $null; bom = $false; why = "" }
    $start = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $start = 3; $r.bom = $true }
    $text = ""
    try { $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes, $start, $bytes.Length - $start) }
    catch { $r.why = "the bytes are not valid UTF-8 text"; return $r }
    $r.text = $text
    if ($text.Trim().Length -eq 0) { $r.why = "the file is empty"; return $r }
    $obj = $null
    try { $obj = $text | ConvertFrom-Json } catch { $r.why = "the file is not valid JSON"; return $r }
    if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { $r.why = "the file is not a JSON object"; return $r }
    $r.ok = $true; $r.obj = $obj
    return $r
}

# Would a normal write of this file have accepted these bytes? @{ ok; why; code; obj }. The SAME checks, not copies of them: feeders.json and cycle.json are read by
# Test-DataFileText (what Read-DataFile does with the text) and checked by Get-ReadBackProblem (what every route's write is held to); the calibration by
# Get-CalibBodyProblem (what /api/calibration/save checks); a job by Read-JobText (what /api/job/save checks, the 8 MiB limit included).
function Test-HistoryBytes([string]$kind, [byte[]]$bytes) {
    $r = @{ ok = $false; why = ""; code = "history_version_invalid"; obj = $null }
    if ($kind -eq "job" -or $kind -eq "named_job") {
        $jt = Read-JobText $bytes
        if (-not $jt.ok) { $r.why = [string]$jt.why; return $r }
        $r.obj = $jt.obj; $r.ok = $true
        return $r
    }
    $p = ConvertFrom-HistoryBytes $bytes
    if (-not $p.ok) { $r.why = [string]$p.why; return $r }
    $r.obj = $p.obj
    if ($kind -eq "feeders" -or $kind -eq "cycle") {
        $leaf = $(if ($kind -eq "feeders") { "feeders.json" } else { "cycle.json" })
        $dr = Test-DataFileText $p.text $leaf
        if ($dr.problem) { $r.why = [string]$dr.problem; return $r }
        $why = Get-ReadBackProblem $leaf $dr.data
        if ($why) { $r.why = $leaf + " would not read back: " + $why; return $r }
        $r.ok = $true
        return $r
    }
    if ($kind -eq "calibration") {
        $cp = Get-CalibBodyProblem $p.obj
        if ($cp) { $r.why = [string]$cp; return $r }
        $r.ok = $true
        return $r
    }
    $r.why = "unknown kind of file"
    return $r
}

# What the FILE NOW would refuse about a version that the version alone cannot show: the validators of a normal write (Test-HistoryBytes) see the bytes only, but a normal
# write of a calibration is also held against the file it replaces. @{ code; why } or $null. Today that is one rule, P1's (nozzle_measured_to_seed): a calibration that turns a
# MEASURED or operator-set nozzle back into exactly the factory seed is refused (Get-CalibSeedLoss, the function /api/calibration/save asks too), because a restore is a second way
# to put a calibration in the file and must not be the one that undoes what P1 closed. It reads the calibration on disk the way the save route does (Read-CalibFile), and
# parses the bytes again, so neither parsed object the caller holds is changed by the frame conversion. A file that is not there or does not read has no measurement to lose.
function Get-HistoryRestoreRefusal($target, [byte[]]$bytes) {
    if ([string]$target.kind -ne "calibration") { return $null }
    $c = Read-CalibFile
    if ($c.problem -or $null -eq $c.data -or -not $c.data.nozzles) { return $null }
    $vp = ConvertFrom-HistoryBytes $bytes
    if (-not $vp.ok) { return $null }
    [void](Convert-CalibToNozzle1Frame $c.data)
    [void](Convert-CalibToNozzle1Frame $vp.obj)
    $loss = Get-CalibSeedLoss $c.data $vp.obj
    if ($null -eq $loss) { return $null }
    return @{ code = "history_restore_measured_to_seed"; why = ("Restore refused: nozzle " + $loss.nozzle + " holds a measured or operator-set offset (" + $loss.why + ") and this version has the exact factory seed for it. No route puts the factory figure back over a measurement on purpose (saving a calibration is refused the same way, nozzle_measured_to_seed). Pick a version in which that nozzle is not the factory seed, or measure it again. Nothing was written") }
}

# The counts a version is listed with (the page shows them in Persian). kind as Resolve-HistoryTarget; $obj the parsed file or $null.
#   feeders      feeders (records), taught (a taught X and Y: nothing here writes a prediction), depth_set
#   cycle        board_points, tips, reject_taught, z_timing_source
#   calibration  nozzles, measured (calibrated: the bottom camera and its focus depth; for nozzle 1 it can mean only the focus), reference (nozzle 1 when it is the X/Y REFERENCE:
#                Test-NozzleXyReference, offset 0, 0 by definition, never «factory» and never an unmeasured offset, and not already counted as measured), factory (exactly the
#                factory seed: Get-FactorySeedState), other (an offset that is none of these: an imprint, an applied measurement without a focus depth, a hand edit), frame, top_link
#   job          parts (components), origin (a board origin is taught), fiducials (marks), name
function Get-HistorySummary([string]$kind, $obj) {
    $s = [ordered]@{ readable = $false }
    if ($null -eq $obj) { return $s }
    $s.readable = $true
    if ($kind -eq "feeders") {
        $total = 0; $taught = 0; $depth = 0
        $f = $obj.feeders
        if ($f -is [System.Management.Automation.PSCustomObject]) {
            foreach ($p in $f.PSObject.Properties) {
                $rec = $p.Value
                if ($null -eq $rec) { continue }
                $total++
                if (Test-FeederTaught $rec) { $taught++ }
                if (Test-FiniteNumber $rec.pick_depth_mm 1e6) { $depth++ }
            }
        }
        $s.feeders = $total; $s.taught = $taught; $s.depth_set = $depth
    } elseif ($kind -eq "cycle") {
        $pts = 0
        if ($obj.board -and $null -ne $obj.board.points) { $pts = @($obj.board.points).Count }
        $tips = 0
        if ($obj.tips -is [System.Management.Automation.PSCustomObject]) { $tips = @($obj.tips.PSObject.Properties).Count }
        $zs = ""
        if ($obj.z_timing) { $zs = [string]$obj.z_timing.source }
        $s.board_points = $pts; $s.tips = $tips; $s.reject_taught = [bool]($null -ne $obj.reject); $s.z_timing_source = $zs
    } elseif ($kind -eq "calibration") {
        $total = 0; $measured = 0; $factory = 0; $reference = 0
        if ($obj.nozzles -is [System.Management.Automation.PSCustomObject]) {
            foreach ($p in $obj.nozzles.PSObject.Properties) {
                if (-not [regex]::IsMatch([string]$p.Name, '^[0-9]{1,2}$')) { continue }
                $total++
                $n = $p.Value
                if ($null -eq $n) { continue }
                if ($n.calibrated -eq $true) { $measured++ }
                elseif ([int]$p.Name -eq 1 -and (Test-NozzleXyReference $obj 1)) { $reference++ }
                elseif ((Get-FactorySeedState $n ([int]$p.Name)).seed) { $factory++ }
            }
        }
        $s.nozzles = $total; $s.measured = $measured; $s.factory = $factory; $s.reference = $reference; $s.other = ($total - $measured - $factory - $reference)
        $s.frame = (Get-CalibFrame $obj); $s.top_link = [bool]($null -ne $obj.top_link)
    } else {
        $parts = 0
        if ($null -ne $obj.components) { $parts = @($obj.components).Count }
        $fids = 0
        if ($obj.fiducials -and $null -ne $obj.fiducials.marks) { $fids = @($obj.fiducials.marks | Where-Object { $null -ne $_ }).Count }
        $s.parts = $parts; $s.origin = [bool]($null -ne $obj.board_origin); $s.fiducials = $fids; $s.name = [string]$obj.name
    }
    return $s
}

# The file now: @{ exists; bytes; sha256; modified; readable; skipped; why; summary; obj }. Reads it as bytes and writes nothing (Read-JobWorking's unreadable-copy write is NOT used).
function Get-HistoryLiveInfo($target) {
    $o = @{ exists = $false; bytes = [long]0; sha256 = ""; modified = ""; readable = $false; skipped = $false; why = ""; summary = $null; obj = $null }
    try {
        if (-not [System.IO.File]::Exists([string]$target.live)) { return $o }
        $o.exists = $true
        $b = [System.IO.File]::ReadAllBytes([string]$target.live)
        $o.bytes = [long]$b.Length
        $o.sha256 = Get-HistoryBytesSha256 $b
        $o.modified = (Get-Item -LiteralPath ([string]$target.live)).LastWriteTimeUtc.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        # A file larger than read_max_bytes is not parsed here (its size, time and hash are given): see Get-HistoryLimits. `skipped` says so; `readable` is then false and is not a verdict.
        if ($o.bytes -gt [long](Get-HistoryLimits).read_max_bytes) {
            $o.skipped = $true; $o.why = "the file is larger than history reads value by value"
            $o.summary = [ordered]@{ readable = $false; skipped = $true }
            return $o
        }
        $p = ConvertFrom-HistoryBytes $b
        if ($p.ok) { $o.readable = $true; $o.obj = $p.obj; $o.summary = Get-HistorySummary ([string]$target.kind) $p.obj }
        else { $o.why = [string]$p.why; $o.summary = Get-HistorySummary ([string]$target.kind) $null }
    } catch { $o.why = "the file could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
    return $o
}
function ConvertTo-HistoryLivePublic($live) {
    return [ordered]@{ exists = [bool]$live.exists; bytes = [long]$live.bytes; sha256 = [string]$live.sha256; modified = [string]$live.modified; readable = [bool]$live.readable; skipped = [bool]$live.skipped; why = [string]$live.why; summary = $live.summary }
}

# What a list says about a version file that does not need the file now: remembered by the file's path, size and last write (a copy in data-history is never changed once written, so
# these three name its content), so a version read once is not read again. @{ sha256; readable; summary }. Bounded: it is emptied when it holds 4000.
$script:historyFactsCache = @{}
function Get-HistoryFactsKey($row) { return ([string]$row.path + "|" + [long]$row.bytes + "|" + [long]$row.ticks) }
function Save-HistoryFacts($row, $facts) {
    if ($null -eq $script:historyFactsCache -or $script:historyFactsCache.Count -ge 4000) { $script:historyFactsCache = @{} }
    $script:historyFactsCache[(Get-HistoryFactsKey $row)] = $facts
}
# The facts of a version from its bytes. $parsed is the parse the caller already has (@{ ok; obj }, as ConvertFrom-HistoryBytes answers) or $null.
function New-HistoryFacts([string]$kind, [byte[]]$bytes, $parsed) {
    $f = @{ sha256 = (Get-HistoryBytesSha256 $bytes); readable = $false; summary = $null }
    if ($null -eq $parsed) { $parsed = ConvertFrom-HistoryBytes $bytes }
    $f.readable = [bool]$parsed.ok
    $f.summary = Get-HistorySummary $kind $(if ($parsed.ok) { $parsed.obj } else { $null })
    return $f
}
# The facts of a row of a list: from the memory, else read now when the budget allows, else $null (not read: the list says «not counted»). $budget is @{ limit; spent } (bytes of
# versions read by this call; the first one read is always allowed). A version larger than read_max_bytes is never read here.
function Get-HistoryRowFacts($target, $row, $budget) {
    $key = Get-HistoryFactsKey $row
    if ($null -ne $script:historyFactsCache -and $script:historyFactsCache.ContainsKey($key)) { return $script:historyFactsCache[$key] }
    if ([long]$row.bytes -gt [long](Get-HistoryLimits).read_max_bytes) { return $null }
    if ($null -ne $budget) {
        if ([long]$budget.spent -gt 0 -and ([long]$budget.spent + [long]$row.bytes) -gt [long]$budget.limit) { return $null }
        $budget.spent = [long]$budget.spent + [long]$row.bytes
    }
    $b = $null
    try { $b = [System.IO.File]::ReadAllBytes([string]$row.path) } catch { return @{ sha256 = ""; readable = $false; summary = (Get-HistorySummary ([string]$target.kind) $null) } }
    $f = New-HistoryFacts ([string]$target.kind) $b $null
    Save-HistoryFacts $row $f
    return $f
}

# A version as the lists show it: id, stamp, time, reason, size, sha256, read, readable, same_as_current, summary. $facts is Get-HistoryRowFacts' answer; $null means the version
# was not read (read false, no counts: summary.skipped). Never throws.
function Get-HistoryRowView($target, $row, $live, $facts) {
    $v = [ordered]@{ id = [string]$row.id; stamp = [string]$row.stamp; at = ([datetime]$row.at).ToString("o", [System.Globalization.CultureInfo]::InvariantCulture); reason = [string]$row.reason; bytes = [long]$row.bytes; sha256 = ""; read = $false; readable = $false; same_as_current = $false; summary = [ordered]@{ readable = $false; skipped = $true } }
    if ($null -eq $facts) { return $v }
    $v.read = $true
    $v.sha256 = [string]$facts.sha256; $v.readable = [bool]$facts.readable; $v.summary = $facts.summary
    $v.same_as_current = [bool]($live.exists -and [string]$v.sha256 -ne "" -and ([string]$live.sha256 -ceq [string]$v.sha256))
    return $v
}
# GET /api/history/files: the files whose history is kept, with what each holds now and how many versions it has. The named jobs that have a history are listed after the four.
function Get-HistoryFilesView {
    $files = New-Object System.Collections.ArrayList
    foreach ($k in @(Get-HistoryFixedKeys)) {
        $t = Resolve-HistoryTarget $k
        if (-not $t.ok) { continue }
        $rows = @(Get-HistoryRows ([string]$t.dir))
        $live = Get-HistoryLiveInfo $t
        $newest = ""
        if ($rows.Count -gt 0) { $newest = [string]$rows[0].id }
        [void]$files.Add([ordered]@{ key = $k; kind = [string]$t.kind; named = $false; versions = $rows.Count; newest = $newest; current = (ConvertTo-HistoryLivePublic $live) })
    }
    try {
        $root = [System.IO.Path]::GetFullPath([string]$jobsDir).TrimEnd([char]'\', [char]'/')
        $jdir = Join-Path (Join-Path ([System.IO.Path]::GetDirectoryName($root)) "data-history") "jobs"
        if ([System.IO.Directory]::Exists($jdir)) {
            foreach ($d in @(Get-ChildItem -LiteralPath $jdir -Directory -Force -ErrorAction SilentlyContinue | Sort-Object -Property Name)) {
                if ($d.Name.Length -le 5 -or -not $d.Name.EndsWith(".json", [System.StringComparison]::Ordinal)) { continue }
                $nm = $d.Name.Substring(0, $d.Name.Length - 5)
                $t = Resolve-HistoryTarget ("jobs/" + $nm)
                if (-not $t.ok) { continue }
                $rows = @(Get-HistoryRows ([string]$t.dir))
                if ($rows.Count -eq 0) { continue }
                [void]$files.Add([ordered]@{ key = ("jobs/" + $nm); kind = "named_job"; named = $true; versions = $rows.Count; newest = [string]$rows[0].id; current = [ordered]@{ exists = [bool][System.IO.File]::Exists([string]$t.live) } })
            }
        }
    } catch { }
    return [ordered]@{ ok = $true; kind = "history_files"; files = @($files.ToArray()); limits = (Get-HistoryLimits); dir = "data-history" }
}

# GET /api/history/list?file=<key>: the versions of one file, newest first, and the file as it is now. At most list_read_budget_bytes of versions not read before are read and
# parsed per call (see Get-HistoryLimits); the others are listed by size and time with read false, and `unread` counts them.
function Get-HistoryListView([string]$key) {
    $t = Resolve-HistoryTarget $key
    if (-not $t.ok) { return @{ ok = $false; code = [string]$t.code; why = [string]$t.why } }
    $lim = Get-HistoryLimits
    $live = Get-HistoryLiveInfo $t
    $rows = @(Get-HistoryRows ([string]$t.dir))
    $list = New-Object System.Collections.ArrayList
    $budget = @{ limit = [long]$lim.list_read_budget_bytes; spent = [long]0 }
    $unread = 0
    foreach ($row in @($rows | Select-Object -First ([int]$lim.max_listed))) {
        $facts = Get-HistoryRowFacts $t $row $budget
        if ($null -eq $facts) { $unread++ }
        [void]$list.Add((Get-HistoryRowView $t $row $live $facts))
    }
    return [ordered]@{
        ok = $true; kind = "history_list"; file = [string]$t.key; file_kind = [string]$t.kind; current = (ConvertTo-HistoryLivePublic $live)
        versions = @($list.ToArray()); count = $rows.Count; truncated = [bool]($rows.Count -gt [int]$lim.max_listed); unread = $unread; limits = $lim
    }
}

# Which path of a document an entity is: a feeder, a nozzle, a tip, a package (by number), a component, a fiducial block (by designator or index), or a section.
# @{ group; id; field }. Pure.
function Get-HistoryEntity([string]$path) {
    $m = [regex]::Match($path, '^(feeders|nozzles|tips|packages)\.([^.\[\]]+)(?:\.(.*))?\z')
    if ($m.Success) { return @{ group = [string]$m.Groups[1].Value; id = [string]$m.Groups[2].Value; field = [string]$m.Groups[3].Value } }
    $m = [regex]::Match($path, '^(components)\[([^\]]*)\](?:\.(.*))?\z')
    if ($m.Success) { return @{ group = [string]$m.Groups[1].Value; id = [string]$m.Groups[2].Value; field = [string]$m.Groups[3].Value } }
    $m = [regex]::Match($path, '^([^.\[]+)(?:\.|(?=\[))?(.*)\z')
    if ($m.Success) { return @{ group = [string]$m.Groups[1].Value; id = ""; field = [string]$m.Groups[2].Value } }
    return @{ group = ""; id = ""; field = $path }
}

# The name an array of objects is matched by (ref, id or name: every element has it, and no two are equal), or "" (matched by position). Pure.
function Get-HistoryArrayKeyName($items) {
    $arr = @($items)
    if ($arr.Count -eq 0) { return "" }
    foreach ($cand in @('ref', 'id', 'name')) {
        $seen = @{}
        $good = $true
        foreach ($it in $arr) {
            if (-not ($it -is [System.Management.Automation.PSCustomObject])) { $good = $false; break }
            $p = $it.PSObject.Properties[$cand]
            if ($null -eq $p -or $null -eq $p.Value) { $good = $false; break }
            if (-not (($p.Value -is [string]) -or ($p.Value -is [ValueType]))) { $good = $false; break }
            $v = [string]$p.Value
            if ($v -eq "" -or $seen.ContainsKey($v)) { $good = $false; break }
            $seen[$v] = $true
        }
        if ($good) { return $cand }
    }
    return ""
}

# Flattens a parsed JSON document into path -> leaf in $out (an [ordered] dictionary). A leaf is @{ t; v } with t null | bool | num | str | emptyobj | emptyarr | deep.
# Objects join their keys with ".", arrays use [key] (Get-HistoryArrayKeyName) or [index]. A time (PowerShell 7 reads an ISO text as a DateTime) is a text in one fixed form.
function Add-HistoryLeaves($node, [string]$path, $out, [int]$depth, [int]$maxLeaves = 0, $state = $null) {
    # Iterative: an explicit stack and no function call per node. The recursive form cost about 200 microseconds a leaf in PowerShell 7 (a 56 KB job of 4500 leaves took 0.95 s, twice
    # for a difference), and a difference is worked out on the server's one thread, where STOP and the status wait behind it. Children are pushed last first, so the leaves are added
    # in document order, as the recursive form added them.
    $stack = New-Object 'System.Collections.Generic.Stack[object]'
    $stack.Push(@($node, $path, $depth))
    while ($stack.Count -gt 0) {
        $fr = $stack.Pop()
        $nd = $fr[0]; $pth = [string]$fr[1]; $dp = [int]$fr[2]
        # $maxLeaves (0: no cap) bounds the work: past it the walk stops and $state.capped says so, so a document of many values cannot hold the thread.
        if ($maxLeaves -gt 0 -and $out.Count -ge $maxLeaves) { if ($null -ne $state) { $state.capped = $true }; return }
        if ($null -eq $nd) { $out[$pth] = [pscustomobject]@{ t = "null"; v = $null }; continue }
        if ($dp -gt 24) { $out[$pth] = [pscustomobject]@{ t = "deep"; v = [string](ConvertTo-Json -InputObject $nd -Compress -Depth 4) }; continue }
        if ($nd -is [string]) { $out[$pth] = [pscustomobject]@{ t = "str"; v = [string]$nd }; continue }
        if ($nd -is [bool]) { $out[$pth] = [pscustomobject]@{ t = "bool"; v = [bool]$nd }; continue }
        if ($nd -is [datetime]) { $out[$pth] = [pscustomobject]@{ t = "str"; v = ([datetime]$nd).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }; continue }
        if ($nd -is [System.Management.Automation.PSCustomObject]) {
            $props = @($nd.PSObject.Properties)
            if ($props.Count -eq 0) { $out[$pth] = [pscustomobject]@{ t = "emptyobj"; v = "{}" }; continue }
            for ($i = $props.Count - 1; $i -ge 0; $i--) {
                $nm = [string]$props[$i].Name
                $stack.Push(@($props[$i].Value, $(if ($pth -eq "") { $nm } else { $pth + "." + $nm }), ($dp + 1)))
            }
            continue
        }
        if ($nd -is [System.Collections.IList]) {
            $items = @($nd)
            if ($items.Count -eq 0) { $out[$pth] = [pscustomobject]@{ t = "emptyarr"; v = "[]" }; continue }
            $kn = Get-HistoryArrayKeyName $items
            for ($i = $items.Count - 1; $i -ge 0; $i--) {
                $seg = $(if ($kn -ne "") { "[" + [string]$items[$i].PSObject.Properties[$kn].Value + "]" } else { "[" + $i + "]" })
                $stack.Push(@($items[$i], ($pth + $seg), ($dp + 1)))
            }
            continue
        }
        if ($nd -is [ValueType]) { $out[$pth] = [pscustomobject]@{ t = "num"; v = $nd }; continue }
        $out[$pth] = [pscustomobject]@{ t = "str"; v = [string]$nd }
    }
}
# Two leaves are equal when they are the same kind and the same value (numbers by value: 1 and 1.0 are one number). Pure.
function Test-HistoryLeafEqual($a, $b) {
    if ([string]$a.t -cne [string]$b.t) { return $false }
    if ([string]$a.t -ceq "null") { return $true }
    if ([string]$a.t -ceq "bool") { return ([bool]$a.v -eq [bool]$b.v) }
    if ([string]$a.t -ceq "num") {
        try { return ([double]$a.v -eq [double]$b.v) } catch { return ([string]$a.v -ceq [string]$b.v) }
    }
    return ([string]$a.v -ceq [string]$b.v)
}

# The paths that have a leaf BELOW them in `dict` (a path -> leaf table of Add-HistoryLeaves): every proper prefix of a leaf's path that ends where the path continues with a dot or
# a bracket, and the root («») when the document has any leaf of its own below it. Built ONCE per document, on the first empty container that needs it: asking each empty
# container by scanning every path was quadratic (3000 empty lists against 3000 values took 1.7 s under PowerShell 7, on the thread STOP waits behind). Pure.
function Get-HistoryLeafPrefixes($dict) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $seps = [char[]]@([char]'.', [char]'[')
    foreach ($k in $dict.Keys) {
        $ks = [string]$k
        if ($ks.Length -lt 2) { continue }
        $i = $ks.IndexOfAny($seps, 1)
        while ($i -ge 0) {
            [void]$set.Add($ks.Substring(0, $i))
            if ($i + 1 -ge $ks.Length) { break }
            $i = $ks.IndexOfAny($seps, $i + 1)
        }
    }
    if ($dict.Count -gt 0 -and -not $dict.Contains("")) { [void]$set.Add("") }
    return ,$set
}
# Is there a leaf below `path`? $prefixes is Get-HistoryLeafPrefixes of the document. Pure.
function Test-HistoryHasChildLeaf($prefixes, [string]$path) {
    return [bool]$prefixes.Contains($path)
}

# What changes when $verObj replaces $curObj ($curObj $null = no file now): every leaf that differs, as @{ total; changes; truncated }. A change is
# @{ path; group; id; field; kind; current; version }: kind changed (both have it, the values differ), removed (the file has it now and the version has not) or
# added (the version has it and the file has not). current / version are the leaf values. At most $max changes are listed; total counts them all. $maxLeaves (0: none) caps the
# values walked in each document; past it the answer is @{ capped = $true; total = 0 } and nothing is compared.
function Get-HistoryChanges($curObj, $verObj, [int]$max, [int]$maxLeaves = 0) {
    $a = [ordered]@{}
    $b = [ordered]@{}
    $cap = @{ capped = $false }
    if ($null -ne $curObj) { Add-HistoryLeaves $curObj "" $a 0 $maxLeaves $cap }
    Add-HistoryLeaves $verObj "" $b 0 $maxLeaves $cap
    # A document with more values than $maxLeaves is not compared at all (a half walk would show a difference that is not one): capped, no changes.
    if ($cap.capped) { return @{ total = 0; changes = @(); truncated = $false; capped = $true } }
    $paths = New-Object System.Collections.ArrayList
    foreach ($k in $a.Keys) { [void]$paths.Add([string]$k) }
    foreach ($k in $b.Keys) { if (-not $a.Contains($k)) { [void]$paths.Add([string]$k) } }
    $list = New-Object System.Collections.ArrayList
    $total = 0
    $prefA = $null; $prefB = $null
    foreach ($pth in $paths) {
        $inA = $a.Contains($pth)
        $inB = $b.Contains($pth)
        $kind = ""
        if ($inA -and $inB) {
            $la = $a[$pth]; $lb = $b[$pth]
            # Two texts are compared right here (what Test-HistoryLeafEqual does for them, and most leaves are texts: a function call per leaf costs more than the rest of the walk); every other
            # kind of leaf goes through it.
            if ([string]$la.t -ceq "str" -and [string]$lb.t -ceq "str") { if ([string]$la.v -ceq [string]$lb.v) { continue } }
            elseif (Test-HistoryLeafEqual $la $lb) { continue }
            $kind = "changed"
        } elseif ($inA) { $kind = "removed" } else { $kind = "added" }
        # An empty list or object on ONE side only is the other side's container seen from above ({} against {"a":1}): its leaves are listed one by one, so the empty one
        # is not a change of its own (it would read «points: [] added» beside every point «removed»).
        if ($kind -ne "changed") {
            $lf = $(if ($inA) { $a[$pth] } else { $b[$pth] })
            if ([string]$lf.t -ceq "emptyobj" -or [string]$lf.t -ceq "emptyarr") {
                $hasKids = $false
                if ($inA) {
                    if ($null -eq $prefB) { $prefB = Get-HistoryLeafPrefixes $b }
                    $hasKids = Test-HistoryHasChildLeaf $prefB $pth
                } else {
                    if ($null -eq $prefA) { $prefA = Get-HistoryLeafPrefixes $a }
                    $hasKids = Test-HistoryHasChildLeaf $prefA $pth
                }
                if ($hasKids) { continue }
            }
        }
        $total++
        if ($list.Count -ge $max) { continue }
        $e = Get-HistoryEntity $pth
        $cv = $null; $vv = $null
        if ($inA) { $cv = $a[$pth].v }
        if ($inB) { $vv = $b[$pth].v }
        [void]$list.Add([ordered]@{ path = [string]$pth; group = [string]$e.group; id = [string]$e.id; field = [string]$e.field; kind = $kind; current = $cv; version = $vv })
    }
    return @{ total = $total; changes = @($list.ToArray()); truncated = [bool]($total -gt $list.Count); capped = $false }
}

# A record with a finite X and Y: what these files call TAUGHT (nothing here writes a prediction to them). Pure.
# H1 (2026-11-12): it asks the one rule (Test-FeederTaught), which is «x_mm and y_mm are both finite numbers», for a feeder, the reject point and the board origin alike.
function Test-HistoryTaughtXy($rec) { return (Test-FeederTaught $rec) }

# Do two records differ in any of these numeric fields? A field that is a finite number on one side and not on the other differs; two finite numbers differ by value. Pure.
function Test-HistoryFieldsDiffer($a, $b, [string[]]$names) {
    foreach ($f in $names) {
        $x = $a.$f; $y = $b.$f
        $fx = Test-FiniteNumber $x 1e9
        $fy = Test-FiniteNumber $y 1e9
        if ($fx -ne $fy) { return $true }
        if ($fx -and [double]$x -ne [double]$y) { return $true }
    }
    return $false
}

# A cycle.json board point as one text (its X, Y, depth and nozzle, numbers in their round-trip form), to tell whether the version still has the same touch. Pure.
function Get-HistoryPointKey($pt) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $parts = New-Object System.Collections.ArrayList
    foreach ($f in @('x_mm', 'y_mm', 'depth_mm', 'nozzle')) {
        $v = $pt.$f
        if (Test-FiniteNumber $v 1e9) { [void]$parts.Add(([double]$v).ToString("R", $inv)) } else { [void]$parts.Add("?" + [string]$v) }
    }
    return ($parts -join "|")
}

# What a restore would take away that somebody TAUGHT or MEASURED, named so the confirm cannot hide it (the labels are the page's: TAUGHT, MEASURED, FACTORY). Each warning is
# @{ kind; ... }, and every kind has its Persian sentence on the page (histWarnFa; a test reads the kinds from this text):
#   feeders      taught_lost       a feeder that is TAUGHT now (an X and a Y) and has none in the version         { feeder }
#                taught_moved      a feeder taught in both, at another X or Y                                      { feeder }
#   calibration  measured_lost     a nozzle that is MEASURED now (calibrated) and is not in the version            { nozzle; becomes: factory | other | missing; xy_reference }
#                measured_moved    measured in both, at another X, Y or focus depth                                { nozzle; xy_reference }
#                offset_replaced   a nozzle whose offset is the operator's or an applied measurement's (a source that is not the factory file's, not calibrated: the nozzles P1's
#                                  rule keeps) and which the version changes                                        { nozzle; becomes }
#                                  xy_reference is true for nozzle 1 when it is the X/Y reference (Test-NozzleXyReference): its «calibrated» then stands for the FOCUS depth only.
#   cycle        board_points_lost board points TAUGHT now (a touch with its X, Y, depth and nozzle) that the version does not have   { lost; now; version }
#                reject_lost       the reject station is taught now and the version has none                       { }
#                reject_moved      taught in both, at another X, Y or drop depth                                    { }
#                tips_lost         nozzles whose tip delta is kept now and the version has none                     { nozzles }
#                tips_moved        nozzles whose tip delta differs                                                   { nozzles }
#                z_timing_lost     the Z timing is MEASURED now and the version's is not                            { becomes: the version's source }
#                z_timing_moved    measured in both, with other numbers                                              { }
#   job          origin_lost       the board origin is TAUGHT now and the version has none                           { }
#                origin_moved      taught in both, at another X or Y                                                 { }
#                fiducials_lost    marks now, more than the version has                                              { now; version }
# A feeder or nozzle key that is not a number is not looked at (a damaged file must not make the question throw). Pure: it reads the two parsed files.
function Get-HistoryWarnings([string]$kind, $curObj, $verObj) {
    $w = New-Object System.Collections.ArrayList
    $max = [int](Get-HistoryLimits).max_warnings
    if ($null -eq $curObj -or $null -eq $verObj) { return @() }
    $isObj = [System.Management.Automation.PSCustomObject]
    if ($kind -eq "calibration" -and $curObj.nozzles -is $isObj) {
        foreach ($p in $curObj.nozzles.PSObject.Properties) {
            if ($w.Count -ge $max) { break }
            if (-not [regex]::IsMatch([string]$p.Name, '^[0-9]{1,2}$')) { continue }
            $noz = [int]$p.Name
            $cn = $p.Value
            if ($null -eq $cn) { continue }
            $measured = ($cn.calibrated -eq $true)
            $operatorSet = ((-not $measured) -and ((Get-FactorySeedState $cn $noz).state -eq "other_source"))
            if (-not ($measured -or $operatorSet)) { continue }
            $vv = $null
            if ($verObj.nozzles -is $isObj) { $vn = $verObj.nozzles.PSObject.Properties[[string]$p.Name]; if ($null -ne $vn) { $vv = $vn.Value } }
            $ref = [bool](Test-NozzleXyReference $curObj $noz)
            if ($measured -and $null -ne $vv -and $vv.calibrated -eq $true) {
                if (Test-HistoryFieldsDiffer $cn $vv @('offset_x_mm', 'offset_y_mm', 'focus_z_steps')) { [void]$w.Add([ordered]@{ kind = "measured_moved"; nozzle = $noz; xy_reference = $ref }) }
                continue
            }
            if ($operatorSet -and $null -ne $vv -and -not (Test-HistoryFieldsDiffer $cn $vv @('offset_x_mm', 'offset_y_mm')) -and [string]$cn.offset_source -ceq [string]$vv.offset_source -and $vv.calibrated -ne $true) { continue }
            $becomes = "missing"
            if ($null -ne $vv) { $becomes = $(if ((Get-FactorySeedState $vv $noz).seed) { "factory" } else { "other" }) }
            if ($measured) { [void]$w.Add([ordered]@{ kind = "measured_lost"; nozzle = $noz; becomes = $becomes; xy_reference = $ref }) }
            else { [void]$w.Add([ordered]@{ kind = "offset_replaced"; nozzle = $noz; becomes = $becomes }) }
        }
    }
    if ($kind -eq "feeders" -and $curObj.feeders -is $isObj) {
        foreach ($p in $curObj.feeders.PSObject.Properties) {
            if ($w.Count -ge $max) { break }
            if (-not [regex]::IsMatch([string]$p.Name, '^[0-9]{1,3}$')) { continue }
            $cr = $p.Value
            if (-not (Test-HistoryTaughtXy $cr)) { continue }
            $vr = $null
            if ($verObj.feeders -is $isObj) { $vp = $verObj.feeders.PSObject.Properties[[string]$p.Name]; if ($null -ne $vp) { $vr = $vp.Value } }
            if (-not (Test-HistoryTaughtXy $vr)) {
                [void]$w.Add([ordered]@{ kind = "taught_lost"; feeder = [int]$p.Name })
            } elseif (Test-HistoryFieldsDiffer $cr $vr @('x_mm', 'y_mm')) {
                [void]$w.Add([ordered]@{ kind = "taught_moved"; feeder = [int]$p.Name })
            }
        }
    }
    if ($kind -eq "cycle") {
        $cp = @(); if ($curObj.board -and $null -ne $curObj.board.points) { $cp = @($curObj.board.points) }
        $vpts = @(); if ($verObj.board -and $null -ne $verObj.board.points) { $vpts = @($verObj.board.points) }
        if ($cp.Count -gt 0) {
            $have = @{}
            foreach ($pt in $vpts) { if ($null -ne $pt) { $have[(Get-HistoryPointKey $pt)] = $true } }
            $lost = 0
            foreach ($pt in $cp) { if ($null -ne $pt -and -not $have.ContainsKey((Get-HistoryPointKey $pt))) { $lost++ } }
            if ($lost -gt 0) { [void]$w.Add([ordered]@{ kind = "board_points_lost"; lost = $lost; now = $cp.Count; version = $vpts.Count }) }
        }
        if (Test-HistoryTaughtXy $curObj.reject) {
            if (-not (Test-HistoryTaughtXy $verObj.reject)) { [void]$w.Add([ordered]@{ kind = "reject_lost" }) }
            elseif (Test-HistoryFieldsDiffer $curObj.reject $verObj.reject @('x_mm', 'y_mm', 'drop_depth_mm')) { [void]$w.Add([ordered]@{ kind = "reject_moved" }) }
        }
        if ($curObj.tips -is $isObj) {
            $lostT = New-Object System.Collections.ArrayList
            $movedT = New-Object System.Collections.ArrayList
            foreach ($p in $curObj.tips.PSObject.Properties) {
                if (-not [regex]::IsMatch([string]$p.Name, '^[0-9]{1,2}$') -or $null -eq $p.Value) { continue }
                $vt = $null
                if ($verObj.tips -is $isObj) { $vq = $verObj.tips.PSObject.Properties[[string]$p.Name]; if ($null -ne $vq) { $vt = $vq.Value } }
                if ($null -eq $vt) { [void]$lostT.Add([int]$p.Name) }
                elseif (Test-HistoryFieldsDiffer $p.Value $vt @('delta_mm')) { [void]$movedT.Add([int]$p.Name) }
            }
            if ($lostT.Count -gt 0) { [void]$w.Add([ordered]@{ kind = "tips_lost"; nozzles = @($lostT.ToArray()) }) }
            if ($movedT.Count -gt 0) { [void]$w.Add([ordered]@{ kind = "tips_moved"; nozzles = @($movedT.ToArray()) }) }
        }
        if ($curObj.z_timing -and [string]$curObj.z_timing.source -ceq "measured") {
            $vz = $verObj.z_timing
            if (-not $vz -or [string]$vz.source -cne "measured") { [void]$w.Add([ordered]@{ kind = "z_timing_lost"; becomes = $(if ($vz) { [string]$vz.source } else { "" }) }) }
            elseif (Test-HistoryFieldsDiffer $curObj.z_timing $vz @('base_ms', 'ms_per_mm')) { [void]$w.Add([ordered]@{ kind = "z_timing_moved" }) }
        }
    }
    if ($kind -eq "job" -or $kind -eq "named_job") {
        if (Test-HistoryTaughtXy $curObj.board_origin) {
            if (-not (Test-HistoryTaughtXy $verObj.board_origin)) { [void]$w.Add([ordered]@{ kind = "origin_lost" }) }
            elseif (Test-HistoryFieldsDiffer $curObj.board_origin $verObj.board_origin @('x_mm', 'y_mm')) { [void]$w.Add([ordered]@{ kind = "origin_moved" }) }
        }
        $cf = 0; if ($curObj.fiducials -and $null -ne $curObj.fiducials.marks) { $cf = @($curObj.fiducials.marks | Where-Object { $null -ne $_ }).Count }
        $vf = 0; if ($verObj.fiducials -and $null -ne $verObj.fiducials.marks) { $vf = @($verObj.fiducials.marks | Where-Object { $null -ne $_ }).Count }
        if ($cf -gt $vf) { [void]$w.Add([ordered]@{ kind = "fiducials_lost"; now = $cf; version = $vf }) }
    }
    if ($w.Count -gt $max) { return @($w.ToArray() | Select-Object -First $max) }
    return @($w.ToArray())
}
# GET /api/history/diff?file=<key>&version=<id>: what a restore of that version would change. current.expect is the revision the restore must be given back
# (the SHA-256 of the file as listed, or «none» when there is no file): a restore of a file that changed since is refused (history_stale).
# can_restore / restore_problem / restore_code say whether a restore would accept the version: the validators of a normal write (history_version_invalid) and the rule that needs the
# file now (Get-HistoryRestoreRefusal: history_restore_measured_to_seed). A version too large to be parsed here has validated false: can_restore is then true and the restore checks it.
# Documents too large (max_diff_bytes together, max_diff_leaves values in one, read_max_bytes for one) are not compared value by value (too_large).
function Get-HistoryDiffView([string]$key, [string]$id) {
    $t = Resolve-HistoryTarget $key
    if (-not $t.ok) { return @{ ok = $false; code = [string]$t.code; why = [string]$t.why } }
    $row = Find-HistoryRow $t $id
    if ($null -eq $row) { return @{ ok = $false; code = "history_version_not_found"; why = ("There is no version " + $id + " of " + $key) } }
    $lim = Get-HistoryLimits
    $vb = $null
    try { $vb = [System.IO.File]::ReadAllBytes([string]$row.path) } catch { return @{ ok = $false; code = "history_version_unreadable"; why = ("The version could not be read: " + $_.Exception.Message) } }
    $live = Get-HistoryLiveInfo $t
    $vsha = Get-HistoryBytesSha256 $vb
    $expect = $(if ($live.exists) { [string]$live.sha256 } else { "none" })
    $identical = [bool]($live.exists -and ([string]$live.sha256 -ceq $vsha))
    # A version larger than read_max_bytes is not parsed here at all (see Get-HistoryLimits): whether the validators accept it is not known until the restore, which runs them
    # (validated false), and the answer says the file is too large to compare. Otherwise it is parsed ONCE, by the validators, and that parse is reused for the counts and the
    # comparison (it used to be parsed three times).
    $big = [bool]([long]$vb.Length -gt [long]$lim.read_max_bytes)
    # The one cheap refusal a large version can get without being parsed: a job over the 8 MiB limit (Read-JobText answers before it parses anything).
    $overJob = [bool](([string]$t.kind -eq "job" -or [string]$t.kind -eq "named_job") -and [long]$vb.Length -gt [long](Get-JobLimits).max_bytes)
    $validated = [bool](-not $big -or $overJob)
    $valid = @{ ok = $true; why = ""; obj = $null }
    $vobj = $null
    $parsed = $null
    if ($validated) {
        $valid = Test-HistoryBytes ([string]$t.kind) $vb
        $vobj = $valid.obj
        if ($null -eq $vobj) { $pp = ConvertFrom-HistoryBytes $vb; if ($pp.ok) { $vobj = $pp.obj } }
        $parsed = @{ ok = [bool]($null -ne $vobj); obj = $vobj }
    }
    $rr = $null
    if (-not $big -and $valid.ok) { $rr = Get-HistoryRestoreRefusal $t $vb }
    $canRestore = [bool]($valid.ok -and $null -eq $rr)
    $restoreProblem = ""; $restoreCode = ""
    if (-not $valid.ok) { $restoreProblem = [string]$valid.why; $restoreCode = "history_version_invalid" }
    elseif ($null -ne $rr) { $restoreProblem = [string]$rr.why; $restoreCode = [string]$rr.code }
    $facts = $null
    if (-not $big) { $facts = New-HistoryFacts ([string]$t.kind) $vb $parsed; Save-HistoryFacts $row $facts }
    $rv = Get-HistoryRowView $t $row $live $facts
    $out = [ordered]@{
        ok = $true; kind = "history_diff"; file = [string]$t.key; file_kind = [string]$t.kind; version = $rv
        current = (ConvertTo-HistoryLivePublic $live); expect = $expect
        can_restore = $canRestore; validated = $validated; restore_problem = $restoreProblem; restore_code = $restoreCode
        identical = $identical
        compared = $false; too_large = $false; total_changes = 0; truncated = $false; changes = @(); warnings = @()
    }
    if ($identical) { return $out }
    if ($big -or [bool]$live.skipped -or (([long]$vb.Length + [long]$live.bytes) -gt [long]$lim.max_diff_bytes)) { $out.too_large = $true; return $out }
    if (-not $parsed.ok) { return $out }
    if ($live.exists -and -not $live.readable) { return $out }
    $ch = Get-HistoryChanges $live.obj $vobj ([int]$lim.max_changes) ([int]$lim.max_diff_leaves)
    if ($ch.capped) { $out.too_large = $true; return $out }
    $out.compared = $true; $out.total_changes = [int]$ch.total; $out.truncated = [bool]$ch.truncated; $out.changes = @($ch.changes)
    $out.warnings = @(Get-HistoryWarnings ([string]$t.kind) $live.obj $vobj)
    return $out
}
# The refusal a restore gets while a production run holds the machine (running, pausing or paused: the busy gate refuses the first two by path, but a paused run allows every
# route, so this check names it itself) or while an armed motion is in progress (the machine is armed and a gantry move is still being checked, or a nozzle is believed
# down). Belief reads only: nothing is asked of the ZMC or a board. $null when a restore may go on. @{ text; code }.
function Get-HistoryMotionRefusal {
    if (Test-RunActive) {
        return @{ code = "history_restore_run_active"; text = "Restore refused: a production run holds the machine (running, pausing or paused). Stop or abandon the run first; a file a run started on must not change under it" }
    }
    $armed = $false
    try { $armed = [bool]$machineState.armed } catch { $armed = $false }
    if (-not $armed) { return $null }
    if ($null -ne $script:gantryTarget) {
        return @{ code = "history_restore_motion"; text = "Restore refused: the machine is armed and a gantry move is still being checked. Wait for it to finish, or press STOP, then restore" }
    }
    $down = $false
    if ($null -ne ${function:Test-AnyNozzleBelievedDown}) { try { $down = [bool](Test-AnyNozzleBelievedDown ([double](Get-MonoMs))) } catch { $down = $false } }
    if ($down) {
        return @{ code = "history_restore_motion"; text = "Restore refused: the machine is armed and a nozzle is believed to be down or still moving. Raise it, or press STOP, then restore" }
    }
    return $null
}

# Does the file on disk now read the way the server reads it? "" when it does, else why not. The loaders themselves, not copies of their checks.
function Get-HistoryLiveProblem($target) {
    $kind = [string]$target.kind
    if ($kind -eq "feeders") { $st = Get-FeedersFileState; return [string]$st.problem }
    if ($kind -eq "cycle") { $st = Get-CycleFileState; return [string]$st.problem }
    if ($kind -eq "calibration") {
        $c = Read-CalibFile
        if ($c.problem) { return [string]$c.problem }
        if ($null -eq $c.data) { return "the calibration file is missing" }
        return [string](Get-CalibBodyProblem $c.data)
    }
    try {
        $b = [System.IO.File]::ReadAllBytes([string]$target.live)
        $jt = Read-JobText $b
        if (-not $jt.ok) { return [string]$jt.why }
    } catch { return ("the file could not be read: " + $_.Exception.Message) }
    return ""
}

# POST /api/history/restore: puts version `id` of file `key` back, byte for byte. $expect is the revision the operator was shown (current.expect of the diff). Returns
# @{ ok; code; why; file; version; written; snapshot; sha256; bytes; previous_sha256 }. Order of the checks, each with its own code, nothing written before the last:
#   history_file_unknown / history_version_not_found   the file or the version is not there
#   history_restore_run_active / history_restore_motion  Get-HistoryMotionRefusal
#   history_expect_invalid / history_stale             `expect` is not a SHA-256 or «none», or the file is no longer what the operator was shown
#   history_live_unreadable                            the file is there and could not be read, so a copy of it could not be kept first
#   history_version_invalid                            the validators of a normal write of that file refuse the bytes
#   history_restore_measured_to_seed                   (a calibration) the version would turn a MEASURED or operator-set nozzle back into the factory seed (Get-HistoryRestoreRefusal)
#   job_exists / job_too_many (a named job that is gone)  the name is taken in another case, or the folder is full
#   history_copy_failed                                the current file could not be snapshotted first
#   history_restore_write_failed / history_restore_unreadable  the swap failed, or the file does not read back as the version (it is put back as it was)
# A version equal to the file now is a success that writes nothing.
function Invoke-HistoryRestore([string]$key, [string]$id, [string]$expect) {
    $r = @{ ok = $false; code = ""; why = ""; file = $key; version = $id; written = $false; snapshot = ""; sha256 = ""; bytes = [long]0; previous_sha256 = "" }
    $t = Resolve-HistoryTarget $key
    if (-not $t.ok) { $r.code = [string]$t.code; $r.why = [string]$t.why; return $r }
    $row = Find-HistoryRow $t $id
    if ($null -eq $row) { $r.code = "history_version_not_found"; $r.why = ("There is no version " + $id + " of " + $key); return $r }
    $mr = Get-HistoryMotionRefusal
    if ($null -ne $mr) { $r.code = [string]$mr.code; $r.why = [string]$mr.text; return $r }
    if ($expect -cne "none" -and -not [regex]::IsMatch([string]$expect, '^[0-9a-f]{64}\z')) {
        $r.code = "history_expect_invalid"; $r.why = "Restore refused: it must be given the revision of the file the operator was shown (expect: a SHA-256, or none when there was no file)"; return $r
    }
    $live = Get-HistoryLiveInfo $t
    if ($live.exists -and [string]$live.sha256 -eq "") {
        $r.code = "history_live_unreadable"; $r.why = "Restore refused: the current file could not be read, so a copy of it could not be kept first. " + [string]$live.why; return $r
    }
    $now = $(if ($live.exists) { [string]$live.sha256 } else { "none" })
    $r.previous_sha256 = $(if ($live.exists) { [string]$live.sha256 } else { "" })
    if ($expect -cne $now) {
        $r.code = "history_stale"; $r.why = "Restore refused: the file changed after the difference was shown (another window, or a save). Look at the difference again, then restore"; return $r
    }
    $vb = $null
    try { $vb = [System.IO.File]::ReadAllBytes([string]$row.path) } catch { $r.code = "history_version_unreadable"; $r.why = ("The version could not be read: " + $_.Exception.Message); return $r }
    $v = Test-HistoryBytes ([string]$t.kind) $vb
    if (-not $v.ok) { $r.code = "history_version_invalid"; $r.why = "Restore refused: this version would not be accepted as a saved file today (" + [string]$v.why + "). Nothing was written"; return $r }
    $vsha = Get-HistoryBytesSha256 $vb
    $r.sha256 = $vsha; $r.bytes = [long]$vb.Length
    if ($live.exists -and [string]$live.sha256 -ceq $vsha) { $r.ok = $true; return $r }
    $lr = Get-HistoryRestoreRefusal $t $vb
    if ($null -ne $lr) { $r.code = [string]$lr.code; $r.why = [string]$lr.why; return $r }
    if ([string]$t.kind -eq "named_job" -and -not $live.exists) {
        $hit = Find-JobName ([string]$t.name)
        if ($null -ne $hit) { $r.code = "job_exists"; $r.why = ("Restore refused: a job named " + [string]$hit.name + " exists (names ignore case), so this one cannot be made"); return $r }
        if (@(Get-JobNames).Count -ge [int](Get-JobLimits).max_jobs) { $r.code = "job_too_many"; $r.why = ("Restore refused: there are already " + (Get-JobLimits).max_jobs + " saved jobs"); return $r }
    }
    # The current file goes into the history FIRST, under its own reason; a copy that cannot be made refuses the restore.
    $snap = Add-HistoryCopy ([string]$t.live) ("before-restore-" + [string]$row.stamp)
    if (-not $snap.ok) { $r.code = [string]$snap.code; $r.why = [string]$snap.why; return $r }
    $r.snapshot = [string]$snap.id
    $prev = $null
    if ($live.exists) { try { $prev = [System.IO.File]::ReadAllBytes([string]$t.live) } catch { $prev = $null } }
    $kind = [string]$t.kind
    $wrote = ""
    if ($kind -eq "calibration") {
        $wrote = Write-CalibFile $v.obj $vb $true ("restore-" + [string]$row.stamp)
    } elseif ($kind -eq "job") {
        $w = Save-JobWorking $vb "" $true $false ("restore-" + [string]$row.stamp)
        if (-not $w.ok) { $wrote = [string]$w.why }
    } else {
        try {
            if ($kind -eq "named_job") { [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live)) }
            Write-HistoryBytes ([string]$t.live) $vb $true
        } catch { $wrote = "the file could not be written: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
    }
    if ($wrote -ne "") { $r.code = "history_restore_write_failed"; $r.why = "Restore failed: " + $wrote + ". The file is as it was"; return $r }
    # Verified after the swap: the file must be the version, byte for byte, and must read the way the server reads it. If not it is put back as it was.
    $bad = ""
    try {
        if ($null -ne $script:historyAfterSwap) { & $script:historyAfterSwap ([string]$t.live) }
        $after = [System.IO.File]::ReadAllBytes([string]$t.live)
        if ((Get-HistoryBytesSha256 $after) -cne $vsha) { $bad = "the file on disk is not the version that was written" }
        if ($bad -eq "") { $bad = Get-HistoryLiveProblem $t }
    } catch { $bad = "the file could not be read back: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
    if ($bad -ne "") {
        try {
            if ($null -ne $prev) { Write-HistoryBytes ([string]$t.live) $prev $false }
            elseif ([System.IO.File]::Exists([string]$t.live)) { [System.IO.File]::Delete([string]$t.live) }
        } catch { }
        $r.code = "history_restore_unreadable"; $r.why = "Restore failed: " + $bad + ". The file was put back as it was"
        return $r
    }
    # The one number this server reads from cycle.json at start-up, and the load problems it showed: they follow the restored file.
    if ($kind -eq "cycle") {
        $cs = Get-CycleFileState
        if ($cs.problem -eq "") {
            if ($null -ne $zTimingCfg) {
                $zTimingCfg.base_ms = [double]$cs.data.z_timing.base_ms
                $zTimingCfg.ms_per_mm = [double]$cs.data.z_timing.ms_per_mm
                $zTimingCfg.source = [string]$cs.data.z_timing.source
            }
            $script:cycleLoadProblem = ""
        }
    } elseif ($kind -eq "feeders") {
        $script:feedersLoadProblem = ""
    }
    $r.ok = $true; $r.written = $true
    Write-Journal "config.changed" ("History: " + $key + " restored from version " + $id + $(if ($r.snapshot -ne "") { " (the file it replaced is kept as " + $r.snapshot + ")" } else { "" })) @{ what = "history_restore"; section = "history"; file = $key; version = $id; sha256 = $vsha; previous_sha256 = [string]$r.previous_sha256; snapshot = [string]$r.snapshot; bytes = [long]$vb.Length } "system"
    return $r
}

# GET /api/history/export: the four files as one bundle, for the page to save: a header (the format, the time in UTC, the frame in force, for each file its size, SHA-256,
# versions held and newest version) and the parts, each the file's EXACT text (bom says whether the bytes began with a byte-order mark; a file that is not UTF-8 text is
# base64 instead), so the bundle's hash of a part is the hash of the bytes it holds. Reads the files as bytes and writes nothing. Import is not built.
function Get-HistoryExportView {
    $parts = [ordered]@{}
    $files = [ordered]@{}
    foreach ($k in @(Get-HistoryFixedKeys)) {
        $t = Resolve-HistoryTarget $k
        $meta = [ordered]@{ exists = $false; bytes = [long]0; sha256 = ""; bom = $false; encoding = ""; versions = 0; newest_version = "" }
        $part = [ordered]@{ file = $k; exists = $false; encoding = ""; bom = $false; text = $null; base64 = $null }
        if ($t.ok) {
            $rows = @(Get-HistoryRows ([string]$t.dir))
            $meta.versions = $rows.Count
            if ($rows.Count -gt 0) { $meta.newest_version = [string]$rows[0].id }
            try {
                if ([System.IO.File]::Exists([string]$t.live)) {
                    $b = [System.IO.File]::ReadAllBytes([string]$t.live)
                    $meta.exists = $true; $meta.bytes = [long]$b.Length; $meta.sha256 = Get-HistoryBytesSha256 $b
                    $part.exists = $true
                    $start = 0
                    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $start = 3; $meta.bom = $true; $part.bom = $true }
                    $txt = $null
                    try { $txt = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($b, $start, $b.Length - $start) } catch { $txt = $null }
                    if ($null -ne $txt) { $meta.encoding = "utf-8"; $part.encoding = "utf-8"; $part.text = $txt }
                    else { $meta.encoding = "base64"; $part.encoding = "base64"; $part.bom = $false; $meta.bom = $false; $part.base64 = [System.Convert]::ToBase64String($b) }
                }
            } catch { $meta.encoding = "unreadable: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
        }
        $files[$k] = $meta
        $parts[$k] = $part
    }
    $frame = $null
    try { $frame = Get-FrameIdentityView } catch { $frame = $null }
    $header = [ordered]@{
        format = "smt-position-files"; format_version = 1
        generated_at_utc = ([datetime]::UtcNow).ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        machine_frame = $frame; files = $files
        note = "Each part is the file's exact bytes (bom, then text; or base64) and sha256 is the hash of those bytes. A position in it is TAUGHT, MEASURED or FACTORY as its file says; the bundle cannot say a number is right. Import is not built."
    }
    return [ordered]@{ ok = $true; kind = "history_export"; header = $header; parts = $parts }
}

# ---- Placement jobs: the working slot, the named jobs and what they keep (P2, 2026-11-11) -------------------------------------------
# hamed (2026-11-11): a saved position stays until the user changes or recalibrates it. The placement job (components, the taught board
# origin, the flips, the panel, the fiducials, the name) used to be one file, job.json, written only when the operator pressed save, with one
# .bak, and never read back at start-up. Now:
#   WORKING SLOT   job.json beside machine-state.json (the legacy file, the legacy routes POST /api/job/save and /api/job/load keep working
#                  on it). The page saves into it by itself after every change (autosave: debounced, one request in flight, failure shown).
#   NAMED JOBS     jobs/<name>.json, written ONLY by an explicit save (POST /api/jobs/save), so an autosave can never overwrite a job somebody
#                  named. List, open, save as, rename and delete are /api/jobs/list, /load, /save, /rename and /delete.
#   WHAT IS KEPT   every write goes through Write-JobBytesAtomic: a temporary copy beside the file, flushed, then the file is replaced and
#                  the previous content stays as <file>.bak (the pattern of feeders.json). A DELETE and an OPEN that replaces working-slot content
#                  no named job holds move the bytes to jobs/.kept/ first (Keep-JobCopy), so no route here destroys the last copy of anything
#                  somebody saved. (P3, below this block's neighbour: every one of these writes also copies the file it replaces into data-history/, see
#                  «History of the saved position files».)
#   NO LOST UPDATE A save of the working slot may carry `base`, the revision (the SHA-256 of the file's bytes) the page last read or wrote; when
#                  the file is not that any more (another window saved) the save is refused (job_changed_elsewhere) and the page says so.
# A name is a FILE NAME, so it is validated before it touches a path (Test-JobName): letters, digits, space, - _ . ( ) and the Persian half-space,
# at most 60 characters, no path separator, no colon, no leading dot (so a name can never be one of this folder's own files: .kept, .last.json,
# a temporary copy), no trailing dot or space, no "..", no Windows device name (CON, PRN, AUX, NUL, COM1-9, LPT1-9, with or without an extension),
# Unicode NFC. The name arrives in a query string and is decoded here as UTF-8 (Get-JobQuery), never by the listener's own, code-page-dependent decoding.
# The path is built from the validated name and checked to lie directly inside jobs/ (Get-JobPath). Names compare case-insensitively (Windows does).
# A body larger than 8 MiB, one that is not valid UTF-8, not valid JSON, or not a JSON object is refused with nothing written.
# ⚠ Not a safety function, and it adds none. It stores what the page sends. The job holds positions taught BY EYE with the top camera, and the
# board origin in it is a belief about a frame (see its `frame`), not a measurement. Nothing here moves a machine or sends a datagram. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host);
# racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Get-JobLimits {
    return @{ max_bytes = 8388608; max_jobs = 200; name_max = 60 }
}

# Is `name` a name a job may have? @{ ok; code; why }. Pure.
function Test-JobName([string]$name) {
    $r = @{ ok = $false; code = "job_name_invalid"; why = "" }
    $lim = Get-JobLimits
    if ($null -eq $name -or $name.Length -eq 0) { $r.why = "The job name is empty"; return $r }
    if ($name.Length -gt [int]$lim.name_max) { $r.why = ("The job name is longer than " + $lim.name_max + " characters"); return $r }
    # \z, never $: a "$" would let "name`n" through (it matches before a final newline).
    if (-not [regex]::IsMatch($name, '^[\p{L}\p{M}\p{Nd}‌ _.()\-]+\z')) { $r.why = "The job name may hold only letters, digits, space, - _ . ( ) and the Persian half-space"; return $r }
    if (-not [regex]::IsMatch($name, '^[\p{L}\p{Nd}]')) { $r.why = "The job name must start with a letter or a digit"; return $r }
    if ($name.EndsWith(" ") -or $name.EndsWith(".")) { $r.why = "The job name must not end with a space or a dot"; return $r }
    if ($name.Contains("..")) { $r.why = "The job name must not contain two dots in a row"; return $r }
    if (-not $name.IsNormalized([System.Text.NormalizationForm]::FormC)) { $r.why = "The job name must be in Unicode normal form C"; return $r }
    $stem = $name
    $dot = $name.IndexOf('.')
    if ($dot -ge 0) { $stem = $name.Substring(0, $dot) }
    $stem = $stem.TrimEnd(' ')
    if ([regex]::IsMatch($stem, '^(con|prn|aux|nul|com[1-9]|lpt[1-9])\z', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $r.why = "The job name is a reserved device name"; return $r }
    $r.ok = $true; $r.code = ""
    return $r
}

# The query string of a request as decoded UTF-8 text, first value wins: the listener's own QueryString is decoded with the request's content
# encoding, which is the system code page when the request names none, and a Persian name would arrive as other letters. "+" is NOT a space
# here (encodeURIComponent never writes one, and no name may hold "+"). Never throws; a request with no readable URL has no query.
function Get-JobQuery($request) {
    $q = @{}
    $raw = ""
    try { $raw = [string]$request.Url.Query } catch { $raw = "" }
    if ($raw.StartsWith("?")) { $raw = $raw.Substring(1) }
    if ($raw -eq "") { return $q }
    foreach ($pair in $raw.Split([char]'&')) {
        if ($pair -eq "") { continue }
        $i = $pair.IndexOf([char]'=')
        $k = $pair; $v = ""
        if ($i -ge 0) { $k = $pair.Substring(0, $i); $v = $pair.Substring($i + 1) }
        try { $k = [System.Uri]::UnescapeDataString($k); $v = [System.Uri]::UnescapeDataString($v) } catch { continue }
        if (-not $q.ContainsKey($k)) { $q[$k] = $v }
    }
    return $q
}

function Get-JobBytesSha256([byte[]]$bytes) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant() } finally { $h.Dispose() }
}

# The path of a named job: jobs/<name>.json for a valid name, $null for any other. The path is built from the validated name and must lie
# DIRECTLY inside jobs/ (a second line of defence behind the name rules). Pure: it touches no file.
function Get-JobPath([string]$name) {
    if (-not (Test-JobName $name).ok) { return $null }
    try {
        $root = [System.IO.Path]::GetFullPath([string]$jobsDir).TrimEnd([char]'\', [char]'/')
        $full = [System.IO.Path]::GetFullPath((Join-Path $root ($name + ".json")))
        $dir = [System.IO.Path]::GetDirectoryName($full)
        if ($dir -cne $root) { return $null }
        if ([System.IO.Path]::GetFileName($full) -cne ($name + ".json")) { return $null }
        return $full
    } catch { return $null }
}

# Decodes a job's bytes and parses them: @{ ok; text; code; why }. The text has no byte-order mark. The refusal text for a body that is not
# JSON is the one the route has always given.
function Read-JobText([byte[]]$bytes) {
    $r = @{ ok = $false; text = ""; code = "job_unreadable"; why = "" }
    $lim = Get-JobLimits
    if ($bytes.Length -gt [int]$lim.max_bytes) { $r.code = "job_too_large"; $r.why = ("The job is larger than " + $lim.max_bytes + " bytes"); return $r }
    $start = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $start = 3 }
    $text = ""
    try { $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes, $start, $bytes.Length - $start) }
    catch { $r.code = "job_not_utf8"; $r.why = "The job is not valid UTF-8 text"; return $r }
    # An empty body is not JSON in any PowerShell: 5.1 throws on it, 7 answers nothing, and the answer must not depend on which one runs.
    if ($text.Trim().Length -eq 0) { $r.code = "job_not_json"; $r.why = "Job is not valid JSON"; return $r }
    $obj = $null
    try { $obj = $text | ConvertFrom-Json } catch { $r.code = "job_not_json"; $r.why = "Job is not valid JSON"; return $r }
    if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { $r.code = "job_not_object"; $r.why = "The job is not a JSON object"; return $r }
    $r.ok = $true; $r.code = ""; $r.text = $text; $r.obj = $obj
    return $r
}

# Reads at most $max bytes of a request body: @{ ok; bytes; code; why }. A longer body is refused after $max + 1 bytes, never read to its end.
function Read-JobRequestBody($stream, [int]$max) {
    $r = @{ ok = $false; bytes = $null; code = "job_unreadable"; why = "" }
    $ms = New-Object System.IO.MemoryStream
    try {
        $buf = New-Object byte[] 65536
        while ($true) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            if ($ms.Length -gt $max) { $r.code = "job_too_large"; $r.why = ("The job is larger than " + $max + " bytes"); return $r }
        }
        $r.ok = $true
        $r.bytes = $ms.ToArray()
    } catch {
        $r.why = "The request body could not be read: " + $_.Exception.Message
    } finally {
        $ms.Dispose()
    }
    return $r
}

# Writes bytes as a file, atomically: a temporary copy beside it (a dotted name, so no listing sees it), flushed to the disk, then the file is
# replaced (the previous content kept as <file>.bak when $backup) or, when there is none yet, moved into place. An interrupted write leaves the old
# file whole. Throws on failure, with the temporary copy removed. The same pattern as Write-JsonAtomic, for raw bytes (the job is stored as
# the page sent it, no byte-order mark). $script:jobAtomicBeforeSwap is a test hook, called with the temporary and the final path.
function Write-JobBytesAtomic([string]$path, [byte[]]$bytes, [bool]$backup) {
    $full = [System.IO.Path]::GetFullPath($path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    $tmp = Join-Path $dir ("." + [System.IO.Path]::GetFileName($full) + "." + [guid]::NewGuid().ToString("N") + ".tmp")
    if ($null -eq $script:fsFlushToDisk) { $script:fsFlushToDisk = [bool]([System.IO.FileStream].GetMethod('Flush', [type[]]@([bool]))) }
    try {
        $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
        try {
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            if ($script:fsFlushToDisk) { $fs.Flush($true) }
        } finally { $fs.Dispose() }
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                if ($null -ne $script:jobAtomicBeforeSwap) { & $script:jobAtomicBeforeSwap $tmp $full }
                if ([System.IO.File]::Exists($full)) {
                    $bak = [System.Management.Automation.Language.NullString]::Value
                    if ($backup) { $bak = $full + ".bak" }
                    [System.IO.File]::Replace($tmp, $full, $bak)
                } else {
                    [System.IO.File]::Move($tmp, $full)
                }
                break
            } catch [System.IO.IOException] {
                if ($attempt -ge 4) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } finally {
        if ([System.IO.File]::Exists($tmp)) { try { [System.IO.File]::Delete($tmp) } catch { } }
    }
}

# The named jobs on disk: @( @{ name; path; bytes; modified } ), by name. A file whose name is not a valid job name (a copy somebody dropped in,
# a leftover) is not a job and is not listed. Reads the folder only: no file is opened.
function Get-JobNames {
    $out = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $jobsDir -PathType Container)) { return @() }
    foreach ($f in @(Get-ChildItem -LiteralPath $jobsDir -File -Force -ErrorAction SilentlyContinue)) {
        if ($f.Name.Length -le 5 -or -not $f.Name.EndsWith(".json", [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $n = $f.Name.Substring(0, $f.Name.Length - 5)
        if (-not (Test-JobName $n).ok) { continue }
        [void]$out.Add(@{ name = $n; path = [string]$f.FullName; bytes = [long]$f.Length; modified = $f.LastWriteTimeUtc.ToString("o") })
    }
    return @($out.ToArray() | Sort-Object { $_.name })
}

# The named job whose name is `name` ignoring case (Windows ignores it, so two names that differ only by case are one file): its row, or $null.
function Find-JobName([string]$name) {
    foreach ($j in @(Get-JobNames)) {
        if ([string]::Equals([string]$j.name, $name, [System.StringComparison]::OrdinalIgnoreCase)) { return $j }
    }
    return $null
}

# Keeps bytes under a name of their own in jobs/.kept/, never overwriting: "<label>.<reason>-<UTC time>-<12 hex of the SHA-256>.json". Returns the
# full path, or "" when it could not be written (the caller then refuses what it was about to do). Never throws.
function Keep-JobCopy([byte[]]$bytes, [string]$label, [string]$reason) {
    try {
        $dir = Join-Path ([string]$jobsDir) ".kept"
        [void][System.IO.Directory]::CreateDirectory($dir)
        $sha = (Get-JobBytesSha256 $bytes).Substring(0, 12)
        $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss", [System.Globalization.CultureInfo]::InvariantCulture)
        $dest = Join-Path $dir ($label + "." + $reason + "-" + $stamp + "-" + $sha + ".json")
        if (-not [System.IO.File]::Exists($dest)) { Write-JobBytesAtomic $dest $bytes $false }
        return $dest
    } catch {
        return ""
    }
}

# The name a kept copy is shown under in answers and the journal: jobs/.kept/<file>. The full path is the server's business.
function Get-JobKeptShown([string]$full) {
    if ($full -eq "") { return "" }
    return ("jobs/.kept/" + [System.IO.Path]::GetFileName($full))
}

# True when some named job holds exactly these bytes (a working slot a save-as just wrote is such a copy). Compares sizes first, so it hashes
# only the files that could be equal.
function Test-JobBytesHeld([byte[]]$bytes) {
    $sha = ""
    foreach ($j in @(Get-JobNames)) {
        if ([long]$j.bytes -ne [long]$bytes.Length) { continue }
        if ($sha -eq "") { $sha = Get-JobBytesSha256 $bytes }
        try { if ((Get-JobBytesSha256 ([System.IO.File]::ReadAllBytes([string]$j.path))) -ceq $sha) { return $true } } catch { }
    }
    return $false
}

# The last opened (or saved-as) job: jobs/.last.json = {name, at_ticks, how}, or $null when there is none or it cannot be read. `at` is the time
# as an "o" text (kept as ticks in the file: PowerShell 7 reads an ISO text back as a DateTime). `exists` says whether that job is still on disk.
# Never throws.
function Get-JobLast {
    try {
        $p = Join-Path ([string]$jobsDir) ".last.json"
        if (-not [System.IO.File]::Exists($p)) { return $null }
        $o = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $n = [string]$o.name
        if (-not (Test-JobName $n).ok) { return $null }
        $at = ""
        try { $at = (New-Object System.DateTime ([long]$o.at_ticks), ([System.DateTimeKind]::Utc)).ToString("o") } catch { $at = "" }
        $hit = Find-JobName $n
        return [ordered]@{ name = $n; at = $at; how = [string]$o.how; exists = [bool]($null -ne $hit) }
    } catch { return $null }
}
function Set-JobLast([string]$name, [string]$how) {
    try {
        [void][System.IO.Directory]::CreateDirectory([string]$jobsDir)
        $o = [ordered]@{ name = $name; at_ticks = [long][DateTime]::UtcNow.Ticks; how = $how }
        Write-JobBytesAtomic (Join-Path ([string]$jobsDir) ".last.json") ((New-Object System.Text.UTF8Encoding($false)).GetBytes(($o | ConvertTo-Json))) $false
        return $true
    } catch { return $false }
}
function Clear-JobLast([string]$name) {
    try {
        $l = Get-JobLast
        if ($null -ne $l -and [string]::Equals([string]$l.name, $name, [System.StringComparison]::OrdinalIgnoreCase)) {
            $p = Join-Path ([string]$jobsDir) ".last.json"
            if ([System.IO.File]::Exists($p)) { [System.IO.File]::Delete($p) }
        }
    } catch { }
}

# The working slot as a file, with no parse: @{ exists; bytes; modified; rev; problem }. `rev` is the SHA-256 of its bytes: the page keeps it
# as `base` for its next save. A file that cannot be read says so in `problem` (and has no rev).
function Get-JobWorking {
    $o = [ordered]@{ exists = $false; bytes = [long]0; modified = ""; rev = ""; problem = "" }
    try {
        if (-not [System.IO.File]::Exists([string]$jobFile)) { return $o }
        $fi = Get-Item -LiteralPath ([string]$jobFile)
        $o.exists = $true; $o.bytes = [long]$fi.Length; $o.modified = $fi.LastWriteTimeUtc.ToString("o")
        if ($fi.Length -gt [long](Get-JobLimits).max_bytes) { $o.problem = "The working job is larger than the limit"; return $o }
        $o.rev = Get-JobBytesSha256 ([System.IO.File]::ReadAllBytes([string]$jobFile))
    } catch { $o.problem = "The working job could not be read: " + $_.Exception.Message }
    return $o
}

# The answer of /api/jobs/list: the named jobs (name, size, time: no file is parsed, so the list costs the single server thread almost nothing),
# the one last opened, and the working slot.
function Get-JobListView {
    $lim = Get-JobLimits
    $names = @(Get-JobNames)
    $rows = New-Object System.Collections.ArrayList
    foreach ($j in ($names | Select-Object -First ([int]$lim.max_jobs))) { [void]$rows.Add([ordered]@{ name = [string]$j.name; bytes = [long]$j.bytes; modified = [string]$j.modified }) }
    return [ordered]@{
        kind = "job_list"; jobs = @($rows.ToArray()); count = [int]$names.Count; truncated = [bool]($names.Count -gt [int]$lim.max_jobs)
        last = (Get-JobLast); working = (Get-JobWorking); limits = $lim; dir = "jobs"; kept_dir = "jobs/.kept"
    }
}

# What /api/job/load answers with: the working slot's bytes, checked. @{ ok; exists; bytes; rev; code; why }. No file is `{}` as it always was.
# A file that is there and cannot be used is refused, and the answer says which of three things it is, because what was kept differs:
#   job_working_unusable  its bytes were read and are not UTF-8, not JSON or not an object: a copy is kept BESIDE it, once, in the server's folder
#                         (Save-UnreadableDataCopy: job.json.unreadable-<12 hex>, never in jobs/.kept), so the next write cannot take the evidence with it
#   job_too_large         it is larger than the limit: it is not read and NO copy is made
#   job_unreadable        it could not be read (locked, no permission): NO copy is made
#   job_working_missing_copy  (H2, 2026-11-11) there is NO working slot, but a copy of it is beside where it was: job.json.bak, a kept job.json.unreadable-*, or a
#                         version in data-history/job.json/ (Get-SavedFileExtraCopies). Answering «no job, {}» there showed the board as a fresh state while the taught
#                         origin and places sat in the history, and the page's next autosave would have written a new working slot over the memory of it. Nothing is
#                         written, no copy is made. The way back is History -> restore, opening a named job, or «replace with this page»; none of them reads the slot through
#                         here, so none is blocked. A fresh install (no .bak, no history, no copy) still answers `{}` as it always did.
# In the last two the file itself is the only evidence, and it is untouched. (⚠ This read, a GET on the busy allowlist, writes that one copy file:
# it changes no file the run reads.)
function Read-JobWorking {
    $r = @{ ok = $true; exists = $false; bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes("{}"); rev = ""; code = ""; why = "" }
    if (-not [System.IO.File]::Exists([string]$jobFile)) {
        $extra = Get-SavedFileExtraCopies ([string]$jobFile)
        $has = @()
        if ([System.IO.File]::Exists([string]$jobFile + ".bak")) { $has += "job.json.bak" }
        $has += @($extra.unreadable)
        if ($has.Count -gt 0 -or [int]$extra.history -gt 0) {
            $segs = @()
            if ($has.Count -gt 0) { $segs += ($has -join " and ") }
            if ([int]$extra.history -gt 0) { $segs += ([string][int]$extra.history + " earlier version" + $(if ([int]$extra.history -gt 1) { "s" } else { "" }) + " in data-history/job.json") }
            $why = "The working job (job.json) is missing, but " + ($segs -join " and ") + $(if ($segs.Count -gt 1 -or $has.Count -gt 1) { " are" } else { " is" }) + " there. It was not answered as an empty job and nothing was written. History -> restore is the way back, or open a saved job"
            return @{ ok = $false; exists = $false; bytes = $null; rev = ""; code = "job_working_missing_copy"; why = $why; kept = "" }
        }
        return $r
    }
    $raw = $null
    $big = $false
    try {
        if ((Get-Item -LiteralPath ([string]$jobFile)).Length -gt [long](Get-JobLimits).max_bytes) { $big = $true }
        else { $raw = [System.IO.File]::ReadAllBytes([string]$jobFile) }
    } catch {
        return @{ ok = $false; exists = $true; bytes = $null; rev = ""; code = "job_unreadable"; why = ("The working job could not be read: " + $_.Exception.Message + ". No copy was made; the file is untouched"); kept = "" }
    }
    if ($big) { return @{ ok = $false; exists = $true; bytes = $null; rev = ""; code = "job_too_large"; why = "The working job (job.json) is larger than the limit. It was not read, no copy was made and the file is untouched"; kept = "" } }
    $t = Read-JobText $raw
    if (-not $t.ok) {
        $kept = Save-UnreadableDataCopy ([string]$jobFile)
        $why = "The working job (job.json) cannot be used: " + $t.why
        if ($kept -ne "") { $why += ". A copy of its bytes is kept as " + [System.IO.Path]::GetFileName($kept) + " beside it" } else { $why += ". No copy of it could be made; the file is untouched" }
        return @{ ok = $false; exists = $true; bytes = $null; rev = ""; code = "job_working_unusable"; why = $why; kept = $kept }
    }
    $r.exists = $true; $r.bytes = $raw; $r.rev = Get-JobBytesSha256 $raw
    return $r
}

# Saves bytes into the working slot (job.json). `base` is what the caller last read or wrote: "" is no check (a caller that sends none, as the
# legacy route always did), "none" means the caller saw no working job, and a SHA-256 (64 lower-case hex) is the revision it saw. When the file is
# not what the caller saw, nothing is written and the answer carries the file's revision (code job_changed_elsewhere), unless $force. The previous
# content is kept as job.json.bak, ONE generation: the next write over it pushes it out. So a write that REPLACES another writer's version on
# purpose (the page's «replace with this page», force=1) passes $keepDisplaced, and the file's bytes are first copied to jobs/.kept/
# (working.forced-over-..., Keep-JobCopy) unless they are empty (`{}`) or a named job already holds exactly them; the write is then refused
# (job_keep_failed, nothing changed) when that copy cannot be made (a full disk, a file that is locked or larger than the limit).
# Save-JobNamed and Open-JobNamed call this with $force and no $keepDisplaced: the first replaces the page's own earlier autosave, the second keeps
# its copy itself. @{ ok; code; why; rev; bytes; modified; current_rev; kept }.
function Save-JobWorking([byte[]]$bytes, [string]$base, [bool]$force, [bool]$keepDisplaced = $false, [string]$historyReason = "") {
    $r = @{ ok = $false; code = ""; why = ""; rev = ""; bytes = [long]$bytes.Length; modified = ""; current_rev = ""; kept = "" }
    if ($base -ne "" -and $base -cne "none" -and $base -cnotmatch '^[0-9a-f]{64}\z') { $r.code = "job_base_invalid"; $r.why = "The base revision is not a SHA-256"; return $r }
    if ($base -ne "" -and -not $force) {
        $have = [System.IO.File]::Exists([string]$jobFile)
        $cur = ""
        if ($have) { try { $cur = Get-JobBytesSha256 ([System.IO.File]::ReadAllBytes([string]$jobFile)) } catch { $cur = "" } }
        $same = $false
        if ($base -ceq "none") { $same = (-not $have) } else { $same = ((-not $have) -or ($cur -ceq $base)) }
        if (-not $same) {
            $r.code = "job_changed_elsewhere"; $r.current_rev = $cur
            $r.why = "The working job on disk is not the one this page last read or wrote: another window saved it"
            return $r
        }
    }
    # The bytes the file already holds are not written again: File.Replace would make job.json.bak a copy of the file itself and so push out the
    # older content the .bak is there to keep. (The page's autosave never sends the same bytes twice, its body carries the time; an explicit save in
    # the same millisecond, or a caller that resends, would.) The answer is the same as for a write: ok, the revision, the size.
    $newRev = Get-JobBytesSha256 $bytes
    $same = $false
    try {
        if ([System.IO.File]::Exists([string]$jobFile) -and ([System.IO.FileInfo]([string]$jobFile)).Length -eq [long]$bytes.Length) {
            $same = ((Get-JobBytesSha256 ([System.IO.File]::ReadAllBytes([string]$jobFile))) -ceq $newRev)
        }
    } catch { $same = $false }
    if (-not $same -and $keepDisplaced -and [System.IO.File]::Exists([string]$jobFile)) {
        $old = $null
        try {
            if (([System.IO.FileInfo]([string]$jobFile)).Length -le [long](Get-JobLimits).max_bytes) { $old = [System.IO.File]::ReadAllBytes([string]$jobFile) }
        } catch { $old = $null }
        if ($null -eq $old) { $r.code = "job_keep_failed"; $r.why = "The working job on disk could not be read (it is locked or larger than the limit), so a copy of it could not be kept and it was not replaced"; return $r }
        if ($old.Length -gt 2 -and -not (Test-JobBytesHeld $old)) {
            $k = Keep-JobCopy $old "working" "forced-over"
            if ($k -eq "") { $r.code = "job_keep_failed"; $r.why = "The working job on disk holds work no named job holds and a copy of it could not be kept, so it was not replaced"; return $r }
            $r.kept = (Get-JobKeptShown $k)
        }
    }
    if (-not $same) {
        # P3: the file this write replaces goes into the history first (data-history/job.json/), and a copy that cannot be made refuses the write.
        $hc = Add-HistoryCopy ([string]$jobFile) $historyReason
        if (-not $hc.ok) { $r.code = [string]$hc.code; $r.why = [string]$hc.why; $r.kept = ""; return $r }
        try { Write-JobBytesAtomic ([string]$jobFile) $bytes $true }
        catch { $r.code = "job_write_failed"; $r.why = "The working job could not be written: " + $_.Exception.Message; $r.kept = ""; return $r }
    }
    $r.ok = $true
    $r.rev = $newRev
    try { $r.modified = (Get-Item -LiteralPath ([string]$jobFile)).LastWriteTimeUtc.ToString("o") } catch { }
    return $r
}

# Saves a named job (explicit save, save as): jobs/<name>.json, then the working slot with the same bytes, then the last-opened pointer. A name
# that is taken is refused (job_exists) unless $overwrite (the previous content stays as <name>.json.bak). If the named file is written and the
# working slot is not, the save stands and says so (working_ok false). @{ ok; code; why; name; rev; bytes; working_ok; working_why }.
function Save-JobNamed([string]$name, [byte[]]$bytes, [bool]$overwrite) {
    $r = @{ ok = $false; code = ""; why = ""; name = $name; rev = ""; bytes = [long]$bytes.Length; working_ok = $false; working_why = ""; modified = "" }
    $nm = Test-JobName $name
    if (-not $nm.ok) { $r.code = $nm.code; $r.why = $nm.why; return $r }
    $lim = Get-JobLimits
    $hit = Find-JobName $name
    if ($null -ne $hit) {
        if (-not $overwrite) { $r.code = "job_exists"; $r.why = ("A job named " + [string]$hit.name + " already exists"); $r.name = [string]$hit.name; return $r }
        $name = [string]$hit.name
    } elseif (@(Get-JobNames).Count -ge [int]$lim.max_jobs) {
        $r.code = "job_too_many"; $r.why = ("There are already " + $lim.max_jobs + " saved jobs"); return $r
    }
    $path = Get-JobPath $name
    if ($null -eq $path) { $r.code = "job_name_invalid"; $r.why = "The job name does not make a path inside the jobs folder"; return $r }
    # P3: the named job this save replaces goes into the history first (data-history/jobs/<name>.json/); a copy that cannot be made refuses the save.
    $hc = Add-HistoryCopy $path ""
    if (-not $hc.ok) { $r.code = [string]$hc.code; $r.why = [string]$hc.why; return $r }
    try {
        [void][System.IO.Directory]::CreateDirectory([string]$jobsDir)
        Write-JobBytesAtomic $path $bytes $true
    } catch { $r.code = "job_write_failed"; $r.why = "The job could not be written: " + $_.Exception.Message; return $r }
    $r.ok = $true; $r.name = $name
    $r.rev = Get-JobBytesSha256 $bytes
    try { $r.modified = (Get-Item -LiteralPath $path).LastWriteTimeUtc.ToString("o") } catch { }
    $w = Save-JobWorking $bytes "" $true
    $r.working_ok = [bool]$w.ok
    if (-not $w.ok) { $r.working_why = [string]$w.why }
    [void](Set-JobLast $name "save")
    return $r
}

# Opens a named job: its bytes become the working slot and the last-opened job. The working slot's previous content is kept first when no
# named job holds it (jobs/.kept/working.replaced-...), and the open is refused (job_keep_failed) if that copy cannot be made. A job that cannot
# be used is refused with nothing changed. @{ ok; code; why; name; rev; bytes; text; kept }.
function Open-JobNamed([string]$name) {
    $r = @{ ok = $false; code = ""; why = ""; name = $name; rev = ""; bytes = [long]0; text = ""; kept = "" }
    $nm = Test-JobName $name
    if (-not $nm.ok) { $r.code = $nm.code; $r.why = $nm.why; return $r }
    $hit = Find-JobName $name
    if ($null -eq $hit) { $r.code = "job_not_found"; $r.why = ("There is no job named " + $name); return $r }
    $name = [string]$hit.name
    $r.name = $name
    $path = Get-JobPath $name
    if ($null -eq $path) { $r.code = "job_name_invalid"; $r.why = "The job name does not make a path inside the jobs folder"; return $r }
    $raw = $null
    try {
        if ((Get-Item -LiteralPath $path).Length -gt [long](Get-JobLimits).max_bytes) { $r.code = "job_too_large"; $r.why = "The job is larger than the limit"; return $r }
        $raw = [System.IO.File]::ReadAllBytes($path)
    } catch { $r.code = "job_unreadable"; $r.why = "The job could not be read: " + $_.Exception.Message; return $r }
    $t = Read-JobText $raw
    if (-not $t.ok) { $r.code = $t.code; $r.why = ("The job " + $name + " cannot be used: " + $t.why); return $r }
    if ([System.IO.File]::Exists([string]$jobFile)) {
        $wb = $null
        try { $wb = [System.IO.File]::ReadAllBytes([string]$jobFile) } catch { $wb = $null }
        if ($null -ne $wb -and $wb.Length -gt 2 -and -not (Test-JobBytesHeld $wb)) {
            $k = Keep-JobCopy $wb "working" "replaced"
            if ($k -eq "") { $r.code = "job_keep_failed"; $r.why = "The working job holds work no named job holds and a copy of it could not be kept, so nothing was opened"; return $r }
            $r.kept = (Get-JobKeptShown $k)
        }
    }
    $w = Save-JobWorking $raw "" $true
    if (-not $w.ok) { $r.code = $w.code; $r.why = $w.why; return $r }
    [void](Set-JobLast $name "open")
    $r.ok = $true; $r.rev = $w.rev; $r.bytes = [long]$raw.Length; $r.text = $t.text
    return $r
}

# Renames a named job (and its .bak). The new name must be free (case-insensitively) unless it is the same file in another case. The last-opened
# pointer follows. @{ ok; code; why; name; from }.
function Rename-JobNamed([string]$from, [string]$to) {
    $r = @{ ok = $false; code = ""; why = ""; name = $to; from = $from }
    foreach ($n in @($from, $to)) { $nm = Test-JobName $n; if (-not $nm.ok) { $r.code = $nm.code; $r.why = $nm.why; return $r } }
    $src = Find-JobName $from
    if ($null -eq $src) { $r.code = "job_not_found"; $r.why = ("There is no job named " + $from); return $r }
    $r.from = [string]$src.name
    $dst = Find-JobName $to
    $sameFile = ($null -ne $dst -and [string]::Equals([string]$dst.name, [string]$src.name, [System.StringComparison]::OrdinalIgnoreCase))
    if ($null -ne $dst -and -not $sameFile) { $r.code = "job_exists"; $r.why = ("A job named " + [string]$dst.name + " already exists"); return $r }
    $srcPath = Get-JobPath ([string]$src.name)
    $dstPath = Get-JobPath $to
    if ($null -eq $srcPath -or $null -eq $dstPath) { $r.code = "job_name_invalid"; $r.why = "The job name does not make a path inside the jobs folder"; return $r }
    $pairs = New-Object System.Collections.ArrayList
    [void]$pairs.Add(@($srcPath, $dstPath))
    if ([System.IO.File]::Exists($srcPath + ".bak")) { [void]$pairs.Add(@(($srcPath + ".bak"), ($dstPath + ".bak"))) }
    try {
        if (-not $sameFile -and [System.IO.File]::Exists($dstPath + ".bak")) {
            # A .bak already stands under the new name (a leftover): it is kept, then the way is cleared. Nothing is overwritten unseen.
            $k = Keep-JobCopy ([System.IO.File]::ReadAllBytes($dstPath + ".bak")) $to "bak-replaced"
            if ($k -eq "") { $r.code = "job_keep_failed"; $r.why = "A .bak under the new name could not be kept, so nothing was renamed"; return $r }
            [System.IO.File]::Delete($dstPath + ".bak")
        }
        foreach ($p in $pairs) {
            if ($sameFile) {
                # A change of case only: through a temporary name, so that a case-insensitive file system sees a rename and not a collision.
                $tmpName = [string]$p[0] + "." + [guid]::NewGuid().ToString("N") + ".rename"
                [System.IO.File]::Move([string]$p[0], $tmpName)
                [System.IO.File]::Move($tmpName, [string]$p[1])
            } else {
                [System.IO.File]::Move([string]$p[0], [string]$p[1])
            }
        }
    } catch { $r.code = "job_write_failed"; $r.why = "The job could not be renamed: " + $_.Exception.Message; return $r }
    $l = Get-JobLast
    if ($null -ne $l -and [string]::Equals([string]$l.name, [string]$src.name, [System.StringComparison]::OrdinalIgnoreCase)) { [void](Set-JobLast $to ([string]$l.how)) }
    $r.ok = $true; $r.name = $to
    return $r
}

# Deletes a named job: its bytes (and its .bak) are moved to jobs/.kept/ first, so a delete is a hiding, never a loss. Refused (job_keep_failed)
# with the job untouched when the copy cannot be made. @{ ok; code; why; name; kept; kept_bak }.
function Remove-JobNamed([string]$name) {
    $r = @{ ok = $false; code = ""; why = ""; name = $name; kept = ""; kept_bak = "" }
    $nm = Test-JobName $name
    if (-not $nm.ok) { $r.code = $nm.code; $r.why = $nm.why; return $r }
    $hit = Find-JobName $name
    if ($null -eq $hit) { $r.code = "job_not_found"; $r.why = ("There is no job named " + $name); return $r }
    $name = [string]$hit.name
    $r.name = $name
    $path = Get-JobPath $name
    if ($null -eq $path) { $r.code = "job_name_invalid"; $r.why = "The job name does not make a path inside the jobs folder"; return $r }
    try {
        $b = [System.IO.File]::ReadAllBytes($path)
        $k = Keep-JobCopy $b $name "deleted"
        if ($k -eq "") { $r.code = "job_keep_failed"; $r.why = "A copy of the job could not be kept, so it was not deleted"; return $r }
        $r.kept = (Get-JobKeptShown $k)
        $kb = ""
        if ([System.IO.File]::Exists($path + ".bak")) {
            $kb = Keep-JobCopy ([System.IO.File]::ReadAllBytes($path + ".bak")) $name "deleted-bak"
            if ($kb -eq "") { $r.code = "job_keep_failed"; $r.why = "A copy of the job's .bak could not be kept, so it was not deleted"; return $r }
            $r.kept_bak = (Get-JobKeptShown $kb)
        }
        # P3: and the history keeps it too (data-history/jobs/<name>.json/, reason deleted): a deleted job can be listed and put back there.
        $hc = Add-HistoryCopy $path "deleted"
        if (-not $hc.ok) { $r.code = [string]$hc.code; $r.why = [string]$hc.why; return $r }
        [System.IO.File]::Delete($path)
        if ($kb -ne "") { [System.IO.File]::Delete($path + ".bak") }
    } catch { $r.code = "job_write_failed"; $r.why = "The job could not be deleted: " + $_.Exception.Message; return $r }
    Clear-JobLast $name
    $r.ok = $true
    return $r
}

# What the last write of machine-state.json held (without last_saved, which changes at every sync) and
# when it was written, on Get-MonoMs's clock.
$script:stateSaved = @{ json = $null; mono = $null }
# H2 (2026-11-11): the machine-state.json the loader could not use is KEPT before this process writes over it.
# What went wrong: a file that failed to parse loaded the code defaults; the first Save-MachineState (at once, then every 30 s even when nothing changed) wrote those
# defaults over it, and the swap kept the damaged bytes as the one .bak, which the 30 s rewrite replaced with the defaults too - so the damaged bytes were gone, and
# the LAST GOOD .bak beside it went out with the first swap. A file that was MISSING with a .bak beside it lost that .bak the same way (the second write pushes it out).
# Invoke-MachineStateKeep copies, once per process and before the first write, the file the loader could not read and the .bak beside it, with Save-UnreadableDataCopy
# (the existing function: <file>.unreadable-<12 hex of the sha256>, never overwriting a copy, never throwing). Write-JsonAtomic never touches such a name, so no later
# save can replace it. Called by Save-MachineState (before its first write: the guard) and by Write-JournalServerStart (so the journal and the page can say what
# was kept); not by the loader, which runs long before Save-UnreadableDataCopy is defined. A copy that cannot be made REFUSES the write (the file stays as it was and
# state.write_failed says why, once a minute) and is tried again at the next sync: the file was already not readable, so a refused write loses nothing the server held.
# Answers @{ copy; bak_copy; failed; problem; ok }: the leaf of the copy of machine-state.json, of its .bak, the names that could not be copied, the sentence the page's
# load-problems banner shows (`problem`, empty when the file loaded or was missing with nothing beside it), and whether every copy that was needed was made.
# DOES NOT: add a history target for this file or a restore route (the journal already versions it, a live restore would be overwritten by the next sync, and the
# loader is start-up code), or an acknowledge latch. machine-state.json has NO one-click restore: the operator copies a kept file back by hand.
# ⚠ Not a safety function, and it adds none. The file says what the server believes, not what the machine does. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live
# only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
$script:machineStateKeep = $null
$script:machineStateLoadProblem = ""
$script:machineStateKeepOk = $true
function Invoke-MachineStateKeep {
    if ($null -ne $script:machineStateKeep) { return $script:machineStateKeep }
    $load = [string]$machineStateLoad
    $r = @{ copy = ""; bak_copy = ""; failed = @(); problem = ""; ok = $true }
    $bakPath = [string]$stateFile + ".bak"
    $targets = @()
    if ($load.StartsWith("unreadable", [System.StringComparison]::Ordinal)) {
        $targets = @(@([string]$stateFile, "machine-state.json"), @($bakPath, "machine-state.json.bak"))
        $r.problem = "machine-state.json: " + $load
    } elseif ($load -ceq "missing" -and (Test-Path -LiteralPath $bakPath)) {
        $targets = @(, @($bakPath, "machine-state.json.bak"))
        $r.problem = "machine-state.json is missing, but machine-state.json.bak is beside it"
    }
    foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath ([string]$t[0]))) { continue }
        $k = [string](Save-UnreadableDataCopy ([string]$t[0]))
        if ($k -eq "") { $r.failed += [string]$t[1] }
        elseif ([string]$t[1] -ceq "machine-state.json") { $r.copy = (Split-Path -Leaf $k) }
        else { $r.bak_copy = (Split-Path -Leaf $k) }
    }
    $r.ok = (@($r.failed).Count -eq 0)
    if ($r.problem -ne "") {
        $names = @($r.copy, $r.bak_copy) | Where-Object { $_ -ne "" }
        if (@($names).Count -gt 0) { $r.problem += " - the original bytes are kept as " + (@($names) -join " and ") }
        if (-not $r.ok) { $r.problem += " - NOT kept (" + (@($r.failed) -join " and ") + " could not be copied aside); nothing is written to machine-state.json until the copy can be made" }
    }
    $script:machineStateLoadProblem = [string]$r.problem
    $script:machineStateKeepOk = [bool]$r.ok
    # A failed keep is not remembered: the next call tries again. A made one is, so the file is hashed once.
    if ($r.ok) { $script:machineStateKeep = $r }
    return $r
}
# Writes machine-state.json from the full sync's $data only when its content has changed (last_saved
# left out of the comparison) or 30 s have passed since the last write. A failed write keeps the
# previous file and is recorded (state.write_failed, at most one every 60 s); the next sync tries again.
# Returns $true when a write was made. A write does not change what the machine does: the state file holds
# the server's flags and the calibration, so a file that is not written is a file that does not say what the
# server now believes. ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no
# external device monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the
# soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing; and the effect of 106r on a Z lift is unproven.
function Save-MachineState($data, $now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    # Keys inserted in sorted order: a hashtable's enumeration order can change with how it was built, and
    # ConvertTo-Json writes keys in that order, so unsorted keys would make the same state compare unequal
    # (found by scripts/test_state_file.ps1, section 5: a changed last_saved alone was written).
    $body = @{}
    foreach ($k in @($data.Keys | Sort-Object)) { $body[$k] = $data[$k] }
    $pos = @{}
    foreach ($k in @($data.current_position.Keys | Sort-Object)) { if ($k -ne 'last_saved') { $pos[$k] = $data.current_position[$k] } }
    $body.current_position = $pos
    $cmp = [string]($body | ConvertTo-Json -Depth 5)
    $due = ($null -eq $script:stateSaved.mono) -or (([double]$now - [double]$script:stateSaved.mono) -ge 30000)
    if (($cmp -ceq [string]$script:stateSaved.json) -and -not $due) { return $false }
    try {
        # H2: the machine-state.json the loader could not use (and the .bak beside it) is kept before this process writes over it; no copy, no write.
        $kp = Invoke-MachineStateKeep
        if (-not $kp.ok) { throw ("the original " + (@($kp.failed) -join " and ") + " could not be copied aside first, so it is not written over") }
        Write-JsonAtomic $stateFile $data -Backup
        $script:stateSaved = @{ json = $cmp; mono = [double]$now }
        return $true
    } catch {
        $msg = ($_.Exception.Message -replace '\s+', ' ').Trim()
        $held = [long]0
        if (Test-JournalRate "state.write_failed" 60 ([ref]$held)) {
            Write-Journal "state.write_failed" ("machine-state.json was not written (" + $msg + "). The previous file is kept, and the next sync tries again.") @{ error = $msg; suppressed = $held } "system"
        }
        return $false
    }
}

# The gantry's health, while the gantry is enabled (plan step 9; extracted from Sync-Hardware-State, which
# runs it too): Y2 still linked to Y1 (LINK_AXIS(2)), Test-EncoderLimits, and AXISSTATUS of axes 0, 1 and 2
# against $axisAlarmMask. A failure puts the machine in the safe state through Enter-SafeState, which
# stops it and disarms it. $link2 is the LINK_AXIS(2) answer the caller has read, or $null to read it here.
# ⚠ The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only
# stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in this host); racking
# (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
function Test-GantryHealth($link2 = $null) {
    if (-not $machineState.gantry_enabled) { return }
    if ($null -eq $link2) { $link2 = Zmc-Exec "?LINK_AXIS(2)" }
    # The Y2 link must still be in place while the gantry is enabled; if it is not, Y1 could move alone.
    if ($link2 -ne "1") {
        Enter-SafeState "Y2 is no longer linked to Y1 (LINK_AXIS(2)=$link2)" "y2_unlinked"
    } elseif (-not (Test-EncoderLimits)) {
        # Test-EncoderLimits has already put the machine in the safe state.
    } else {
        foreach ($ax in 0, 1, 2) {
            $st = Zmc-Exec "?AXISSTATUS($ax)"
            if ($st -match '^\d+') {
                if (([int]$st -band $axisDisarmMask) -ne 0) {
                    Enter-SafeState ("Axis $ax alarm (AXISSTATUS=${st}: " + (Get-AxisStatusText $st) + ")") "axis_alarm"
                    break
                }
            }
        }
    }
}

# One-shot latch for the "Task 0 running again" detector. Set when a restart was already
# handled (datum cleared, machine disarmed). Cleared only once Task 0 is seen not running,
# so ARM is not immediately undone while the vendor MAIN.BAS is still the same running program.
if ($null -eq $script:zmcTask0RestartLatched) { $script:zmcTask0RestartLatched = $false }

# Sync with hardware. Never re-enables anything on its own: a dropped link or an axis alarm
# disarms the machine and the operator has to arm again.
function Sync-Hardware-State {
    # Plan step 9: when this full sync began. /api/status answers from the state this sync left while it
    # is under 1 s old, and Invoke-Supervision runs the next one once a second.
    $script:lastFullSyncMs = [double](Get-MonoMs)
    $script:lastHealthMs = $script:lastFullSyncMs
    # This runs only from the main loop, never inside a homing cycle (which answers status
    # polls itself), so no cycle can be in progress here. Clearing the flag means a cycle that
    # ended in an exception cannot leave the page showing "homing" forever.
    $machineState.homing_active = $false
    $machineState.homing_blockers = @(Get-HomingBlockers)
    $machineState.switch_home_available = [bool](Test-SwitchHomeAvailable)
    $machineState.machine_origin = Get-MachineOriginView
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero -and -not $script:endStopsApplied) {
        $task = Zmc-Exec "?*task"
        if (-not ($task -match 'Task:0 Running')) { [void](Apply-GantryEndStops) }
    }
    if ($controllerConnected) { [void](Update-EndStopsLive) }
    $machineState.end_stops = Get-EndStopsStatus
    $machineState.link_up[2].status = $(if ($controllerConnected) { "Connected" } else { "Not connected" })
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) {
        $journalWasEnabled = [bool]$machineState.gantry_enabled
        if (($machineState.gantry_enabled -or $machineState.armed) -and $gantryCfg.zmc_lost_stops -ne $false) {
            # The full stop for a lost ZMC (production-cycle plan step 5; gantry.zmc_lost_stops, a
            # default the owner may change): the stop core runs as for any other cause, so the
            # feeders go to rest and halt, both vendor boards get their stop frames and the machine
            # is disarmed. Also while the machine is armed with the gantry off (in force from
            # 2026-10-20; the owner's decision, card of 2026-10-19 13:51, time zone not recorded):
            # Invoke-Arm allows arming without a ZMC, and this check disarms such a machine at the
            # next sync, so it does not stay armed with no ZMC. Recorded after the stop, so
            # zmc.connection_lost follows its safe_state.
            # The branch is reached in two ways. With the gantry enabled, only by a connection that
            # drops while the ZMC is connected, which no path produces today (controllerConnected
            # becomes false only where the ZMC stops answering, below, and that path clears
            # gantry_enabled whatever this flag says); scripts/test_stop_core.ps1 sets that state by
            # hand. With the machine armed and no ZMC, which Invoke-Arm produces.
            # ⚠ It cannot reach the ZMC: a move the ZMC was running goes on until it ends, or until
            # the E-stop. The standing residuals: the E-stop is single-channel and needs a person,
            # and it is the only stop known to reach all three controllers; there is no external
            # device monitoring (EDM) and no guard interlock; no controller or drive enforces a
            # travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
            # undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no
            # software stop is proven to reach the head board's Z lifts (the effect of 106r is
            # unproven).
            Enter-SafeState "ZMC connection lost - machine disarmed, datum cleared. No stop reached the ZMC: use the E-stop if the gantry is still moving." "zmc_lost"
            Write-Journal "zmc.connection_lost" "ZMC connection lost: the server entered the safe state (stop frames to both vendor boards, machine disarmed); nothing reached the ZMC or its drives." @{ armed_left = [bool]$machineState.armed; gantry_was_enabled = $journalWasEnabled; shown = [string]$machineState.last; safe_state = $true } "zmc"
        } elseif ($machineState.gantry_enabled) {
            $machineState.gantry_enabled = $false
            $machineState.datum_set = $false
            $machineState.last = "SAFE STATE: ZMC connection lost - gantry disabled, datum cleared"
            # ⚠ Recorded, not fixed: only this server's flags changed. Nothing reached the drives,
            # the feeder queue was not cleared, and armed stays as it was (armed_left).
            # (With gantry.zmc_lost_stops false; with it true the branch above runs instead.)
            Write-Journal "zmc.connection_lost" "ZMC connection lost: the server cleared its gantry-enabled and datum flags; nothing reached the drives." @{ armed_left = [bool]$machineState.armed; gantry_was_enabled = $true; shown = [string]$machineState.last; safe_state = $false } "zmc"
        }
        [void](Try-ConnectZmc)
    }
    if ($controllerConnected) {
        $dpos0 = Zmc-Exec "?DPOS(0)"
        if ($dpos0 -eq "") {
            # Execute failed: treat the link as lost.
            $journalWasEnabled = [bool]$machineState.gantry_enabled
            # The full stop, as above, while anything is live (the machine armed or the gantry
            # enabled; a disarmed machine has nothing to stop), and before the ping below, which
            # can take 300 ms. Still marked connected, so after the board frames the ZMC is sent
            # RAPIDSTOP(2) and WDOG=0 too (review of production-cycle plan step 5): one missed
            # answer is not a dead controller, and a ZMC that answers again must not be left with
            # its drives enabled under a server that shows the machine disarmed. On a ZMC that is
            # really gone each call runs to its 1000 ms timeout and the relink is left out, about
            # 2.3 s of this thread; no board frame waits for it, and nothing says the ZMC got any
            # of it.
            # ⚠ The standing residuals: the E-stop is single-channel and needs a person, and it is
            # the only stop known to reach all three controllers; there is no external device
            # monitoring (EDM) and no guard interlock; no controller or drive enforces a travel
            # limit (the soft limits live only in this host); racking (Y1 against Y2) is
            # undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no
            # software stop is proven to reach the head board's Z lifts (the effect of 106r is
            # unproven).
            $zmcLostStop = ($gantryCfg.zmc_lost_stops -ne $false) -and ($machineState.gantry_enabled -or $machineState.armed)
            if ($zmcLostStop) {
                Enter-SafeState "ZMC stopped answering - machine disarmed, datum cleared. The stop was sent to the ZMC as well, but it may not have reached it: use the E-stop if the gantry is still moving." "zmc_not_answering"
            }
            # To the console only, never to the pipeline: whatever a function prints there is part
            # of its return, and this one ends in a stop.
            $journalPing = (New-Object System.Net.NetworkInformation.Ping).Send($ZmcIp, 300).Status
            try { [Console]::Out.WriteLine(("{0:HH:mm:ss} ZMC stopped answering (ping: {1})" -f (Get-Date), $journalPing)) } catch { }
            $script:controllerConnected = $false
            if ($machineState.gantry_enabled) {
                $machineState.gantry_enabled = $false
                $machineState.datum_set = $false
                $machineState.last = "SAFE STATE: ZMC stopped answering - gantry disabled, datum cleared"
            }
            # ⚠ Recorded, not fixed: as above, only this server's flags changed.
            # (When the stop above did not run; when it did, its safe_state comes first.)
            Write-Journal "zmc.not_answering" ("ZMC stopped answering (ping: " + [string]$journalPing + "): the server " + $(if ($zmcLostStop) { "entered the safe state (stop frames to both vendor boards, then RAPIDSTOP(2) and WDOG=0 to the ZMC, which may not have received them; machine disarmed) and marked it not connected." } else { "marked it not connected and cleared its own flags; nothing reached the drives." })) @{ ping = [string]$journalPing; armed_left = [bool]$machineState.armed; gantry_was_enabled = $journalWasEnabled; shown = [string]$machineState.last; safe_state = [bool]$zmcLostStop } "zmc"
            return
        }
        $dpos1 = Zmc-Exec "?DPOS(1)"
        $link2 = Zmc-Exec "?LINK_AXIS(2)"
        $machineState.moving = -not (Test-AxesIdle)
        # Watched while the datum is set, and while armed with gantry.zmc_lost_stops on (the owner's
        # choice, 2026-10-20 03:21 UTC). Arm stops the controller's program first (Enable-Drives,
        # STOPTASK 0, which runs only once the Y2 follow ratio is verified), so with the ratio verified
        # a program running while armed started after the arm; with it unverified the arm sends no
        # STOPTASK 0 and this check reports the vendor program. The owner said on 2026-10-21 that the Y1 and
        # Y2 conversion ratios are identical and that he checked it: his check, not a measurement here, and
        # the flag in machine-state.json is what gates Enable-Drives (see SAFETY-RESIDUALS.md 2026-10-20
        # later). Only task 0 is read. The check runs at each sync, not on a timer, so it is blind during
        # the busy waits. Not while disarmed: the vendor's MAIN.BAS runs from every boot, and with no
        # datum that would be recorded as a restart at every sync. With the flag false only the datum
        # counts, as before.
        $task0Running = ((Zmc-Exec "?*task") -match 'Task:0 Running')
        if (-not $task0Running) { $script:zmcTask0RestartLatched = $false }
        $restartWatch = $machineState.datum_set -or ($machineState.armed -and $gantryCfg.zmc_lost_stops -ne $false)
        # One-shot: after a restart has already cleared the datum and disarmed, do not keep
        # refusing ARM while the same vendor program is still running. A later stop of Task 0
        # clears the latch; if Task 0 starts again after that, this is a new restart.
        if ($restartWatch -and $task0Running -and -not $script:zmcTask0RestartLatched) {
            $script:zmcTask0RestartLatched = $true
            # The controller's own program is running again: it was rebooted or restarted.
            $journalWasEnabled = [bool]$machineState.gantry_enabled
            # The full stop, as above, while anything is live. This ZMC answers, so it gets
            # RAPIDSTOP(2) and WDOG=0 as well; neither stops its program (arming does), and
            # nothing confirms a drive switched off.
            # ⚠ The standing residuals: the E-stop is single-channel and needs a person, and it is
            # the only stop known to reach all three controllers; there is no external device
            # monitoring (EDM) and no guard interlock; no controller or drive enforces a travel
            # limit (the soft limits live only in this host); racking (Y1 against Y2) is
            # undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no
            # software stop is proven to reach the head board's Z lifts (the effect of 106r is
            # unproven).
            $zmcLostStop = ($gantryCfg.zmc_lost_stops -ne $false) -and ($machineState.gantry_enabled -or $machineState.armed)
            if ($zmcLostStop) {
                Enter-SafeState "ZMC program restarted (controller reboot?) - machine disarmed, datum cleared. Arm again." "zmc_restarted"
            }
            try { [Console]::Out.WriteLine(("{0:HH:mm:ss} ZMC program running again - controller reboot?" -f (Get-Date))) } catch { }
            $machineState.datum_set = $false
            $machineState.gantry_enabled = $false
            if (-not $zmcLostStop) { $machineState.last = "ZMC program restarted (controller reboot?) - datum cleared, gantry disabled. Arm again." }
            # ⚠ Recorded, not fixed: as above, only this server's flags changed.
            # (When the stop above did not run; when it did, its safe_state comes first.)
            Write-Journal "zmc.program_restarted" ("ZMC program running again (controller reboot?): the server " + $(if ($zmcLostStop) { "entered the safe state (stop frames to both vendor boards and to the ZMC, machine disarmed)." } else { "cleared its datum and gantry-enabled flags; nothing reached the drives." })) @{ armed_left = [bool]$machineState.armed; gantry_was_enabled = $journalWasEnabled; shown = [string]$machineState.last; safe_state = [bool]$zmcLostStop } "zmc"
        }
        if (-not $machineState.gantry_enabled -and $link2 -ne "1") {
            if (Lock-Gantry) { $link2 = "1" }
        }
        $machineState.y2_locked = ($link2 -eq "1")

        # The gantry's health (plan step 9: Test-GantryHealth, also run every 250 ms by Invoke-Supervision).
        Test-GantryHealth $link2

        if ($dpos0 -match '^-?\d+') {
            $xMm = $cal.x_sign * [double]$dpos0 / $cal.pulses_per_mm_x
            # 3 decimals: one pulse is 0.002 mm, and a nozzle offset is read off this figure
            # after micro-jogging in 1-5 um steps; 2 decimals threw away the last 10 um.
            $machineState.x = [Math]::Round($xMm, 3)
            $machineState.board_x = [Math]::Round($xMm, 2)
        }
        if ($dpos1 -match '^-?\d+') {
            $yMm = [double]$dpos1 / $cal.pulses_per_mm_y
            $machineState.y = [Math]::Round($yMm, 3)
            $machineState.board_y = [Math]::Round($yMm, 2)
        }
        
        $saveData = @{
            calibration = $cal
            current_position = @{
                x_mm = $machineState.x
                y_mm = $machineState.y
                dpos_x = [double]$dpos0
                dpos_y1 = [double]$dpos1
                last_saved = (Get-Date).ToString("o")
            }
            gantry = $gantryCfg
            homing = $homingCfg
            switch_home_available = [bool](Test-SwitchHomeAvailable)
            head = $headCfg
            motion = $motionCfg
            status = @{
                # Never a homing cycle: only "the counters were zeroed in this session".
                datum_set_this_session = [bool]$machineState.datum_set
                y2_linked = ($link2 -eq "1")
                controller_ip = $ZmcIp
            }
        }
        # Written only when its content changed, or every 30 s (plan step 9; Save-MachineState).
        [void](Save-MachineState $saveData)
    }
}

# Server start sends the stop and rest frames (production-cycle plan step 11): see Invoke-StartRestState.
# When the ZMC is not connected, the connection attempt that Sync-Hardware-State would make first is
# made here instead, so the block sees its result. -NoRelink: that attempt does not relink Y2, which must
# not come before the block's RAPIDSTOP(2). Try-ConnectZmc's ten-second throttle makes this a no-op
# within ten seconds of the attempt above.
if (-not $controllerConnected) { [void](Try-ConnectZmc -NoRelink) }
Invoke-StartRestState
# The one line the operator sees for the block: what was sent and what came back. The boards acknowledge
# nothing, so the feeder count is of frames that left this PC.
if ($script:startRest.connected) {
    $rsText = $(if ($null -eq $script:startRest.rapidstop_rc) { "gave no return code (its call threw; see zmc.execute_error)" } else { "returned " + [int]$script:startRest.rapidstop_rc })
    $wdText = $(if ($null -eq $script:startRest.wdog_rc) { "gave no return code (its call threw; see zmc.execute_error)" } else { "returned " + [int]$script:startRest.wdog_rc })
    Write-Output ("  Start: ZMC commands attempted: RAPIDSTOP(2) " + $rsText + "; WDOG=0 " + $wdText + ". Rest frames to the feeders: " + [int]$script:startRest.feeders_rested + " of 80 left this PC; the boards acknowledge nothing.")
} else {
    Write-Output ("  Start: the ZMC is not connected, so no command was sent to it. Rest frames to the feeders: " + [int]$script:startRest.feeders_rested + " of 80 left this PC; the boards acknowledge nothing.")
}

Sync-Hardware-State

# Start HTTP Listener
$prefix = "http://localhost:$Port/"
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
} catch {
    $Port = 8085
    $prefix = "http://localhost:$Port/"
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($prefix)
    $listener.Start()
}

# The second stop door (production-cycle plan step 10): on Port+1 (8081, or 8086 after the 8085 fallback), in a runspace
# of its own, started here at top level and never by a function. Its state is $stopSync; /api/status reports it
# (Set-StopDoorStatus). A bind that fails is reported on the console and to the page, and STOP then goes by the main
# port only. ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is
# the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no
# controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z lifts (106r is unproven).
$stopSync.port = [int]$Port + 1
$stopSync.mainPort = [int]$Port
$stopSentinelShell = $null
$stopSentinelRunspace = $null
$stopSentinelHandle = $null
try {
    $stopSentinelRunspace = [runspacefactory]::CreateRunspace()
    $stopSentinelRunspace.Open()
    $stopSentinelShell = [powershell]::Create()
    $stopSentinelShell.Runspace = $stopSentinelRunspace
    [void]$stopSentinelShell.AddScript($stopSentinelWorker).AddArgument($stopSync)
    $stopSentinelHandle = $stopSentinelShell.BeginInvoke()
} catch {
    $stopSync.bound = $false
    $stopSync.bindCode = "not_started"
    $stopSync.bindError = "the second stop door did not start: " + $_.Exception.Message
}
# Its bind is given up to half a second to report, as the board listener's is below, so this line says what happened.
for ($sdWait = 0; $sdWait -lt 50 -and -not $stopSync.bound -and -not $stopSync.bindCode; $sdWait++) { Start-Sleep -Milliseconds 10 }
if ($stopSync.bound) { Write-Output "  Stop door: listening on http://localhost:$($stopSync.port)/stop (a STOP that does not wait for the main thread)" } else { Write-Output "  Stop door: NOT listening on $($stopSync.port) ($($stopSync.bindCode): $($stopSync.bindError)). STOP goes by the main port only." }
Write-Output "SERVER_STARTED: $prefix"
Write-Output "  ZMC Controller: $ZmcIp (connected: $controllerConnected, drives NOT enabled until operator arms)"
Write-Output "  Gantry/Feeder Controller: ${GantryIp}:1000"
Write-Output "  Head Controller: ${HeadIp}:2000"
# Plan step 8: the boards' reports, heard from start-up by the listener started above. Its bind is
# given up to half a second to report, so this line says what happened rather than guessing.
for ($rxWait = 0; $rxWait -lt 50 -and -not $boardRx.bound -and -not $boardRx.bindError; $rxWait++) { Start-Sleep -Milliseconds 10 }
if ($boardRx.bound) { Write-Output "  Board reports: listening on UDP $($boardRx.port) (head $HeadIp, gantry $GantryIp; any other sender is counted and ignored)" } else { Write-Output "  Board reports: NOT listening on UDP $($boardRx.port) ($($boardRx.bindError)). Close the vendor's software: the listener tries again every second, and a head reset or Reset refuses until it has the port." }
Write-Output "Safe Boundaries Enforced:"
Write-Output ("  X: " + $cal.x_min_safe_mm + " .. " + $cal.x_max_safe_mm + " mm (relative to the datum set this session)")
Write-Output ("  Y: " + $cal.y_min_safe_mm + " .. " + $cal.y_max_safe_mm + " mm (relative to the datum set this session)")
Write-JournalServerStart
# Plan step 18: the run executor's checkpoint is read once, here. A run that was running, pausing or paused when the last server
# went down is loaded as 'interrupted' and written back so; nothing is resumed, started or sent (Initialize-RunState sends nothing,
# and no run is started by a server that starts). Guarded: cycle.ps1 may not be there.
if ($null -ne ${function:Initialize-RunState}) { Initialize-RunState }

# ---- Supervision without the page (production-cycle plan step 9) -----------------------------------
# Invoke-Supervision runs from Invoke-MachineTick, at every pass of the main loop, and never waits on
# anything but a ZMC call (about a millisecond each; a call that does not answer takes 1000 ms, and the
# Try-ConnectZmc it may make is throttled to one every 10 s).
#   - While the ZMC is connected and the gantry is enabled: Test-GantryHealth every 250 ms (every 100 ms while
#     a run is active, see Test-RunActive, which only the executor's Start-Run sets). An axis alarm or a lost Y2 link
#     stops the machine whether or not a page is open. A LINK_AXIS(2) that gets no answer goes to the full
#     sync instead, which finds the ZMC not answering in the same way as before.
#   - While armed, with a datum set, or with the gantry enabled: Sync-Hardware-State once a second. That is the
#     sync that finds a lost ZMC (gantry.zmc_lost_stops: a stop, and a disarm, at the next sync) and a restarted
#     ZMC program (the restart watch, while armed or with a datum: fdeb9dc).
#   - Otherwise (disarmed, no datum, gantry off) only Try-ConnectZmc runs. This branch cannot run while armed,
#     because armed makes the machine live. A datum keeps the full sync running while disarmed: the plan said
#     "only Try-ConnectZmc" there, but the program-restart watch with a datum (fdeb9dc) needs the sync, so the
#     datum is the one case kept. With a datum and no gantry, that sync sends no board frame; its ZMC writes are
#     the Y2 relink Lock-Gantry sends when the link is down (BASE(2), AXIS_MODE=0, CLUTCH_RATE, CONNECT), which
#     the status poll sent at HEAD. Recorded in docs/SAFETY-RESIDUALS.md (2026-10-21, step 9, decisions 1 and 6).
#   - Sync-Hardware-State, run by the live branch, also calls Try-ConnectZmc when the ZMC is gone (pre-existing,
#     at HEAD on each status poll). So while ARMED with the ZMC gone it is called from the tick too, at most once
#     every 10 s (the throttle), and it can hold the tick for the 300 ms ping plus ZMC_OpenEth's wait. The plan
#     said "never while armed" for this call. It is kept: it is the only way back to the ZMC for a machine that
#     gantry.zmc_lost_stops false leaves armed. Decision for hamed (docs/SAFETY-RESIDUALS.md, 2026-10-21, step 9, 6).
# ⚠ Nothing here is a safety function, and it adds none: it runs the checks the sync already ran, sooner and
# with the page closed. The standing residuals are unchanged: the E-stop is single-channel and needs a person,
# and it is the only stop known to reach all three controllers; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in this
# host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# and no software stop is proven to reach the head board's Z lifts (the effect of 106r is unproven).
# It emits nothing: it reaches Enter-SafeState through Test-GantryHealth.
function Invoke-Supervision($now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    $live = [bool]($machineState.armed -or $machineState.datum_set -or $machineState.gantry_enabled)
    if (-not $live) {
        if (-not $controllerConnected) { [void](Try-ConnectZmc) }
        return
    }
    if ($controllerConnected -and $machineState.gantry_enabled) {
        $every = 250.0
        if (Test-RunActive) { $every = 100.0 }
        if ($null -eq $script:lastHealthMs -or ($now - [double]$script:lastHealthMs) -ge $every) {
            $script:lastHealthMs = $now
            $link = Zmc-Exec "?LINK_AXIS(2)"
            if ($link -eq "") { Sync-Hardware-State } else { Test-GantryHealth $link }
        }
    }
    if ($null -eq $script:lastFullSyncMs -or ($now - [double]$script:lastFullSyncMs) -ge 1000.0) { Sync-Hardware-State }
}

# Plan step 7: nothing here is a safety function; see Get-ReadyRequests for the standing residuals.
# The tick is the loop's periodic work, run once per pass and never inside a request. It takes in the boards'
# reports and fills $machineState.boards (plan step 8, Update-BoardReports); step 9 (supervision) will add to it. Its records
# carry route 'tick' and request number 0; journalRoute and journalReq are put back afterwards, so the
# requests keep counting up.
function Invoke-MachineTick {
    $savedRoute = [string]$script:journalRoute
    $savedReq = $script:journalReq
    try {
        $script:journalRoute = "tick"
        $script:journalReq = [long]0
        # Plan step 8: take in what the listener queued, record it, and put its state in
        # $machineState.boards. The listener receives on its own thread, so a busy wait that keeps
        # the tick from running delays only this, never the receive. Emits nothing.
        try {
            Update-BoardReports
        } catch { try { Write-JournalException $_ "tick" "" } catch {} }
        # Plan step 9: each step in its own block, so that one that throws does not stop the others. None of
        # them waits; the ZMC calls inside Invoke-Supervision take milliseconds.
        # Plan step 10: a STOP the second stop door accepted is carried out here if the loop has not yet; the door's
        # refusals are written to the journal; and the door's status is copied for the next status answer.
        try { Invoke-SentinelStopOutside } catch { Write-TickFault $_ "sentinel_stop" }
        try { Write-StopSentinelRefusals } catch { Write-TickFault $_ "sentinel_refusals" }
        try { Set-StopDoorStatus } catch { Write-TickFault $_ "stop_door_status" }
        try { Update-HeadPing } catch { Write-TickFault $_ "head_ping" }
        try { Update-BoardLiveness } catch { Write-TickFault $_ "board_liveness" }
        # Plan step 12: a gantry move that was sent is read back here, and a move past its deadline is a stop.
        try { Invoke-GantryArrivalCheck } catch { Write-TickFault $_ "gantry_arrival" }
        try { Invoke-Supervision } catch { Write-TickFault $_ "supervision" }
        # Plan step 18: the run executor's step, after the arrival read-back and the supervision (so a gantry move that arrived, an
        # alarm or a lost ZMC is seen before the next op). Looked up on the function drive, as Set-StopHalts looks up Stop-ActiveRun:
        # cycle.ps1 may not be there, and a failed command lookup would cost about 10 ms. Step-Run catches its own exceptions (a fault
        # is a stop), never sleeps and never waits on an axis; with no run it returns at once. Nothing starts a run here.
        # Plan step 19: the console-presence check comes first, so a console that went quiet pauses the run before the next op is
        # issued (Update-RunPresence: a PAUSE, honoured at the next boundary; it sends nothing and stops nothing). Looked up on the
        # function drive, as Step-Run is, and in a block of its own: one that throws does not keep the step back.
        try { if ($null -ne ${function:Update-RunPresence}) { [void](Update-RunPresence) } } catch { Write-TickFault $_ "run_presence" }
        try { if ($null -ne ${function:Step-Run}) { Step-Run } } catch { Write-TickFault $_ "run_step" }
    } catch {
        try { Write-JournalException $_ "tick" "" } catch {}
    } finally {
        $script:journalRoute = $savedRoute
        $script:journalReq = $savedReq
    }
}

# A tick step that threw: recorded as an exception, at most one every 60 s per step (a step that throws on
# every pass would otherwise fill the journal). Never throws.
function Write-TickFault($err, [string]$where) {
    try {
        $held = [long]0
        if (Test-JournalRate ("tick.fault:" + $where) 60 ([ref]$held)) { Write-JournalException $err "tick" "" }
    } catch { }
}

# Whether a run holds the machine. Only the executor (cycle.ps1: Start-Run sets it; Stop-ActiveRun, Complete-Run and Abandon-Run clear
# it) sets $script:runActive, and Start-Run is called by POST /api/run/start and the tests that run against the simulator.
function Test-RunActive { return ([bool]$script:runActive) }

# Whether a run is RUNNING or PAUSING, the two states in which the busy allowlist applies (plan step 19). A PAUSED run holds the machine
# (Test-RunActive) but is idle, and everything is allowed while it is paused: the operator may jog, teach or move to put things right
# (a resume then refuses what it can see changed). Read from the run's own state, in memory; $false without a run, or without cycle.ps1.
function Test-RunBusy {
    $r = $script:run
    if ($null -eq $r) { return $false }
    $s = [string]$r.state
    return (($s -ceq 'running') -or ($s -ceq 'pausing'))
}

# The busy allowlist (plan step 19): the refusal a request gets while a run is running or pausing, or $null when it is let through.
# Let through: everything that is not under /api; /api/stop; /api/arm unless it arms (on=1), which is a disarm and so a stop;
# /api/status; every /api/run/ route; and the read-only reads - the job (one exception to «writes nothing»: a job.json that cannot be used is copied
# ONCE, beside it, to job.json.unreadable-<hash>, a file no run reads: Read-JobWorking) and, since P2 2026-11-11, the list of named jobs (a folder
# read that parses no file), the production statistics, the nozzle calibration, the feeders,
# the cycle data, the Z log, the machine and the nozzle tip preview (a GET that moves and writes nothing). Every other /api route is refused
# with the code run_busy and does nothing. The test is by PATH and by nothing else, ignoring case as the routes' own comparisons do, so a
# request cannot reach a route by the way it spells it, and the verb does not matter: the page POSTs some of the read-only routes, which
# answer the same to either. The tip preview is the one read that is a GET route only, and the gate does not check the verb: a POST to it
# is let through, and the dispatch answers it with the not-found text, which moves nothing and writes nothing. A path that is under
# /api and on no list is refused: a route added later is refused during a run until someone decides it may run. Decided 2026-11-11 (S3):
# /api/nozzle/coverage, a read that sends and writes nothing, is NOT on the list - a large plan's table is worked out on the server's one
# thread and a run's step boundaries and STOP should not wait behind a screen - so it answers run_busy like any other route off the list.
# Decided 2026-11-11 (P3), for the same reason: none of the five /api/history/ routes (files, list, diff, export, restore) is on the list. The first four read the
# copies and the files themselves (a diff or an export reads whole documents on this one thread) and the fifth writes a position file, which nothing may do under a run.
# Pure: it reads the run's state and the two strings, and answers @{ text; code } or $null.
# ⚠ A refusal here is not a safety function and stops nothing: it keeps this server from adding commands to a machine a run is already
# commanding. The standing residuals are unchanged: the E-stop is single-channel and needs a person; no external device monitoring
# (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-RunBusyRefusal([string]$path, [string]$on = "") {
    if (-not (Test-RunBusy)) { return $null }
    $cmp = [System.StringComparison]::OrdinalIgnoreCase
    if (-not $path.StartsWith("/api", $cmp)) { return $null }
    if ($path -eq "/api/stop" -or $path -eq "/api/status" -or $path.StartsWith("/api/run/", $cmp)) { return $null }
    if ($path -eq "/api/arm" -and $on -ne "1") { return $null }
    $readOnly = @("/api/job/load", "/api/jobs/list", "/api/production/stats", "/api/calibration/get", "/api/feeders", "/api/cycle/data", "/api/head/z-log", "/api/machine", "/api/nozzle/tip-preview", "/api/frame/checks")
    if ($readOnly -contains $path) { return $null }
    return @{ text = "Busy: a run is in progress - pause or stop it first"; code = "run_busy" }
}

while ($listener.IsListening) {
    # One pass: wait up to $script:requestWaitMs for a request, then take every request that is
    # waiting and serve them in the order Get-ReadyRequests left them, STOP first. The tick runs
    # once after them, so it runs about every 50 ms while the server is idle.
    $script:journalRoute = ""
    # The second stop door (production-cycle plan step 10): a STOP it accepted is carried out at the top of the pass,
    # before this pass waits for a request. Never throws (Invoke-SentinelStopOutside).
    Invoke-SentinelStopOutside
    try {
        Get-ReadyRequests $script:requestWaitMs
    } catch {
        # The listener did not hand a request over. That is no request's error, so it belongs to no route, and
        # its record carries request number 0, as the tick's does. A request it had already taken is in the queue
        # (Get-ReadyRequests), and the next pass goes on from the listener.
        $listenerError = $_
        Write-JournalOutsideRequest "listener" { Write-JournalException $listenerError "" "" }
        # Only this failure path sleeps: a listener that keeps failing would otherwise spin the loop and the
        # journal. It does not sleep while a request is queued, so a request already taken is served at once.
        if ($script:readyRest.Count -eq 0) { Start-Sleep -Milliseconds 50 }
    }

    # Requests are served one at a time. Test-QueuedRequest takes in what the listener has received first, so a
    # STOP that has arrived is queued ahead of the requests it supersedes.
    while (Test-QueuedRequest) {
        # Before each queued request is served, a STOP the second stop door accepted is carried out first (plan step 10).
        # That refuses the queued state-changing requests, so the queue is looked at again before it is read.
        Invoke-SentinelStopOutside
        # A STOP the door carried out may have refused everything queued: then the check of the queue ends the batch.
        if ($script:readyRest.Count -eq 0) { continue }
        $context = $script:readyRest[0]
        $script:readyRest.RemoveAt(0)
        try {
            $request = $context.Request
            $response = $context.Response

            $urlPath = $request.Url.AbsolutePath
            $method = $request.HttpMethod
            # Set by /api/datum/reset when it armed the machine in this request, so that the homing route it
            # hands over to can say so if it refuses after the arm (plan step 8, review). Per request.
            $resetArmedHere = $false
            # Every event recorded while this request is served carries its path and number.
            $script:journalRoute = ""
            $script:journalReq++
            $script:journalRoute = $urlPath

            # ⚠ Nothing this server sends may be cached. Without this header the desktop shell's
            # webview kept serving an older index.html against a newer server: the operator saw
            # yesterday's buttons and yesterday's instructions with today's refusals underneath,
            # which is exactly how a page comes to tell someone to push the gantry by hand after
            # the server has stopped asking for it.
            $response.AddHeader("Cache-Control", "no-store, max-age=0")

            # Helper to return JSON
            function Send-Json($obj, [int]$depth = 5) {
                $response.ContentType = "application/json; charset=utf-8"
                $json = $obj | ConvertTo-Json -Depth $depth
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
                $response.Close()
            }

            # The same, for an answer that is already JSON text (the job routes embed the stored job exactly as it is on disk: a job read, parsed
            # and written out again would change its dates and numbers).
            function Send-JsonText([string]$json) {
                $response.ContentType = "application/json; charset=utf-8"
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
                $response.Close()
            }

            # Refuse an action with a message the UI shows, and the current state. $code, when given,
            # is the refusal's stable code, answered as "code" beside the English text; the journal
            # derives the same cause from that text (journal_store.REFUSAL_RULES).
            # $extra, when given, is a hashtable whose keys are answered beside them (a refused run plan answers its problem list,
            # plan step 19); it can never replace the error text or the code.
            function Send-Refusal([string]$msg, [string]$code = "", $extra = $null) {
                $machineState.last = "REFUSED: $msg"
                $obj = @{}
                foreach ($k in $machineState.Keys) { $obj[$k] = $machineState[$k] }
                if ($null -ne $extra) { foreach ($k in $extra.Keys) { $obj[$k] = $extra[$k] } }
                $obj.error = $msg
                if ($code) { $obj.code = $code }
                # Recorded before the answer goes out, so a refusal whose answer fails (the page
                # went away) is still recorded, followed by the server.exception of that failure.
                Write-Journal "refusal" $msg
                # Deeper than the default when the answer carries a plan check's problem list (its arguments nest further).
                if ($null -ne $extra) { Send-Json $obj 8 } else { Send-Json $obj }
            }

            # Also checked when a request is queued (Add-WaitingRequest), so a foreign request is answered there, before it
            # can wait behind others. This is the check for anything that reaches a route here.
            # Same-origin only. No CORS headers are sent, and any /api/ request that a browser
            # marks as coming from another site is rejected, so a web page open in another tab
            # cannot arm or move the machine.
            # The prefix is recognised whatever the case of its letters (Test-IsApiPath), because the routes below ignore case: /API/run/start
            # reaches the start route, so it must meet the origin test too.
            if (Test-IsApiPath $urlPath) {
                $origin = $request.Headers["Origin"]
                $fetchSite = $request.Headers["Sec-Fetch-Site"]
                $allowedOrigins = @("http://localhost:$Port", "http://127.0.0.1:$Port")
                $badOrigin = ($origin -and ($allowedOrigins -notcontains $origin))
                $badSite = ($fetchSite -and ($fetchSite -ne "same-origin") -and ($fetchSite -ne "none"))
                if ($method -eq "OPTIONS" -or $badOrigin -or $badSite) {
                    $response.StatusCode = 403
                    # Recorded before the answer goes out, as Send-Refusal is, and at most one every
                    # 10 s with the count of the rest (Write-JournalForbidden).
                    Write-JournalForbidden $origin $fetchSite $urlPath $method
                    $msg = [System.Text.Encoding]::UTF8.GetBytes("Forbidden: cross-origin request")
                    $response.OutputStream.Write($msg, 0, $msg.Length)
                    $response.Close()
                    continue
                }
            }

            # The busy allowlist (production-cycle plan step 19): while a run is running or pausing, a request outside the list is
            # answered run_busy and does nothing (Get-RunBusyRefusal). It sits after the origin check and before every route, so no
            # route has to remember it; /api/stop, a disarm, the status and the run routes are let through. A paused run allows all.
            # ⚠ Not a safety function: it keeps this server from adding commands to a machine a run is already commanding. Residuals,
            # unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
            # no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge
            # nothing; the effect of 106r on a Z lift is unproven.
            $busyRefusal = Get-RunBusyRefusal $urlPath ([string]$request.QueryString["on"])
            if ($null -ne $busyRefusal) {
                Send-Refusal $busyRefusal.text $busyRefusal.code
                continue
            }

            # Every command that can move something or energise an output passes this gate.
            # A wrapper over Get-ArmedRefusal (production-cycle plan step 12): the same text, sent here.
            function Test-Armed {
                $r = Get-ArmedRefusal
                if ($null -ne $r) { Send-Refusal $r.text $r.code; return $false }
                return $true
            }

            # A head command the board will not receive is refused, not sent and recorded as made
            # (Get-HeadBoardProblem). A failed check is not evidence of a dead board.
            function Test-HeadReachable {
                # Plan step 9: a head board that restarted ignores motion until its head reset has run again (one
                # move, then nothing; docs/udp-protocol.md section 10.39). Refused with its own code, before the
                # ping check. The head reset itself (Invoke-HeadInit) is not gated here: it is the cure. Every head
                # motion route passes this, except the bottom-camera route, which has its own gate before its
                # gantry move (and Move-NozzleZ refuses the Z frame itself). ⚠ Residuals, unchanged: the E-stop is
                # single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
                # controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
                # acknowledge nothing; the effect of 106r on a Z lift is unproven.
                # A wrapper over Get-HeadReachableRefusal (production-cycle plan step 12): the same texts, sent here.
                $r = Get-HeadReachableRefusal
                if ($null -ne $r) { Send-Refusal $r.text $r.code; return $false }
                return $true
            }

            # The same for the gantry board's own commands: the feeders, the pump, the conveyor, the
            # clamp, the rail width and its parameter push (production-cycle plan step 4). Until then
            # they checked neither this nor what Send-Gantry-Udp answered, so a dead :1000 link
            # looked like success. Refused with the code gantry_not_delivered and nothing sent when
            # this PC has no live port on the board's network; each route also refuses, saying what
            # did leave, when a frame cannot be sent. Only this PC's port is checked: whether the
            # gantry board answers ping is not recorded anywhere, and it acknowledges nothing, so a
            # frame that left may still be lost. A failed check is not evidence of a dead link. The
            # camera lamp keeps its own check, and no stop is ever refused: Clear-FeederQueue and
            # the stops send regardless.
            # ⚠ A refusal here is not a safety function, and a command let through is one that LEFT
            # this PC, never one the board is known to have taken. The standing residuals are
            # unchanged: the E-stop is single-channel and needs a person; there is no external
            # device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel
            # limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected;
            # the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop
            # is proven to reach the head board's Z lifts (the effect of 106r is unproven).
            function Test-GantryBoardReachable {
                $why = Get-BoardPortProblem $GantryIp
                if ($why) { Send-Refusal ("Gantry board command not delivered: " + $why + ". Nothing was sent.") "gantry_not_delivered"; return $false }
                return $true
            }

            # Plan step 9: a gantry board that restarted has lost its parameter set (the ok-handshake push), so
            # the feeders, the pump on, the conveyor, the clamp and the rail are refused until the gantry-board
            # init has succeeded. The init itself, and every stop, are not gated. Nothing is sent.
            # ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device
            # monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits
            # live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing;
            # and the effect of 106r on a Z lift is unproven. A refusal here is a command NOT sent, never a stop.
            function Test-GantryBoardLive {
                if ($machineState.gantry_board_restarted) {
                    Send-Refusal ("The gantry board restarted (it announced itself on UDP 6666 at " + [string]$machineState.gantry_restarted_at + ", after this session's gantry-board init), and its parameters are lost. Run the gantry-board init first. Nothing was sent.") "gantry_board_restarted"
                    return $false
                }
                return $true
            }

            # Gantry motion additionally needs the ZMC, a datum, and no motion already in progress.
            # A wrapper over Get-GantryReadyProblem (production-cycle plan step 12): the same checks and texts, sent here.
            function Test-GantryReady {
                $r = Get-GantryReadyProblem
                if ($null -ne $r) { Send-Refusal $r.text $r.code; return $false }
                return $true
            }

            # 1. API: Status

            # Admin Teach (session, teaching flows). Session arm does not ARM the machine.
            if ($urlPath -eq "/api/admin/session") {
                Send-Json (Get-AdminTeachView)
                continue
            }
            if ($urlPath -eq "/api/admin/session/arm") {
                $b = Read-JsonRequestBody
                $op = ""
                $ack = $false
                if ($null -ne $b) {
                    if ($b.PSObject.Properties.Name -contains "operator_id") { $op = [string]$b.operator_id }
                    if ($b.PSObject.Properties.Name -contains "ack_safety") { $ack = [bool]$b.ack_safety }
                }
                if ([string]::IsNullOrWhiteSpace($op)) { Send-AdminError "operator_id is required"; continue }
                if (-not $ack) { Send-AdminError "ack_safety must be true (operator at the machine, hand on E-Stop)"; continue }
                $script:adminTeach.armed = $true
                $script:adminTeach.operator = $op
                $script:adminTeach.ack = $true
                $script:adminTeach.armed_at = [datetime]::UtcNow
                $script:adminTeach.last = [datetime]::UtcNow
                Write-Journal "admin.session_arm" ("Admin Teach session armed by " + $op) @{ operator = $op } "machine"
                Send-Json (Get-AdminTeachView)
                continue
            }
            if ($urlPath -eq "/api/admin/session/disarm") {
                $script:adminTeach.armed = $false
                $script:adminTeach.ack = $false
                Send-Json (Get-AdminTeachView)
                continue
            }
            if ($urlPath -eq "/api/admin/stop-all") {
                $script:adminTeach.armed = $false
                $script:adminTeach.ack = $false
                if ($null -ne ${function:Invoke-SoftwareStop}) {
                    Invoke-SoftwareStop "admin-stop-all" "/api/admin/stop-all" "software_stop"
                } else {
                    Enter-SafeState "Admin STOP ALL" "operator_stop"
                }
                Sync-Hardware-State
                Send-Json @{ ok = $true; session = (Get-AdminTeachView); last = $machineState.last; armed = [bool]$machineState.armed }
                continue
            }
            if ($urlPath -eq "/api/camera/bottom/autofocus" -or $urlPath -eq "/api/camera/top/autofocus") {
                if (-not (Require-AdminTeachSession)) { continue }
                $cam = $(if ($urlPath -like "*top*") { "top" } else { "bottom" })
                $score = Get-CameraFocusScore $cam
                if ($null -eq $score -or -not $score.ok) {
                    Send-AdminError ("No focus score from the " + $cam + " camera (is the camera streaming?).") "focus_unavailable"
                    continue
                }
                # A full Z Tenengrad sweep is only safe once Z is homed and the machine is already
                # armed by the operator. This endpoint reports the live score; the page can still
                # call it after jogging Z. It does not move the machine on its own.
                Send-Json @{ ok = $true; camera = $cam; tenengrad = $score.tenengrad; mean = $score.mean; note = "Live contrast only; Z was not moved. Jog Z or use the head Z controls, then measure again. A motorised sweep is refused until Z is homed and you are armed." }
                continue
            }
            if ($urlPath -match '^/api/admin/feeder/(\d+)/dry-hover$') {
                if (-not (Require-AdminTeachSession)) { continue }
                $slot = [int]$Matches[1]
                $b = Read-JsonRequestBody
                $noz = 1
                if ($null -ne $b -and $b.PSObject.Properties.Name -contains "nozzle") { $noz = [int]$b.nozzle }
                Sync-Hardware-State
                $cr = Invoke-NozzleGoFeeder ([string]$noz) ([string]$slot)
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code (Get-CycleRefusalExtra $cr); continue }
                Sync-Hardware-State
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -match '^/api/admin/feeder/(\d+)/nudge$') {
                if (-not (Require-AdminTeachSession)) { continue }
                $slot = [int]$Matches[1]
                $b = Read-JsonRequestBody
                if ($null -eq $b) { Send-AdminError "JSON body with dx_mm and dy_mm is required"; continue }
                $dx = 0.0; $dy = 0.0
                if ($b.PSObject.Properties.Name -contains "dx_mm") { $dx = [double]$b.dx_mm }
                if ($b.PSObject.Properties.Name -contains "dy_mm") { $dy = [double]$b.dy_mm }
                if ([Math]::Abs($dx) -gt 2.0 -or [Math]::Abs($dy) -gt 2.0) { Send-AdminError "nudge is limited to 2 mm per axis"; continue }
                if ($null -eq ${function:Invoke-FeederNudge}) {
                    Send-AdminError "Apply this offset in the existing feeder-teach card (فیدرها و ارتفاع‌ها): a dedicated nudge store is not wired on this server yet." "nudge_unwired"
                    continue
                }
                $cr = Invoke-FeederNudge $slot $dx $dy
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json $cr
                continue
            }
            if ($urlPath -match '^/api/admin/feeder/(\d+)/verify-pick$') {
                if (-not (Require-AdminTeachSession)) { continue }
                Send-AdminError "Verify-pick is available as a guided flow only after a feeder is taught and pick depth is saved. Use dry-hover, then the existing feeder / head Z / valve controls for a test pick. A fully automatic pick-and-prove cycle is not auto-run from this button yet." "verify_pick_manual"
                continue
            }
            if ($urlPath -eq "/api/admin/part/release") {
                if (-not (Require-AdminTeachSession)) { continue }
                $b = Read-JsonRequestBody
                $noz = 1
                if ($null -ne $b -and $b.PSObject.Properties.Name -contains "nozzle") { $noz = [int]$b.nozzle }
                # Vacuum OFF then a short blow, matching the existing /api/head/valve type=vacuum|blow.
                $urlPathVac = "/api/head/valve"
                # Reuse the same UDP frames the valve route sends, through whatever helper it uses, by temporarily constructing query-like calls if helpers exist.
                if ($null -ne ${function:Send-VacuumFrame}) {
                    [void](Send-VacuumFrame $noz $false)
                }
                $machineState.last = "Admin Teach: nozzle $noz vacuum released (session $($script:adminTeach.operator))"
                Send-Json @{ ok = $true; nozzle = $noz; last = $machineState.last }
                continue
            }
            if ($urlPath -eq "/api/admin/click-center") {
                if (-not (Require-AdminTeachSession)) { continue }
                $scale = Get-AdminCamScale
                if ($null -eq $scale) { Send-AdminError "Top camera scale is not calibrated yet (cam_xx / cam_yy are empty). Run the 0201 glass-plate calibration first."; continue }
                $b = Read-JsonRequestBody
                if ($null -eq $b) { Send-AdminError "JSON body with dx_px and dy_px (or x_px, y_px and image size) is required"; continue }
                $dx = 0.0; $dy = 0.0
                if ($b.PSObject.Properties.Name -contains "dx_px") { $dx = [double]$b.dx_px }
                if ($b.PSObject.Properties.Name -contains "dy_px") { $dy = [double]$b.dy_px }
                $dmmX = $scale.xx * $dx + $scale.xy * $dy
                $dmmY = $scale.yx * $dx + $scale.yy * $dy
                $tx = [double]$machineState.x + $dmmX
                $ty = [double]$machineState.y + $dmmY
                $why = $null
                if ($null -ne ${function:Start-GantryMoveTo}) {
                    # Start-GantryMoveTo signature may vary; use /api/moveto-style helper if present later.
                }
                if (-not (Test-GantryReady)) { continue }
                Sync-Hardware-State
                $refusal = Start-GantryMoveTo $tx $ty 0
                if ($null -ne $refusal) { Send-Refusal $refusal.text $refusal.code; continue }
                Sync-Hardware-State
                Send-Json @{ ok = $true; x = $machineState.x; y = $machineState.y; target_xy_mm = @([Math]::Round($tx,3), [Math]::Round($ty,3)); last = $machineState.last }
                continue
            }
            if ($urlPath -match '^/api/admin/nozzle/(\d+)/stamp-calibrate$') {
                if (-not (Require-AdminTeachSession)) { continue }
                $noz = [int]$Matches[1]
                $b = Read-JsonRequestBody
                if ($null -eq $b) { Send-AdminError "JSON body with stamp_gantry_xy_mm and view_gantry_xy_mm is required"; continue }
                $sx = [double]$b.stamp_gantry_xy_mm[0]; $sy = [double]$b.stamp_gantry_xy_mm[1]
                $vx = [double]$b.view_gantry_xy_mm[0]; $vy = [double]$b.view_gantry_xy_mm[1]
                $ox = $sx - $vx
                $oy = $sy - $vy
                $machineState.last = "Stamp calibration for nozzle $noz : offset X $ox Y $oy mm (not yet written to nozzle-calibration.json from this button; use the existing nozzle wizard / apply-offsets to persist a measured offset)."
                Send-Json @{ ok = $true; nozzle = $noz; offset_xy_mm = @([Math]::Round($ox,4), [Math]::Round($oy,4)); last = $machineState.last }
                continue
            }
            if ($urlPath -eq "/api/admin/board/fiducials/align") {
                if (-not (Require-AdminTeachSession)) { continue }
                Send-AdminError "Use the existing fiducials tools on this Studio for board alignment. This Admin Teach button is a shortcut and needs a taught fiducial pair first." "fiducials_use_existing"
                continue
            }
            if ($urlPath -eq "/api/admin/place/verify-pad") {
                if (-not (Require-AdminTeachSession)) { continue }
                Send-AdminError "Dry-verify needs a taught pad / fiducial transform. Use the existing placement and fiducials cards, then park the top camera over the pad with moveto." "verify_pad_manual"
                continue
            }
            if ($urlPath -eq "/api/admin/place/trial-place") {
                if (-not (Require-AdminTeachSession)) { continue }
                Send-AdminError "Trial-place is not auto-run from this button: it would pick and place a real part. Use dry-hover and the existing feeder / head / placement controls with your hand on E-Stop." "trial_place_manual"
                continue
            }


            if ($urlPath -eq "/api/status") {
                # Plan step 9: answered from the state the last full sync left, while that is under 1 s old, with no
                # ZMC call and no file write (it used to cost nine ZMC round trips and a write). Otherwise the full
                # sync runs here first, as it always did. snapshot_age_ms says how old what is answered is. The page
                # may show a state up to 1 s old: that is what the tick last read, and the tick, not this poll, is what
                # stops the machine. ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is
                # no external device monitoring (EDM) and no guard interlock; no controller- or drive-enforced travel
                # limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r
                # on a Z lift is unproven.
                $nowS = [double](Get-MonoMs)
                # Plan step 18: while a run holds the machine a poll never refreshes a snapshot that exists, so a status poll makes no ZMC
                # call in the middle of the executor's ops (the tick's supervision takes the full sync once a second, and
                # snapshot_age_ms below says how old the answer is). Before the first sync has ever been taken it still runs, as it did.
                # The run block below is built from memory (Get-RunStatus). No safety function: the tick, not this poll, stops the machine.
                if (($null -eq $script:lastFullSyncMs) -or (($nowS - [double]$script:lastFullSyncMs) -ge 1000.0 -and -not (Test-RunActive))) { Sync-Hardware-State }
                $machineState.snapshot_age_ms = [int][Math]::Max(0, [double](Get-MonoMs) - [double]$script:lastFullSyncMs)
                # The journal's health, for the page. A status poll itself is never recorded.
                $machineState.journal = Get-JournalStatus
                # The second stop door's port, whether it is listening, and its refusals (plan step 10). No I/O.
                Set-StopDoorStatus
                # Plan step 13: the Z belief, labelled (Get-ZBeliefStatus): each nozzle's commanded height, the busy time left in
                # its window, whether it is believed down, and the timing model's source ('assumed' until hamed measures). The
                # label says what the height is: a belief from what was commanded, not a reading. No I/O.
                $machineState.z_belief = Get-ZBeliefStatus
                # Plan step 18: the run block (memory only; $null when there has been no run since the server started).
                $machineState.run = $null
                if ($null -ne ${function:Get-RunStatus}) { $machineState.run = Get-RunStatus }
                Send-Json $machineState
                continue
            }

            # 2. API: Machine Info
            if ($urlPath -eq "/api/machine") {
                $info = @{
                    controller = "ZMotion ZMC303X (IP $ZmcIp)"
                    gantry_controller = "${GantryIp}:1000"
                    head_controller = "${HeadIp}:2000"
                    gantry_mode = "ZMC software follow: axis 2 CONNECT to axis 1 (ratio from machine-state.json; racking not detected)"
                    limits = $cal
                    nozzles = 12
                    feeders = 80
                    machine_origin = Get-MachineOriginView
                    end_stops = Get-EndStopsStatus
                }
                Send-Json $info
                continue
            }

            # 2b. API: board reports (plan step 8). Read-only: the listener's state, the newest report per source,
            # and the newest 64 reports each board sent, in the order they arrived (recent.head, recent.gantry),
            # as far as the request thread has taken them (queued says how many are still waiting).
            if ($urlPath -eq "/api/board-reports") {
                Update-BoardReports
                $boardsNow = Get-BoardReportStatus
                $boardsNow.recent = @{ head = (Get-BoardRecentReports 'head' 64); gantry = (Get-BoardRecentReports 'gantry' 64)
                                       note = "Oldest first, by seq: every report numbered above a 101w's seq (GET /api/head/z-log) arrived after it. Not the gantry's position stream or the heartbeats." }
                Send-Json $boardsNow
                continue
            }

            # Plan step 8: each Z frame sent and the head board's z,<pulses>,s and D reports paired with it,
            # by time only (Get-ZLog). Read-only; nothing is decided from it.
            if ($urlPath -eq "/api/head/z-log") {
                Update-BoardReports
                Send-Json (Get-ZLog)
                continue
            }

            # 3. API: Arm / Disarm
            if ($urlPath -eq "/api/arm") {
                $on = $request.QueryString["on"] -eq "1"
                if (-not $on) {
                    Enter-SafeState "Operator disarmed" "operator_disarm"
                    Sync-Hardware-State
                    Send-Json $machineState
                    continue
                }
                # Head, feeders and conveyor do not depend on the ZMC, so arming authorises them.
                # With the ZMC down and gantry.zmc_lost_stops true (the default), the sync below stops
                # and disarms the machine, and the arm does not take (the ARM-stop decision, card of
                # 2026-10-19 13:51, time zone not recorded). With the flag false the machine stays
                # armed and the reply says the gantry is not live.
                Invoke-Arm
                Sync-Hardware-State
                # An arm that did not take says why, as a refusal the page shows - until 2026-10-18
                # the reason went only into a field the page never displayed, and the operator saw
                # a button that stayed DISARMED with nothing to go on.
                if (-not $machineState.armed) { Send-Refusal ("Arm did not take. " + $machineState.last); continue }
                if (-not $machineState.gantry_enabled) { Send-Refusal ("Armed, but the gantry is not live. " + $script:armGantryMsg); continue }
                Send-Json $machineState
                continue
            }

            # 4. API: Jog (WITH 2 CM BOUNDARY SAFETY ENFORCEMENT)
            if ($urlPath -eq "/api/jog") {
                $axis = "$($request.QueryString["axis"])".ToLower()
                $mm = [double]($request.QueryString["mm"])
                if ($axis -ne "x" -and $axis -ne "y") { Send-Refusal "Unknown axis '$axis'"; continue }
                if (-not (Test-GantryReady)) { continue }
                # Production-cycle plan step 12, review of 2026-10-21: a jog is a motion, so it is refused after an off-target move
                # until the datum is set again (Get-GantryOffTargetRefusal). Jog's own MOVE is not otherwise changed here.
                $offRefusal = Get-GantryOffTargetRefusal
                if ($null -ne $offRefusal) { Send-Refusal $offRefusal.text $offRefusal.code; continue }
                $why = Get-NozzleTravelProblem $mm
                if ($why) { Send-Refusal $why; continue }
                Sync-Hardware-State

                $currentX = [double]$machineState.x
                $currentY = [double]$machineState.y
            
                $targetX = if ($axis -eq "x") { $currentX + $mm } else { $currentX }
                $targetY = if ($axis -eq "y") { $currentY + $mm } else { $currentY }
            
                # Check 2 cm Safety Limits!
                $violates = $false
                $errorMsg = ""
            
                # Soft limits, relative to the datum set this session (not to a homed position).
                # The same bounds as /api/moveto, so a jog cannot reach what an absolute move refuses.
                if ($axis -eq "x") {
                    if ($targetX -lt $cal.x_min_safe_mm) {
                        $violates = $true
                        $errorMsg = "X- soft limit (" + $cal.x_min_safe_mm + " mm from datum)"
                    } elseif ($targetX -gt $cal.x_max_safe_mm) {
                        $violates = $true
                        $errorMsg = "X+ soft limit (" + $cal.x_max_safe_mm + " mm from datum)"
                    }
                } elseif ($axis -eq "y") {
                    if ($targetY -lt $cal.y_min_safe_mm) {
                        $violates = $true
                        $errorMsg = "Y- soft limit (" + $cal.y_min_safe_mm + " mm from datum)"
                    } elseif ($targetY -gt $cal.y_max_safe_mm) {
                        $violates = $true
                        $errorMsg = "Y+ soft limit (" + $cal.y_max_safe_mm + " mm from datum)"
                    }
                }

                # Outside the safe area (just after the corner reference) a jog that brings the axis
                # back towards the safe area is allowed; one that goes further out never is.
                if ($violates) {
                    $inward = $false
                    if ($axis -eq "x") {
                        $inward = ($currentX -gt $cal.x_max_safe_mm -and $targetX -lt $currentX) -or ($currentX -lt $cal.x_min_safe_mm -and $targetX -gt $currentX)
                    } else {
                        $inward = ($currentY -gt $cal.y_max_safe_mm -and $targetY -lt $currentY) -or ($currentY -lt $cal.y_min_safe_mm -and $targetY -gt $currentY)
                    }
                    if (-not $inward) { Send-Refusal $errorMsg; continue }
                }

                # Execute Real Motion on ZMC
                # Plan step 13: the jog's length is counted against the travel allowance since a nozzle went below clear (before the MOVE).
                Add-GantryTravelSinceClear $mm
                if ($true) {
                    if ($axis -eq "x") {
                        $pulses = $cal.x_sign * [int][Math]::Round($mm * $cal.pulses_per_mm_x)
                        Set-GantryProfile 0
                        Zmc-Exec "MOVE($pulses)"
                    } elseif ($axis -eq "y") {
                        $pulses = [int][Math]::Round($mm * $cal.pulses_per_mm_y)
                        Set-GantryProfile 1
                        Zmc-Exec "MOVE($pulses)"
                    }
                    $machineState.last = "Moving $axis by $mm mm (target: X=$targetX mm, Y=$targetY mm)"
                    # P1 fix round: the operator moved the gantry by hand, so the place the last commanded move ended is no longer where the
                    # counter is (the reference check, Invoke-FrameCheck, reads this).
                    $script:gantryLastGoto = $null
                }
            
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # 5. API: MoveTo Absolute (Clamped to Safe Boundaries)
            if ($urlPath -eq "/api/moveto") {
                $reqX = [double]($request.QueryString["x"])
                $reqY = [double]($request.QueryString["y"])
                # Production-cycle plan step 12: the checks (ARM, the STOP gate, the gantry's, not-a-number, the soft
                # limits, the nozzle travel check) and the two MOVEs are Start-GantryMoveTo's, with its texts. A
                # refused MOVE is refused here and no target is recorded. The arrival is read back by the tick.
                # Sync-Hardware-State runs before the checks, as at HEAD (review of 2026-10-21): a refusal is answered
                # from the state the controller reported, and the lost-ZMC stop that a sync runs is run by this request.
                if (-not (Test-GantryReady)) { continue }
                Sync-Hardware-State
                $refusal = Start-GantryMoveTo $reqX $reqY 0
                if ($null -ne $refusal) { Send-Refusal $refusal.text $refusal.code; continue }
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # Park (the vendor's reset end position). X first, then Y, each waited for.
            if ($urlPath -eq "/api/park") {
                if (-not (Test-GantryReady)) { continue }
                # A park is a motion: refused after an off-target move until the datum is set again (review of 2026-10-21).
                $offRefusal = Get-GantryOffTargetRefusal
                if ($null -ne $offRefusal) { Send-Refusal $offRefusal.text $offRefusal.code; continue }
                Sync-Hardware-State
                $dx = $gantryCfg.park_x_mm - [double]$machineState.x
                $dy = $gantryCfg.park_y_mm - [double]$machineState.y
                $parkLen = Get-GantryMoveLengthMm $dx $dy
                $why = Get-NozzleTravelProblem $parkLen
                if ($why) { Send-Refusal $why; continue }
                # Plan step 13: the same length the check above used is counted against the travel allowance (before the first MOVE).
                Add-GantryTravelSinceClear $parkLen
                # Each axis is waited for with STOP served (Wait-GantryServingStop, production-cycle
                # plan step 6). A STOP ends this request with the stop's state, and no later axis
                # moves; a timeout enters the safe state with its own cause, as before. A STOP's answer follows
                # the stop core's 300 ms WDOG wait (Disable-Drives); its board frames and RAPIDSTOP(2) do not wait.
                # ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs
                # a person, and it is the only stop known to reach all three controllers; there is no
                # external device monitoring (EDM) and no guard interlock; no controller or drive
                # enforces a travel limit (the soft limits live only in this host); racking (Y1 against
                # Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
                # and no software stop is proven to reach the head board's Z lifts (106r is unproven).
                if ([Math]::Abs($dx) -gt 0.01) {
                    Set-GantryProfile 0 200
                    Zmc-Exec ("MOVE(" + ($cal.x_sign * [int][Math]::Round($dx * $cal.pulses_per_mm_x)) + ")") | Out-Null
                    # STOP is served during this wait; its answer follows the 300 ms WDOG wait (see above).
                    $parkErr = Wait-GantryServingStop 30000 "parking" "park X"
                    if ($parkErr) {
                        if ($script:idleWaitOutcome -eq "stopped") { Send-Json $machineState; continue }
                        Enter-SafeState "Park: X did not arrive within 30 s" "move_timeout"; Send-Json $machineState; continue
                    }
                }
                if ([Math]::Abs($dy) -gt 0.01) {
                    # A STOP that has arrived since the X wait ended is served before Y moves (production-cycle plan step 7).
                    if (Test-StopRequested) { Send-Json $machineState; continue }
                    Set-GantryProfile 1 120
                    Zmc-Exec ("MOVE(" + [int][Math]::Round($dy * $cal.pulses_per_mm_y) + ")") | Out-Null
                    # STOP is served during this wait; its answer follows the 300 ms WDOG wait (see above).
                    $parkErr = Wait-GantryServingStop 30000 "parking" "park Y"
                    if ($parkErr) {
                        if ($script:idleWaitOutcome -eq "stopped") { Send-Json $machineState; continue }
                        Enter-SafeState "Park: Y did not arrive within 30 s" "move_timeout"; Send-Json $machineState; continue
                    }
                }
                Sync-Hardware-State
                $machineState.last = "Parked at X=" + $gantryCfg.park_x_mm + " Y=" + $gantryCfg.park_y_mm + " mm"
                Send-Json $machineState
                continue
            }

            # The gantry motion profile: a level (1-5, $motionLevels) or explicit figures, and the
            # head's Z speed factor. Stored only; the next move takes it (Set-GantryProfile runs
            # before every MOVE), so a move already running keeps its own speed. The Z factor goes
            # to the head board at the next head reset.
            if ($urlPath -eq "/api/motion/profile") {
                if ($machineState.homing_active) { Send-Refusal "Busy: homing in progress"; continue }
                $q = $request.QueryString
                $new = @{}
                foreach ($k in 'x_speed', 'x_accel', 'x_decel', 'y_speed', 'y_accel', 'y_decel', 'sramp_ms') { $new[$k] = $motionCfg[$k] }
                $lvl = [int]$motionCfg.level
                if ($q["level"]) {
                    $lvl = [int]$q["level"]
                    $preset = $motionLevels | Where-Object { $_.level -eq $lvl } | Select-Object -First 1
                    if (-not $preset) { Send-Refusal ("Unknown speed level $lvl (1.." + $motionLevels.Count + ")"); continue }
                    foreach ($k in @($new.Keys)) { $new[$k] = [double]$preset[$k] }
                }
                foreach ($k in @($new.Keys)) { if ($q[$k]) { $new[$k] = [double]$q[$k]; if (-not $q["level"]) { $lvl = 0 } } }
                $bad = @()
                $vMaxX = $motionLimits.max_pps / $cal.pulses_per_mm_x
                $vMaxY = $motionLimits.max_pps / $cal.pulses_per_mm_y
                if ($new.x_speed -lt $motionLimits.min_speed -or $new.x_speed -gt $vMaxX) { $bad += ("X speed " + $new.x_speed + " mm/s (allowed " + $motionLimits.min_speed + ".." + [Math]::Round($vMaxX) + ")") }
                if ($new.y_speed -lt $motionLimits.min_speed -or $new.y_speed -gt $vMaxY) { $bad += ("Y speed " + $new.y_speed + " mm/s (allowed " + $motionLimits.min_speed + ".." + [Math]::Round($vMaxY) + ")") }
                foreach ($k in 'x_accel', 'x_decel', 'y_accel', 'y_decel') {
                    if ($new[$k] -lt $motionLimits.min_accel -or $new[$k] -gt $motionLimits.max_accel) { $bad += ("$k " + $new[$k] + " mm/s2 (allowed " + $motionLimits.min_accel + ".." + $motionLimits.max_accel + ")") }
                }
                if ($new.sramp_ms -lt 0 -or $new.sramp_ms -gt 250) { $bad += ("S-curve " + $new.sramp_ms + " ms (allowed 0..250)") }
                $zf = $motionCfg.z_factor
                if ($q["z_factor"]) {
                    $zf = [double]$q["z_factor"]
                    if (-not ($motionLimits.z_factors -contains $zf)) { $bad += ("Z speed factor $zf (allowed " + ($motionLimits.z_factors -join ", ") + ")") }
                }
                if ($bad.Count) { Send-Refusal ("Speed setting refused: " + ($bad -join "; ")); continue }
                foreach ($k in @($new.Keys)) { $motionCfg[$k] = $new[$k] }
                $motionCfg.level = $lvl
                $zChanged = ($zf -ne $motionCfg.z_factor)
                $motionCfg.z_factor = $zf
                $motionCfg.set_by_operator = $true
                $machineState.last = ("Speed " + $(if ($lvl) { "level $lvl" } else { "custom" }) + ": X " + $new.x_speed + " mm/s, " + $new.x_accel + " mm/s2; Y " + $new.y_speed + " mm/s, " + $new.y_accel + " mm/s2; S-curve " + $new.sramp_ms + " ms. Takes effect on the next move." + $(if ($zChanged) { " Z speed x$zf from the next head reset (Reset)." } else { "" }))
                # Recorded once applied: the new values (the old ones are in the journal's snapshot
                # of machine-state.json, section motion).
                Write-Journal "config.changed" $machineState.last @{ what = "motion_profile"; section = "motion"; level = $lvl; x_speed = $new.x_speed; x_accel = $new.x_accel; x_decel = $new.x_decel; y_speed = $new.y_speed; y_accel = $new.y_accel; y_decel = $new.y_decel; sramp_ms = $new.sramp_ms; z_factor = $zf }
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # Top-camera scale: px shift of the mark per +1 mm X and per +1 mm Y.
            if ($urlPath -eq "/api/topcam/cal" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                try { $b = $reader.ReadToEnd() | ConvertFrom-Json } catch { Send-Refusal "Bad calibration data"; continue }
                $det = [double]$b.xx * [double]$b.yy - [double]$b.yx * [double]$b.xy
                if ([Math]::Abs($det) -lt 1.0) { Send-Refusal "Camera calibration rejected: X and Y shifts are parallel or too small"; continue }
                $pre = $(if ($request.QueryString["cam"] -eq "bottom") { "bcam_" } else { "cam_" })
                $gantryCfg[$pre + "xx"] = [double]$b.xx; $gantryCfg[$pre + "xy"] = [double]$b.xy
                $gantryCfg[$pre + "yx"] = [double]$b.yx; $gantryCfg[$pre + "yy"] = [double]$b.yy
                $machineState.last = ($(if ($pre -eq "bcam_") { "Bottom" } else { "Top" }) + " camera calibrated: 1 mm X = (" + $b.xx + ", " + $b.xy + ") px, 1 mm Y = (" + $b.yx + ", " + $b.yy + ") px")
                Write-Journal "config.changed" $machineState.last @{ what = "camera_scale"; section = "gantry"; camera = $(if ($pre -eq "bcam_") { "bottom" } else { "top" }); ($pre + "xx") = $gantryCfg[$pre + "xx"]; ($pre + "xy") = $gantryCfg[$pre + "xy"]; ($pre + "yx") = $gantryCfg[$pre + "yx"]; ($pre + "yy") = $gantryCfg[$pre + "yy"] }
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # The camera is centred on the reference mark now: remember where that is.
            if ($urlPath -eq "/api/refmark/set-here") {
                if (-not $machineState.datum_set) { Send-Refusal "No datum set in this session"; continue }
                Sync-Hardware-State
                $gantryCfg.mark_x_mm = [double]$machineState.x
                $gantryCfg.mark_y_mm = [double]$machineState.y
                $machineState.last = "Reference mark taught at X=" + $gantryCfg.mark_x_mm + " Y=" + $gantryCfg.mark_y_mm + " mm"
                Write-Journal "config.changed" $machineState.last @{ what = "reference_mark"; section = "gantry"; mark_x_mm = $gantryCfg.mark_x_mm; mark_y_mm = $gantryCfg.mark_y_mm; datum_id = $machineState.datum_id }
                Send-Json $machineState
                continue
            }

            # The camera is centred on the reference mark now: correct the datum so that this
            # position reads as the taught mark position. Reports the correction.
            if ($urlPath -eq "/api/datum/from-mark") {
                if ($null -eq $gantryCfg.mark_x_mm) { Send-Refusal "Reference mark not taught yet"; continue }
                if (-not (Test-GantryReady)) { continue }
                Sync-Hardware-State
                $ex = [Math]::Round([double]$machineState.x - $gantryCfg.mark_x_mm, 3)
                $ey = [Math]::Round([double]$machineState.y - $gantryCfg.mark_y_mm, 3)
                # "mark", not the default "corner_manual": with that default every move after a
                # refinement was refused as a hand-pushed datum once sensor homing was on.
                Set-Datum $gantryCfg.mark_x_mm $gantryCfg.mark_y_mm "mark"
                Sync-Hardware-State
                $machineState.last = "Datum refined on the reference mark (correction X $ex mm, Y $ey mm)"
                Send-Json $machineState
                continue
            }

            # The current position becomes the park position (kept in machine-state.json).
            if ($urlPath -eq "/api/park/set-here") {
                if (-not $machineState.datum_set) { Send-Refusal "No datum set in this session"; continue }
                Sync-Hardware-State
                $gantryCfg.park_x_mm = [double]$machineState.x
                $gantryCfg.park_y_mm = [double]$machineState.y
                $machineState.last = "Park position set to X=" + $gantryCfg.park_x_mm + " Y=" + $gantryCfg.park_y_mm + " mm"
                Write-Journal "config.changed" $machineState.last @{ what = "park_position"; section = "gantry"; park_x_mm = $gantryCfg.park_x_mm; park_y_mm = $gantryCfg.park_y_mm; datum_id = $machineState.datum_id }
                Send-Json $machineState
                continue
            }

            # 6. API: Stop
            if ($urlPath -eq "/api/stop") {
                # A stop is never refused, whatever the arm state. The same stop is served during a
                # homing cycle by Test-StopRequested.
                Invoke-SoftwareStop
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # 7. API: Home / Set Datum
            if ($urlPath -eq "/api/home" -or $urlPath -eq "/api/set-datum") {
                # Removed 2026-10-16: "here = X0 Y0" taken at the rear-right corner (the only physical
                # reference this machine has) made the next park move drive the gantry INTO the
                # right end stop. The corner reference (/api/set-datum-corner) is the only datum.
                Send-Refusal "Plain datum removed: push the gantry to the rear-right corner and use the corner reference"
                continue
                # ⚠ NOT a homing cycle: no limit or home switch is read. This zeroes the counters
                # wherever the gantry stands, and every soft limit is measured from here. Only valid
                # if the operator has put the gantry at the left-rear reference by hand/jog.
                # Done disarmed, so the Y2 link is not in place while the counters change.
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                if (-not (Test-AxesIdle)) { Send-Refusal "Axes still moving"; continue }
                Set-Datum 0 0
                $machineState.last = "Datum set at the current position (manual datum, not a homing cycle)"
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # Read every general input the controller has, live. Read-only: it sends no motion
            # command, needs no arm, and energises nothing.
            #
            # This is how the home switches get their input numbers WITHOUT reading a pin table:
            # wire a sensor, open this, put a flag in its slot and watch which input changes. It
            # answers the input number and the sensor's polarity in one go, and it is the only
            # check of a new sensor that carries no risk at all.
            #
            # IN0..IN23 on three 10-pin blocks (ZMC304X/306X hardware manual V1.3 §2.2.4), plus
            # the one general input on each axis connector (IN24.., pin 2, "suggested: drive
            # alarm"). ⚠ IN0 and IN1 are also the hardware position latch (锁存 A/B), which is
            # why the two HOME switches are wired there (§17.8f) - a latch is a better datum than
            # a creep, and nothing else on this machine needs an on-the-fly position capture.
            if ($urlPath -eq "/api/io/inputs") {
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                $last = [int]($request.QueryString["last"])
                if ($last -le 0 -or $last -gt 31) { $last = 23 }
                $vals = @{}
                for ($n = 0; $n -le $last; $n++) {
                    $v = Read-ZmcInputAsRaw $n
                    # Physical level: -1 for on and 0 for off (invert undone in software when
                    # end-stop invert is ON). Anything else means the input does not exist.
                    if ("$v" -match '^-?\d+$') { $vals["in_$n"] = [int]$v } else { $vals["in_$n"] = $null }
                }
                $obj = @{}
                foreach ($k in $machineState.Keys) { $obj[$k] = $machineState[$k] }
                $obj.inputs = $vals
                $obj.last = "Read inputs 0..$last from the controller (read-only, nothing was moved or energised)"
                Send-Json $obj
                continue
            }

            # Prove a home sensor actually reaches the input it is supposed to, by WATCHING THE
            # INPUT CHANGE. Read-only: it sends no motion command, needs no arm, energises nothing.
            #
            # ⚠⚠ Why this exists rather than a checkbox. Everything downstream is an unbounded
            # move: no controller and no drive on this machine enforces a travel limit, so if
            # `homing.x_datum_in` names the wrong input the search runs to the end stop and the
            # only thing that stops it is the software bound in Invoke-GantryHome, in the same
            # host that would be at fault. A number somebody typed is not evidence. A number the
            # controller was seen to change, while the operator put a flag in that sensor's slot,
            # is. It also records the sensor's POLARITY - the level the input reads while the
            # sensor is blocked - which the search needs, because the ZMC takes an origin input as
            # active when OFF and this sensor goes ON when blocked.
            #
            #   phase=baseline  -> samples every input and remembers it (sensor clear)
            #   phase=watch     -> samples again and compares, without forgetting the baseline,
            #                      so the page can poll it while the operator blocks the sensor:
            #                      "waiting" until something changes. Confirmation is granted ONLY
            #                      if EXACTLY ONE input changed and it is the one named for that
            #                      axis. Two inputs changing means something else moved too and is
            #                      refused; the wrong input changing names what it actually found,
            #                      which is the answer the operator needs.
            #   phase=trigger   -> the same comparison, once (the older two-button form).
            #   phase=released  -> whether the confirmed sensor reads clear again, so the page can
            #                      wait for the operator's hand before checking the next sensor.
            #
            # When both axes are confirmed the server sets homing.method = "switch" itself. That
            # is the owner's 2026-10-17 point: the manual confirmations were a workaround for not
            # knowing the sensors existed, and they retire once the sensors are proven.
            if ($urlPath -eq "/api/io/datum-check") {
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                $axis = $request.QueryString["axis"]
                if ($axis -ne "x" -and $axis -ne "y") { Send-Refusal "axis must be x or y"; continue }
                $phase = $request.QueryString["phase"]
                $want = if ($axis -eq "x") { $homingCfg.x_datum_in } else { $homingCfg.y1_datum_in }
                if ($null -eq $want) { Send-Refusal "No ZMC input is named for the $axis home sensor yet"; continue }
                $levelKey = if ($axis -eq "x") { "x_home_active_level" } else { "y1_home_active_level" }
                $reply = @{}
                foreach ($k in $machineState.Keys) { $reply[$k] = $machineState[$k] }

                # Physical levels only, without changing INVERT_IN, so hardware end stops stay armed.
                # Read-ZmcInputAsRaw undoes invert in software when it is ON.

                if ($phase -eq "released") {
                    $v = Read-ZmcInputAsRaw $want
                    $lvl = $homingCfg[$levelKey]
                    $reply.check_state = $(if ($v -match '^-?\d+$' -and $null -ne $lvl -and [int]$v -ne [int]$lvl) { "released" } else { "held" })
                    Send-Json $reply
                    continue
                }

                $now = @{}
                for ($n = 0; $n -le 23; $n++) {
                    $v = Read-ZmcInputAsRaw $n
                    if ("$v" -match '^-?\d+$') { $now["$n"] = [int]$v }
                }
                if ($phase -eq "baseline") {
                    $script:datumCheckBase = @{ axis = $axis; inputs = $now }
                    $machineState.last = "Sensor check: inputs recorded with the $axis sensor clear. Now hold a finger or a piece of paper in that sensor's slot."
                    $reply.last = $machineState.last
                    $reply.check_state = "baseline"
                    Send-Json $reply
                    continue
                }
                if ($phase -ne "trigger" -and $phase -ne "watch") { Send-Refusal "phase must be baseline, watch, trigger or released"; continue }
                if ($null -eq $script:datumCheckBase -or $script:datumCheckBase.axis -ne $axis) {
                    Send-Refusal "Run step 1 for this axis first: the check compares against a reading taken with the sensor clear"
                    continue
                }
                $changed = @()
                foreach ($k in $now.Keys) {
                    if ($script:datumCheckBase.inputs.ContainsKey($k) -and $script:datumCheckBase.inputs[$k] -ne $now[$k]) {
                        $changed += [int]$k
                    }
                }
                if ($changed.Count -eq 0 -and $phase -eq "watch") {
                    $reply.check_state = "waiting"
                    Send-Json $reply
                    continue
                }
                $script:datumCheckBase = $null
                if ($changed.Count -eq 0) {
                    Send-Refusal "No input changed. Either the sensor is not reaching the controller, or the flag did not break its beam. Nothing was confirmed."
                    continue
                }
                if ($changed.Count -gt 1) {
                    Send-Refusal ("More than one input changed (" + ($changed -join ", ") + "). Something else moved at the same time, so this proves nothing and nothing was confirmed.")
                    continue
                }
                if ($changed[0] -ne $want) {
                    # Exactly one input changed, so this is where the sensor is. Adopt that number,
                    # but do NOT confirm it: the check has to be run again against the new number.
                    # Never an input that already has a job: one job per input, and a home input is
                    # never also a limit (HARDWARE-FINDINGS.md §17.8d).
                    $other = $(if ($axis -eq "x") { $homingCfg.y1_datum_in } else { $homingCfg.x_datum_in })
                    if ($changed[0] -eq $other -or $changed[0] -eq $homingCfg.x_limit_in -or $changed[0] -eq $homingCfg.y_limit_in) {
                        Send-Refusal ("Input " + $changed[0] + " changed, not " + $want + ", and input " + $changed[0] + " already belongs to another sensor (the other home sensor or a travel limit). Nothing was changed or confirmed - check which sensor was blocked, and the wiring.")
                        continue
                    }
                    $key = $(if ($axis -eq "x") { "x_datum_in" } else { "y1_datum_in" })
                    $homingCfg[$key] = [int]$changed[0]
                    # A configuration change, though it is answered as a refusal: recorded as both.
                    Write-Journal "config.changed" ("The $axis home sensor's input changed from " + $want + " to " + $changed[0] + ", not yet confirmed.") @{ what = "home_input"; section = "homing"; axis = $axis; ($key) = [int]$changed[0]; asked = $want; confirmed = $false }
                    Send-Refusal ("The $axis home sensor is on input " + $changed[0] + ", not " + $want + ". The number has been changed to " + $changed[0] + " - run the sensor check once more to confirm it.")
                    continue
                }
                if ($axis -eq "x") { $homingCfg.x_input_confirmed = $true } else { $homingCfg.y1_input_confirmed = $true }
                $homingCfg[$levelKey] = $now["$want"]
                $msg = "Confirmed: the $axis home sensor changes input $want on this machine, and reads " + $(if ($now["$want"] -eq -1) { "ON" } else { "OFF" }) + " while blocked."
                if ($homingCfg.x_input_confirmed -and $homingCfg.y1_input_confirmed -and $homingCfg.method -ne "switch") {
                    $homingCfg.method = "switch"
                    $msg += " Both sensors are now proven, so homing is switched on and the hand-pushed corner reference is no longer how this machine finds itself. ⚠ The first homing cycle is still an unbounded move - run it with a hand on the E-stop."
                }
                $machineState.last = $msg
                Write-Journal "config.changed" $msg @{ what = "home_input_confirmed"; section = "homing"; axis = $axis; input = $want; ($(if ($axis -eq "x") { "x_input_confirmed" } else { "y1_input_confirmed" })) = $true; ($levelKey) = $homingCfg[$levelKey]; method = [string]$homingCfg.method }
                Sync-Hardware-State
                $reply = @{}
                foreach ($k in $machineState.Keys) { $reply[$k] = $machineState[$k] }
                $reply.check_state = "confirmed"
                Send-Json $reply
                continue
            }

            # The one button to press after a power-on, which is what the owner asked for on
            # 2026-10-17: *"every time the machine is switched off and on, press reset once first,
            # then start the work."*
            #
            # It is a real homing cycle when one is available, and it REFUSES rather than falling
            # back to anything else. A silent fallback to the hand-pushed corner is how an
            # operator comes to believe the machine homed itself when it did not.
            #
            # ⚠⚠ This is NOT run automatically at boot, deliberately. A homing search on this
            # machine is an unbounded move with no controller- or drive-enforced travel limit, and
            # starting one while nobody is standing at the machine is the one thing that must not
            # happen. A person presses once; the software makes that press REQUIRED and SUFFICIENT.
            if ($urlPath -eq "/api/datum/reset") {
                if (-not (Test-SwitchHomeAvailable)) {
                    Send-Refusal ("Reset cannot home this machine yet: " + ((Get-HomingBlockers) -join " "))
                    continue
                }
                # Plan step 8: Reset raises every nozzle with the head reset before the gantry sweeps, and that
                # reset hears z1..zN and P only through the listener on UDP 6666. While another program holds the
                # port (or the listener holds it and has stopped reading it), refuse here, before the arm, so
                # nothing is enabled and nothing moves. The homing route checks again before the datum is cleared,
                # and the head reset once more before its first frame: the listener can lose the port between any
                # two of them, and a refusal after this request armed the machine says so (board_reports_unbound_armed).
                # ⚠ Not a safety function: the standing residuals are unchanged (a single-channel E-stop that needs
                # a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking
                # undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift unproven).
                $resetArmedHere = $false
                $rx = Get-BoardRxRefusalParts
                if ($null -ne $rx) {
                    Send-Refusal ("Reset stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because " + $rx.state + ". Nothing was enabled and nothing was sent. " + $rx.advice + " Then press Reset again.") "board_reports_unbound"
                    continue
                }
                # One button (owner, 2026-10-18): Reset arms the machine itself when the gantry is
                # not live, exactly as the ARM button would. The page asks once before it does.
                if (-not $machineState.armed -or -not $machineState.gantry_enabled) {
                    $resetArmedHere = $true
                    Invoke-Arm
                    Sync-Hardware-State
                    if (-not $machineState.gantry_enabled) {
                        # Either the arm could not enable it, or the first check after it took it down.
                        $whyNot = $(if ($script:armGantryMsg -like "Gantry NOT*") { $script:armGantryMsg } else { $machineState.last })
                        Send-Refusal ("Reset armed the machine but the gantry is not live. " + $whyNot)
                        continue
                    }
                }
                $urlPath = "/api/datum/home"
            }

            # A real homing cycle, which is what the owner described on 2026-10-18 - wherever the
            # gantry is: *"first it goes and finds the rear sensors, goes slower, then comes
            # forward and stops on home."* In order:
            #   1. every nozzle up (the vendor's head reset, 101w; never 102w): the search sweeps the
            #      gantry across the work area and a nozzle left down would hit what is there;
            #   2. X to its sensor at the right end and 3. Y to its sensor at the rear, with Y2
            #      following Y1: both fast and at the same time, then each creeping off its sensor
            #      in turn (Invoke-GantryHome);
            #   4. that corner is named in the frame this server has always used;
            #   5. X and Y move out to the factory stop position together and stop.
            # STOP from the page is served throughout (Test-StopRequested).
            #
            # Y2 stays linked to Y1 throughout, so the Y search moves both sides together. That
            # homes the gantry; it does NOT square it. Squaring needs a second switch on Y2 and
            # the link dropped, and nothing here does that - racking stays undetected.
            if ($urlPath -eq "/api/datum/home") {
                $why = @(Get-HomingBlockers)
                if ($why.Count -gt 0) { Send-Refusal ("Homing is not available: " + ($why -join " ")); continue }
                if (-not (Test-Armed)) { continue }
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                if (-not $machineState.gantry_enabled) { Send-Refusal "Gantry drives are not enabled (see the message shown when arming)"; continue }
                if (-not (Test-AxesIdle)) { Send-Refusal "Axes still moving - wait for the previous move to finish"; continue }
                if (-not $machineState.y2_locked) { Send-Refusal "Y2 is not linked to Y1: homing Y would move one side of the gantry alone"; continue }

                # Where the cycle will end, checked before anything moves.
                $homeX = Get-HomedCoordinate "x"
                $homeY = Get-HomedCoordinate "y"
                $stopX = $homeX - $homingCfg.x_home_dir * $homingCfg.x_stop_from_home_mm
                $stopY = $homeY - $homingCfg.y_home_dir * $homingCfg.y_stop_from_home_mm
                if ($stopX -lt $cal.x_min_safe_mm -or $stopX -gt $cal.x_max_safe_mm -or $stopY -lt $cal.y_min_safe_mm -or $stopY -gt $cal.y_max_safe_mm) {
                    Send-Refusal ("The stop position after homing (X " + [Math]::Round($stopX, 2) + ", Y " + [Math]::Round($stopY, 2) + " mm) is outside the soft limits. Check homing.x_stop_from_home_mm / y_stop_from_home_mm.")
                    continue
                }

                # Plan step 8: the head reset below must hear z1..zN and P on UDP 6666. While the listener does not
                # hold that port it would refuse before sending 101w, and the sweep that follows would cross the
                # work area with every nozzle where it was. So refuse here, before the datum is cleared and before
                # any frame or motion. (Until this step a head reset that could not open the port went on to the
                # sweep with no 101w sent.) When /api/datum/reset armed the machine in this request
                # ($resetArmedHere), the port was heard at its own check and lost since: the drives are enabled
                # by then, so the refusal says the machine was armed and stays armed (board_reports_unbound_armed)
                # rather than that nothing was enabled.
                # ⚠ Not a safety function: the standing residuals are unchanged (a single-channel E-stop that needs
                # a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking
                # undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift unproven).
                $rx = Get-BoardRxRefusalParts
                if ($null -ne $rx) {
                    if ($resetArmedHere) {
                        Send-Refusal ("Reset armed the machine, then stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because " + $rx.state + ". The machine stays armed with the gantry drives enabled; press Disarm if it is not to stay so. " + $rx.advice + " Then press Reset again.") "board_reports_unbound_armed"
                    } else {
                        Send-Refusal ("Reset stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because " + $rx.state + ". Nothing was sent. " + $rx.advice + " Then press Reset again.") "board_reports_unbound"
                    }
                    continue
                }

                # The datum is false from the first pulse of the search until the cycle completes.
                $resetWatch = [System.Diagnostics.Stopwatch]::StartNew()
                $machineState.datum_set = $false
                $machineState.homing_active = $true

                # 1. Nozzles up: the vendor's head reset (parameters + 101w, Invoke-HeadInit), which
                #    homes each nozzle on its own sensor and reports zN, then P. ⚠⚠ Never 102w: it
                #    hangs this head board until a power cycle (headwatch log, 2026-10-18 01:09:53).
                #    A head board that does not answer, or a nozzle that does not report home, does
                #    not stop the gantry sweep: the result names it and says to look, as before.
                $machineState.last = "Homing: head reset (parameters + 101w) - raising every nozzle to its home sensor..."
                $hi = Invoke-HeadInit 30
                if ($hi.msg -like "Stopped by the operator*") { Enter-SafeState $hi.msg "head_reset_stopped"; $machineState.homing_active = $false; Write-JournalHeadReset $hi "homing"; Send-Refusal $hi.msg; continue }
                Write-JournalHeadReset $hi "homing"
                # The listener lost the port between the check above and the head reset, which then refused
                # before any frame: no 101w went out, so no nozzle was raised. Nothing has moved; the gantry
                # does not sweep. (The datum stays cleared: it is set again by a completed Reset.)
                if ($hi.code -eq "board_reports_unbound") {
                    $machineState.homing_active = $false
                    if ($resetArmedHere) {
                        Send-Refusal ("Reset armed the machine, then stopped before anything moved, and the nozzles were not raised. The machine stays armed with the gantry drives enabled; press Disarm if it is not to stay so. The gantry's datum was cleared; a completed Reset sets it again. " + $hi.msg) "board_reports_unbound_armed"
                    } else {
                        Send-Refusal ("Reset stopped before anything moved, and the nozzles were not raised. The gantry's datum was cleared; a completed Reset sets it again. " + $hi.msg) "board_reports_unbound"
                    }
                    continue
                }
                $machineState.home_head_problem = $(if (-not $hi.ok) { $hi.msg + " Check by eye that every nozzle is up." } elseif ($hi.missing.Count) { $hi.msg } else { "" })
                # ...except a nozzle this server itself sent down and nobody has seen come up: the
                # sweep would drag it across the work area. Raising it, or 'nozzles are at the top'
                # after a look, clears this.
                $why = Get-NozzleTravelProblem 1000
                if ($why) {
                    $machineState.homing_active = $false
                    Send-Refusal ("Reset stopped before the gantry moved. " + $why + ": the head reset did not see it come up. " + $hi.msg)
                    continue
                }

                # The counters are not touched before the search: each axis's travel is measured
                # from where it starts, and nothing is redefined until both sensors are found.

                # 2 and 3. X to its sensor at the right end and Y (both sides together) to its sensor
                #    at the rear, at the same time; then each creeps off its sensor in turn.
                if ((Zmc-Exec "?LINK_AXIS(2)") -ne "1") {
                    $err = "Y2 is no longer linked to Y1 - Y not homed."
                    Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue
                }
                $machineState.last = "Homing: X and Y to their sensors at the rear right..."
                $hg = Invoke-GantryHome @(
                    @{ name = "x"; axis = 0; input = [int]$homingCfg.x_datum_in; dir = (Get-HomeCtrlDir "x"); level = (Get-HomeActiveLevel "x"); maxMm = [Math]::Min($homingCfg.search_max_mm, $cal.x_total_stroke_mm + 20); ppm = $cal.pulses_per_mm_x },
                    @{ name = "y"; axis = 1; input = [int]$homingCfg.y1_datum_in; dir = (Get-HomeCtrlDir "y"); level = (Get-HomeActiveLevel "y"); maxMm = [Math]::Min($homingCfg.search_max_mm, $cal.y_total_stroke_mm + 20); ppm = $cal.pulses_per_mm_y }
                )
                if ($hg.err) { $err = $hg.err; Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue }
                $hx = $hg.x; $hy = $hg.y

                # 4. Both sensors found: each edge is the home corner on its axis. Name where the
                #    gantry stands now from those edges (Set-Datum writes the counters with the Y2
                #    link out of the way, the axes idle, so nothing moves).
                $d0 = Zmc-Exec "?DPOS(0)"; $d1 = Zmc-Exec "?DPOS(1)"
                if (-not ($d0 -match '^-?[\d.]+$' -and $d1 -match '^-?[\d.]+$')) {
                    $err = "Both sensors found, but the gantry position could not be read back - no datum set."
                    Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue
                }
                $xNow = $homeX + $cal.x_sign * ([double]$d0 - $hx.edge) / $cal.pulses_per_mm_x
                $yNow = $homeY + ([double]$d1 - $hy.edge) / $cal.pulses_per_mm_y
                Set-Datum $xNow $yNow "switch_home"
                if ((Zmc-Exec "?LINK_AXIS(2)") -ne "1") {
                    $err = "Homed, but Y2 did not link to Y1 again - not moving to the stop position."
                    Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue
                }

                # 5. Out to the factory stop position, X and Y together, waited for.
                # At the jog profile ($motionCfg): an ordinary move with a known endpoint inside the
                # stroke, not a search. Both ends of the line are inside the soft limits (checked
                # above), so every point between them is too.
                $machineState.last = "Homing: moving to the stop position..."
                Set-GantryProfile 0
                Zmc-Exec ("MOVE(" + ($cal.x_sign * [int][Math]::Round(($stopX - $xNow) * $cal.pulses_per_mm_x)) + ")") | Out-Null
                Set-GantryProfile 1
                Zmc-Exec ("MOVE(" + [int][Math]::Round(($stopY - $yNow) * $cal.pulses_per_mm_y) + ")") | Out-Null
                $err = Wait-IdleServingStop 30000 "the move to the stop position"
                if ($err) { Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue }

                $machineState.homing_active = $false
                Sync-Hardware-State
                $machineState.home_past_mm = @{ x = $hx.past_mm; y = $hy.past_mm }
                $machineState.home_seconds = [Math]::Round($resetWatch.ElapsedMilliseconds / 1000.0, 1)
                $machineState.home_ms_per_read = $hg.ms_per_read
                $machineState.last = ("Homed on the sensors and stopped at X " + [Math]::Round($stopX, 2) + ", Y " + [Math]::Round($stopY, 2) + " mm (home corner X " + [Math]::Round($homeX, 2) + ", Y " + [Math]::Round($homeY, 2) + ") in " + $machineState.home_seconds + " s. Past the sensor before stopping: X " + $hx.past_mm + " mm, Y " + $hy.past_mm + " mm; " + $hg.ms_per_read + " ms per sensor read during the search. The gantry is homed, NOT squared - Y1 and Y2 moved together and nothing compared them." + $(if ($machineState.home_head_problem) { " ⚠ " + $machineState.home_head_problem } else { " Every nozzle homed on its sensor." }))
                Write-Journal "homing.done" $machineState.last @{ seconds = $machineState.home_seconds; past_x_mm = $hx.past_mm; past_y_mm = $hy.past_mm; ms_per_read = $hg.ms_per_read; head_problem = [string]$machineState.home_head_problem; stop_x = $stopX; stop_y = $stopY } "gantry"
                Send-Json $machineState
                continue
            }

            # Recover the datum from the fixed reference mark, WITHOUT moving and WITHOUT knowing
            # where the gantry is. This is the one answer to "the controller does not know where
            # the gantry is after a power-on" that needs no new wiring.
            #
            # The top camera is on the gantry and the mark is fixed to the frame, so where the mark
            # falls in the picture says where the gantry is. The UI sends the mark's offset from the
            # image centre in pixels; cam_* turns that into millimetres (taught by /api/topcam/cal),
            # and mark_* is the point that offset is measured from (taught by /api/refmark/set-here).
            # If the mark is not in the picture this refuses - it never guesses and never searches.
            #
            # ⚠ It is only as good as the mark teaching, which was itself taken from the hand-pushed
            # corner reference. It carries that reference forward across a power cycle; it does not
            # replace a homing cycle, and it says nothing about Y1 against Y2.
            if ($urlPath -eq "/api/datum/recover-from-mark") {
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                if ($null -eq $gantryCfg.mark_x_mm) { Send-Refusal "Reference mark not taught yet: set the datum at the corner once, centre the camera on the mark and teach it"; continue }
                if ($null -eq $gantryCfg.cam_xx) { Send-Refusal "Top camera not calibrated: run the camera calibration once"; continue }
                if (-not (Test-AxesIdle)) { Send-Refusal "Axes still moving"; continue }
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                try { $b = $reader.ReadToEnd() | ConvertFrom-Json } catch { Send-Refusal "No mark detection sent"; continue }
                if ($null -eq $b.dx_px -or $null -eq $b.dy_px) { Send-Refusal "The mark was not found in the top camera"; continue }

                # Inverse of the calibration: the mark sits (dx, dy) px off centre, and a +1 mm move
                # in X shifts it by (cam_xx, cam_xy) px, in Y by (cam_yx, cam_yy) px. Solve for the
                # gantry's offset from the taught mark position.
                $det = $gantryCfg.cam_xx * $gantryCfg.cam_yy - $gantryCfg.cam_yx * $gantryCfg.cam_xy
                if ([Math]::Abs($det) -lt 1.0) { Send-Refusal "Top camera calibration is degenerate - calibrate again"; continue }
                $dx = [double]$b.dx_px; $dy = [double]$b.dy_px
                $offX = ($dx * $gantryCfg.cam_yy - $gantryCfg.cam_yx * $dy) / $det
                $offY = ($gantryCfg.cam_xx * $dy - $gantryCfg.cam_xy * $dx) / $det
                if ([Math]::Abs($offX) -gt $homingCfg.mark_recover_max_mm -or [Math]::Abs($offY) -gt $homingCfg.mark_recover_max_mm) {
                    Send-Refusal ("The mark implies an offset of X " + [Math]::Round($offX, 1) + " mm, Y " + [Math]::Round($offY, 1) + " mm, more than the " + $homingCfg.mark_recover_max_mm + " mm a mark inside the camera's field can be. Either the detection found something else or the camera calibration is wrong.")
                    continue
                }
                $newX = $gantryCfg.mark_x_mm + $offX
                $newY = $gantryCfg.mark_y_mm + $offY
                Set-Datum $newX $newY "mark"
                Sync-Hardware-State
                $machineState.last = ("Datum recovered from the reference mark with no motion: the gantry is at X " + [Math]::Round($newX, 3) + " mm, Y " + [Math]::Round($newY, 3) + " mm (" + [Math]::Round($offX, 3) + ", " + [Math]::Round($offY, 3) + " mm from the mark).")
                Send-Json $machineState
                continue
            }

            # Mechanical reference: the gantry pushed by hand to the rear-right end stops.
            # That point is X = full X stroke, Y = 0. Not a homing cycle - repeatable only as far
            # as the end stops are, and the stroke itself is unmeasured.
            if ($urlPath -eq "/api/set-datum-corner") {
                if (-not $controllerConnected) { Send-Refusal "ZMC not connected"; continue }
                if ($machineState.gantry_enabled) { Send-Refusal "Disarm first: the gantry is pushed into the corner by hand with the drives off"; continue }
                if (-not (Test-AxesIdle)) { Send-Refusal "Axes still moving"; continue }
                Set-Datum $cal.x_total_stroke_mm 0 "corner_manual"
                $machineState.last = ("Reference set: rear-right corner = X " + $cal.x_total_stroke_mm + " mm, Y 0 mm. First move: X- and Y+ by at least " + $cal.safety_margin_mm + " mm into the safe area.")
                Sync-Hardware-State
                Send-Json $machineState
                continue
            }

            # 8. API: Head Z-Lift (Nozzle 1..12)
            # One nozzle to an absolute depth below home (mm), through the same limits as a jog.
            if ($urlPath -eq "/api/head/z-to") {
                if (-not (Test-Armed)) { continue }
                if (-not (Test-HeadReachable)) { continue }
                $noz = [int]($request.QueryString["nozzle"])
                $q = "$($request.QueryString["mm"])"
                $mmTarget = $(if ($q -eq "pick") { $headCfg.pick_depth_mm } else { [double]$q })
                if ($null -eq $mmTarget) { Send-Refusal "No pick depth taught yet: jog a nozzle down onto a part in a feeder, then press 'save pick depth'"; continue }
                if (-not $machineState.z_homed) { Send-Refusal "Z position unknown - press Reset (or the head reset) first"; continue }
                # A nozzle the last head reset did not see home has no height to move from.
                if ($machineState.z_unhomed -and ($machineState.z_unhomed -contains $noz)) { Send-Refusal "Nozzle $noz did not reach its home sensor in the last head reset, so its height is unknown - only up moves until it homes"; continue }
                $steps = [int][Math]::Round($mmTarget * $headCfg.z_pulses_per_mm) - [int]$machineState.z_heights["z_$noz"]
                # Plan step 13: the Z gate with its code (Get-NozzleZMoveRefusal: a STOP in both directions, then the Z-down gate for a
                # move down), so the page and the journal can key on it. Move-NozzleZ makes the same check for every other caller and
                # sends nothing either way.
                $zGate = Get-NozzleZMoveRefusal $steps
                if ($null -ne $zGate) { Send-Refusal $zGate.text $zGate.code; continue }
                $why = Move-NozzleZ $noz $steps
                if ($why) { Send-Refusal $why; continue }
                $machineState.last = "Head Z: nozzle $noz to " + [Math]::Round($mmTarget, 2) + " mm below home ($steps steps)"
                Send-Json $machineState
                continue
            }

            # The current height of one nozzle becomes the pick depth (kept in machine-state.json).
            if ($urlPath -eq "/api/head/pick-depth/set") {
                $noz = [int]($request.QueryString["nozzle"])
                if (-not $machineState.z_homed -or ($machineState.z_unhomed -and ($machineState.z_unhomed -contains $noz))) { Send-Refusal "Nozzle $noz has no known height - Reset first"; continue }
                $mm = [Math]::Round([int]$machineState.z_heights["z_$noz"] / $headCfg.z_pulses_per_mm, 2)
                if ($mm -le 0) { Send-Refusal "Nozzle $noz is at home (0 mm) - jog it down onto a part first"; continue }
                $headCfg.pick_depth_mm = $mm
                $machineState.last = "Pick depth saved: $mm mm below home (from nozzle $noz)"
                Write-Journal "config.changed" $machineState.last @{ what = "pick_depth"; section = "head"; pick_depth_mm = $mm; nozzle = $noz }
                Send-Json $machineState
                continue
            }

            if ($urlPath -eq "/api/head/z") {
                if (-not (Test-Armed)) { continue }
                if (-not (Test-HeadReachable)) { continue }
                $noz = [int]($request.QueryString["nozzle"])
                # Either mm (preferred) or raw steps. Positive = down.
                if ($request.QueryString["mm"]) {
                    $steps = [int][Math]::Round([double]($request.QueryString["mm"]) * $headCfg.z_pulses_per_mm)
                } else {
                    $steps = [int]($request.QueryString["steps"])
                }
                # Plan step 13: the Z gate with its code (Get-NozzleZMoveRefusal: a STOP in both directions, then the Z-down gate for a
                # move down). A Z UP is never refused by the gantry or feeder rules.
                $zGate = Get-NozzleZMoveRefusal $steps
                if ($null -ne $zGate) { Send-Refusal $zGate.text $zGate.code; continue }
                $why = Move-NozzleZ $noz $steps
                if ($why) { Send-Refusal $why; continue }
                $zmm = [Math]::Round([int]$machineState.z_heights["z_$noz"] / $headCfg.z_pulses_per_mm, 2)
                $machineState.last = "Head Z: nozzle $noz moved $steps steps -> " + $(if ($machineState.z_homed) { "$zmm mm below home" } else { "position unknown (not homed)" })
                Send-Json $machineState
                continue
            }

            # The operator has raised every nozzle to its top stop and says so: Z = 0 from here,
            # for every nozzle, including one the last head reset did not see reach its sensor.
            if ($urlPath -eq "/api/head/z-zero-here") {
                for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
                    $machineState.z_heights["z_$n"] = 0
                    # Plan step 13: the operator's word supersedes the hold an unsent move put on each nozzle (its busy window is kept).
                    Set-NozzleZBeliefSuperseded $n
                }
                $machineState.z_homed = $true
                $machineState.z_unhomed = @()
                $machineState.last = "Z zero set: all nozzles taken as at the top stop (operator)"
                # Ungated, and recorded: the operator's word that every nozzle is up.
                Write-Journal "head.z_zero_asserted" $machineState.last @{ nozzle_count = $headCfg.nozzle_count } "head"
                Send-Json $machineState
                continue
            }

            # Plan step 13 (2026-10-21): GET /api/head/z-timing?nozzle=N&mm=D. One stroke down to D mm and one back up to the height
            # the nozzle had. Every head report that arrives within each stroke's window (at least window_ms, and its predicted time
            # plus margin_ms when that is longer) is timed from its command, and the answer says whether the size of the first
            # z,<pulses>,s equals the commanded size (its sign is reported, not compared: the sign convention is unverified). It changes no value of $zTimingCfg, and the
            # belief moves as any Z move does. While it runs, the server serves only STOP (busyWhat 'measuring Z timing').
            # ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring
            # (EDM) and no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host);
            # racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and the
            # effect of 106r on a Z lift is unproven. Z stays open loop: this measures what the head board SAYS, not where the lift is.
            if ($urlPath -eq "/api/head/z-timing") {
                if (-not (Test-Armed)) { continue }
                if (-not (Test-HeadReachable)) { continue }
                $noz = [int]($request.QueryString["nozzle"])
                $mmText = [string]$request.QueryString["mm"]
                $zt = Get-ZTimingRefusal $noz $mmText
                if ($null -ne $zt) { Send-Refusal $zt.text $zt.code; continue }
                $mmZt = [double]::Parse($mmText, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture)
                $zm = Invoke-ZTimingMeasure $noz $mmZt
                # A STOP served during the measurement ends it here: no up stroke is sent, and this request is answered with the state.
                if ($zm.ContainsKey("stopped")) { Send-Json $machineState; continue }
                if ($zm.ContainsKey("refusal")) { Send-Refusal $zm.refusal.text $zm.refusal.code; continue }
                $zr = $zm.result
                $machineState.z_timing_last = $zr
                $machineState.last = [string]$zr.summary
                Write-Journal "head.z_timing" ([string]$zr.summary) @{ nozzle = $noz; mm = $zr.mm; home_pulses = $zr.home_pulses; depth_pulses = $zr.depth_pulses; window_ms = $zr.window_ms; down_window_ms = $zr.down.window_ms; up_window_ms = $zr.up.window_ms; source = [string]$zr.timing.source; down_first_after_ms = $zr.down.first_after_ms; down_first_pulses = $zr.down.first_pulses; down_matches = [bool]$zr.down.matches; up_first_after_ms = $zr.up.first_after_ms; up_first_pulses = $zr.up.first_pulses; up_matches = [bool]$zr.up.matches; predicted_ms = $zr.down.predicted_ms; sign_checked = $false; changed_model = $false } "head"
                Send-Json $machineState
                continue
            }

            # ---- Production-cycle data (plan step 15, docs/CYCLE-DATA.md) -----------------------------------------------------
            # The feeders, the board surface, the tips, the packages, the reject station and the cycle settings are the server's
            # data, in feeders.json and cycle.json. A route that writes answers Get-CycleAnswer, or refuses with its text and code,
            # and writes nothing after a refusal. The only route here that moves a motor is /api/feeder/visit, and it moves through
            # Start-GantryMoveTo with that function's gates. ⚠ Residuals: as the header of the step-15 section.
            if ($urlPath -eq "/api/feeders" -and $method -eq "GET") { Send-Json (Get-FeedersView); continue }
            if ($urlPath -eq "/api/cycle/data" -and $method -eq "GET") { Send-Json (Get-CycleView); continue }

            if ($urlPath -eq "/api/feeder/teach" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederTeach ([string]$request.QueryString["id"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                # H1: the answer says whether the frame the point was taught in can recur (a warning, never a refusal).
                $ta = Get-CycleAnswer $cr.message
                $ta.frame_stable = [bool]$cr.frame_stable
                $ta.frame_note = [string]$cr.frame_note
                Send-Json $ta
                continue
            }
            # ---- The reference check (P1, 2026-11-11; docs/CYCLE-DATA.md, "The frame and the reference check") -------------------------
            # POST /api/frame/check?feeder=N reads the gantry counter (as the teach does, so it needs armed, a live gantry and a datum) and
            # records how far it is from feeder N's taught point, after a Reset: the measurement of the homing repeatability. READ-ONLY on
            # the machine and on every stored point: it moves nothing, sends nothing, and shifts, re-bases or corrects NO taught point. It
            # writes frame-checks.json and a frame.check journal event, and nothing else. GET /api/frame/checks answers the series and the
            # frame in force with no ZMC call and no write; it is on the busy allowlist as a read (Get-RunBusyRefusal), the POST is not.
            # ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
            # interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge
            # nothing; the effect of 106r on a Z lift is unproven. Not a safety function.
            if ($urlPath -eq "/api/frame/checks" -and $method -eq "GET") { Send-Json (Get-FrameChecksView); continue }
            if ($urlPath -eq "/api/frame/check" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FrameCheck ([string]$request.QueryString["feeder"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code (Get-CycleRefusalExtra $cr); continue }
                $fa = Get-FrameChecksView
                $fa.success = $true
                $fa.message = [string]$cr.message
                $fa.check = $cr.check
                Send-Json $fa
                continue
            }
            if ($urlPath -eq "/api/feeder/depth" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederDepth ([string]$request.QueryString["id"]) ([string]$request.QueryString["nozzle"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code (Get-CycleRefusalExtra $cr); continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/set" -and $method -eq "POST") {
                $cr = Invoke-FeederSet ([string]$request.QueryString["id"]) (Get-CycleQueryValues $request.QueryString)
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/visit" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederVisit ([string]$request.QueryString["id"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code (Get-CycleRefusalExtra $cr); continue }
                Sync-Hardware-State
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            # Nozzle n's tip over feeder f's pocket, or over a point of the board (gantry frame, as a board touch records it).
            if ($urlPath -eq "/api/nozzle/go-feeder" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-NozzleGoFeeder ([string]$request.QueryString["nozzle"]) ([string]$request.QueryString["id"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code (Get-CycleRefusalExtra $cr); continue }
                Sync-Hardware-State
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/nozzle/go-tip" -and $method -eq "POST") {
                Sync-Hardware-State
                $tx = 0.0; $ty = 0.0
                $okX = [double]::TryParse([string]$request.QueryString["x"], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$tx)
                $okY = [double]::TryParse([string]$request.QueryString["y"], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$ty)
                if (-not ($okX -and $okY)) { $cr = New-CycleFailure "x and y must be numbers (mm, gantry frame)" "bad_target"; Send-Refusal $cr.text $cr.code; continue }
                $cr = Invoke-NozzleGoTo ([string]$request.QueryString["nozzle"]) $tx $ty ("the board point X " + (Format-CycleNum $tx) + ", Y " + (Format-CycleNum $ty))
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Sync-Hardware-State
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }

# GET /api/nozzle/tip-preview?nozzle=N&id=F or &x=X&y=Y: where the gantry would go for nozzle N's tip to be over feeder F's taught pocket,
            # or over the point X, Y (gantry frame, mm), and whether that gantry target is inside the soft limits. A read: it answers with
            # the preview (or a refusal with its code) and moves and writes nothing. No Sync-Hardware-State, no ZMC read, no motion (Invoke-TipPreview).
            # A refusal is answered here, not through Send-Refusal: it is not journalled and does not set the last message, so it leaves no trace.
            # It is on the busy allowlist as a read (Get-RunBusyRefusal), so it is answered while a run runs.
            # ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
            # no controller- or drive-enforced travel limit (the soft limits live only in this host, and this preview only reports them);
            # racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a
            # Z lift is unproven. The tip's place is predicted from nozzle-calibration.json, not measured on the machine.
            if ($urlPath -eq "/api/nozzle/tip-preview" -and $method -eq "GET") {
                $qs = $request.QueryString
                $idQ = $qs["id"]
                $xQ = $qs["x"]
                $yQ = $qs["y"]
                $nozQ = [string]$qs["nozzle"]
                $cr = Invoke-TipPreview $nozQ $idQ $xQ $yQ
                if (-not $cr.ok) {
                    $tpAns = @{ ok = $false; error = [string]$cr.text; code = [string]$cr.code; motion = $false; written = $false }
                    $tpExtra = Get-CycleRefusalExtra $cr
                    if ($null -ne $tpExtra) { $tpAns.missing = [string]$tpExtra.missing }
                    Send-Json $tpAns
                    continue
                }
                Send-Json $cr.preview
                continue
            }

            # ---- The nozzle coverage table (S3, 2026-11-11; docs/CYCLE-DATA.md, "The nozzle coverage table") -------------------------
            # GET /api/nozzle/coverage answers the table of every fitted nozzle against every feeder: the gantry point G that puts the
            # nozzle's tip over the feeder's taught pocket (G = X - top_link - off_n, Get-RunGantryPoint - the arithmetic the run check
            # uses, one implementation), how far G is from the nearest soft limit and which, whether it is inside, the owner's declared
            # pairs, and the provenance of every number (the nozzle's offset: reference / measured / factory; top_link's own source text;
            # whether the feeder was taught under the datum now in force). POST /api/nozzle/coverage takes a run plan - the JSON
            # /api/run/check takes, which the page builds with buildRunPlan: there is no second format - and answers the same table with
            # the job's parts too (both legs of each: the pick at its feeder, the place at its point). Get-NozzleCoverageFor does it.
            # A READ. It sends no datagram, issues no ZMC command and reads no ZMC counter, does NOT run Sync-Hardware-State, writes no file,
            # starts nothing and moves nothing: it reads nozzle-calibration.json and feeders.json through the server's own readers and the
            # server's own variables. Every position in the answer is a PREDICTION (arithmetic from the calibration and from points taught
            # by eye), never a measurement, and "inside the soft limits" is not "safe".
            # A refusal is answered here, not through Send-Refusal (as the tip preview's is): it is not journalled and does not set the last
            # message. A throw is journalled as an exception (Write-JournalException, the one journal call here) and answered coverage_failed.
            # It is NOT on the busy allowlist (Get-RunBusyRefusal): while a run is running or pausing (Test-RunBusy: a PAUSED run is served, as every route
            # is) it answers run_busy, because a large plan's table would hold the server's one thread (the tick, the step boundary, the STOP) for longer
            # than a run should be held for a screen. The page's tab does not re-send a job on opening (a request that lands at one of this route's polls is
            # answered Busy by Test-StopRequested and journalled, it does not wait): the job is worked out only when the person asks for it.
            # $script:busyWhat names it while it runs and is restored, a throw included; a STOP is served at the next poll
            # (Test-RunPlanStopPoll: before anything is read, while the plan's shape is read, every 50 parts), the table is not sent, and the
            # answer is coverage_stopped.
            # ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
            # controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft
            # limits live only in this host, and this table only reports them); racking (Y1 against Y2) undetected; the vendor boards
            # acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not a safety function.
            if ($urlPath -eq "/api/nozzle/coverage" -and ($method -eq "GET" -or $method -eq "POST")) {
                if (-not (Get-Command Get-NozzleCoverageFor -ErrorAction SilentlyContinue)) {
                    Send-Json @{ ok = $false; error = "Nozzle coverage unavailable: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was read."; code = "coverage_unavailable"; motion = $false; written = $false }
                    continue
                }
                $cvPlan = $null
                if ($method -eq "POST") {
                    $cvLimits = Get-RunPlanLimits
                    $cvBody = Read-RunPlanBody $request.InputStream ([int]$cvLimits.max_body_bytes)
                    if (-not $cvBody.ok) { Send-Json @{ ok = $false; error = ("Nozzle coverage refused: " + $cvBody.why + ". Nothing was read."); code = "coverage_body"; motion = $false; written = $false }; continue }
                    # An empty body is "no plan": the table of the feeders alone. A body that is there is a run plan or it is refused.
                    if ([string]$cvBody.text -ne "" -and ([string]$cvBody.text).Trim() -ne "") {
                        $cvParsed = ConvertFrom-RunPlanText ([string]$cvBody.text)
                        if (-not $cvParsed.ok) { Send-Json @{ ok = $false; error = ("Nozzle coverage refused: " + $cvParsed.why + ". Nothing was read."); code = "coverage_body"; motion = $false; written = $false }; continue }
                        $cvPlan = $cvParsed.plan
                    }
                }
                $cvAnswer = $null
                $cvError = $null
                $cvPrevBusy = $script:busyWhat
                $script:busyWhat = 'reading the nozzle coverage table (nothing moves)'
                try {
                    $cvAnswer = Get-NozzleCoverageFor $cvPlan ${function:Test-RunPlanStopPoll}
                } catch {
                    $cvError = $_
                } finally {
                    $script:busyWhat = $cvPrevBusy
                }
                if ($null -ne $cvError) {
                    $cvWhy = (($cvError.Exception.Message -replace '\s+', ' ').Trim())
                    try { Write-JournalException $cvError "/api/nozzle/coverage" $method } catch { }
                    Send-Json @{ ok = $false; error = ("Nozzle coverage failed: " + $cvWhy + ". Nothing was sent and nothing was written."); code = "coverage_failed"; motion = $false; written = $false }
                    continue
                }
                if ($null -ne $cvAnswer -and $cvAnswer.stopped -eq $true) {
                    Send-Json @{ ok = $false; error = "Nozzle coverage stopped: a STOP was carried out while the table was being worked out. Nothing was sent."; code = "coverage_stopped"; motion = $false; written = $false }
                    continue
                }
                if ($null -ne $cvAnswer -and $cvAnswer.invalid -eq $true) {
                    Send-Json @{ ok = $false; error = ("Nozzle coverage refused: the plan is not a run plan the check accepts (" + [string]$cvAnswer.why + "). Nothing was read."); code = "coverage_plan_invalid"; why = [string]$cvAnswer.why; motion = $false; written = $false }
                    continue
                }
                Send-Json $cvAnswer
                continue
            }

            if ($urlPath -eq "/api/cycle/board-touch" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-BoardTouch ([string]$request.QueryString["nozzle"]) ([string]$request.QueryString["job"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/board-clear" -and $method -eq "POST") {
                $cr = Invoke-BoardClear
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/tip" -and $method -eq "POST") {
                $cr = Invoke-TipSet ([string]$request.QueryString["nozzle"]) ([string]$request.QueryString["source"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/package" -and $method -eq "POST") {
                $cr = Invoke-PackageSet ([string]$request.QueryString["pkg"]) ([string]$request.QueryString["mm"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/reject/set-here" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-RejectSetHere
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/reject/drop-depth" -and $method -eq "POST") {
                $cr = Invoke-RejectDropDepth ([string]$request.QueryString["mm"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/z-timing/set" -and $method -eq "POST") {
                $cr = Invoke-ZTimingSet ([string]$request.QueryString["base_ms"]) ([string]$request.QueryString["ms_per_mm"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/cycle/set" -and $method -eq "POST") {
                $cr = Invoke-CycleSet (Get-CycleQueryValues $request.QueryString)
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }

            # Z home: the vendor's head reset (parameters + 101w, Invoke-HeadInit). Each nozzle homes
            # on its own sensor and is recorded at 0 only when the board reports it (zN). Never
            # 102w, the vendor's Z-axis-zero button: it hangs this head board until a power cycle.
            if ($urlPath -eq "/api/head/z-home") {
                if (-not (Test-Armed)) { continue }
                $hi = Invoke-HeadInit 30
                Write-JournalHeadReset $hi "api/head/z-home"
                # UDP 6666 not heard: the head reset refused before any frame. The page's code for this button is
                # head_reset_unbound, whose Persian names the head reset's own button, not Reset's (review of step 8).
                if ($hi.code -eq "board_reports_unbound") { Send-Refusal ([string]$hi.msg) "head_reset_unbound"; continue }
                if (-not $hi.ok) { Send-Refusal $hi.msg ([string]$hi.code); continue }
                $machineState.last = $hi.msg
                Send-Json $machineState
                continue
            }

            # ---- A run plan: checked, never started (production-cycle plan step 17, docs/CYCLE.md) ------------------------------
            # POST /api/run/check takes a run plan as JSON (the page builds it: buildRunPlan), checks it against the machine's
            # facts and data, and answers { ok, stopped, problems, warnings, summary } with every gantry position the server works
            # out (G = X - top_link - off_n; Test-RunPlan in cycle.ps1). It starts no run, writes no file, sends no datagram to a
            # board and issues no ZMC command that moves or changes anything: it READS the ZMC's ?IDLE (twice, the gantry gate) and
            # the state the tick last kept (up to a second old, the head board's ping answer among it). It does NOT call
            # Sync-Hardware-State (review of 2026-10-22): a sync can carry out the lost-ZMC stop and clear the homing flag, which is
            # a change of machine state that a check must not make; the tick (Invoke-Supervision) and /api/status keep the state fresh.
            # A plan that fails is an ANSWER (HTTP 200, ok false), never a refusal; a body that is not a plan at all is refused.
            # A STOP sent during the check is served at the next poll (Test-RunPlanStopPoll: one before anything is read, one every 50
            # placements while the shape check reads them, one after it, one every 50 placements while the check works through them,
            # and one before the batches check), the check ends, and the route refuses with
            # run_plan_stopped. $script:busyWhat names the check while it runs, so a request refused meanwhile says what holds the
            # thread. The poll cannot interrupt the JSON parse, the file reads or a ZMC read (up to 1000 ms each if the ZMC hangs).
            # Nothing here moves or switches anything, and nothing in it is a safety function: a plan that passes is one whose
            # inputs are consistent, not one known to place a part where it should.
            # ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
            # interlock; no controller- or drive-enforced travel limit (the soft limits checked here live only in this host);
            # racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
            if ($urlPath -eq "/api/run/check" -and $method -eq "POST") {
                if (-not (Get-Command Test-RunPlan -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run plan check unavailable: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was checked." "run_plan_unavailable"
                    continue
                }
                $rpLimits = Get-RunPlanLimits
                $rpBody = Read-RunPlanBody $request.InputStream ([int]$rpLimits.max_body_bytes)
                if (-not $rpBody.ok) { Send-Refusal ("Run plan refused: " + $rpBody.why + ". Nothing was checked.") "run_plan_body"; continue }
                $rpParsed = ConvertFrom-RunPlanText ([string]$rpBody.text)
                if (-not $rpParsed.ok) { Send-Refusal ("Run plan refused: " + $rpParsed.why + ". Nothing was checked.") "run_plan_body"; continue }
                $rpCheck = $null
                $rpError = $null
                $rpPrevBusy = $script:busyWhat
                $script:busyWhat = 'checking a run plan (nothing moves)'
                try {
                    $rpCheck = Test-RunPlan $rpParsed.plan ${function:Test-RunPlanStopPoll}
                } catch {
                    $rpError = $_
                } finally {
                    $script:busyWhat = $rpPrevBusy
                }
                if ($null -ne $rpError) {
                    $rpWhy = (($rpError.Exception.Message -replace '\s+', ' ').Trim())
                    try { Write-JournalException $rpError "/api/run/check" "POST" } catch { }
                    Send-Refusal ("Run plan check failed: " + $rpWhy + ". Nothing was started.") "run_plan_failed"
                    continue
                }
                if ($null -ne $rpCheck -and $rpCheck.stopped -eq $true) {
                    Send-Refusal "Run plan check stopped: a STOP was carried out while the plan was being checked. Nothing was checked, and nothing was started." "run_plan_stopped"
                    continue
                }
                Send-Json $rpCheck
                continue
            }

            # ---- A run: started, paused, resumed, abandoned (production-cycle plan step 19, docs/CYCLE.md) --------------------------
            # POST /api/run/start takes a run plan (the JSON /api/run/check takes) and STARTS it through Start-Run (cycle.ps1), which
            # checks it again with the executor's facts, runs the preflight, writes run-plan.json and run-state.json and sets the run.
            # THIS IS THE ONLY CALL OF Start-Run IN THE SERVER and nothing calls it by itself: not the server's start, not the tick, not a
            # restart (Initialize-RunState loads an old run as 'interrupted' and starts nothing). Start-Run sends no board frame; the
            # first op is issued by the next tick. A plan or a preflight that fails is a REFUSAL (code run_plan_body for a body that is
            # not a plan; the executor's own code otherwise: run_check_failed, not_armed, datum_lost, ...) and carries "check", the plan
            # check's full list of problems and warnings, so the page can say what to fix. Nothing about the machine is changed by a
            # refusal. Only the modes this build runs start (air, since plan step 20 pick_to_reject: a part is picked and dropped at
            # the reject station, and since step 21 production: a part is picked and placed, the part check off).
            # POST /api/run/pause asks for a pause at the next boundary (after a placement's pick, after its place): it sends nothing and
            # stops nothing. POST /api/run/resume resumes a PAUSED run through the preflight and the watch (Resume-Run) or withdraws a
            # pause that has not happened yet, and (plan step 21) takes up a STOPPED or INTERRUPTED run through the stop recovery
            # (Resume-StoppedRun: no placement dropped, none repeated, held parts carried to the reject station first).
            # POST /api/run/abandon ends a paused, stopped or interrupted run (it moves nothing).
            # GET /api/run/status answers the run block from memory (Get-RunStatus: no ZMC call, no file read), which /api/status carries too.
            # STOP is /api/stop (and the sentinel door); there is no run route that stops: a stop is one thing, Invoke-Stop.
            # $script:busyWhat names a start or a resume while it works, because both read the ZMC's idle flags on this thread (up to a
            # second each when the ZMC does not answer). The route-level busy allowlist (Get-RunBusyRefusal) has already run.
            # ⚠ Not a safety function, and nothing here makes a run safe. Residuals, unchanged: the E-stop is single-channel and needs a
            # person (nothing stops this machine automatically except software that may itself have failed); no external device
            # monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host);
            # racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on
            # a Z lift is unproven. The first real run of a mode is made with hamed present and a hand on the E-stop.
            if ($urlPath -eq "/api/run/start" -and $method -eq "POST") {
                if (-not (Get-Command Start-Run -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run plan refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was started." "run_plan_unavailable"
                    continue
                }
                $rsLimits = Get-RunPlanLimits
                $rsBody = Read-RunPlanBody $request.InputStream ([int]$rsLimits.max_body_bytes)
                if (-not $rsBody.ok) { Send-Refusal ("Run plan refused: " + $rsBody.why + ". Nothing was started.") "run_plan_body"; continue }
                $rsParsed = ConvertFrom-RunPlanText ([string]$rsBody.text)
                if (-not $rsParsed.ok) { Send-Refusal ("Run plan refused: " + $rsParsed.why + ". Nothing was started.") "run_plan_body"; continue }
                $rsPrevBusy = $script:busyWhat
                $script:busyWhat = 'starting a run'
                $rsRes = $null
                try {
                    $rsRes = Start-Run $rsParsed.plan ${function:Test-RunPlanStopPoll}
                } finally {
                    $script:busyWhat = $rsPrevBusy
                }
                if (-not [bool]$rsRes.ok) {
                    Send-Refusal ("Run refused: " + [string]$rsRes.text) ([string]$rsRes.code) @{ run = $rsRes.status; check = (Get-RunCheckBrief $rsRes.check) }
                    continue
                }
                $rsOut = @{}
                foreach ($k in $machineState.Keys) { $rsOut[$k] = $machineState[$k] }
                $rsOut.run = $rsRes.status
                $rsOut.check = Get-RunCheckBrief $rsRes.check
                $machineState.last = "Run started: " + [string]$rsRes.status.uid + " (" + [string]$rsRes.status.mode + ", " + [int]$rsRes.status.total + " placements)"
                $rsOut.last = $machineState.last
                Send-Json $rsOut 8
                continue
            }

            if ($urlPath -eq "/api/run/pause" -and $method -eq "POST") {
                if (-not (Get-Command Request-Pause -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was changed." "run_plan_unavailable"
                    continue
                }
                $rsRes = Request-Pause 'operator'
                if (-not [bool]$rsRes.ok) { Send-Refusal ("Run refused: " + [string]$rsRes.text) ([string]$rsRes.code) @{ run = $rsRes.status }; continue }
                Send-Json $machineState
                continue
            }

            if ($urlPath -eq "/api/run/resume" -and $method -eq "POST") {
                if (-not (Get-Command Resume-Run -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was changed." "run_plan_unavailable"
                    continue
                }
                $rsPrevBusy = $script:busyWhat
                $script:busyWhat = 'resuming a run'
                $rsRes = $null
                try {
                    $rsRes = Resume-Run
                } finally {
                    $script:busyWhat = $rsPrevBusy
                }
                # A refusal over the plan's own check (run_check_failed, held_no_reject) carries the check's brief, as a start's does, so the page can list
                # the problems; any other refusal has none.
                if (-not [bool]$rsRes.ok) {
                    $rsExtra = @{ run = $rsRes.status }
                    if ($null -ne $rsRes.check) { $rsExtra.check = (Get-RunCheckBrief $rsRes.check) }
                    Send-Refusal ("Run refused: " + [string]$rsRes.text) ([string]$rsRes.code) $rsExtra
                    continue
                }
                Send-Json $machineState
                continue
            }

            if ($urlPath -eq "/api/run/abandon" -and $method -eq "POST") {
                if (-not (Get-Command Abandon-Run -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was changed." "run_plan_unavailable"
                    continue
                }
                $rsRes = Abandon-Run
                if (-not [bool]$rsRes.ok) { Send-Refusal ("Run refused: " + [string]$rsRes.text) ([string]$rsRes.code) @{ run = $rsRes.status }; continue }
                Send-Json $machineState
                continue
            }

            # POST /api/run/nozzles-empty (plan step 21): the operator says the parts a stopped or interrupted run held were taken off the
            # nozzles by hand (the page's «نازل‌ها خالی‌اند»). The run's held list is settled as 'removed' and those placements go back to
            # pending. It RECORDS and SENDS NOTHING: no vacuum is closed here (a head reset does that), and a run that is running or paused
            # refuses it. It is the operator's word; no sensor reads a nozzle.
            if ($urlPath -eq "/api/run/nozzles-empty" -and $method -eq "POST") {
                if (-not (Get-Command Set-RunNozzlesEmpty -ErrorAction SilentlyContinue)) {
                    Send-Refusal "Run refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was changed." "run_plan_unavailable"
                    continue
                }
                $rsRes = Set-RunNozzlesEmpty
                if (-not [bool]$rsRes.ok) { Send-Refusal ("Run refused: " + [string]$rsRes.text) ([string]$rsRes.code) @{ run = $rsRes.status }; continue }
                Send-Json $machineState
                continue
            }

            if ($urlPath -eq "/api/run/status" -and $method -eq "GET") {
                $rsStatus = $null
                if ($null -ne ${function:Get-RunStatus}) { $rsStatus = Get-RunStatus }
                # modes_built: the modes this build starts (cycle.ps1: Get-RunModesBuilt), so the page can say a mode is not built BEFORE it
                # moves the camera to read the board's marks for a run the start would then refuse (review of plan step 19). A static list;
                # an empty one when cycle.ps1 is not loaded.
                $rsModes = @()
                if ($null -ne ${function:Get-RunModesBuilt}) { $rsModes = @(Get-RunModesBuilt) }
                Send-Json ([ordered]@{ kind = 'run_status'; run = $rsStatus; modes_built = $rsModes })
                continue
            }

            # 9. API: Head R-Rotation (Nozzle 1..12)
            # A relative step count. The tracked angle moves by steps / 17.778 degrees, the factory
            # figure /api/nozzle/rotate-deg also uses (6400 steps per turn, NOT measured); until
            # 2026-10-18 it moved by steps / 10, so 1600 steps showed as 160 degrees. r_steps keeps
            # the integer total, which a measured R scale is applied to.
            # The angle is kept unrounded (the page shows one decimal): rounding it at every call
            # added up, and rotate-deg and align-component take their step counts from it.
            # ⚠ Both are beliefs: R has no home and no feedback, and the head board acknowledges
            # nothing, so a dropped datagram leaves them wrong with nothing to show it. A datagram
            # this host could not send is refused and counted nowhere. The E-stop is single-channel
            # and needs a person, and no software stop reaches the head board.
            if ($urlPath -eq "/api/head/r") {
                $noz = [int]($request.QueryString["nozzle"])
                $steps = [int]($request.QueryString["steps"])
                # Production-cycle plan step 12: the gate (ARM, the head board, no STOP, a fitted nozzle) and the R
                # state are Get-NozzleRGate and Move-NozzleR, with their texts. Refused, not ignored: an unfitted
                # nozzle used to answer with the state and no error, which reads as a rotation that happened.
                $g = Get-NozzleRGate $noz $true
                if ($null -ne $g) { Send-Refusal $g.text $g.code; continue }
                $m = Move-NozzleR $noz $steps 'step' 0.0
                if ($null -ne $m.refusal) { Send-Refusal $m.refusal.text $m.refusal.code; continue }
                $machineState.last = "Head R: Nozzle $noz ($($m.letter)) rotated $steps steps (Cmd: $($m.cmd))"
                Send-Json $machineState
                continue
            }

            # 10. API: Solenoid Valves (Bank A = Vacuum 1..12, Bank B = Blow 13..24)
            if ($urlPath -eq "/api/head/valve") {
                $noz = [int]($request.QueryString["nozzle"])
                $type = "$($request.QueryString["type"])".ToLower() # "vacuum" or "blow"
                $state = [int]($request.QueryString["state"])   # 1 = ON, 0 = OFF

                # Blow-off polarity is unproven (CLAUDE.md: the vendor pair is k then q), so no on/off is offered for a
                # blow valve - use the purge pulse, which sends the vendor's pair. Refused before any other check.
                if ($type -eq "blow") { Send-Refusal "Blow valve on/off is not offered (polarity unproven) - use Purge"; continue }
                # Closing a vacuum valve is always allowed. Opening one needs ARM, a head board that answers and no STOP,
                # and Set-NozzleVacuum makes those checks (Get-HeadOutputGate); the frame's own return is checked too.
                if ($type -eq "vacuum") {
                    $r = Set-NozzleVacuum $noz ($state -eq 1)
                    if ($null -ne $r) { Send-Refusal $r.text $r.code; continue }
                }
                Send-Json $machineState
                continue
            }

            # 11. API: All Valves Master Control
            if ($urlPath -eq "/api/head/all-valves") {
                $act = "$($request.QueryString["action"])".ToLower()
                # The blow valves are refused (polarity unproven). The blow_off branch that used to follow this refusal
                # could never run, and is gone (production-cycle plan step 12).
                if ($act -eq "blow_off") { Send-Refusal "Blow valve on/off is not offered (polarity unproven) - use Purge"; continue }
                if ($act -eq "vacuum_on") {
                    $r = Get-HeadOutputGate
                    if ($null -ne $r) { Send-Refusal $r.text $r.code; continue }
                }
                if ($act -eq "vacuum_on" -or $act -eq "vacuum_off") {
                    $on = ($act -eq "vacuum_on")
                    # Every nozzle is sent, as before; a frame that did not leave is named in the refusal.
                    $missed = @()
                    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
                        if (Send-VacuumFrame $n $on) {
                            if ($on) { [void](Add-JournalCount ("nozzle:" + $n) "vacuum_open_cmd") }
                        } else { $missed += $n }
                    }
                    if ($missed.Count -gt 0) { Send-Refusal ("Head board command not delivered: the vacuum datagram for nozzle(s) " + ($missed -join ", ") + " could not be sent."); continue }
                    if ($on) { $machineState.last = "All 12 Vacuum Valves OPEN" } else { $machineState.last = "All 12 Vacuum Valves CLOSED" }
                }
                Send-Json $machineState
                continue
            }

            # 12. API: Purge Pulse (Puff air for N ms)
            # Production-cycle plan step 6 (2026-10-19). The pulse is 20..300 ms, and anything else is
            # refused before a frame is sent. Its two waits are 10 ms slices that call Test-StopRequested,
            # so a STOP is served during the pulse. The blow pair is registered in $script:blowOpen before
            # its opening frame leaves, so a STOP during the blow sends the closing frame 00<n+12>q with
            # the rest of the stop (Send-StopBoardFrames): the stop sends the closing frame, and this handler sends
            # it only when an exception leaves the blow open. The answer says a frame was sent, not that the valve
            # moved: the head board acknowledges nothing.
            # ⚠ A pulse is a belief about the blow valve: the head board acknowledges nothing, and the
            # blow's polarity is unproven (see /api/head/valve). Not a safety function. The standing
            # residuals are the ones stated at /api/park: the E-stop is single-channel and needs a person,
            # no EDM, no guard interlock, no controller-enforced travel limit, racking undetected, a Z
            # height is a belief, and no software stop is proven to reach the head board's Z lifts.
            if ($urlPath -eq "/api/head/purge") {
                $noz = [int]($request.QueryString["nozzle"])
                # Production-cycle plan step 12: the gate, the pulse's range (20..300 ms) and the pulse itself are
                # Invoke-PurgePulse's, with its texts. The vacuum-off frame goes first, and no blow is opened unless it left.
                $r = Invoke-PurgePulse $noz ([string]$request.QueryString["ms"])
                if ($null -ne $r) { Send-Refusal $r.text $r.code; continue }
                Send-Json $machineState
                continue
            }

            # Gantry-board parameter push: what the vendor software sends every time the gantry
            # board says "ok" (udp-protocol.md 10.37; frames from smt_link::udp
            # vendor_handshake_parameter_push, values from the run-parameter file). The board does
            # not keep them through power-off, so without this its rail / conveyor / feeder motors
            # may have no speed. 10666r and 10187k have no decoded meaning.
            if ($urlPath -eq "/api/gantry-board/init") {
                if (-not (Test-Armed)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                $frames = @("10666r", "5111333S", "5213500S", "6110S", "6210S", "7150S", "7250S", "73400S",
                            "74800S", "815S", "825S", "91900S", "92900S", "10187k")
                # The first frame that cannot be sent ends the push: the rest, 10187k among them
                # (no decoded meaning), stay unsent, and the board counts as not initialised.
                # bounded: at most 14 frames, 8 ms apart (one sleep per frame).
                # Plan step 9: this board's init window opens before its first frame (Complete-BoardInit closes it).
                Start-BoardInit 'gantry'
                $initSent = 0
                foreach ($f in $frames) {
                    if (-not (Send-Gantry-Udp $f)) { break }
                    $initSent++
                    Start-Sleep -Milliseconds 8
                }
                if ($initSent -lt $frames.Count) {
                    $machineState.gantry_board_init = $false
                    Complete-BoardInit 'gantry' $false ($initSent -gt 0)
                    Send-Refusal ("Gantry board command not delivered: this PC could not send parameter frame " + ($initSent + 1) + " of " + $frames.Count + " (" + $frames[$initSent] + ": " + $script:gantryUdpError + "). The " + $initSent + " before it left this PC and the rest were not sent; send the parameters again once the link is back.") "gantry_not_delivered"
                    continue
                }
                $machineState.gantry_board_init = $true
                # The init that cures a gantry board restart: its flag is cleared here (plan step 9).
                Complete-BoardInit 'gantry' $true $true
                $machineState.last = "Gantry board parameters sent (" + $frames.Count + " frames, vendor ok-handshake set)"
                # The frames COMMANDED: the gantry board acknowledges nothing and keeps none of it
                # through a power-off.
                Write-Journal "config.changed" $machineState.last @{ what = "gantry_board_parameters"; frames_commanded = $frames; acknowledged = $false }
                Send-Json $machineState
                continue
            }

            # 13. API: Feeders Advance (1..80)
            # A feeder outside 1..80, an interval outside 10..500 ms (80 when none is given) and a
            # stroke while a stop has halted the feeders are refused, and nothing is sent. Until
            # 2026-10-19 a feeder outside 1..80 was answered as if nothing were wrong, and any
            # interval was taken. So is a stroke the gantry board cannot be sent
            # (gantry_not_delivered, Test-GantryBoardReachable), which until plan step 4 was
            # answered as advancing.
            if ($urlPath -eq "/api/feeder/advance") {
                if (-not (Test-Armed)) { continue }
                $fdText = [string]$request.QueryString["id"]
                $ivText = [string]$request.QueryString["interval"]
                $fd = 0
                $interval = 80
                $intStyle = [System.Globalization.NumberStyles]::Integer
                $invCulture = [System.Globalization.CultureInfo]::InvariantCulture
                if (-not [int]::TryParse($fdText, $intStyle, $invCulture, [ref]$fd) -or $fd -lt 1 -or $fd -gt 80) {
                    if ($fdText.Length -gt 12) { $fdText = $fdText.Substring(0, 12) + "..." }
                    Send-Refusal ("Feeder stroke refused: the feeder must be a whole number from 1 to 80, not '" + $fdText + "'. Nothing was sent")
                    continue
                }
                if ($ivText -and (-not [int]::TryParse($ivText, $intStyle, $invCulture, [ref]$interval) -or $interval -lt 10 -or $interval -gt 500)) {
                    if ($ivText.Length -gt 12) { $ivText = $ivText.Substring(0, 12) + "..." }
                    Send-Refusal ("Feeder stroke refused: the interval must be a whole number of ms from 10 to 500, not '" + $ivText + "'. Nothing was sent")
                    continue
                }
                # Sequence: 01<fd>k -> wait -> 01<fd>q -> wait -> 01<fd>k. The first frame
                # goes out now; the other two are queued for the worker thread, so this
                # handler returns at once and the gantry can travel across the stroke.
                # It also means /api/stop stays answerable while a feeder is advancing,
                # which it was not while this slept.
                if (-not (Test-GantryBoardLive)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                # Plan step 13: a feeder stroke waits while any nozzle is believed below clear (Get-NozzleDownBoardRefusal).
                $ndGate = Get-NozzleDownBoardRefusal
                if ($null -ne $ndGate) { Send-Refusal $ndGate.text $ndGate.code; continue }
                if (-not (Add-FeederStroke $fd $interval)) {
                    if ($feederSync.halt) {
                        Send-Refusal "Feeder stroke refused: the feeders are halted since the last stop, until the machine is armed again. Nothing was sent"
                    } else {
                        Send-Refusal ("Gantry board command not delivered: this PC could not send 01" + $fd + "k (" + $script:gantryUdpError + "), so the stroke was not queued. Nothing was sent.") "gantry_not_delivered"
                    }
                    continue
                }
                $machineState.last = "Feeder $fd advancing (interval $interval ms; stroke runs in the background, overlapping gantry travel)"
                Send-Json $machineState
                continue
            }

            # 14. API: Main Vacuum Pump
            if ($urlPath -eq "/api/pump") {
                $state = [int]($request.QueryString["state"])
                if ($state -eq 1 -and -not (Test-Armed)) { continue }
                # 10188k = on, 10188q = off
                # WARNING: CLAUDE.md records that the vendor's own buttons contradict each other on
                # this polarity (reset sends 10188q as "on"). Unresolved - verify on the machine.
                $letter = if ($state -eq 1) { "k" } else { "q" }
                $cmd = "10188" + $letter
                # Pump OFF is never refused here (plan step 9): it is the stop's direction.
                if ($state -eq 1 -and -not (Test-GantryBoardLive)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                if (-not (Send-Gantry-Udp $cmd)) {
                    Send-Refusal ("Gantry board command not delivered: this PC could not send " + $cmd + " (" + $script:gantryUdpError + "). Nothing was sent.") "gantry_not_delivered"
                    continue
                }
                $machineState.pump = ($state -eq 1)
                $machineState.last = "Main Vacuum Pump: " + $(if ($state -eq 1) { "ON" } else { "OFF" }) + " (Cmd: $cmd)"
                Send-Json $machineState
                continue
            }

            # 15. API: Conveyor In / Out
            if ($urlPath -eq "/api/conveyor") {
                if (-not (Test-Armed)) { continue }
                $dir = $request.QueryString["dir"].ToLower()
                $cmd = if ($dir -eq "in") { "102D" } else { "101D" }
                if (-not (Test-GantryBoardLive)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                # Plan step 13: the conveyor waits while any nozzle is believed below clear (Get-NozzleDownBoardRefusal).
                $ndGate = Get-NozzleDownBoardRefusal
                if ($null -ne $ndGate) { Send-Refusal $ndGate.text $ndGate.code; continue }
                if (-not (Send-Gantry-Udp $cmd)) {
                    Send-Refusal ("Gantry board command not delivered: this PC could not send " + $cmd + " (" + $script:gantryUdpError + "). Nothing was sent.") "gantry_not_delivered"
                    continue
                }
                $machineState.last = "Conveyor: Manual Board " + $dir.ToUpper() + " (Cmd: $cmd)"
                Send-Json $machineState
                continue
            }

            # 16. API: PCB Clamp Cylinder
            if ($urlPath -eq "/api/clamp") {
                if (-not (Test-Armed)) { continue }
                # HaRbhix5G: 10182k then 10182q
                if (-not (Test-GantryBoardLive)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                # Plan step 13: the clamp waits while any nozzle is believed below clear (Get-NozzleDownBoardRefusal).
                $ndGate = Get-NozzleDownBoardRefusal
                if ($null -ne $ndGate) { Send-Refusal $ndGate.text $ndGate.code; continue }
                if (-not (Send-Gantry-Udp "10182k")) {
                    Send-Refusal ("Gantry board command not delivered: this PC could not send 10182k (" + $script:gantryUdpError + "). Nothing was sent.") "gantry_not_delivered"
                    continue
                }
                # bounded: one 60 ms sleep, between the two halves of the press.
                Start-Sleep -Milliseconds 60
                # Half a press: what the cylinder does on 10182k alone is not known, so the clamp's
                # state is left as it was, and the message says how to finish the pair.
                if (-not (Send-Gantry-Udp "10182q")) {
                    Send-Refusal ("Gantry board command not delivered: 10182k left this PC but 10182q could not be sent (" + $script:gantryUdpError + "), so the clamp output may be left on 10182k. Press the clamp again once the link is back.") "gantry_not_delivered"
                    continue
                }
                $machineState.clamp = -not $machineState.clamp
                $machineState.last = "PCB Clamp Cylinder toggled (Cmd: 10182k/q)"
                Send-Json $machineState
                continue
            }

            # 17. API: Rail Width Adjustment Stepper
            if ($urlPath -eq "/api/rail") {
                if (-not (Test-Armed)) { continue }
                $deltaMm = [double]($request.QueryString["delta_mm"])
                $steps = [int][Math]::Round($deltaMm * 400.0) # 400 steps/mm from run-parameter
                $cmd = "10" + $steps + "B"
                if (-not (Test-GantryBoardLive)) { continue }
                if (-not (Test-GantryBoardReachable)) { continue }
                # Plan step 13: the rail waits while any nozzle is believed below clear (Get-NozzleDownBoardRefusal).
                $ndGate = Get-NozzleDownBoardRefusal
                if ($null -ne $ndGate) { Send-Refusal $ndGate.text $ndGate.code; continue }
                # A relative move: never sent twice, so a frame that failed is reported, not retried.
                if (-not (Send-Gantry-Udp $cmd)) {
                    Send-Refusal ("Gantry board command not delivered: this PC could not send " + $cmd + " (" + $script:gantryUdpError + "). Nothing was sent.") "gantry_not_delivered"
                    continue
                }
                $machineState.last = "Rail width adjust: $deltaMm mm ($steps steps, Cmd: $cmd)"
                Send-Json $machineState
                continue
            }

            # 18. API: Upload Pick & Place CSV
            if ($urlPath -eq "/api/upload-csv" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $csvContent = $reader.ReadToEnd()
                $csvFile = Join-Path $webuiDir "pnp-uploaded.csv"
                [System.IO.File]::WriteAllText($csvFile, $csvContent, [System.Text.Encoding]::UTF8)
                $res = @{ success = $true; message = "CSV uploaded successfully"; length = $csvContent.Length }
                Send-Json $res
                continue
            }

            # 19. API: Camera LED Lights (Head & Base)
            if ($urlPath -eq "/api/camera/light") {
                $cam = $request.QueryString["cam"].ToLower()
                $state = [int]($request.QueryString["state"]) # 1 = ON, 0 = OFF
                # Unacknowledged UDP: a lamp command into a dead port used to report ON. Set-Lamp checks each board's
                # port before anything is sent, and refuses a frame that did not leave (production-cycle plan step 12).
                $r = Set-Lamp $cam ($state -eq 1)
                if ($null -ne $r) { Send-Refusal $r.text $r.code; continue }
                $machineState.last = "Camera LED light ($cam): " + $(if ($state -eq 1) { "ON" } else { "OFF" })
                Send-Json $machineState
                continue
            }

            # 20. API: Rotate Nozzle to Absolute Degree (0..360)
            if ($urlPath -eq "/api/nozzle/rotate-deg") {
                $noz = [int]($request.QueryString["nozzle"])
                $targetDeg = [double]($request.QueryString["deg"])
                # The gate and the rotation are Get-NozzleRGate and Move-NozzleR (production-cycle plan step 12).
                $g = Get-NozzleRGate $noz $true
                if ($null -ne $g) { Send-Refusal $g.text $g.code; continue }
                $currentDeg = [double]($machineState.rotations["r_$noz"])
                $deltaDeg = $targetDeg - $currentDeg
                # Stepper: 17.778 steps per degree (6400 steps / 360 deg). An assumption, not measured: see Move-NozzleR.
                $steps = [int][Math]::Round($deltaDeg * 17.778)
                if ($steps -ne 0) {
                    $m = Move-NozzleR $noz $steps 'absolute' $targetDeg
                    if ($null -ne $m.refusal) { Send-Refusal $m.refusal.text $m.refusal.code; continue }
                    $machineState.last = "Nozzle $noz rotated to $targetDeg deg ($steps steps, Cmd: $($m.cmd))"
                }
                Send-Json $machineState
                continue
            }

            # 21. API: Match Component Orientation to Nozzle
            if ($urlPath -eq "/api/nozzle/align-component") {
                $ref = $request.QueryString["ref"]
                $compRot = [double]($request.QueryString["comp_rot"])
                $feederAngle = if ($request.QueryString["feeder_angle"]) { [double]($request.QueryString["feeder_angle"]) } else { 0.0 }
                $noz = [int]($request.QueryString["nozzle"])

                # Net angle = (Comp - Feeder) % 360
                $netAngle = ($compRot - $feederAngle) % 360.0
                if ($netAngle -lt 0) { $netAngle += 360.0 }

                # The gate (ARM, the head board, no STOP). An unfitted nozzle is left alone, as before.
                $g = Get-NozzleRGate $noz $false
                if ($null -ne $g) { Send-Refusal $g.text $g.code; continue }
                # Rotate nozzle
                if ($noz -ge 1 -and $noz -le $headCfg.nozzle_count -and $nozzleLetters.ContainsKey($noz)) {
                    $currentDeg = [double]($machineState.rotations["r_$noz"])
                    $deltaDeg = $netAngle - $currentDeg
                    $steps = [int][Math]::Round($deltaDeg * 17.778)
                    if ($steps -ne 0) {
                        $m = Move-NozzleR $noz $steps 'absolute' $netAngle
                        if ($null -ne $m.refusal) { Send-Refusal $m.refusal.text $m.refusal.code; continue }
                    }
                    $machineState.last = "Aligned Nozzle $noz to Component $ref (Comp: $compRot deg -> Net Nozzle: $netAngle deg)"
                }
                Send-Json $machineState
                continue
            }

            # API: the placement job (components, feeder / nozzle assignment, board origin, flips, panel, fiducials), P2 2026-11-11 (docs/CYCLE-DATA.md
            # «The placement job»). /api/job/save and /api/job/load work on the WORKING slot, job.json: the page autosaves into it (kind=auto) and the
            # explicit save writes it too. `base` is the revision (SHA-256 of the file's bytes) the page last read or wrote: a save over a file that is
            # not that is refused (job_changed_elsewhere) unless force=1, and a force=1 first KEEPS the version it displaces under jobs/.kept. The body is
            # stored as sent (UTF-8, at most 8 MiB, a JSON object); the previous file stays as job.json.bak (one generation). The named jobs are /api/jobs/*: only an explicit save writes one, and none of these routes moves anything or
            # sends a datagram. All but the list are refused while a run runs (the busy gate), like every route that writes a file.
            if ($urlPath -eq "/api/job/save" -and $method -eq "POST") {
                $jq = Get-JobQuery $request
                $jb = Read-JobRequestBody $request.InputStream ([int](Get-JobLimits).max_bytes)
                if (-not $jb.ok) { Send-Refusal $jb.why $jb.code; continue }
                $jt = Read-JobText $jb.bytes
                if (-not $jt.ok) { Send-Refusal $jt.why $jt.code; continue }
                $jsonBody = $jt.text
                $jobParsed = $jt.obj
                # force=1 is the page's «replace with this page»: it overwrites another writer's version ON PURPOSE, so the version it displaces is first kept
                # under jobs/.kept (Save-JobWorking, $keepDisplaced), and the write is refused when that copy cannot be made.
                $jforce = [bool]([string]$jq["force"] -ceq "1")
                $jsv = Save-JobWorking $jb.bytes ([string]$jq["base"]) $jforce $jforce $(if ([string]$jq["kind"] -ceq "auto") { "api-job-save-auto" } else { "api-job-save" })
                if (-not $jsv.ok) { Send-Refusal $jsv.why $jsv.code @{ current_rev = [string]$jsv.current_rev }; continue }
                if ([string]$jsv.kept -ne "") { Write-Journal "config.changed" "The working job was replaced by the page's version; the version it displaced is kept" @{ what = "job_replace_forced"; section = "jobs"; file = "job.json"; kept = [string]$jsv.kept; sha256 = [string]$jsv.rev } }
                # An autosave is recorded at most once every 30 s (the config watcher of the journal service keeps every version of the file).
                $jhow = $(if ([string]$jq["kind"] -ceq "auto") { "autosave" } else { "manual" })
                $jheld = [long]0
                if ($jhow -ne "autosave" -or (Test-JournalRate "job.autosave" 30 ([ref]$jheld))) { Write-JournalJobSaved $jsonBody $jobParsed "job.json" $jhow }
                Send-Json @{ success = $true; kind = "job_save"; rev = [string]$jsv.rev; bytes = [long]$jsv.bytes; modified = [string]$jsv.modified; kept = [string]$jsv.kept }
                continue
            }
            if ($urlPath -eq "/api/jobs/list") {
                Send-Json (Get-JobListView)
                continue
            }
            if ($urlPath -eq "/api/jobs/load" -and $method -eq "POST") {
                $jq = Get-JobQuery $request
                $jo = Open-JobNamed ([string]$jq["name"])
                if (-not $jo.ok) { Send-Refusal $jo.why $jo.code @{ name = [string]$jq["name"] }; continue }
                Write-Journal "config.changed" ("Job " + $jo.name + " opened as the working job") @{ what = "job_open"; section = "jobs"; file = ("jobs/" + $jo.name + ".json"); sha256 = [string]$jo.rev; kept = [string]$jo.kept }
                Send-JsonText ('{"success":true,"kind":"job_load","name":' + (ConvertTo-Json -InputObject ([string]$jo.name) -Compress) + ',"rev":"' + [string]$jo.rev + '","bytes":' + [long]$jo.bytes + ',"kept":' + (ConvertTo-Json -InputObject ([string]$jo.kept) -Compress) + ',"job":' + ([string]$jo.text).Trim() + '}')
                continue
            }
            if ($urlPath -eq "/api/jobs/save" -and $method -eq "POST") {
                $jq = Get-JobQuery $request
                $jb = Read-JobRequestBody $request.InputStream ([int](Get-JobLimits).max_bytes)
                if (-not $jb.ok) { Send-Refusal $jb.why $jb.code; continue }
                $jt = Read-JobText $jb.bytes
                if (-not $jt.ok) { Send-Refusal $jt.why $jt.code; continue }
                $jn = Save-JobNamed ([string]$jq["name"]) $jb.bytes ([bool]([string]$jq["overwrite"] -ceq "1"))
                if (-not $jn.ok) { Send-Refusal $jn.why $jn.code @{ name = [string]$jn.name }; continue }
                Write-JournalJobSaved $jt.text $jt.obj ("jobs/" + $jn.name + ".json") "named"
                Send-Json @{ success = $true; kind = "job_save_named"; name = [string]$jn.name; rev = [string]$jn.rev; bytes = [long]$jn.bytes; modified = [string]$jn.modified; working_ok = [bool]$jn.working_ok; working_why = [string]$jn.working_why }
                continue
            }
            if ($urlPath -eq "/api/jobs/rename" -and $method -eq "POST") {
                $jq = Get-JobQuery $request
                $jr = Rename-JobNamed ([string]$jq["from"]) ([string]$jq["to"])
                if (-not $jr.ok) { Send-Refusal $jr.why $jr.code @{ name = [string]$jq["to"]; from = [string]$jq["from"] }; continue }
                Write-Journal "config.changed" ("Job " + $jr.from + " renamed to " + $jr.name) @{ what = "job_rename"; section = "jobs"; file = ("jobs/" + $jr.name + ".json"); from = [string]$jr.from }
                Send-Json @{ success = $true; kind = "job_rename"; name = [string]$jr.name; from = [string]$jr.from }
                continue
            }
            if ($urlPath -eq "/api/jobs/delete" -and $method -eq "POST") {
                $jq = Get-JobQuery $request
                $jx = Remove-JobNamed ([string]$jq["name"])
                if (-not $jx.ok) { Send-Refusal $jx.why $jx.code @{ name = [string]$jq["name"] }; continue }
                Write-Journal "config.changed" ("Job " + $jx.name + " deleted (kept under jobs/.kept)") @{ what = "job_delete"; section = "jobs"; file = ("jobs/" + $jx.name + ".json"); kept = [string]$jx.kept; kept_bak = [string]$jx.kept_bak }
                Send-Json @{ success = $true; kind = "job_delete"; name = [string]$jx.name; kept = [string]$jx.kept; kept_bak = [string]$jx.kept_bak }
                continue
            }
            # API: the history of the saved position files (P3, 2026-11-11, docs/CYCLE-DATA.md «The history of the saved files»). GET /api/history/files, /list?file=,
            # /diff?file=&version= and /export read the copies in data-history and the files themselves and write nothing; POST /api/history/restore?file=&version=&expect=
            # puts one version back (Invoke-HistoryRestore: the same validators as a normal write of that file, refused while a run holds the machine or an armed motion is in
            # progress, the current file snapshotted first, journalled as config.changed). None of them is on the run-busy allowlist: while a run is running or pausing each answers
            # run_busy, like the other routes that read a large file on this one thread. None moves anything, energises anything or sends a datagram.
            # ⚠ History keeps what was written; it cannot say a number was RIGHT. Residuals, restated: the E-stop is single-channel and needs a person; no external device
            # monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing;
            # the effect of 106r on a Z lift is unproven.
            # Each handler is wrapped: a history route that THROWS (a damaged file that no function expected) is answered history_internal_error and the loop goes on. Without it the
            # main loop's own catch would end a run that is only PAUSED (Invoke-Stop, cause cycle_fault) for a question about a file.
            if ($urlPath -eq "/api/history/files") {
                try { Send-Json (Get-HistoryFilesView) 8 }
                catch { Send-Refusal ("History could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) + " - nothing was written") "history_internal_error" }
                continue
            }
            if ($urlPath -eq "/api/history/list") {
                try {
                    $hq = Get-JobQuery $request
                    $hv = Get-HistoryListView ([string]$hq["file"])
                    if (-not $hv.ok) { Send-Refusal ([string]$hv.why) ([string]$hv.code) @{ file = [string]$hq["file"] } } else { Send-Json $hv 8 }
                } catch { Send-Refusal ("History could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) + " - nothing was written") "history_internal_error" }
                continue
            }
            if ($urlPath -eq "/api/history/diff") {
                try {
                    $hq = Get-JobQuery $request
                    $hv = Get-HistoryDiffView ([string]$hq["file"]) ([string]$hq["version"])
                    if (-not $hv.ok) { Send-Refusal ([string]$hv.why) ([string]$hv.code) @{ file = [string]$hq["file"]; version = [string]$hq["version"] } } else { Send-Json $hv 8 }
                } catch { Send-Refusal ("History could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) + " - nothing was written") "history_internal_error" }
                continue
            }
            if ($urlPath -eq "/api/history/export") {
                try { Send-Json (Get-HistoryExportView) 8 }
                catch { Send-Refusal ("History could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) + " - nothing was written") "history_internal_error" }
                continue
            }
            if ($urlPath -eq "/api/history/restore" -and $method -eq "POST") {
                $hq = Get-JobQuery $request
                $hr = $null
                try { $hr = Invoke-HistoryRestore ([string]$hq["file"]) ([string]$hq["version"]) ([string]$hq["expect"]) }
                catch { Send-Refusal ("Restore failed unexpectedly: " + (($_.Exception.Message -replace '\s+', ' ').Trim()) + " - check the file before trying again") "history_internal_error"; continue }
                if (-not $hr.ok) { Send-Refusal ([string]$hr.why) ([string]$hr.code) @{ file = [string]$hq["file"]; version = [string]$hq["version"] }; continue }
                Send-Json @{ success = $true; kind = "history_restore"; file = [string]$hr.file; version = [string]$hr.version; written = [bool]$hr.written; snapshot = [string]$hr.snapshot; sha256 = [string]$hr.sha256; previous_sha256 = [string]$hr.previous_sha256; bytes = [long]$hr.bytes }
                continue
            }
            # API: production counters and history. The page sends one record when a run finishes;
            # the server appends it to production-log.jsonl and adds it to the counters. A route
            # test (camera only, nothing picked or placed) is counted apart from real production,
            # so the board counter never counts a board that received no parts.
            if ($urlPath -eq "/api/production/record" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $jsonBody = $reader.ReadToEnd()
                $rec = $null
                try { $rec = $jsonBody | ConvertFrom-Json } catch { Send-Refusal "Production record is not valid JSON"; continue }
                $prRes = Add-ProductionRecord $rec
                if (-not $prRes.ok) { Send-Refusal ([string]$prRes.error); continue }
                Send-Json @{ success = $true; counters = $prRes.counters }
                continue
            }
            if ($urlPath -eq "/api/production/stats") {
                $recent = @()
                if (Test-Path $prodLogFile) {
                    foreach ($line in (Get-Content $prodLogFile -Tail 200 -Encoding UTF8)) {
                        if ($line.Trim()) { try { $recent += ($line | ConvertFrom-Json) } catch {} }
                    }
                }
                Send-Json @{ counters = (Get-ProductionCounters); recent = $recent }
                continue
            }
            # Zeroes the counters only; the history file is never cleared from the page.
            if ($urlPath -eq "/api/production/reset-counters" -and $method -eq "POST") {
                # What the zeroing replaces is recorded with it, so the journal keeps the counts the
                # file no longer does (and a reset is a marker, not a silent zero).
                $previous = $null
                try { $previous = Get-ProductionCounters } catch { $previous = $null }
                $c = New-ProductionCounters
                [System.IO.File]::WriteAllText($prodCountFile, ($c | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
                Write-Journal "production.counters_reset" "Production counters zeroed; production-log.jsonl is kept." @{ previous = $previous; since = $c.since }
                Send-Json @{ success = $true; counters = $c }
                continue
            }

            # The working slot as it is on disk (P2: checked, and with its revision in X-Job-Rev, which the page sends back as `base`). No file is `{}`,
            # as it always was; a file that cannot be used is refused (job_unreadable) and its bytes are kept beside it (Read-JobWorking).
            if ($urlPath -eq "/api/job/load") {
                $jl = Read-JobWorking
                if (-not $jl.ok) { Send-Refusal $jl.why $jl.code; continue }
                $response.ContentType = "application/json; charset=utf-8"
                if ([string]$jl.rev -ne "") { $response.AddHeader("X-Job-Rev", [string]$jl.rev) }
                $bytes = $jl.bytes
                $response.ContentLength64 = $bytes.Length
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
                $response.Close()
                continue
            }

            # 22. API: Get Calibration Data (12 Nozzles + Camera Center)
            # ⚠ A file that is there but cannot be read is refused, never replaced (Read-CalibFile):
            # the seeds below are written only when there is no file at all, and no .bak or .tmp of
            # one either. A file still in the old top-camera frame is re-expressed in the nozzle_1
            # frame here, once, and the old file is kept as nozzle-calibration.top_camera_legacy.json
            # (Convert-CalibToNozzle1Frame, Write-CalibFile).
            # Plan step 19 (review): this read is on the busy allowlist, so while a run is running or pausing it must change no file the run
            # reads: the answer is the same, the re-expression and the seeds are made in the answer only, and the file is left as it is
            # (the next read after the run, or while it is paused, writes them). A run's resume compares the calibration file's hash
            # with the one it started on (run_files_changed), so a write behind it would be seen, but it is better not to make one.
            if ($urlPath -eq "/api/calibration/get") {
                $calRunBusy = [bool](Test-RunBusy)
                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem ([string]$rd.code); continue }
                $data = $rd.data
                if ($data -and (Convert-CalibToNozzle1Frame $data)) {
                    $why = ""
                    if ($calRunBusy) { $why = "a run is in progress, so the file was not rewritten" } else { $why = Write-CalibFile $data }
                    $tl = $data.top_link
                    if ($why) {
                        $machineState.last = "Nozzle calibration re-expressed relative to nozzle 1 for this read only - " + $why
                    } elseif ($tl) {
                        $machineState.last = "Nozzle calibration moved to the nozzle_1 frame: nozzle 1's imprint (X " + $tl.x_mm + ", Y " + $tl.y_mm + " mm) is now top_link; the old file is nozzle-calibration.top_camera_legacy.json"
                    } else {
                        $machineState.last = "Nozzle calibration moved to the nozzle_1 frame; the old file is nozzle-calibration.top_camera_legacy.json"
                    }
                }
                if (-not $data) {
                    # No file yet: nominal placeholders only. Nothing here is measured, so nothing is
                    # marked calibrated (CLAUDE.md head.rs: "an invented offset is a fabricated calibration").
                    $nozzlesObj = @{}
                    for ($i = 1; $i -le $headCfg.nozzle_count; $i++) {
                        $letter = $nozzleLetters[$i]
                        # Seeded from the factory head table, not from an invented pitch.
                        $pitchOffset = if ($factoryNozzleOffsetsX.ContainsKey($i)) { [double]$factoryNozzleOffsetsX[$i] } else { ($i - 1) * 22.0 }
                        $yOffset = if ($factoryNozzleOffsetsY.ContainsKey($i)) { [double]$factoryNozzleOffsetsY[$i] } else { 0.0 }
                        $nozzlesObj["$i"] = @{
                            id = $i
                            letter = $letter
                            offset_x_mm = [Math]::Round($pitchOffset, 3)
                            offset_y_mm = [Math]::Round($yOffset, 3)
                            wobble_um = $null
                            wobble_phase_deg = $null
                            focus_z_steps = 600
                            tip_type = "unknown"
                            offset_source = (Get-FactoryOffsetSource $i)
                            calibrated = $false
                            certified_0201 = $false
                            last_cal = $null
                        }
                    }
                    # The factory table is relative to nozzle 1 (its nozzle 1 is 0, 0): nozzle_1 frame.
                    $data = @{
                        offset_frame = "nozzle_1"
                        bottom_camera_center = @{ x_mm = 210.0; y_mm = 55.0; set_by_operator = $false }
                        nozzles = $nozzlesObj
                        last_updated = (Get-Date).ToString("o")
                    }
                    if (-not $calRunBusy) { [void](Write-CalibFile $data) }
                }
                Send-Json $data
                continue
            }

            # 22b. API: Re-stamp the nozzles that are STILL EXACTLY the factory seed (P1, 2026-11-11: "saved positions stay saved").
            # It used to overwrite every nozzle that was not `calibrated` and whose source did not begin "imprint" or "bottom camera", which
            # took an offset measured and applied without a focus depth (apply-offsets keeps calibrated false then) and any hand edit with
            # another source text. Now a nozzle is overwritten ONLY when Get-FactorySeedState says it is the seed: its offset_source begins
            # with its own factory source text, its X and Y equal the factory table's, and it is not calibrated. Every other nozzle is KEPT, and
            # the answer lists it under `kept` with the reason (code and sentence), so nothing is changed without being named. A file the
            # operator has edited, measured or re-expressed is therefore not touched by this button at all. Nothing is written when nothing
            # would change (no .bak churn). Moves nothing, energises nothing, and sends nothing to a board.
            # ⚠ A factory offset is NOT measured. Residuals, restated: the E-stop is single-channel and needs a person; no external device
            # monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the
            # vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
            if ($urlPath -eq "/api/calibration/seed-from-factory" -and $method -eq "POST") {
                # Read and written through the same helpers as every other writer of the file: the
                # factory seeds are relative to nozzle 1, so they go into a nozzle_1-frame file only.
                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem ([string]$rd.code); continue }
                $data = $rd.data
                if (-not $data) { Send-Refusal "No calibration file yet - open the calibration tab once so it is created"; continue }
                $seedConverted = [bool](Convert-CalibToNozzle1Frame $data)

                $seeded = @()
                $kept = @()
                $seedChanged = $false
                for ($i = 1; $i -le $headCfg.nozzle_count; $i++) {
                    $nKey = "$i"
                    $n = $null
                    if ($data.nozzles) { $n = $data.nozzles.$nKey }
                    $ss = Get-FactorySeedState $n $i
                    if (-not $ss.seed) {
                        $kept += ,([ordered]@{ nozzle = $i; code = [string]$ss.state; reason = [string]$ss.why })
                        continue
                    }
                    # Exactly the seed already: re-stamped with the table's own values. Only a differing source text (a suffix the file
                    # conversion appended) is a change; the values are equal by the test above.
                    $wantSrc = Get-FactoryOffsetSource $i
                    if ([string]$n.offset_source -cne $wantSrc) { $seedChanged = $true }
                    # Add-Member: an entry saved without one of these fields would throw on assignment.
                    Add-Member -InputObject $n -NotePropertyName offset_x_mm -NotePropertyValue ([Math]::Round([double]$factoryNozzleOffsetsX[$i], 3)) -Force
                    Add-Member -InputObject $n -NotePropertyName offset_y_mm -NotePropertyValue ([Math]::Round([double]$factoryNozzleOffsetsY[$i], 3)) -Force
                    Add-Member -InputObject $n -NotePropertyName offset_source -NotePropertyValue $wantSrc -Force
                    Add-Member -InputObject $n -NotePropertyName calibrated -NotePropertyValue $false -Force
                    $seeded += $i
                }
                $keptText = @()
                foreach ($k in $kept) { $keptText += ("nozzle " + $k.nozzle + ": " + $k.reason) }
                $wrote = $false
                if ($seedChanged -or $seedConverted) {
                    Add-Member -InputObject $data -NotePropertyName last_updated -NotePropertyValue ((Get-Date).ToString("o")) -Force
                    $why = Write-CalibFile $data
                    if ($why) { Send-Refusal ("Calibration not saved: " + $why); continue }
                    $wrote = $true
                }
                $machineState.last = "Factory offsets: " + $seeded.Count + " nozzle(s) were still exactly the factory seed" + $(if ($wrote) { " and were re-stamped" } else { " (nothing to change, nothing written)" }) + "; " + $kept.Count + " nozzle(s) kept as they are" + $(if ($kept.Count -gt 0) { " (" + ($keptText -join "; ") + ")" } else { "" })
                Send-Json @{ success = $true; seeded = $seeded; kept = $kept; written = $wrote; message = $machineState.last }
                continue
            }

            # 23. API: Save Calibration Data
            # The page sends the whole file. Until 2026-10-18 it was written verbatim, so a body cut
            # short emptied the file. Now it must be a calibration (JSON with nozzles, in a frame this
            # server knows) before anything is written, and the old file is kept as .bak.
            # In the nozzle_1 frame nozzle 1's offset is 0 by definition: an imprint written there
            # (the old wizard's step 1) would shift every other nozzle by it, so it is refused.
            if ($urlPath -eq "/api/calibration/save" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $jsonBody = $reader.ReadToEnd()
                $data = $null
                try { $data = $jsonBody | ConvertFrom-Json } catch { $data = $null }
                # Get-CalibBodyProblem: the checks this route has always made (valid calibration JSON in a known frame; nozzle 1's offset 0 in the nozzle_1 frame), now one
                # function so that a history restore is held to the same ones (P3).
                $calBodyProblem = Get-CalibBodyProblem $data
                if ($calBodyProblem) { Send-Refusal $calBodyProblem; continue }
                # A body still in the old frame (a page that read the file before it was converted)
                # is converted the same way before it is written.
                [void](Convert-CalibToNozzle1Frame $data)
                # P1 (2026-11-11, "saved positions stay saved"), the audit of this route. It writes the page's WHOLE copy, so a page that read
                # the file before a measurement was applied (a second tab, a vision session's apply-offsets) would write the older figures back
                # without a word. Two things are done about that, neither of which changes what a deliberate save does:
                #   - a nozzle whose stored offset is a MEASUREMENT or an operator's own (calibrated, or a source that is not the factory file's:
                #     Get-FactorySeedState) is REFUSED when the body would write it back as exactly the factory seed (nozzle_measured_to_seed). No
                #     page flow does that on purpose: the factory seed is restored only by the seed route, which never touches such a nozzle;
                #   - every such nozzle whose offsets, source or calibrated flag the save changes is listed in the answer (`changed`, with the
                #     old and the new figures) and counted in the last message, so a changed measurement is never silent.
                # Nothing else is checked here: the page remains free to save any valid calibration. A file that cannot be read is left to
                # Write-CalibFile, which refuses it.
                $saveChanged = @()
                $saveCur = Read-CalibFile
                if (-not $saveCur.problem -and $saveCur.data -and $saveCur.data.nozzles) {
                    [void](Convert-CalibToNozzle1Frame $saveCur.data)
                    $saveLost = ""
                    # Only a MEASURED or other-sourced nozzle is refused its way back to the seed; a hand-edited one (factory source text, other figures) is named in `changed`
                    # below but may be put back by a deliberate save (Test-NozzleOffsetIsNamed). The rule is Get-CalibSeedLoss, which a history restore (P3) asks of a version too.
                    $saveLoss = Get-CalibSeedLoss $saveCur.data $data
                    if ($null -ne $saveLoss) {
                        $saveLost = "nozzle " + $saveLoss.nozzle + " holds a measured or operator-set offset (" + $saveLoss.why + ") and this save would turn it back into the factory seed"
                    }
                    foreach ($sp in @($data.nozzles.PSObject.Properties)) {
                        $sk = [string]$sp.Name
                        if ($sk -notmatch '^[0-9]{1,2}$') { continue }
                        $si = [int]$sk
                        $sOld = $saveCur.data.nozzles.$sk
                        if ($null -eq $sOld -or -not (Test-NozzleOffsetIsNamed $sOld $si)) { continue }
                        $sNew = $sp.Value
                        $oldTxt = (Format-CycleNum $sOld.offset_x_mm) + "," + (Format-CycleNum $sOld.offset_y_mm) + "," + [string]$sOld.offset_source + "," + [string]($sOld.calibrated -eq $true)
                        $newTxt = $(if ($null -eq $sNew) { "gone" } else { (Format-CycleNum $sNew.offset_x_mm) + "," + (Format-CycleNum $sNew.offset_y_mm) + "," + [string]$sNew.offset_source + "," + [string]($sNew.calibrated -eq $true) })
                        if ($oldTxt -cne $newTxt) {
                            $saveChanged += ,([ordered]@{
                                nozzle = $si
                                was = [ordered]@{ offset_x_mm = $sOld.offset_x_mm; offset_y_mm = $sOld.offset_y_mm; offset_source = [string]$sOld.offset_source; calibrated = ($sOld.calibrated -eq $true) }
                                now = $(if ($null -eq $sNew) { $null } else { [ordered]@{ offset_x_mm = $sNew.offset_x_mm; offset_y_mm = $sNew.offset_y_mm; offset_source = [string]$sNew.offset_source; calibrated = ($sNew.calibrated -eq $true) } })
                            })
                        }
                    }
                    if ($saveLost) { Send-Refusal ("Calibration not saved: " + $saveLost + " - reload the calibration tab (the page's copy is older than the file) and nothing was written") "nozzle_measured_to_seed"; continue }
                }
                # H3 (2026-11-11): the bottom camera's centre is stamped with the frame it was taught in, HERE and by the server alone (Update-CalibCentreStamp, rules in
                # the comment above Get-BottomCamFrame): the datum in force (datum_set true, Get-DatumInForce) when the centre's numbers change against the stored file and the
                # centre carries no stamp of its own, the stored stamp when they do not, and never the page's own. A changed centre that carries a stamp, a placeholder, or a
                # change made with no datum in force is stored unsigned; a body with no centre object is saved as it is and the taught centre it drops is named (centre_dropped).
                # Nothing is refused for it and no number is changed. ⚠ The stamp is the datum in force when this request was received. Residuals: the E-stop is single-channel and
                # needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; 106r unproven.
                $saveStored = $null
                if (-not $saveCur.problem -and $saveCur.data) { $saveStored = $saveCur.data }
                $saveStamp = Update-CalibCentreStamp $data $saveStored
                $why = Write-CalibFile $data
                if ($why) { Send-Refusal ("Calibration not saved: " + $why); continue }
                $stampNote = ""
                if ($saveStamp.action -eq "stamped") { $stampNote = "; bottom camera centre stamped with datum " + $saveStamp.datum_id }
                elseif ($saveStamp.action -eq "unsigned" -or $saveStamp.action -eq "cleared") { $stampNote = "; bottom camera centre stored UNSIGNED (" + $saveStamp.why + ")" }
                elseif ($saveStamp.centre_dropped) { $stampNote = "; bottom camera centre DROPPED (" + $saveStamp.why + ")" }
                $machineState.last = "Nozzle calibration saved to disk" + $(if ($saveChanged.Count -gt 0) { " (" + $saveChanged.Count + " measured or operator-set nozzle(s) changed: " + (($saveChanged | ForEach-Object { [string]$_.nozzle }) -join ", ") + ")" } else { "" }) + $stampNote
                $res = @{ success = $true; message = "Calibration saved successfully"; changed = $saveChanged; centre_stamp = $saveStamp }
                Send-Json $res
                continue
            }

            # 23b. API: Apply measured offsets to nozzle-calibration.json (POST, JSON body):
            #   {record_id, offset_frame:"nozzle_1", datum_id?, datum_source?,
            #    bottom_camera_center:{x_mm,y_mm}?, top_link:{x_mm,y_mm,source}?,
            #    nozzles:{"n":{offset_x_mm, offset_y_mm, focus_z_steps, wobble_um, wobble_phase_deg, offset_source}}?}
            # A validated MERGE, never a whole-file save: only the nozzles listed change, and the
            # centre and top_link only when sent. Everything is checked before anything is written,
            # so a refusal leaves the file exactly as it was. Nozzles and the centre are measurements
            # and need the record_id of the measurement they came from; a top_link alone (the
            # imprint) may come without one. A listed nozzle that carries focus_z_steps becomes
            # calibrated - from then on move-to-bottom-cam LOWERS it to that depth on its own - and
            # one without keeps the calibrated flag it had, so a factory 600 steps is never switched
            # on by an offset. certified_0201 stays false: nothing here certifies a nozzle. Only
            # fitted nozzles are accepted. Moves nothing and energises nothing itself.
            # ⚠ The automatic Z-down this enables is open loop: Z height is a belief (the head board
            # acknowledges nothing), and the E-stop is single-channel and needs a person - no EDM,
            # no guard interlock. The standing residuals hold for it as for every move: no controller
            # or drive enforces a travel limit (the soft limits here are host-only, relative to this
            # session's datum); Y1/Y2 racking is undetected; and the effect of 106r on a Z lift is
            # unproven, so no software stop is known to reach that nozzle's Z lift.
            if ($urlPath -eq "/api/calibration/apply-offsets" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $jsonBody = $reader.ReadToEnd()
                $body = $null
                try { $body = $jsonBody | ConvertFrom-Json } catch { $body = $null }
                if (-not ($body -is [System.Management.Automation.PSCustomObject])) { Send-Refusal "Offsets not applied: the request is not a JSON object"; continue }
                $why = ""
                $maxFocus = [int][Math]::Round($headCfg.z_max_down_mm * $headCfg.z_pulses_per_mm)
                $items = @()
                $bcc = $body.bottom_camera_center
                $tl = $body.top_link
                if ([string]$body.offset_frame -ne "nozzle_1") { $why = "offset_frame must be nozzle_1 (every offset relative to nozzle 1)" }
                elseif ($null -ne $body.record_id -and -not ($body.record_id -is [string])) { $why = "record_id must be text" }
                elseif (($null -ne $body.nozzles -or $null -ne $bcc) -and -not ([string]$body.record_id).Trim()) { $why = "record_id is required with nozzles or bottom_camera_center - they must name the measurement they came from" }
                elseif ($null -ne $body.datum_id -and -not ($body.datum_id -is [string])) { $why = "datum_id must be text" }
                elseif ($null -ne $body.datum_source -and -not ($body.datum_source -is [string])) { $why = "datum_source must be text" }
                elseif ($null -ne $body.nozzles -and -not ($body.nozzles -is [System.Management.Automation.PSCustomObject])) { $why = "nozzles must be an object keyed by nozzle number" }
                elseif ($null -ne $bcc -and -not ((Test-FiniteNumber $bcc.x_mm 1000) -and (Test-FiniteNumber $bcc.y_mm 1000))) { $why = "bottom_camera_center needs x_mm and y_mm as finite numbers within 1000 mm" }
                elseif ($null -ne $tl -and -not ((Test-FiniteNumber $tl.x_mm 1000) -and (Test-FiniteNumber $tl.y_mm 1000))) { $why = "top_link needs x_mm and y_mm as finite numbers within 1000 mm" }
                elseif ($null -ne $tl -and $null -ne $tl.source -and -not ($tl.source -is [string])) { $why = "top_link source must be text" }
                if (-not $why -and $null -ne $body.nozzles) {
                    $seen = @()
                    foreach ($p in @($body.nozzles.PSObject.Properties)) {
                        $k = $p.Name
                        $v = $p.Value
                        if ($k -notmatch '^[0-9]{1,2}$' -or [int]$k -lt 1 -or [int]$k -gt 12) { $why = "nozzle '$k' is not 1..12"; break }
                        $nn = [int]$k
                        if ($nn -gt $headCfg.nozzle_count -or -not $nozzleLetters.ContainsKey($nn)) { $why = "nozzle $nn is not fitted"; break }
                        if ($seen -contains $nn) { $why = "nozzle $nn is listed twice"; break }
                        $seen += $nn
                        if (-not ($v -is [System.Management.Automation.PSCustomObject])) { $why = "nozzle $nn has no values"; break }
                        if (-not ((Test-FiniteNumber $v.offset_x_mm 1000) -and (Test-FiniteNumber $v.offset_y_mm 1000))) { $why = "nozzle $nn offset_x_mm / offset_y_mm must be finite numbers within 1000 mm"; break }
                        if ($nn -eq 1 -and -not ((Test-FiniteNumber $v.offset_x_mm 0) -and (Test-FiniteNumber $v.offset_y_mm 0))) { $why = "nozzle 1 offset must be 0 - the imprint goes to top_link"; break }
                        if ($null -ne $v.focus_z_steps -and -not ((Test-FiniteNumber $v.focus_z_steps $maxFocus) -and [double]$v.focus_z_steps -ge 0)) { $why = "nozzle $nn focus_z_steps must be 0.." + $maxFocus + " (z_max_down_mm x z_pulses_per_mm)"; break }
                        if ($null -ne $v.wobble_um -and -not ((Test-FiniteNumber $v.wobble_um 1000) -and [double]$v.wobble_um -ge 0)) { $why = "nozzle $nn wobble_um must be 0..1000"; break }
                        if ($null -ne $v.wobble_phase_deg -and -not (Test-FiniteNumber $v.wobble_phase_deg 360)) { $why = "nozzle $nn wobble_phase_deg must be within 360"; break }
                        if ($null -ne $v.offset_source -and -not ($v.offset_source -is [string])) { $why = "nozzle $nn offset_source must be text"; break }
                        $items += , @($nn, $v)
                    }
                }
                if (-not $why -and $items.Count -eq 0 -and $null -eq $bcc -and $null -eq $tl) { $why = "nothing to apply (no nozzles, bottom_camera_center or top_link)" }
                if ($why) { Send-Refusal ("Offsets not applied: " + $why); continue }

                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal ("Offsets not applied: " + $rd.problem) ([string]$rd.code); continue }
                if (-not $rd.exists) { Send-Refusal "Offsets not applied: there is no nozzle-calibration.json yet - open the calibration tab once so it is created"; continue }
                $data = $rd.data
                [void](Convert-CalibToNozzle1Frame $data)
                $now = (Get-Date).ToUniversalTime()
                $stamp = $now.ToString("yyyy-MM-dd'T'HH:mm", [Globalization.CultureInfo]::InvariantCulture)
                $rid = $null
                if (([string]$body.record_id).Trim()) { $rid = ([string]$body.record_id).Trim() }
                $did = $null
                if ($body.datum_id) { $did = [string]$body.datum_id }
                # H3 (2026-11-11): the centre keeps the datum the measurement session ran under (its id, which must stay: it is the SESSION's datum and not necessarily the
                # one in force now) and, when the body names it, that datum's source. Neither is taken from the machine's datum in force.
                $dsrc = $null
                if ($body.datum_source) { $dsrc = [string]$body.datum_source }
                $applied = @()
                # P1 (2026-11-11), the audit of this route: it replaces what the listed nozzles hold, which is the point of a new measurement, but
                # it did so without saying that it replaced a MEASUREMENT or an operator's own figure (calibrated, or a source that is not the
                # factory file's: Get-FactorySeedState). Those are now listed in the answer, `replaced`, with the old and the new figures, and
                # counted in the last message; what is written is exactly what it was. A nozzle that was still the factory seed or empty is not listed.
                $replaced = @()
                foreach ($it in $items) {
                    $nn = $it[0]
                    $v = $it[1]
                    $e = $data.nozzles."$nn"
                    $wasKept = $false
                    $wasFig = $null
                    if ($null -ne $e) {
                        $wasKept = [bool](Test-NozzleOffsetIsNamed $e $nn)
                        if ($wasKept) { $wasFig = [ordered]@{ offset_x_mm = $e.offset_x_mm; offset_y_mm = $e.offset_y_mm; offset_source = [string]$e.offset_source; calibrated = ($e.calibrated -eq $true) } }
                    }
                    if ($null -eq $e) {
                        $e = [pscustomobject][ordered]@{ id = $nn; letter = $nozzleLetters[$nn]; tip_type = "unknown"; calibrated = $false }
                        Add-Member -InputObject $data.nozzles -NotePropertyName "$nn" -NotePropertyValue $e -Force
                    }
                    $src = $(if ($v.offset_source) { [string]$v.offset_source } else { "bottom camera, vision calibration " + $rid })
                    $set = [ordered]@{ offset_x_mm = [double]$v.offset_x_mm; offset_y_mm = [double]$v.offset_y_mm; offset_source = $src; certified_0201 = $false; last_cal = $stamp }
                    if ($null -ne $v.focus_z_steps) {
                        $set.focus_z_steps = [int][Math]::Round([double]$v.focus_z_steps)
                        $set.calibrated = $true
                    }
                    if ($null -ne $v.wobble_um) { $set.wobble_um = [double]$v.wobble_um }
                    if ($null -ne $v.wobble_phase_deg) { $set.wobble_phase_deg = [double]$v.wobble_phase_deg }
                    foreach ($k in $set.Keys) { Add-Member -InputObject $e -NotePropertyName $k -NotePropertyValue $set[$k] -Force }
                    if ($wasKept) { $replaced += ,([ordered]@{ nozzle = $nn; was = $wasFig; now = [ordered]@{ offset_x_mm = $e.offset_x_mm; offset_y_mm = $e.offset_y_mm; offset_source = [string]$e.offset_source; calibrated = ($e.calibrated -eq $true) } }) }
                    $applied += $nn
                }
                if ($null -ne $bcc) {
                    Add-Member -InputObject $data -NotePropertyName bottom_camera_center -NotePropertyValue ([ordered]@{
                        x_mm = [double]$bcc.x_mm; y_mm = [double]$bcc.y_mm; set_by_operator = $true; frame = "nozzle_1"; datum_id = $did; datum_source = $dsrc; source = $rid
                    }) -Force
                }
                if ($null -ne $tl) {
                    $tsrc = $(if ($tl.source) { [string]$tl.source } elseif ($rid) { $rid } else { $null })
                    Add-Member -InputObject $data -NotePropertyName top_link -NotePropertyValue ([ordered]@{ x_mm = [double]$tl.x_mm; y_mm = [double]$tl.y_mm; source = $tsrc }) -Force
                }
                Add-Member -InputObject $data -NotePropertyName offset_frame -NotePropertyValue "nozzle_1" -Force
                # A top_link sent alone carries no record: the last record that did stays named.
                if ($rid) { Add-Member -InputObject $data -NotePropertyName last_record_id -NotePropertyValue $rid -Force }
                Add-Member -InputObject $data -NotePropertyName last_updated -NotePropertyValue $now.ToString("o") -Force
                $why = Write-CalibFile $data
                if ($why) { Send-Refusal ("Offsets not applied: " + $why); continue }
                $parts = @()
                if ($applied.Count) { $parts += ("nozzle(s) " + ($applied -join ", ")) }
                if ($null -ne $bcc) { $parts += "bottom camera centre" }
                if ($null -ne $tl) { $parts += "top_link" }
                $machineState.last = "Offsets applied to nozzle-calibration.json: " + ($parts -join ", ") + $(if ($rid) { " (record " + $rid + ")" } else { "" }) + $(if ($replaced.Count -gt 0) { "; replaced the measured or operator-set offsets of nozzle(s) " + (($replaced | ForEach-Object { [string]$_.nozzle }) -join ", ") } else { "" })
                Send-Json @{ success = $true; nozzles = $applied; bottom_camera_center = ($null -ne $bcc); top_link = ($null -ne $tl); record_id = $rid; replaced = $replaced; message = $machineState.last }
                continue
            }

            # 24. API: Move Nozzle over Bottom Fly Camera
            # Target = bottom_camera_center - the nozzle's offset, both in the nozzle_1 frame.
            # ⚠ Refused, never clamped: until 2026-10-18 a target outside the soft limits was moved
            # to the nearest edge, which puts the nozzle BESIDE the camera - and a calibrated nozzle
            # is then lowered onto whatever is there. And there is no nominal 20 mm pitch to fall
            # back on any more: a nozzle with no offset in the file is refused by name.
            # ⚠ A calibrated nozzle is lowered here on its own, open loop: Z height is a belief (the
            # head board acknowledges nothing), and the E-stop is single-channel and needs a person -
            # no EDM, no guard interlock. The standing residuals hold for it as for every move: no
            # controller or drive enforces a travel limit (the soft limits here are host-only); Y1/Y2
            # racking is undetected; and the effect of 106r on a Z lift is unproven, so no software
            # stop is known to reach that nozzle's Z lift.
            if ($urlPath -eq "/api/calibration/move-to-bottom-cam") {
                $noz = [int]($request.QueryString["nozzle"])
                if ($noz -lt 1 -or $noz -gt $headCfg.nozzle_count) { Send-Refusal ("Nozzle must be 1.." + $headCfg.nozzle_count); continue }
                if (-not (Test-GantryReady)) { continue }
                # The bottom-camera move is a motion: refused after an off-target move until the datum is set again (review of
                # 2026-10-21). Its own MOVEs are not otherwise changed here.
                $offRefusal = Get-GantryOffTargetRefusal
                if ($null -ne $offRefusal) { Send-Refusal $offRefusal.text $offRefusal.code; continue }
                Sync-Hardware-State

                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem ([string]$rd.code); continue }
                $cdata = $rd.data
                $cam = $null
                if ($cdata) { $cam = $cdata.bottom_camera_center }
                if (-not $cam -or $cam.set_by_operator -ne $true -or -not ((Test-FiniteNumber $cam.x_mm 1000) -and (Test-FiniteNumber $cam.y_mm 1000))) { Send-Refusal "Bottom camera centre not set by the operator yet - jog nozzle 1 over the camera and press 'set camera centre'"; continue }
                $nz = $cdata.nozzles."$noz"
                if (-not $nz -or -not ((Test-FiniteNumber $nz.offset_x_mm 1000) -and (Test-FiniteNumber $nz.offset_y_mm 1000))) { Send-Refusal "Nozzle $noz has no offset in nozzle-calibration.json"; continue }
                $zSteps = [int]$nz.focus_z_steps
                $nozCalibrated = ($nz.calibrated -eq $true)
                # H3 (2026-11-11): which frame the centre was taught in, against the datum in force, worked out BEFORE anything moves and carried by the answer
                # (bottom_cam_frame: frame same | other | unsigned | no_datum, how, why and a Persian sentence). SHOWN, never a refusal: the route moves exactly as it did, a
                # centre of another frame is not clamped, refused or shifted (the page asks its question before calling this). A centre with no stamp is «unsigned»
                # and used as it is. No motion gate is added or removed by this line. Get-BottomCamFrame, and the comment above it, say what a verdict does not mean.
                $bcNow = Get-DatumInForce
                $bcFrame = Get-BottomCamFrame $cam $bcNow.id $bcNow.source
                # Plan step 9 (review, blocking): a restarted head refuses the Z lowering that this route is for (Move-NozzleZ
                # refuses it too, but only after the gantry has moved and the light has come on). For a calibrated nozzle
                # the route is therefore refused here, before any motion, with the head's reason; nothing is sent. An
                # uncalibrated nozzle's Z is not touched, so the route runs as before. ⚠ Residuals, unchanged: the E-stop is
                # single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
                # or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing;
                # the effect of 106r on a Z lift is unproven.
                if ($nozCalibrated -and $machineState.head_needs_reset) { Send-Refusal (Get-HeadRebootedText) "head_rebooted"; continue }

                # Target gantry position so Nozzle i is over bottom camera
                $targetGantryX = [double]$cam.x_mm - [double]$nz.offset_x_mm
                $targetGantryY = [double]$cam.y_mm - [double]$nz.offset_y_mm
                if ($targetGantryX -lt $cal.x_min_safe_mm -or $targetGantryX -gt $cal.x_max_safe_mm -or $targetGantryY -lt $cal.y_min_safe_mm -or $targetGantryY -gt $cal.y_max_safe_mm) {
                    Send-Refusal ("Bottom-camera position for nozzle $noz (X=" + [Math]::Round($targetGantryX, 3) + ", Y=" + [Math]::Round($targetGantryY, 3) + ") is outside the soft limits - re-measure the nozzle offsets (step 3)")
                    continue
                }
                $safeX = $targetGantryX
                $safeY = $targetGantryY

                $bcLen = Get-GantryMoveLengthMm ($safeX - [double]$machineState.x) ($safeY - [double]$machineState.y)
                $why = Get-NozzleTravelProblem $bcLen
                if ($why) { Send-Refusal $why; continue }
                # Plan step 13: the same length is counted against the travel allowance since a nozzle went below clear, before the MOVEs.
                Add-GantryTravelSinceClear $bcLen

                $moved = $true
                $bcStopped = $false
                if ($true) {
                    $curX = [double]$machineState.x
                    $curY = [double]$machineState.y
                    $deltaX = $safeX - $curX
                    $deltaY = $safeY - $curY

                    if ([Math]::Abs($deltaX) -gt 0.005) {
                        $pulsesX = $cal.x_sign * [int][Math]::Round($deltaX * $cal.pulses_per_mm_x)
                        Set-GantryProfile 0 300
                        Zmc-Exec "MOVE($pulsesX)"
                    }
                    if ([Math]::Abs($deltaY) -gt 0.005) {
                        $pulsesY = [int][Math]::Round($deltaY * $cal.pulses_per_mm_y)
                        Set-GantryProfile 1 160
                        Zmc-Exec "MOVE($pulsesY)"
                    }
                    # MOVE does not wait. The nozzle must not come down until the gantry has arrived.
                    # The wait serves STOP (production-cycle plan step 6): a STOP ends this request
                    # here, before the light or the nozzle is touched. Its answer follows the stop core's 300 ms
                    # WDOG wait (Disable-Drives). "Arrived" means the axes were seen idle: no check is race-free, so
                    # the checks before the light and before the nozzle moves catch a STOP that came after the last
                    # poll. ⚠ Not a safety function; the standing residuals are the ones stated at /api/park.
                    $bcErr = Wait-GantryServingStop 20000 "moving to the bottom camera" "the move to the bottom camera"
                    $moved = ($bcErr -eq "")
                    $bcStopped = ($script:idleWaitOutcome -eq "stopped")
                }

                if (-not $moved -and $bcStopped) { Send-Json $machineState; continue }
                if (-not $moved) {
                    Enter-SafeState "Gantry did not reach the bottom camera within 20 s" "move_timeout"
                    Send-Json $machineState
                    continue
                }

                # Turn on Bottom Camera Red Ring LED (10190q to Gantry board)
                # A STOP that arrived since the wait ended is served before the light is turned on.
                if (Test-StopRequested) { Send-Json $machineState; continue }
                Send-Gantry-Udp "10190q"
                $machineState.lights.lower = $true

                # Lower the nozzle to the focal plane only for a nozzle whose focus height was
                # actually set by the operator; an uncalibrated nozzle stays where it is.
                $letter = $nozzleLetters[$noz].ToUpper()
                if ($nozCalibrated) {
                    # The wire command is relative: move by the difference to the focus height.
                    # A STOP that arrived since the wait ended is served before the nozzle moves.
                    if (Test-StopRequested) { Send-Json $machineState; continue }
                    $why = Move-NozzleZ $noz ($zSteps - [int]$machineState.z_heights["z_$noz"])
                    if ($why) {
                        $machineState.last = "Positioned Nozzle $noz above Bottom Camera - Z NOT lowered: $why"
                    } else {
                        $machineState.last = "Positioned Nozzle $noz ($letter) above Bottom Camera (Z=$zSteps steps, LED=ON)"
                    }
                } else {
                    $machineState.last = "Positioned Nozzle $noz ($letter) above Bottom Camera - Z NOT lowered (nozzle not calibrated)"
                }
                Sync-Hardware-State
                # H3: the state, as it always was, with the centre's frame beside it (a copy, so the verdict is never kept in the machine's own state).
                $bcAnswer = @{}
                foreach ($bcKey in $machineState.Keys) { $bcAnswer[$bcKey] = $machineState[$bcKey] }
                $bcAnswer.bottom_cam_frame = $bcFrame
                Send-Json $bcAnswer
                continue
            }

            # 25. API: Set Bottom Camera Center Reference
            # The gantry position with NOZZLE 1 centred over the bottom camera: already the nozzle_1
            # frame's bottom_camera_center, so the meaning is unchanged. What changed 2026-10-18:
            # it refuses when there is no file, or one it cannot read, instead of writing a file
            # holding nothing but the centre over it; and it assigns through Add-Member, because
            # assigning a property a parsed file does not have throws.
            # H3 (2026-11-11): it stamps the centre with the datum in force, its id AND its source (datum_source), which the frame verdict (Get-BottomCamFrame) reads
            # through the one shared comparison. Moves nothing, energises nothing and sends nothing to a board. ⚠ A stamp says which frame the centre was taught in, not
            # that it is right; «same frame» is the same Home corner, whose repeatability is NOT MEASURED. Residuals, restated:
            # the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit;
            # racking (Y1 against Y2) undetected; each vendor board acknowledges nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
            if ($urlPath -eq "/api/calibration/set-cam-center") {
                $curX = [double]$machineState.x
                $curY = [double]$machineState.y

                if (-not $machineState.datum_set) { Send-Refusal "No datum set in this session"; continue }
                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem ([string]$rd.code); continue }
                $cdata = $rd.data
                if (-not $cdata) { Send-Refusal "No calibration file yet - open the calibration tab once so it is created"; continue }
                [void](Convert-CalibToNozzle1Frame $cdata)
                Add-Member -InputObject $cdata -NotePropertyName bottom_camera_center -NotePropertyValue ([ordered]@{
                    x_mm = $curX; y_mm = $curY; set_by_operator = $true; frame = "nozzle_1"; datum_id = $machineState.datum_id
                    datum_source = $(if ([string]$machineState.datum_source -ne "") { [string]$machineState.datum_source } else { $null })
                }) -Force
                Add-Member -InputObject $cdata -NotePropertyName last_updated -NotePropertyValue ((Get-Date).ToString("o")) -Force
                $why = Write-CalibFile $cdata
                if ($why) { Send-Refusal ("Calibration not saved: " + $why); continue }

                $machineState.last = "Bottom Camera Center set to current Gantry position: X=$curX, Y=$curY mm"
                Send-Json @{ success = $true; x_mm = $curX; y_mm = $curY }
                continue
            }

            # 26. Serve Static Web Files (HTML, JS, CSS, CSV)
            $filePath = $null
            if ($urlPath -eq "/" -or $urlPath -eq "/studio" -or $urlPath -eq "/index.html") {
                $filePath = Join-Path $webuiDir "index.html"
            } elseif ($urlPath -eq "/console") {
                $filePath = Join-Path $webuiDir "operator-console.html"
            } elseif ($urlPath -eq "/legacy") {
                $filePath = Join-Path $webuiDir "placement-studio.html"
            } else {
                $cleanRel = $urlPath.TrimStart("/").Replace("/", "\")
                $candidate = Join-Path $webuiDir $cleanRel
                if (Test-Path $candidate) {
                    $filePath = $candidate
                }
            }

            if ($filePath -and (Test-Path $filePath)) {
                $ext = [System.IO.Path]::GetExtension($filePath).ToLower()
                $mime = switch ($ext) {
                    ".html" { "text/html; charset=utf-8" }
                    ".js"   { "application/javascript; charset=utf-8" }
                    ".css"  { "text/css; charset=utf-8" }
                    ".json" { "application/json; charset=utf-8" }
                    ".csv"  { "text/csv; charset=utf-8" }
                    default { "application/octet-stream" }
                }
                $response.ContentType = $mime
                $contentBytes = [System.IO.File]::ReadAllBytes($filePath)
                $response.ContentLength64 = $contentBytes.Length
                $response.OutputStream.Write($contentBytes, 0, $contentBytes.Length)
                $response.Close()
                continue
            }

            # 404
            $response.StatusCode = 404
            $msg = [System.Text.Encoding]::UTF8.GetBytes("Not Found: $urlPath")
            $response.OutputStream.Write($msg, 0, $msg.Length)
            $response.Close()

        } catch {
            $journalError = $_
            # Plan step 7: a request that failed while a run is active leaves a machine nobody has checked, so it is
            # stopped as a cycle fault, before the 500 answer goes out (the plan's order). A run exists only after
            # Start-Run, which only POST /api/run/start calls (plan step 19), so on a server that has not been given a run
            # this is not reached. That includes a throw inside a run route itself (a start that threw after it had set the
            # run, a pause or a resume): the run is stopped, and the page is told by the 500 and by the status.
            # ⚠ Not a safety function. Residuals, unchanged: the E-stop is single-channel and needs a person; no external
            # device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
            # Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
            if (Test-RunActive) { try { [void](Invoke-Stop ("server error in " + [string]$script:journalRoute) 'cycle_fault') } catch {} }
            try {
                $response.StatusCode = 500
                $err = [System.Text.Encoding]::UTF8.GetBytes("Server Error: $journalError")
                $response.OutputStream.Write($err, 0, $err.Length)
                $response.Close()
            } catch {}
            Write-JournalException $journalError ([string]$script:journalRoute) $(if ($script:journalRoute) { [string]$method } else { "" })
        }
    }

    # The tick: after every request taken in this pass. A failure in it is recorded, and the loop goes on.
    # Its records carry route 'tick' and request number 0 (Invoke-MachineTick sets them).
    try {
        Invoke-MachineTick
    } catch {
        $tickError = $_
        Write-JournalOutsideRequest "tick" { Write-JournalException $tickError "" "" }
    }
}
# With what Test-JournalRate still held back, so no ZMC execute error or cross-origin request
# goes uncounted.
Write-Journal "server.stop" "The server's request loop ended." @{ suppressed = (Get-JournalSuppressed) }

$feederSync.run = $false
try { $feederShell.Dispose() } catch {}
try { $feederRunspace.Close() } catch {}
# The listener on UDP 6666 (plan step 8): its loop ends within one receive timeout and closes the
# socket, so the port is free for the next start; waited for at most 1 s.
$boardRx.run = $false
try { if ($null -ne $boardRxHandle) { [void]$boardRxHandle.AsyncWaitHandle.WaitOne(1000) } } catch {}
try { if ($null -ne $boardRxShell) { $boardRxShell.Dispose() } } catch {}
try { if ($null -ne $boardRxRunspace) { $boardRxRunspace.Close() } } catch {}
# The second stop door (production-cycle plan step 10): its loop ends within one 50 ms poll, which closes its listener and
# its two board sockets, and the runspace is waited for at most 1 s, as the board listener's is above.
$stopSync.run = $false
try { if ($null -ne $stopSentinelHandle) { [void]$stopSentinelHandle.AsyncWaitHandle.WaitOne(1000) } } catch {}
try { if ($null -ne $stopSentinelShell) { $stopSentinelShell.Dispose() } } catch {}
try { if ($null -ne $stopSentinelRunspace) { $stopSentinelRunspace.Close() } } catch {}
$stopSync.bound = $false
# The two board sockets, last used by the request loop above.
try { if ($null -ne $script:headUdp) { $script:headUdp.Close() } } catch {}
try { if ($null -ne $script:gantryUdp) { $script:gantryUdp.Close() } } catch {}

if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
    [ZmcHardware]::ZMC_Close($zmcHandle) | Out-Null
}

# The journal last, so the shutdown above keeps its timing: the worker writes what is queued
# and spool.close, and is waited for at most 1 s.
if ($null -ne $journalSync) {
    $journalSync.run = $false
    try { if ($null -ne $journalHandle) { [void]$journalHandle.AsyncWaitHandle.WaitOne(1000) } } catch { }
    try { if ($null -ne $journalHandle -and $journalHandle.IsCompleted) { $journalShell.Dispose(); $journalRunspace.Close() } } catch { }
}