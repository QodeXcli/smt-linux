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
# The head backend (docs/HEAD-BACKEND.md sections 1 and 3.1, step S3): headplc.ps1 holds the resolver, the gate and mode checks, the
# machine-evidence latch and the refusals. It is loaded behind Test-Path, as cycle.ps1 is. ⚠ Nothing in it is a safety function, and
# the standing residuals hold: under plc the head leg of a software stop reaches no device in this step (pending decision 16).
# [Superseded in place by step S6: under plc-sim and plc-bench the head leg is fired by the stop core, the homing stop and the second stop door.]
if (Test-Path -LiteralPath (Join-Path $scriptDir 'headplc.ps1')) { . (Join-Path $scriptDir 'headplc.ps1') }
$webuiDir = Join-Path $scriptDir "smt-linux-claude-pick-and-place-software-yl6sia\webui"
if (-not (Test-Path $webuiDir)) {
    $webuiDir = Join-Path $scriptDir "webui"
}

$stateFile = Join-Path $scriptDir "machine-state.json"
# The head backend (docs/HEAD-BACKEND.md section 1.2): resolved once, here, before the first Try-ConnectZmc call, and never again while
# the process runs. No head-backend.json means vendor-udp, as before. A file that cannot be read or checked, or a headplc.ps1 that did
# not load, latches refused, and nothing falls back to vendor-udp (section 1.3). ⚠ Not a safety function: the standing residuals hold.
$script:headBackend = 'vendor-udp'
$script:headBackendWhy = 'no head-backend.json'
# Combined review fix (g1 item 1): the PLC mode the evidence latch replaces with refused (headplc.ps1), '' otherwise.
$script:headBackendPre = ''
$hbFile = Join-Path (Split-Path $stateFile) 'head-backend.json'
if (Test-Path -LiteralPath $hbFile) {
    if ($null -ne ${function:Resolve-HeadBackend}) {
        try {
            $hbRes = Resolve-HeadBackend $hbFile (Join-Path (Join-Path $scriptDir 'docs') 'HEAD-PLC-GATE.json') (Join-Path (Join-Path $scriptDir 'docs') 'SAFETY-RESIDUALS.md') $ZmcIp $GantryIp $HeadIp
            $script:headBackend = [string]$hbRes.backend
            $script:headBackendWhy = [string]$hbRes.why
        } catch { $script:headBackend = 'refused'; $script:headBackendWhy = 'resolver threw: ' + $_.Exception.Message }
    } else { $script:headBackend = 'refused'; $script:headBackendWhy = 'head-backend.json present but headplc.ps1 not loaded' }
}
# The head PLC stop leg (step S6, docs/HEAD-BACKEND.md section 6.2): started here, once, under plc-sim and plc-bench only, with the endpoint
# from head-backend.json. Under vendor-udp nothing is loaded and nothing is called. A failure leaves the head leg NOT SENT, with its reason,
# and the server runs on. Not a safety function: the standing residuals hold (single-channel E-stop, no EDM, no guard interlock, no
# controller-enforced travel limit, racking undetected, the vendor boards acknowledge nothing, the effect of 106r is unproven).
$script:headPlcStopType = ''
if ((($script:headBackend -ceq 'plc-sim') -or ($script:headBackend -ceq 'plc-bench')) -and (Test-Path -LiteralPath $hbFile)) {
    if ($null -ne ${function:Start-HeadPlcStopLeg}) {
        try { [void](Start-HeadPlcStopLeg $hbFile) } catch { $script:headPlcStopType = ''; $script:headPlcStopWhy = 'the head PLC stop leg did not start: ' + $_.Exception.Message }
    }
}
$jobFile = Join-Path $scriptDir "job.json"
# One line per finished run, and the counters the operator page shows. Kept apart so the
# counters can be zeroed for a new job or shift without losing the history.
$prodLogFile = Join-Path $scriptDir "production-log.jsonl"
$prodCountFile = Join-Path $scriptDir "production-counters.json"
# The air-run ledger (docs/SETUP-STATUS.md): one line for each air run that COMPLETED, written only by the cycle executor (Write-AirRunLedger,
# cycle.ps1) through Add-AirRunLedgerLine. The startup checklist's dry-run stage counts these lines and nothing posted from the page.
$airRunsFile = Join-Path $scriptDir "air-runs.jsonl"
$calibFile = Join-Path $scriptDir "nozzle-calibration.json"
# The production-cycle data (plan step 15, docs/CYCLE-DATA.md): feeders.json and cycle.json beside machine-state.json.
# Machine data, gitignored, and never written over an unreadable copy (Read-DataFile).
$feedersFile = Join-Path $scriptDir "feeders.json"
$cycleFile = Join-Path $scriptDir "cycle.json"
# The operator's typed readings of the air and vacuum gauges (plan step 5, Invoke-GaugeRecord). Machine data, read the same safe way.
$gaugesFile = Join-Path $scriptDir "gauges.json"
# The measured placement points of the test placement report (plan step 3, Get-TestPlacementView). Machine data like the two above.
$testPlacementFile = Join-Path $scriptDir "test-placement.json"
$testPlacementMaxParts = 500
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
    keep = @{ "stop.software" = $true; "safe_state" = $true; "stop.legs" = $true }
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

# A deep copy of a value that is about to be journalled (combined review fix, report item g1-9). Write-Journal enqueues its data by REFERENCE and the worker serialises it
# later, so a table that the main thread goes on to change (the stop's legs, whose head leg Update-HeadPlcStopVerdict edits in place when the PLC's verdict arrives) would
# be written with its LATER content, and could be enumerated by the worker while the main thread writes it. Hashtables and ordered dictionaries become new hashtables /
# ordered dictionaries, other collections become new arrays, and a string, a number, a boolean, $null or any other object is kept as it is. Never throws: a value that cannot
# be copied is returned as it was (the row is then written as before, which is the old behaviour and not a lost row). Reads nothing and sends nothing.
function Copy-JournalValue($v, [int]$depth) {
    if ($null -eq $v) { return $null }
    if ($v -is [string]) { return $v }
    if ($depth -gt 8) { return $v }
    if ($v -is [System.Collections.IDictionary]) {
        if ($v -is [System.Collections.Specialized.OrderedDictionary]) { $c = [ordered]@{} } else { $c = @{} }
        foreach ($k in @($v.Keys)) { $c[$k] = Copy-JournalValue $v[$k] ($depth + 1) }
        return $c
    }
    if ($v -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $v) { [void]$list.Add((Copy-JournalValue $item ($depth + 1))) }
        return ,$list.ToArray()
    }
    return $v
}
function Copy-JournalData($v) {
    try { return (Copy-JournalValue $v 0) } catch { return $v }
}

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
            Write-Journal "config.file_unreadable" ("machine-state.json: " + $load + ". Every value not read from it is the built-in default.") @{ file = "machine-state.json"; load = $load }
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
        Write-Journal "head.reset" ([string]$hi.msg) @{ ok = [bool]$hi.ok; homed = @($hi.homed); missing = @($hi.missing); reset_done = $hi.reset_done; reset_token = [string]$hi.reset_token; heard = @($hi.heard); heard_extra = $hi.heard_extra; since_seq = $hi.since_seq; code = [string]$hi.code; z_factor = $motionCfg.z_factor; via = $via; head_backend = [string]$script:headBackend; homed_basis = $(if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) { 'count_zero' } else { 'sensor' }) } "head"
    } catch { }
}

# What "homed" means in a head.reset row (data.homed_basis, written above, inline so that a harness that loads only Write-JournalHeadReset still writes the row) and in the homing result (report items g1-37 and r1-20, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"). Under the vendor backend a nozzle
# is "homed" when the head board reported its home sensor, so the basis is 'sensor'. Under a PLC backend there is no home sensor (decision 15): a nozzle is "homed" when its count is valid and zero, which
# is the operator's tick plus SET_COUNT 0, or a raise by the PLC count, so the basis is 'count_zero' (and the homing result's own wording, 'declared_or_counted'). Neither says that any lift is at its top.
function Get-HomingNozzleBasis {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) { return 'declared_or_counted' }
    return 'sensor'
}
# The last clause of the homing result when the head reported no problem (report item r1-20). The vendor words are the ones the route always ended with. Under a PLC backend no sensor confirmed a nozzle,
# so the words say who did: the operator's look and tick, or the PLC's count. A person's look is not a measurement, and a count is a belief (residual 13 of docs/HEAD-BACKEND.md).
function Get-HomingNozzleClause {
    if ((Get-HomingNozzleBasis) -ceq 'declared_or_counted') { return " Nozzle heights were declared by you (looked at, ticked) or raised by the PLC count; no sensor confirmed them." }
    return " Every nozzle homed on its sensor."
}

# head.reset_declared (docs/HEAD-BACKEND.md section 8.4, step S11d): the row that Invoke-HeadInitPlc built for a sequence that raised, asked for or declared a
# nozzle, written here because headplc.ps1 writes no journal row. The server has no operator identity, so the row records the route and says that the
# declaration is the operator's tick on the Reset dialog; it records no person. Under plc-sim and plc-bench only. A row proves only that the server wrote it,
# not that any lift is at its top, and it is not a safety function.
function Write-JournalHeadResetDeclared($hi) {
    if ($null -eq $journalSync) { return }
    if (([string]$script:headBackend -cne 'plc-sim') -and ([string]$script:headBackend -cne 'plc-bench')) { return }
    try {
        if ($null -eq $hi) { return }
        $row = $hi.journal
        if ($null -eq $row) { return }
        # Combined review fix (report item g1-37): data.via of this row is the init source ('reset' for the Reset homing cycle, 'z-home' for /api/head/z-home), which is not the vocabulary
        # of head.reset's data.via ('homing', 'api/head/z-home'). data.route says the same thing in head.reset's words, so one query joins the two rows; via is left as it was.
        try {
            $rd = $row.data
            if ($null -ne $rd) {
                $rt = ''
                if ([string]$rd['via'] -ceq 'reset') { $rt = 'homing' } elseif ([string]$rd['via'] -ceq 'z-home') { $rt = 'api/head/z-home' }
                $rd['route'] = $rt
            }
        } catch { }
        Write-Journal "head.reset_declared" ([string]$row.text) $row.data "head"
    } catch { }
}

# head.plc_link and head.plc_fault (docs/HEAD-BACKEND.md section 8.4; combined review fix, report item g1-33). The two kinds were registered at step S8b and nothing wrote them, and the safe
# state's own rows are written only while the machine is armed, so a link that went down or a PLC that restarted while the machine was not armed (the usual state during a Reset and a Z
# homing) left a head.plc_ticket LOST or REFUSED row with no cause on record. Called by the tick (Update-HeadPlcLink) once per pass, armed or not, and it writes:
#   head.plc_link  one row when the link state (the sidecar's LINK line, $hl.linkUp) differs from the state the last row stood for, and one row for each RESTART line the link read;
#   head.plc_fault one row when the ST names a fault (FAULT not zero) or a watchdog trip (state WDOG_TRIPPED or cause WATCHDOG) that the last row did not, and one row when BOOT_COUNT
#                  is not the one the last ST showed. STOP_LATCHED alone is not a fault here: a stop this server took latches the PLC by design.
# Rate limit: a row of a kind is written at most once a second, and a state that changed inside that second is written at the first tick after it (the net change, not each flap),
# so a link that flaps does not fill the journal. Each row says whether the machine was armed; the Persian title of head.plc_fault says "in ARM state" and a row written disarmed
# carries data.armed false (the wording is the owner's to review). A row records what the link and the ST said when the server read them. It is a record, not a stop, not a
# measurement of the PLC and not a safety function. Under plc-sim and plc-bench only.
function Write-JournalHeadPlcLinkRows([bool]$armed) {
    if ($null -eq $journalSync) { return }
    if (([string]$script:headBackend -cne 'plc-sim') -and ([string]$script:headBackend -cne 'plc-bench')) { return }
    try {
        $hl = $script:headLink
        if ($null -eq $hl) { return }
        $now = [double](Get-MonoMs)
        $minMs = 1000.0
        # The link state.
        $cur = 'down'
        if ([bool]$hl.linkUp) { $cur = 'up' }
        $was = [string]$script:headPlcLinkRowState
        if ($was -eq '') { $was = 'down' }
        $lastAt = -1.0
        if ($null -ne $script:headPlcLinkRowAtMs) { $lastAt = [double]$script:headPlcLinkRowAtMs }
        if (($cur -cne $was) -and (($lastAt -lt 0) -or (($now - $lastAt) -ge $minMs))) {
            $script:headPlcLinkRowState = $cur
            $script:headPlcLinkRowAtMs = $now
            $why = [string]$hl.linkWhy
            $txt = 'Head PLC link ' + $cur + ' (it was ' + $was + ').'
            if (($cur -ceq 'down') -and ($why -ne '')) { $txt = 'Head PLC link down (it was up): ' + $why + '.' }
            Write-Journal "head.plc_link" $txt @{ event = ('link_' + $cur); state = $cur; was = $was; why = $why; contract_mismatch = [bool]$hl.contractBad; armed = $armed; head_backend = [string]$script:headBackend } "head"
        }
        # A RESTART line the link read (the PLC restarted, or the first link's classification). One row for each line, told apart by the time the server read it.
        $rs = $hl.restart
        if ($null -ne $rs) {
            $rsAt = [double]$rs.atMs
            $seenAt = -1.0
            if ($null -ne $script:headPlcRestartRowAtMs) { $seenAt = [double]$script:headPlcRestartRowAtMs }
            $rsLast = -1.0
            if ($null -ne $script:headPlcRestartRowWrittenMs) { $rsLast = [double]$script:headPlcRestartRowWrittenMs }
            if (($rsAt -ne $seenAt) -and (($rsLast -lt 0) -or (($now - $rsLast) -ge $minMs))) {
                $script:headPlcRestartRowAtMs = $rsAt
                $script:headPlcRestartRowWrittenMs = $now
                $rf = @{}
                foreach ($k in @($rs.fields.Keys)) { $rf[[string]$k] = [string]$rs.fields[$k] }
                Write-Journal "head.plc_link" 'Head PLC restart reported on the link (a RESTART line).' @{ event = 'restart'; fields = $rf; armed = $armed; head_backend = [string]$script:headBackend } "head"
            }
        }
        # The newest ST: a fault, a watchdog trip, a BOOT_COUNT that is not the last one seen.
        $stn = $hl.st
        if (($null -ne $stn) -and ($null -ne $stn.fields)) {
            $f = $stn.fields
            $fault = [long]0
            if ([regex]::IsMatch([string]$f['fault'], '^[0-9]{1,18}$')) { $fault = [long][string]$f['fault'] }
            $state = [string]$f['state']
            $cause = [string]$f['cause']
            $tripped = (($state -ceq 'WDOG_TRIPPED') -or ($cause -ceq 'WATCHDOG'))
            $key = ''
            if (($fault -ne 0) -or $tripped) { $key = 'fault=' + [string]$fault + ';state=' + $state + ';cause=' + $cause }
            $lastKey = [string]$script:headPlcFaultRowKey
            $fAt = -1.0
            if ($null -ne $script:headPlcFaultRowAtMs) { $fAt = [double]$script:headPlcFaultRowAtMs }
            if ($key -cne $lastKey) {
                if ($key -eq '') {
                    $script:headPlcFaultRowKey = ''
                } elseif (($fAt -lt 0) -or (($now - $fAt) -ge $minMs)) {
                    $script:headPlcFaultRowKey = $key
                    $script:headPlcFaultRowAtMs = $now
                    $txt = 'Head PLC reports a fault: FAULT ' + [string]$fault + ', state ' + $state + ', cause ' + $cause + '.'
                    if ($tripped -and ($fault -eq 0)) { $txt = 'Head PLC reports a watchdog trip: state ' + $state + ', cause ' + $cause + '.' }
                    Write-Journal "head.plc_fault" $txt @{ event = 'fault'; fault = $fault; state = $state; cause = $cause; fcode = [string]$f['fcode']; armed = $armed; head_backend = [string]$script:headBackend } "head"
                }
            }
            $boot = [long]-1
            if ([regex]::IsMatch([string]$f['boot'], '^[0-9]{1,18}$')) { $boot = [long][string]$f['boot'] }
            $seenBoot = [long]-1
            if ($null -ne $script:headPlcBootSeen) { $seenBoot = [long]$script:headPlcBootSeen }
            if ($boot -ge 0) {
                if (($seenBoot -ge 0) -and ($boot -ne $seenBoot)) {
                    $bAt = -1.0
                    if ($null -ne $script:headPlcBootRowAtMs) { $bAt = [double]$script:headPlcBootRowAtMs }
                    if (($bAt -lt 0) -or (($now - $bAt) -ge $minMs)) {
                        $script:headPlcBootRowAtMs = $now
                        $script:headPlcBootSeen = $boot
                        Write-Journal "head.plc_fault" ('Head PLC BOOT_COUNT changed from ' + [string]$seenBoot + ' to ' + [string]$boot + ' (the PLC restarted).') @{ event = 'boot_count_changed'; boot_was = $seenBoot; boot = $boot; armed = $armed; head_backend = [string]$script:headBackend } "head"
                    }
                } elseif ($seenBoot -lt 0) {
                    $script:headPlcBootSeen = $boot
                }
            }
        }
    } catch { }
}

# head.z_suspect (docs/HEAD-BACKEND.md section 8.4, step S11e): one row for each event that marked a nozzle suspect and one for each Reset declaration that cleared a mark,
# built by headplc.ps1 (Add-HeadPlcSuspectRow queues it; headplc.ps1 writes no journal row) and written here. data.event is mark or clear and data.cause names the cause;
# an estop_proxy cause is a GUESS about an event the server saw, not a reading of the E-stop. Under plc-sim and plc-bench only. A row proves only that the server wrote
# it. It is not a safety function, and it does not say that any lift is where its count says.
function Write-JournalHeadZSuspect($row) {
    if ($null -eq $journalSync) { return }
    if (([string]$script:headBackend -cne 'plc-sim') -and ([string]$script:headBackend -cne 'plc-bench')) { return }
    try {
        if ($null -eq $row) { return }
        Write-Journal "head.z_suspect" ([string]$row.text) $row.data "head"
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
function Write-JournalJobSaved([string]$body, $parsed) {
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
        Write-Journal "job.saved" ("job.json written: " + $bytes.Length + " bytes.") @{ file = "job.json"; sha256 = $sha; bytes = $bytes.Length; name = $name }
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
    # The head backend (docs/HEAD-BACKEND.md section 1.2): under plc-sim and plc-bench no machine may be connected, so this refuses
    # before any ping or ZMC call, for all four of its callers. The refusal is journaled once, not on every try.
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        $zmcRefusal = 'ZMC connection refused: head backend ' + [string]$script:headBackend + ' forbids a machine'
        if ([string]$script:zmcRefusalText -cne $zmcRefusal) { $script:zmcRefusalText = $zmcRefusal; Write-JournalZmcConnect $false $null $zmcRefusal }
        return $false
    }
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

# ------------------------------------------------------------ the gantry token, server side (step S10b; docs/HEAD-BACKEND.md sections 5.1 to 5.4)
# Under plc-sim and plc-bench only. Under vendor-udp none of this sends or waits, and the backstop in Zmc-Exec does nothing. The token is a host rule:
# it is enforced here (the Zmc-Exec backstop and the request and release functions) and in the sidecar (GantryArbiter). Nothing on the ZMC, the head
# PLC or a drive enforces it, and a second process or a direct ZMC call that does not pass the backstop bypasses it.
# WARNING: not a safety function. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is
# no external device monitoring and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected.

# The token state, main thread only. held: the sidecar granted G and it is not yet released. gepoch: the epoch of that grant. tokId: the id of the TOK
# out (0 when none). tokSentStops and stops: the stop count when that TOK was sent, and the count now. grantMs: when the grant was taken (-1 before any).
# orphan: the epoch of a grant that is to be released once the gantry is idle, or -1. lastDenyWhy: the reason of the last denial, for the text.
$script:gantryToken = @{ held = $false; gepoch = [long]0; tokId = [long]0; tokSentStops = [long]0; stops = [long]0; grantMs = [double]-1.0; orphan = [long]-1; lastDenyWhy = '' }
# The time (Get-MonoMs) of the last gantry MOVE that the backstop let through; -1 before any. The settle time counts from the later of it and the grant.
$script:gantryLastMoveMs = -1.0
# The raw motion verbs that the backstop holds back (docs/HEAD-BACKEND.md section 5.1). CONNECT( is not one of them, on purpose.
$script:gantryMotionVerbPattern = '(?i)\b(MOVE\w*|VMOVE|FORWARD|REVERSE|DATUM|CONNPATH|CAMBOX|CAM|MOVELINK|MOVESLINK|MHELICAL|MSPHERICAL|ADDAX)\s*\('

# Whether a command is a raw motion verb that the backstop holds back (section 5.1). Pure: it reads the pattern above and sends nothing.
function Test-ZmcMotionVerb([string]$cmd) {
    return ([string]$cmd -match $script:gantryMotionVerbPattern)
}

function Test-GantryTokenMode {
    return (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench'))
}

function Test-GantryTokenHeld { return [bool]$script:gantryToken.held }

function Test-GantryTokenBusy { return ([long]$script:gantryToken.tokId -gt 0) }

function Get-GantryTokenLastDenyWhy { return [string]$script:gantryToken.lastDenyWhy }

# The executor's denial bound and the route's wait, in ms (section 5.1). The constants live in headplc.ps1 with the other token constants.
function Get-GantryTokenWaitMs {
    if ($null -ne $script:headPlcTokenWaitMs) { return [double]$script:headPlcTokenWaitMs }
    return 1000.0
}
function Get-GantryTokenRouteMs {
    if ($null -ne $script:headPlcTokenRouteMs) { return [double]$script:headPlcTokenRouteMs }
    return 300.0
}

# The refusal a gantry move answers with when the token is not granted (code gantry_token). English only: its Persian text is step S13's.
# Regression review fix (rank 14, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: server"): the sentence after the reason names the party that waits. The
# gantry's callers (every MOVE route, the executor's move op) pass no side and get the gantry move's sentence, byte for byte as before. The executor's Z down, which faults after
# it waited for G to be released and for no TOK to be out, passes 'z_down' and gets the Z down's. A side other than 'z_down' reads as none. The code, the opening words (which
# journal_store.py's gantry_token rule reads) and the reason are the same for both. Wording only: nothing here decides a refusal.
function New-GantryTokenRefusal([string]$why, [string]$side = '') {
    $waits = 'A gantry move waits until every Z is up and no Z is moving.'
    if ($side -ceq 'z_down') { $waits = 'A Z down waits until the gantry is idle and G is released.' }
    return (New-ActuatorRefusal ('The gantry token was not granted (' + $why + '). ' + $waits + ' Nothing was sent.') 'gantry_token')
}

# Whether the last Zmc-Exec call was refused by the backstop for want of the token.
function Test-ZmcRefusedByToken {
    if ($null -eq $script:zmcLast) { return $false }
    return ([string]$script:zmcLast.refused -ceq 'gantry_token')
}

# The settle time (plc.gantry_settle_ms, default 150): the gantry must have been still this long after its last MOVE before G is released.
function Get-GantrySettleMs {
    $v = $null
    try { if ($null -ne $script:headPlcCfg) { $v = $script:headPlcCfg.gantry_settle_ms } } catch { $v = $null }
    $d = 0.0
    if (([string]$v -ne '') -and [double]::TryParse([string]$v, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d) -and ($d -ge 0.0) -and ($d -le 60000.0)) { return $d }
    return 150.0
}

# How long the executor's z_down waits for G before it gives up (report item g1-15, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): the token wait plus the settle time. The tick
# releases G only once the gantry has been still for the settle time after its last MOVE, so a wait that did not include it gave up before a legal setting (up to 60000 ms) could ever release G, and every
# production run faulted. The wait sends nothing; Get-GantryTokenWaitMs itself is unchanged (it also bounds a denied gantry TOK, which has nothing to do with the settle time).
function Get-GantryZDownWaitMs {
    return ([double](Get-GantryTokenWaitMs) + [double](Get-GantrySettleMs))
}

# Whether the Y2 follower is linked and still (section 5.2, item 3): LINK_AXIS(2) = 1 and VP_SPEED(2) = 0. An unreadable flag is false.
function Test-GantryY2Still {
    if (-not $controllerConnected) { return $false }
    $link = Read-ZmcInteger "?LINK_AXIS(2)"
    if (($null -eq $link) -or ([long]$link -ne 1)) { return $false }
    $vp = Read-ZmcInteger "?VP_SPEED(2)"
    if ($null -eq $vp) { return $false }
    return ([long]$vp -eq 0)
}

# Whether the gantry has been still for the settle time since the later of its last MOVE and the last grant (section 5.1).
function Test-GantrySettled([double]$nowMs) {
    $since = [double]$script:gantryLastMoveMs
    if ([double]$script:gantryToken.grantMs -gt $since) { $since = [double]$script:gantryToken.grantMs }
    if ($since -lt 0.0) { return $true }
    return (($nowMs - $since) -ge (Get-GantrySettleMs))
}

# The release conditions of section 5.1 that the server reads from the ZMC: no gantry move awaits its arrival, axes 0 and 1 are idle, Y2 is linked and
# still, and the settle time has passed. An unreadable flag is false. Reads the ZMC; sends nothing.
function Test-GantryIdleAttested([double]$nowMs) {
    if ($null -ne $script:gantryTarget) { return $false }
    if (-not (Test-AxesIdle)) { return $false }
    if (-not (Test-GantryY2Still)) { return $false }
    return (Test-GantrySettled $nowMs)
}

# Takes the answer to the TOK out, if the link has read one (Get-HeadPlcTokAnswer). A GRANT is held, unless a stop was carried out after the TOK was
# sent: then the grant names an epoch the sidecar has moved past, it is an orphan, it is not held here, and the tick releases it once the gantry is idle.
# A DENY is recorded with its reason. Returns 'GRANT', 'DENY' (an orphan counts as DENY: it is not granted here), or '' when no answer has come.
function Read-GantryTokAnswer {
    $gt = $script:gantryToken
    $id = [long]$gt.tokId
    if ($id -le 0) {
        # Combined review fix (report item r1-28, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): no TOK is out, so an answer that is still in the link's table is for a TOK
        # whose id this state no longer holds (the link was lost with the TOK out, the state was reset, and the sidecar then answered). A GRANT among them means the sidecar holds G with no owner
        # here, so it is recorded as an orphan, which the tick releases with a REL once the gantry is attested idle, as a grant for a TOK sent before a stop is released. A DENY is dropped.
        # Nothing is granted to anything and no frame is sent here.
        if ((Test-GantryTokenMode) -and ($null -ne $script:headLink) -and ($null -ne $script:headLink.tokenAnswers) -and ($script:headLink.tokenAnswers.Count -gt 0)) {
            foreach ($uk in @($script:headLink.tokenAnswers.Keys)) {
                $ua = $script:headLink.tokenAnswers[$uk]
                [void]$script:headLink.tokenAnswers.Remove($uk)
                if (($null -ne $ua) -and ([string]$ua.verb -ceq 'GRANT')) {
                    $ugs = ''
                    try { $ugs = [string]$ua.fields['gepoch'] } catch { $ugs = '' }
                    if ([regex]::IsMatch($ugs, '^[0-9]{1,18}$')) { $gt.orphan = [long]$ugs; $gt.lastDenyWhy = 'a grant arrived for a request this state no longer held, so it is released' }
                }
            }
        }
        return ''
    }
    $a = $null
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Get-HeadPlcTokAnswer})) {
        try { $a = Get-HeadPlcTokAnswer $id } catch { $a = $null }
    }
    $verb = ''
    if ($null -ne $a) { $verb = [string]$a.verb }
    if ($verb -ceq '') { return '' }
    $gt.tokId = [long]0
    if ($verb -ceq 'GRANT') {
        if ([long]$gt.tokSentStops -ne [long]$gt.stops) {
            $gt.orphan = [long]$a.gepoch
            $gt.lastDenyWhy = 'a stop was carried out after the request, so its grant is released'
            return 'DENY'
        }
        $gt.held = $true
        $gt.gepoch = [long]$a.gepoch
        $gt.grantMs = [double](Get-MonoMs)
        $gt.lastDenyWhy = ''
        return 'GRANT'
    }
    $why = [string]$a.why
    if ([int]$a.ax -ge 0) { $why = $why + ' on axis ' + [string]$a.ax }
    $gt.lastDenyWhy = $why
    return 'DENY'
}

# Sends TOK want=G when none is out (Submit-HeadPlcTok). Returns 'sent', or why it was not sent. Nothing is waited for.
function Send-GantryTokRequest {
    if (Test-GantryTokenBusy) { return 'sent' }
    $t = $null
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Submit-HeadPlcTok})) {
        try { $t = Submit-HeadPlcTok } catch { $t = @{ ok = $false; id = [long]0; why = 'exception' } }
    }
    if ($null -eq $t) { return 'no_link' }
    if (-not [bool]$t.ok) { return [string]$t.why }
    $script:gantryToken.tokId = [long]$t.id
    $script:gantryToken.tokSentStops = [long]$script:gantryToken.stops
    return 'sent'
}

# Whether a Z move that has not reached DONE is pending on the server (section 5.1). A failure reads as pending: the request then refuses.
function Test-GantryPendingZ {
    $tickets = $null
    if ($null -ne $script:headLink) { $tickets = $script:headLink.tickets }
    # Combined review fix (g1 item 4): the newest fresh status lets a move that a stop aborted (ACKED for good) stop counting as pending once the axis shows idle. With no
    # fresh status, or an error reading it, every ACKED move counts, as before.
    $pendFields = $null
    if ($null -ne ${function:Get-HeadPlcFreshFields}) { try { $pendFields = Get-HeadPlcFreshFields } catch { $pendFields = $null } }
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Test-HeadPlcAnyZPending})) {
        try { return [bool](Test-HeadPlcAnyZPending $tickets $pendFields) } catch { return $true }
    }
    return $false
}

# The route's request for G (section 5.1, Request-GantryToken). Returns $null when the server holds G, else the refusal to answer with (code
# gantry_token). It refuses at once while a Z move is pending on the server, with no round trip. Otherwise it sends TOK want=G when none is out, and
# waits up to 300 ms, serving a STOP (Test-StopRequested renews the lease). Under vendor-udp it returns $null and sends nothing.
function Request-GantryToken {
    if (-not (Test-GantryTokenMode)) { return $null }
    [void](Read-GantryTokAnswer)
    if (Test-GantryTokenHeld) { return $null }
    if (Test-GantryPendingZ) { return (New-GantryTokenRefusal 'a Z move is pending on the server') }
    $sent = Send-GantryTokRequest
    if ($sent -cne 'sent') { return (New-GantryTokenRefusal ('TOK not sent: ' + $sent)) }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $got = Read-GantryTokAnswer
        if (Test-GantryTokenHeld) { return $null }
        if ($got -ceq 'DENY') { return (New-GantryTokenRefusal (Get-GantryTokenLastDenyWhy)) }
        if ($sw.ElapsedMilliseconds -ge (Get-GantryTokenRouteMs)) { break }
        if (Test-StopRequested) { return (New-GantryTokenRefusal 'a STOP was carried out while the request waited') }
        Start-Sleep -Milliseconds 10
    }
    return (New-GantryTokenRefusal ('no answer within ' + [string][int](Get-GantryTokenRouteMs) + ' ms'))
}

# Releases G (section 5.1). The local hold is cleared before REL is sent, so no MOVE passes the backstop after the release. The caller has attested
# the gantry idle. Returns the send's result.
function Send-GantryTokRelease {
    $gt = $script:gantryToken
    $ge = [long]$gt.gepoch
    $gt.held = $false
    $r = 'no_link'
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Send-HeadPlcRel})) {
        try { $r = [string](Send-HeadPlcRel $ge $true ([long]0)) } catch { $r = 'exception' }
    }
    return $r
}

# The route's release (section 5.1, Release-GantryTokenIfSettled), after an arrival wait: it judges a move the arrival read-back has not judged yet,
# then waits at most the settle time (plus a margin), serving a STOP, for the gantry to be attested idle, and releases G. Returns $true when G was
# released. $false leaves G to the tick's Update-GantryTokenRelease.
function Release-GantryTokenIfSettled {
    if (-not (Test-GantryTokenMode)) { return $false }
    if (-not (Test-GantryTokenHeld)) { return $false }
    $limit = (Get-GantrySettleMs) + 100.0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if ($null -ne $script:gantryTarget) { [void](Test-GantryArrived) }
        if (Test-GantryIdleAttested ([double](Get-MonoMs))) { break }
        if ($sw.ElapsedMilliseconds -ge $limit) { return $false }
        if (Test-StopRequested) { return $false }
        Start-Sleep -Milliseconds 10
    }
    [void](Send-GantryTokRelease)
    return $true
}

# The tick's part of the token (section 5.1): it takes the answer to a TOK out, releases a held G once the gantry is attested idle, and releases an
# orphan grant the same way. It reads the ZMC only while G is held or an orphan is owed. Returns 'released', 'orphan' or ''.
function Update-GantryTokenRelease {
    if (-not (Test-GantryTokenMode)) { return '' }
    [void](Read-GantryTokAnswer)
    $gt = $script:gantryToken
    if ((-not [bool]$gt.held) -and ([long]$gt.orphan -lt 0)) { return '' }
    if (-not (Test-GantryIdleAttested ([double](Get-MonoMs)))) { return '' }
    if ([bool]$gt.held) {
        [void](Send-GantryTokRelease)
        return 'released'
    }
    $og = [long]$gt.orphan
    $gt.orphan = [long]-1
    $r = 'no_link'
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Send-HeadPlcRel})) {
        try { $r = [string](Send-HeadPlcRel $og $true ([long]0)) } catch { $r = 'exception' }
    }
    return 'orphan'
}

# A stop revokes the token here, as the sidecar's stop revokes its own (section 5.1). Under plc only. No frame is sent and no request is made. A TOK
# out is still read, and a grant for it is then an orphan.
function Revoke-GantryTokenOnStop {
    # Combined review fix (g1 item 1): a backend that the evidence latch refused still revokes the token its stop belongs to (headplc.ps1, $script:headBackendPre).
    $hbRev = [string]$script:headBackend
    if ($hbRev -ceq 'refused') { $hbRev = [string]$script:headBackendPre }
    if (($hbRev -cne 'plc-sim') -and ($hbRev -cne 'plc-bench')) { return }
    $gt = $script:gantryToken
    $gt.held = $false
    $gt.stops = [long]$gt.stops + 1
    $gt.lastDenyWhy = 'a stop was carried out'
}

# The link lost (section 2.8): the sidecar that held G is gone or is being restarted, so the token state is cleared. No frame is sent.
function Reset-GantryTokenState {
    $gt = $script:gantryToken
    $gt.held = $false
    $gt.tokId = [long]0
    $gt.orphan = [long]-1
    $gt.lastDenyWhy = ''
}

# The Z-down gate of section 5.2 for one nozzle under plc (Get-HeadPlcZDownGate over eight facts, each read here). Null when a Z down may be sent,
# else the refusal (text and code). Reads the ZMC and sends nothing. A fact that cannot be read is false.
function Get-NozzleZDownTokenRefusal([int]$noz) {
    if (-not (Test-GantryTokenMode)) { return $null }
    $now = [double](Get-MonoMs)
    $facts = @{
        controllerConnected = [bool]$controllerConnected
        gantryIdle = $false
        y2Still = $false
        gantryTargetClear = ($null -eq $script:gantryTarget)
        settled = $false
        tokenFree = ((-not (Test-GantryTokenHeld)) -and (-not (Test-GantryTokenBusy)))
        rNotBusy = $false
        nozzleReady = $false
    }
    if ([bool]$controllerConnected) {
        $facts.gantryIdle = [bool](Test-AxesIdle)
        $facts.y2Still = [bool](Test-GantryY2Still)
    }
    $facts.settled = [bool](Test-GantrySettled $now)
    $tickets = $null
    $fields = $null
    if ($null -ne $script:headLink) {
        $tickets = $script:headLink.tickets
        if ($null -ne $script:headLink.st) { $fields = $script:headLink.st.fields }
    }
    $rbFields = $null
    if ($null -ne ${function:Get-HeadPlcFreshFields}) { try { $rbFields = Get-HeadPlcFreshFields } catch { $rbFields = $null } }
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Test-HeadPlcRBusy})) {
        try { $facts.rNotBusy = (-not [bool](Test-HeadPlcRBusy $tickets $noz $rbFields)) } catch { $facts.rNotBusy = $false }
    }
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Test-HeadPlcNozzleReady})) {
        try { $facts.nozzleReady = [bool](Test-HeadPlcNozzleReady $noz $fields) } catch { $facts.nozzleReady = $false }
    }
    $g = $null
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Get-HeadPlcZDownGate})) {
        try { $g = Get-HeadPlcZDownGate $facts } catch { $g = $null }
    }
    if ($null -eq $g) { return (New-ActuatorRefusal 'Z down refused: the gate could not run. Nothing was sent.' 'z_down_no_gantry_state') }
    if ([bool]$g.ok) { return $null }
    return (New-ActuatorRefusal ('Z down refused (nozzle ' + [string]$noz + '): ' + [string]$g.why + '. Nothing was sent.') ([string]$g.code))
}

# The strict belief of one nozzle under plc (section 5.4): Test-HeadPlcNozzleBelievedDown over the newest ST and the tickets. Until a status has been
# read, a nozzle is believed down. A failure reads as down (fail closed).
function Test-NozzleBelievedDownPlc([int]$noz) {
    if ($null -eq $script:headLink) { return $true }
    if ($null -eq $script:headLink.st) { return $true }
    if ((Test-GantryTokenMode) -and ($null -ne ${function:Test-HeadPlcNozzleBelievedDown})) {
        try {
            $lim = [double][Math]::Round([double]$motionCfg.z_travel_clear_mm * [double]$headCfg.z_pulses_per_mm)
            $plcPpm = $null
            if ($null -ne $script:headPlcCfg) { $plcPpm = $script:headPlcCfg.z_pulses_per_mm }
            return [bool](Test-HeadPlcNozzleBelievedDown $noz $script:headLink.st.fields $script:headLink.tickets $lim $headCfg.z_pulses_per_mm $plcPpm ([bool]$script:headPlcR8Declared))
        } catch { return $true }
    }
    return $true
}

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
    # Step S10b (section 5.1, the backstop): under plc a raw motion verb is not sent unless the server holds the gantry token. Nothing is sent, and the
    # answer is null with zmcLast.refused set, so the caller answers gantry_token. A motion verb sent while the token is held stamps the time the
    # settle time counts from. Not a safety function: a direct ZMC call that does not pass here is not held back by it.
    if ((([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) -and (Test-ZmcMotionVerb $cmd)) {
        if (-not [bool]$script:gantryToken.held) {
            $script:zmcLast = @{ cmd = $cmd; rc = $null; ms = 0.0; refused = 'gantry_token' }
            return $null
        }
        $script:gantryLastMoveMs = [double](Get-MonoMs)
    }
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

# The gaps between this server's main-thread LEASE POINTS (head-backend design step S1, docs/HEAD-BACKEND.md section 7.2; recorded in
# docs/SAFETY-RESIDUALS.md, 2026-11-03). A lease point is a place where, under the head PLC design, a lease would be renewed: the tick,
# every call of Test-StopRequested, and every pass of Wait-AxesIdle (every other stop-serving wait reaches Test-StopRequested on each
# pass, so none has a call of its own). Note-MainAlive, called there, stores the time since the previous call in this ring buffer; the
# tick closes each minute with Write-MainGapRow, which writes one server.main_gap journal row (the largest gap, p50, p99, p99.9 and the
# sample count) and starts the next minute. The numbers set the head PLC's lease and watchdog from evidence instead of a guess
# (docs/HEAD-BACKEND.md section 12, decision 4).
#   - A MEASUREMENT ONLY. It sends nothing to any board, the ZMC or any PLC, changes no answer, adds no wait, no refusal and no fault.
#     Each call from existing code is behind a function-drive guard and a try, so a failure of it never reaches the stop path.
#   - The state is made HERE, by the server's top level, and nowhere else: a test that loads every function but never runs this line has
#     no state, so Note-MainAlive returns at once and Write-MainGapRow writes nothing. The clock is the performance counter
#     (Stopwatch.GetTimestamp: monotonic, not the wall clock), never Get-MonoMs, which a simulator replaces with a model clock.
#   - Main thread only, a plain hashtable, no lock. Note-MainAlive writes into the buffer and does nothing else: no sort, no journal call.
#   - 65536 gaps are kept in a ring. More than that in one minute (a tight poll loop can) and the percentiles are over the newest 65536
#     (the row says kept); the largest gap stays exact. The first call has no predecessor and records no gap.
#   - KNOWN LIMITS: a Start-Sleep of 10 or 50 ms inside a wait is rounded up to the system timer tick, about 15.6 ms on Windows PowerShell
#     5.1, so a gap measured inside a wait is expected near that, not near the sleep (the counter itself is finer; the row carries hi_res).
#     A served STOP shows as a gap of at least 300 ms (the stop core's WDOG wait runs inside the poll that serves it). A thread that hangs
#     writes no row. The cost of a call is NOT measured on Windows PowerShell 5.1.
# WARNING Not a safety function, and it adds none. The standing residuals: the E-stop is single-channel and needs a person, and it is the
# only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller or drive enforces
# a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so
# a Z height is a belief; the head leg of a software stop reaches no device today; and the effect of 106r on a Z lift is unproven.
$mainGap = @{
    buf = (New-Object 'double[]' 65536)
    cap = 65536
    pos = 0
    n = [long]0
    maxMs = 0.0
    last = [long]-1
    since = [long]-1
    msPerTick = (1000.0 / [double][System.Diagnostics.Stopwatch]::Frequency)
    hiRes = [bool][System.Diagnostics.Stopwatch]::IsHighResolution
    windowMs = 60000.0
}

# Records the time since the previous lease point. Returns nothing, whatever happens; called only through the guard
# if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } } so that it may be absent and may fail. ⚠ Not a safety
# function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
# controllers; no EDM; no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Note-MainAlive {
    $g = $script:mainGap
    if ($null -eq $g) { return }
    $t = [System.Diagnostics.Stopwatch]::GetTimestamp()
    $prev = [long]$g.last
    $g.last = $t
    if ($prev -lt 0) { return }
    $ms = [double]($t - $prev) * [double]$g.msPerTick
    if ($ms -lt 0.0) { $ms = 0.0 }
    $p = [int]$g.pos
    $g.buf[$p] = $ms
    $p = $p + 1
    if ($p -ge [int]$g.cap) { $p = 0 }
    $g.pos = $p
    $g.n = [long]$g.n + 1
    if ($ms -gt [double]$g.maxMs) { $g.maxMs = $ms }
}

# Closes the minute: when at least windowMs have passed since the last row, writes one server.main_gap row from the gaps noted since,
# and starts the next minute (the largest gap and the count are cleared; the last call's time is kept, so a gap that straddles the
# boundary is still counted). Called ONLY from the end of the tick, after the run executor's step, never from a stop poll and never from
# another thread: it copies and sorts the buffer, which a stop poll must not pay for. Nearest-rank percentiles (the value at rank
# ceil(kept x q) of the sorted gaps, so each is a gap that really happened). No row when no gap was noted. The window closes at a
# tick, so window_ms can exceed 60000 after a long handler, and the row says so. The state is cleared BEFORE the row is queued, so a
# row that failed is lost rather than retried on every tick. Writes nothing to any controller. ⚠ Not a safety function. The standing
# residuals: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no EDM; no
# guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Write-MainGapRow {
    $g = $script:mainGap
    if ($null -eq $g) { return }
    $now = [System.Diagnostics.Stopwatch]::GetTimestamp()
    if ([long]$g.since -lt 0) { $g.since = $now; return }
    $spanMs = [double]($now - [long]$g.since) * [double]$g.msPerTick
    if ($spanMs -lt [double]$g.windowMs) { return }
    $count = [long]$g.n
    $peak = [double]$g.maxMs
    $kept = 0
    $sorted = $null
    if ($count -gt 0) {
        $kept = [int][Math]::Min([long]$g.cap, $count)
        $sorted = New-Object 'double[]' $kept
        [Array]::Copy($g.buf, $sorted, $kept)
        [Array]::Sort($sorted)
    }
    $g.n = [long]0
    $g.pos = 0
    $g.maxMs = 0.0
    $g.since = $now
    if ($count -le 0) { return }
    $perMille = @(500, 990, 999)
    $pct = New-Object 'double[]' 3
    for ($k = 0; $k -lt 3; $k++) {
        $ix = ([int][Math]::Floor(([double]$kept * [double]$perMille[$k] + 999.0) / 1000.0)) - 1
        if ($ix -lt 0) { $ix = 0 }
        if ($ix -ge $kept) { $ix = $kept - 1 }
        $pct[$k] = [Math]::Round([double]$sorted[$ix], 2)
    }
    $peak = [Math]::Round($peak, 2)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $secs = [long][Math]::Round($spanMs / 1000.0)
    $msg = "Main thread gaps over the last " + $secs.ToString($inv) + " s: largest " + $peak.ToString("0.##", $inv) + " ms, p50 " + $pct[0].ToString("0.##", $inv) + " ms, p99 " + $pct[1].ToString("0.##", $inv) + " ms, p99.9 " + $pct[2].ToString("0.##", $inv) + " ms (" + $count.ToString($inv) + " samples)."
    $data = @{ window_ms = [Math]::Round($spanMs, 1); samples = $count; kept = $kept; max_ms = $peak; p50_ms = $pct[0]; p99_ms = $pct[1]; p999_ms = $pct[2]; hi_res = [bool]$g.hiRes }
    Write-Journal "server.main_gap" $msg $data "system"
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
    # The head backend guard (docs/HEAD-BACKEND.md section 3.1): under any backend other than vendor-udp no UDP head frame leaves this
    # PC. It fails closed and never translates. Pending decision 16: no head stop leg exists until steps S5 and S6.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $script:headUdpError = 'head backend is ' + [string]$script:headBackend + ': no UDP head frame'; return $false }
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
    # Under a PLC backend the head board is the head PLC, and its problem is the link's (docs/HEAD-BACKEND.md section 1.2, step S8).
    # Under vendor-udp this block is not reached and nothing here changes.
    if ([string]$script:headBackend -clike 'plc-*') {
        if ($null -ne ${function:Get-HeadPlcProblem}) {
            try { return [string](Get-HeadPlcProblem ([double](Get-MonoMs))) } catch { return 'head_plc_link_down: the head PLC link check threw' }
        }
        return 'head_plc_link_down: the head PLC link check is not loaded'
    }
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
    # Step S12b (docs/HEAD-BACKEND.md section 4.1): under plc-sim and plc-bench the flag is derived from the head PLC's own status
    # (Update-HeadPlcNeedsReset), and the text names that cause: a restart (BOOT_COUNT), a failed contract check, a latched stop or a fault.
    # It never mentions the vendor's UDP port, which carries nothing under a head PLC. Under vendor-udp the text below is unchanged. The text
    # is a statement of what the host read; it is not a safety function, and the residuals above hold.
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        $plcWhy = [string]$script:headPlcResetText
        if ($plcWhy -eq '') { $plcWhy = 'the head PLC needs a reset' }
        return ("The head PLC is not ready for head motion: " + $plcWhy + ". Nothing was sent.")
    }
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
    # The head backend (docs/HEAD-BACKEND.md section 1.5, headplc.ps1): under plc-sim, plc-bench and plc-t13 the machine-evidence latch
    # and the end of the T13 window are checked on every tick. A throw latches refused, which fails closed. This is a proxy, not a
    # safety function, and an E-stop press is still recorded nowhere.
    if ((([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench') -or ([string]$script:headBackend -ceq 'plc-t13')) -and ($null -ne ${function:Invoke-HeadEvidenceCheck})) {
        try { Invoke-HeadEvidenceCheck } catch { Invoke-HeadBackendLatch 'head_backend_evidence' ('the evidence check threw: ' + $_.Exception.Message) }
    }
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
    if ($machineState.head_needs_reset) {
        # Step S12b (section 4.1): under a head PLC backend the head_restarted chip shows for a BOOT_COUNT change only. A latched or faulted PLC is
        # not a restart, and a disarmed PLC is normally watchdog-tripped. Under vendor-udp the chip is as it was.
        $plcQuiet = ((([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) -and ([string]$script:headPlcResetCause -cne 'boot_count'))
        if (-not $plcQuiet) { [void]$alerts.Add(@{ code = 'head_restarted'; detail = [string]$machineState.head_restarted_at }) }
    }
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
        # Step S14b (docs/HEAD-BACKEND.md section 6.6, pending decision 1): under the head PLC's drop policy a Reset keeps no nozzle open, whatever head_reset_keeps_held says.
        # Test-HeadPlcValveDrop is false under vendor-udp and under every other backend, so the vendor head reset reads this function exactly as before. Not a safety function;
        # the residuals restated above hold (the E-stop is single-channel and needs a person, no EDM, no guard interlock, racking undetected, the vendor boards acknowledge nothing).
        if ($null -ne ${function:Test-HeadPlcValveDrop}) {
            $dropNow = $false
            try { $dropNow = [bool](Test-HeadPlcValveDrop) } catch { $dropNow = $false }
            if ($dropNow) { return @() }
        }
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
    # Step S11d (docs/HEAD-BACKEND.md section 4.2, second half): under plc-sim and plc-bench the head reset is the head PLC's. Invoke-HeadInitPlc raises the nozzles whose
    # count is valid, takes the operator's declarations, clears the valves, and answers with the nozzles still undeclared; no vendor frame is built below this point,
    # and no board init window is opened (the head board is not the vendor's). The Reset route's answers were stamped with this request's number (section 4.3) and are
    # used once. headplc.ps1 writes no journal row, so head.reset_declared is written here. Under vendor-udp this block is not entered and nothing above or below changes.
    # Not a safety function; the standing residuals of docs/SAFETY-RESIDUALS.md hold.
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        $hiPlc = $null
        try {
            if ($null -ne ${function:Invoke-HeadInitPlc}) { $hiPlc = Invoke-HeadInitPlc $script:headPlcInitCall }
        } catch {
            $hiPlc = $null
        }
        $script:headPlcInitCall = $null
        if ($null -eq $hiPlc) {
            $hiPlc = @{ ok = $false; code = "head_plc_not_armed"; homed = @(); missing = @(); undeclared = @(); reset_done = $false; reset_token = ""; heard = @(); heard_extra = 0; since_seq = (Get-BoardRxSeq); msg = "Head PLC reset NOT done: the head PLC reset did not run (it threw, or is not loaded). No nozzle may be taken for raised." }
        }
        Write-JournalHeadResetDeclared $hiPlc
        # Step S11e: the head.z_suspect rows of this sequence (a mark cleared by the declaration) are written now, after the reset row, so the two sit in order.
        if ($null -ne ${function:Apply-HeadPlcSuspectRows}) { Apply-HeadPlcSuspectRows }
        return $hiPlc
    }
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
function Enable-Drives {
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
        Write-Output "Operator arm: configuring axes 0/1/2 and enabling drives..."
        # Stop whatever program the controller is running in task 0 so it cannot move axes
        # behind this server's back.
        Zmc-Exec "STOPTASK 0"

        # MAIN.BAS (another machine's program, autorun at every ZMC boot) maps limit and
        # origin inputs onto inputs this machine now uses for its home sensors: found
        # 2026-10-18 FWD_IN(0)=REV_IN(0)=0 (IN0 = X home sensor) and FWD_IN(1)=2 (IN2 = X reed),
        # which raised AXISSTATUS 48 (both hard limits) on X and blocked every X move.
        # No input is a controller-side limit or origin on this machine yet, so all are cleared.
        foreach ($ax in 0, 1, 2) {
            Zmc-Exec "BASE($ax)" | Out-Null
            Zmc-Exec "FWD_IN=-1" | Out-Null
            Zmc-Exec "REV_IN=-1" | Out-Null
            Zmc-Exec "DATUM_IN=-1" | Out-Null
        }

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
    if (-not $controllerConnected -or -not $gantryCfg.y2_direction_verified) { return $false }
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
        # Each call's return code is kept for the stop's legs (step S4). A call that did not reach the controller leaves none.
        $rapidRc = $script:zmcLastRc
        if ($null -ne $rec) { Add-StopFrame $rec "RAPIDSTOP(2)" $null $rapidRc; Set-StopZmcAnswer $rec 'rapid' $rapidRc }
        Start-Sleep -Milliseconds 300
        $wdogAt = $null
        try { $wdogAt = [double](Get-MonoMs) } catch { $wdogAt = $null }
        Zmc-Exec "WDOG=0" | Out-Null
        $wdogRc = $script:zmcLastRc
        if ($null -ne $rec) { Add-StopFrame $rec "WDOG=0" $null $wdogRc; Set-StopZmcAnswer $rec 'wdog' $wdogRc }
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

# Combined review r1-29 (docs/SAFETY-RESIDUALS.md): whether the head PLC arm sequence refused because the PLC already reads ARMED (an earlier press armed it and its gantry
# half failed). The two routes then answer with a text that says so, and not that the PLC was not armed; every other refusal keeps the text it always had, so the journal's
# arm_not_taken rule and the pins on those texts hold. It decides a message and nothing else: no refusal, code or step of the flow changes, and letting the second press run
# only the gantry half is the owner's decision. Not a safety function; the standing residuals of docs/SAFETY-RESIDUALS.md hold.
function Test-HeadArmRefusalAlready([string]$refusal) {
    return ([string]$refusal).StartsWith('head_plc_not_armed: the head PLC already reports ARMED', [System.StringComparison]::Ordinal)
}

# Regression review fix (new-gates-02, English half): the answer of the ARM route and of the Reset route when the head PLC arm sequence failed AFTER ARM was written
# ($script:armRefusalSent, set by Invoke-Arm from the sequence's armSent). The wrapper of a refusal before ARM says "nothing was armed", which was true only before the write; after it the
# PLC may be ARMED, and the stop the sequence fired may not have left this PC (the refusal text says which). Both texts begin "Arm did not take", the journal's arm_not_taken
# literal, so a Reset refusal is classified as an arm that did not take and not as board_reports_unbound. The host side is as the refusal says: nothing was enabled and armed
# stays false. The code is the refusal's own (head_plc_arm_unconfirmed for the exits that were head_plc_not_armed, head_plc_link_down or head_plc_stop_leg_down). A text only: nothing
# is sent and no flow changes. Not a safety function; the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no
# external device monitoring (EDM) and no guard interlock.
function Get-HeadArmSentRefusalText([string]$refusal, [bool]$fromReset) {
    $lead = 'Arm did not take. '
    if ($fromReset) { $lead = 'Arm did not take. Reset stopped before anything moved: ' }
    return ($lead + 'ARM was sent to the head PLC and the PLC may be ARMED: ' + $refusal + '. Nothing was enabled on the host side. Keep a hand on the E-stop: it is the only stop known to reach all three controllers.')
}

# Arm: head, feeders and conveyor are authorised, and the gantry drives are enabled when
# the ZMC and the verified Y2 ratio allow it. Shared by the ARM button and by Reset, which
# arms first when it has to (owner, 2026-10-18: one button). What happened to the gantry is
# left in $script:armGantryMsg; $machineState.gantry_enabled says whether it is live.
function Invoke-Arm {
    # The head backend (docs/HEAD-BACKEND.md section 4.2, step S3): under any backend other than vendor-udp the arm is refused before any
    # halt is released, and armed stays false. Step S11 adds the head PLC's arm sequence and the Reset route's check on $script:armRefusal,
    # so until then this refusal is the whole of the plc arm (pending decision 16 is not involved in it).
    # [Step S11c, docs/HEAD-BACKEND.md section 4.2: under plc-sim and plc-bench the refusal is now the head PLC arm sequence's. Invoke-HeadPlcArm runs here, first,
    # behind this test and in a try that fails closed, so a refused arm releases no halt, sets nothing armed and leaves $script:armRefusal as <code>: <text>.
    # Any other non-vendor backend (refused, plc-t13) keeps the refusal above. The Reset route hands its answers over in $script:headPlcArmCall, read once.
    # Not a safety function: the standing residuals of docs/SAFETY-RESIDUALS.md hold, and an armed PLC is the PLC's own word.]
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        $hpCall = $script:headPlcArmCall
        $script:headPlcArmCall = $null
        $hpRefusal = ''
        $script:armRefusalSent = $false
        if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
            if ($null -ne ${function:Invoke-HeadPlcArm}) {
                try {
                    $hpRes = Invoke-HeadPlcArm $hpCall
                    if (-not [bool]$hpRes.ok) {
                        $hpRefusal = [string]$hpRes.code + ': ' + [string]$hpRes.why
                        # Regression review fix (new-gates-02): ARM was written before the sequence failed, so the routes must not say that nothing was armed.
                        $script:armRefusalSent = [bool]$hpRes.armSent
                    }
                } catch { $hpRefusal = 'head_plc_not_armed: the head PLC arm sequence threw: ' + $_.Exception.Message }
            } else { $hpRefusal = 'head_backend_refused: head PLC not wired' }
        } elseif ($null -ne ${function:Get-HeadArmRefusal}) {
            try { $hpRefusal = Get-HeadArmRefusal } catch { $hpRefusal = 'head_backend_refused: head PLC not wired' }
        } else { $hpRefusal = 'head_backend_refused: head PLC not wired' }
        if ($hpRefusal -ne '') {
            $script:armRefusal = $hpRefusal
            return
        }
    }
    # Arming is what releases the feeders a stop halted (Clear-FeederQueue): the operator's
    # authorisation, never something a stop or a timer undoes on its own.
    if ($null -ne $feederSync) { $feederSync.halt = $false }
    # The second stop door's halt lasts as long as the feeders' does: until the operator arms (plan step 10).
    if ($null -ne $script:stopSync) { $script:stopSync.halt = $false }
    $machineState.armed = $true
    $machineState.armed_by = "Operator at machine"
    if (-not $controllerConnected) {
        $script:armGantryMsg = "Gantry NOT enabled: ZMC not connected."
    } elseif (-not $gantryCfg.y2_direction_verified) {
        $script:armGantryMsg = "Gantry NOT enabled: Y2 follow ratio not verified (HARDWARE-FINDINGS.md 3f, then gantry.y2_direction_verified=true in machine-state.json)."
    } else {
        Enable-Drives
        Start-Sleep -Milliseconds 200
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
        }
    }
    # Step S11c: under plc "head live" is printed only when the newest fresh status shows the PLC armed (an armed PLC is the PLC's own word, and the gantry half
    # above takes time in which it can have stopped). Under vendor-udp $headLive stays true and the line is the one it always was.
    $headLive = $true
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        $headLive = $false
        # One pass of the link first: the gantry half above takes time, and the newest status would otherwise be stale and read as "not armed" when it is.
        if ($null -ne ${function:Step-HeadPlcLink}) { try { [void](Step-HeadPlcLink $true) } catch { } }
        if ($null -ne ${function:Test-HeadPlcStateArmed}) { try { $headLive = [bool](Test-HeadPlcStateArmed) } catch { $headLive = $false } }
        try { Update-HeadPlcNeedsReset } catch { }
    }
    if ($headLive) {
        $machineState.last = "ARMED - head, feeders and conveyor live. $script:armGantryMsg Hand on the E-stop: it is the only stop that reaches all three controllers."
    } else {
        $machineState.last = "Armed, but the head PLC status does not show ARMED. The head is not live. $script:armGantryMsg Hand on the E-stop: it is the only stop that reaches all three controllers."
    }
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
        # The head PLC link (docs/HEAD-BACKEND.md section 2.4, step S8): called here directly, because this wait does not go through
        # Test-StopRequested. Under a PLC backend only. Not a safety function; the residuals above hold.
        if ([string]$script:headBackend -and ([string]$script:headBackend -cne 'vendor-udp')) {
            $hpCause = ''
            if ($null -ne ${function:Step-HeadPlcLink}) { try { $hpCause = [string](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { $hpCause = '' } }
            if ($hpCause -ne '') {
                Enter-HeadPlcSafeState $hpCause
                return $false
            }
        }
        # A lease point (server.main_gap, docs/HEAD-BACKEND.md section 7.2, step S1): one call notes the time since the previous lease point.
        # A measurement only: it sends nothing, changes no answer, and a failure of it is swallowed here. Nothing in production code calls
        # this function today, so this call measures nothing until something does. ⚠ Not a safety function. The standing residuals: the E-stop
        # is single-channel and needs a person, and it is the only stop known to reach all three controllers; no EDM; no guard interlock; no
        # controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z
        # height is a belief; the effect of 106r on a Z lift is unproven.
        if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } }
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
    # Park position: where the vendor's reset left the gantry. Read off this UI by the owner
    # 2026-10-16 with the gantry standing there (matches the vendor's initial stop
    # X 113.33 from the right end, Y 135, within ~10 mm).
    park_x_mm = 557.0
    park_y_mm = 118.1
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
    # this console with the gantry parked there (gantry.park_x_mm 557.0, park_y_mm 118.1)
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

# ZMC AXISSTATUS bits that stop and disarm, by ZMotion's table (Get-AxisStatusText):
# remote-axis link error (4), remote drive error (8), forward / reverse hardware limit
# (16 / 32), HOLD input (128), following error limit (256), forward / reverse soft limit
# (512 / 1024). ⚠ Corrected 2026-10-18 twice: the comment had named the bits one off, and the
# value lacked 32 and 1024 - which mattered, because MAIN.BAS (autorun) had set FWD_IN(0) =
# REV_IN(0) = 0 on the controller; Enable-Drives now clears those inputs.
$axisAlarmMask = 4 + 8 + 16 + 32 + 128 + 256 + 512 + 1024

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
            $cal.pulses_per_mm_x = [double]$loaded.calibration.pulses_per_mm_x
            if ($loaded.calibration.x_sign -eq 1 -or $loaded.calibration.x_sign -eq -1) { $cal.x_sign = [int]$loaded.calibration.x_sign }
            $cal.pulses_per_mm_y = [double]$loaded.calibration.pulses_per_mm_y
            $cal.x_total_stroke_mm = [double]$loaded.calibration.x_total_stroke_mm
            $cal.y_total_stroke_mm = [double]$loaded.calibration.y_total_stroke_mm
            $cal.safety_margin_mm = [double]$loaded.calibration.safety_margin_mm
            $cal.x_min_safe_mm = [double]$loaded.calibration.x_min_safe_mm
            $cal.x_max_safe_mm = [double]$loaded.calibration.x_max_safe_mm
            $cal.y_min_safe_mm = [double]$loaded.calibration.y_min_safe_mm
            $cal.y_max_safe_mm = [double]$loaded.calibration.y_max_safe_mm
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

# Reads nozzle-calibration.json. exists: the file is there. data: the parsed object, only when
# it is a calibration this server can interpret (an object with nozzles, in a frame it knows).
# problem: the refusal to send when the file is there and data is not - or when it is missing
# but a .bak or .tmp of it is not.
# ⚠ A file that exists and cannot be read is REFUSED, never replaced: until 2026-10-18
# /api/calibration/get wrote the factory seeds over it, so one stray byte cost every measured
# offset. Read as UTF-8 explicitly: the file is written without a BOM, and Windows
# PowerShell 5.1's Get-Content would read it in the ANSI code page.
# ⚠ A MISSING file is seeded only when nothing of it is left. With a .bak or .tmp beside it
# (an operator who deleted a broken file to put the .bak back, a write cut off half-way) the
# seeds would go in, the next write would copy them into .bak, and every measured offset
# would be gone - so that is refused too, and the copy is put back by hand.
function Read-CalibFile {
    $r = @{ exists = $false; data = $null; problem = "" }
    if (-not (Test-Path -LiteralPath $calibFile)) {
        $left = @()
        foreach ($ext in @(".bak", ".tmp")) {
            if (Test-Path -LiteralPath ($calibFile + $ext)) { $left += ("nozzle-calibration.json" + $ext) }
        }
        if ($left.Count) { $r.problem = "Calibration file missing - not seeded; " + ($left -join " and ") + $(if ($left.Count -gt 1) { " are there - copy one" } else { " is there - copy it" }) + " back to nozzle-calibration.json" }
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
function Write-CalibFile($data) {
    $tmp = $calibFile + ".tmp"
    $cur = Read-CalibFile
    if (-not $cur.exists -and $cur.problem) { return $cur.problem }
    try {
        $json = $data | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if ($cur.exists) {
            $legacy = Join-Path (Split-Path -Parent $calibFile) "nozzle-calibration.top_camera_legacy.json"
            if ($cur.data -and (Get-CalibFrame $cur.data) -eq "top_camera_legacy" -and -not (Test-Path -LiteralPath $legacy)) {
                Copy-Item -LiteralPath $calibFile -Destination $legacy -ErrorAction Stop
            }
            $keep = $(if ($cur.data) { $calibFile + ".bak" } else { $calibFile + ".unreadable" })
            [System.IO.File]::Replace($tmp, $calibFile, $keep)
        } else {
            [System.IO.File]::Move($tmp, $calibFile)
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
        pitch_mm = $null; pitch_strokes = $null; pitch_measured_mm = $null; pitch_error_mm = $null; pitch_limit_mm = $null; pitch_ok = $null; pitch_at = $null
        window_nozzle = $null; window_dx_mm = $null; window_dy_mm = $null; window_error_mm = $null; window_limit_mm = $null; window_ok = $null; window_x_mm = $null; window_y_mm = $null; window_at = $null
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
# file's name ('feeders.json', 'gauges.json' or 'cycle.json'). Returns '' when the file would read back, else the sentence.
function Get-ReadBackProblem([string]$leaf, $obj) {
    $why = ""
    if ($leaf -eq 'feeders.json') { $why = Test-FeedersShape $obj } elseif ($leaf -eq 'gauges.json') { $why = Test-GaugesShape $obj } else { $why = Test-CycleShape $obj }
    if ($why) { return ("the change would leave " + $leaf + " unreadable (" + $why + ")") }
    return ""
}

# --- the two files: read, check, complete, write ----------------------------------------------------------------------------

# Reads one of the cycle data files. Returns @{ exists; data; problem }: data is the parsed object only when it is an object of
# version 1; problem is the sentence to refuse with, when the file is there and cannot be read, or when it is MISSING while a
# .bak or a leftover temp file of it is beside it. ⚠ A file that is there and cannot be read is REFUSED and never replaced
# (Read-CalibFile's rule). A missing file with a copy beside it is refused too, so that the defaults never go over the last good
# copy. Read as UTF-8 explicitly, as the rest of this server reads its JSON.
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
        if ($left.Count -gt 0) { $r.problem = ($label + " is missing, but " + ($left -join " and ") + " is there - copy it back by hand; the defaults are not written over it") }
        return $r
    }
    $r.exists = $true
    $text = $null
    try { $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch { $text = $null }
    $d = $null
    if ($null -ne $text -and $text.Trim() -ne "") { try { $d = $text | ConvertFrom-Json } catch { $d = $null } }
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
        (Test-CycleField $rec 'advance_source' 'text' 0 0 $true),
        (Test-CycleField $rec 'pitch_mm' 'number' 0.5 50 $true),
        (Test-CycleField $rec 'pitch_strokes' 'integer' 10 200 $true),
        (Test-CycleField $rec 'pitch_measured_mm' 'number' 0 10000 $true),
        (Test-CycleField $rec 'pitch_error_mm' 'number' -10000 10000 $true),
        (Test-CycleField $rec 'pitch_limit_mm' 'number' 0 10 $true),
        (Test-CycleField $rec 'pitch_ok' 'bool' 0 0 $true),
        (Test-CycleField $rec 'pitch_at' 'text' 0 0 $true),
        (Test-CycleField $rec 'window_nozzle' 'integer' 1 12 $true),
        (Test-CycleField $rec 'window_dx_mm' 'number' -10 10 $true),
        (Test-CycleField $rec 'window_dy_mm' 'number' -10 10 $true),
        (Test-CycleField $rec 'window_error_mm' 'number' 0 20 $true),
        (Test-CycleField $rec 'window_limit_mm' 'number' 0 10 $true),
        (Test-CycleField $rec 'window_ok' 'bool' 0 0 $true),
        (Test-CycleField $rec 'window_x_mm' 'number' -2000 2000 $true),
        (Test-CycleField $rec 'window_y_mm' 'number' -2000 2000 $true),
        (Test-CycleField $rec 'window_at' 'text' 0 0 $true)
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
function Save-CycleFile([string]$path, $obj) {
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
        return @{ ok = $false; text = "ZMC not answering: the gantry position (?DPOS) could not be read. Nothing was written."; code = "gantry_position_unread"; x_mm = 0.0; y_mm = 0.0 }
    }
    $x = [double]$cal.x_sign * [double]$p0 / [double]$cal.pulses_per_mm_x
    $y = [double]$p1 / [double]$cal.pulses_per_mm_y
    return @{ ok = $true; text = ""; code = ""; x_mm = $x; y_mm = $y }
}

# A refusal sentence when the gantry point is outside the soft limits, or ''. Refuse, never clamp.
function Get-CycleSoftLimitProblem([double]$x, [double]$y) {
    if ($x -lt [double]$cal.x_min_safe_mm -or $x -gt [double]$cal.x_max_safe_mm -or $y -lt [double]$cal.y_min_safe_mm -or $y -gt [double]$cal.y_max_safe_mm) {
        return ("the gantry point X " + (Format-CycleNum $x) + ", Y " + (Format-CycleNum $y) + " mm is outside the soft limits X " + (Format-CycleNum $cal.x_min_safe_mm) + ".." + (Format-CycleNum $cal.x_max_safe_mm) + ", Y " + (Format-CycleNum $cal.y_min_safe_mm) + ".." + (Format-CycleNum $cal.y_max_safe_mm))
    }
    return ""
}

# Nozzle n's tip position on the board, in gantry coordinates: G + top_link + offset_n (nozzle_1 frame). Returns @{ ok; x; y;
# offset_measured; code; why }. A file without a top_link, or without this nozzle's offset, gives a code, never a position.
function Get-NozzleBoardXy([int]$n, [double]$gx, [double]$gy) {
    $out = @{ ok = $false; x = 0.0; y = 0.0; offset_measured = $false; code = ""; why = "" }
    $rd = Read-CalibFile
    if ($rd.problem) { $out.code = "calibration_unreadable"; $out.why = $rd.problem; return $out }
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
    $out.offset_measured = ($nz.calibrated -eq $true)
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
    # Step S11 (docs/HEAD-BACKEND.md section 4.7): under the head PLC a nozzle's work is refused while a Z move of its own is still pending on
    # the PLC, and while the PLC holds no valid count for it, so its height is not known. With no PLC status held the count is not valid, so
    # this fails closed. Under vendor-udp the block does nothing and the vendor checks below run as before. It does not yet read the suspect
    # state of residual 10 (the E-stop proxy, not in the code), so a suspect nozzle whose count is still valid passes this block.
    # [Superseded in place by step S11e, for the two sentences above that say this block does not read the suspect state: it does. Test-HeadPlcCountValid is asked with
    # its third argument, so a nozzle that is suspect (marked by the host after a PLC restart, a link loss, an abort, a lost Z command or an E-stop proxy event, or reported
    # suspect by the sidecar) is refused here as unconfirmed, with a text that names the cause. The proxy is a guess about an event and not a reading of the E-stop; residual
    # 10 is narrowed by this and not closed. A host check and not a safety function; the standing residuals above hold.]
    # WARNING: a host check, not a safety function. The standing residuals hold: the E-stop is single-channel and needs a person; there is no
    # external device monitoring and no guard interlock; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; a Z
    # height under the head PLC is a belief, not a measurement.
    # The backend test is the same one the server uses everywhere (Test-HeadPlcBackendActive in headplc.ps1 says the same thing). A helper
    # that is missing or throws fails closed here, as an unknown height, and never as a pass.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        try {
            $plcTickets = $null
            $plcFields = $null
            if ($null -ne $script:headLink) {
                $plcTickets = $script:headLink.tickets
                if ($null -ne $script:headLink.st) { $plcFields = $script:headLink.st.fields }
            }
            # Combined review fix (report item g1-26, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): a nozzle the head PLC does not count is refused for what it is, and
            # the text does not send the operator to Reset, which can never make it countable (SET_COUNT is never sent for these). A nozzle beyond the PLC's eight, and a nozzle that is parked
            # (decision 17, option A: 5 and 7). Both stay refused, as before; only the words and the code differ. The words are the ones the journal's rules for these two causes already match.
            if (($n -lt 1) -or ($n -gt 8)) {
                return (New-CycleProblem ("nozzle " + $n + " is not on the head PLC (it counts nozzles 1 to 8), so no Z height is known for it and it is not worked. Nothing was sent.") "nozzle_not_on_plc")
            }
            if (($null -ne ${function:Test-HeadPlcNozzleParked}) -and (Test-HeadPlcNozzleParked $n)) {
                return (New-CycleProblem ("Nozzle " + $n + " is parked (decision 17, option A): the head PLC does not count its Z height or move it, so it is not worked. Nothing was sent.") "nozzle_r8_parked")
            }
            # Combined review fix (g1 item 4): with a fresh status an aborted move that stayed ACKED no longer holds the nozzle as moving.
            $plcFresh = $null
            if ($null -ne ${function:Get-HeadPlcFreshFields}) { $plcFresh = Get-HeadPlcFreshFields }
            if (Test-HeadPlcAxisPending $plcTickets ($n - 1) $plcFresh) {
                return (New-CycleProblem ("nozzle " + $n + " has a Z move the head PLC has not finished - wait for it to arrive, then record") "nozzle_moving")
            }
            if (($null -eq $plcFields) -or (-not (Test-HeadPlcCountValid $plcFields ($n - 1) $true))) {
                $suspWhy = ''
                if (($null -ne $plcFields) -and (Test-HeadPlcCountValid $plcFields ($n - 1)) -and ($null -ne ${function:Get-HeadPlcSuspectText})) { $suspWhy = [string](Get-HeadPlcSuspectText $n $plcFields) }
                if ($suspWhy -ne '') {
                    return (New-CycleProblem ("nozzle " + $n + " is suspect (" + $suspWhy + "), so its height is not known - declare it at its top in the Reset dialog before it is worked") "nozzle_unconfirmed")
                }
                return (New-CycleProblem ("nozzle " + $n + " has no valid height on the head PLC, so it is not known - press Reset before it is worked") "nozzle_unconfirmed")
            }
        } catch {
            return (New-CycleProblem ("nozzle " + $n + " has no height the head PLC could be asked for, so it is not known - press Reset before it is worked") "nozzle_unconfirmed")
        }
    }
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
function Get-BoardPlane($cycle, [string]$datumId = "") {
    $out = @{ a = 0.0; b = 0.0; c = 0.0; hull = @(); used = 0; untipped = 0; datum_mismatch = 0; problem = ""; why = "" }
    $rows = New-Object System.Collections.ArrayList
    foreach ($p in @($cycle.board.points)) {
        $tip = Get-TipDelta ([int]$p.nozzle) $cycle
        if ($tip.problem) { $out.untipped++; continue }
        [void]$rows.Add([pscustomobject]@{ X = [double]$p.x_mm; Y = [double]$p.y_mm; Z = ([double]$p.depth_mm - [double]$tip.mm) })
        if ($datumId -ne "" -and [string]$p.datum_id -ne $datumId) { $out.datum_mismatch++ }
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
    Write-Journal "config.changed" $msg @{ what = "feeder_position"; section = "feeders"; file = "feeders.json"; feeder = $fd; x_mm = $rec.x_mm; y_mm = $rec.y_mm; datum_id = $rec.datum_id } "gantry"
    Write-Journal "feeder.taught" $msg @{ feeder = $fd; x_mm = $rec.x_mm; y_mm = $rec.y_mm; datum_id = $rec.datum_id; datum_source = $rec.datum_source } "gantry"
    return (New-CycleSuccess $msg)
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
    if ($null -eq $rec -or $null -eq $rec.x_mm) { return (New-CycleProblem ("feeder " + $fd + " has no taught position yet - teach it first, so that the nozzle can be checked over its pocket") "feeder_not_taught") }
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

# --- the tape pitch test (production-cycle plan step 2, 2026-10-24) ----------------------------------------------------------
# The operator sends N strokes to one feeder with the page's «فرمان N ضربه» (one /api/feeder/advance per stroke, the same stroke as
# everywhere else), measures with a ruler how far the tape has moved, and records it here. The server compares the measured distance
# with N times the pitch the operator gives for the tape, and reports the accumulated error and the error per stroke.
# Nothing here moves a machine. ⚠ The server never sees the tape move: the gantry board acknowledges nothing, so the distance is the
# operator's ruler reading and the stroke count is what the page says it sent (the server journals each stroke it commands, which is
# the check on that count). ⚠ The limit is an ASSUMPTION, not measured on this machine: 0.10 mm of error per stroke. It is written
# with every result, so a later change of the limit does not rewrite an old one. A ruler at 0.5 mm over ten strokes is 0.05 mm a
# stroke, which is why ten is the fewest strokes. docs/CYCLE-DATA.md (pitch_* fields), docs/SETUP-STATUS.md (feeder_pitch).
$feederPitchLimitMm = 0.10
$feederPitchMinStrokes = 10
$feederPitchMaxStrokes = 200

# The verdict of one pitch test, as a pure function of the three values the operator gives: the strokes (a whole number, 10 to 200),
# the tape pitch in mm (0.5 to 50) and the distance measured in mm (0 to 10000). Returns @{ valid; problem; strokes; pitch_mm;
# measured_mm; expected_mm; error_mm; per_stroke_mm; limit_mm; within }. error_mm is the measured distance minus the expected one,
# so plus means the tape went further than the pitch says. The test is within when the error per stroke is no more than the limit
# in either direction. Writes nothing and sends nothing.
function Get-FeederPitchVerdict([string]$strokesText, [string]$pitchText, [string]$measuredText) {
    $out = @{ valid = $false; problem = ""; strokes = 0; pitch_mm = 0.0; measured_mm = 0.0; expected_mm = 0.0; error_mm = 0.0; per_stroke_mm = 0.0; limit_mm = $feederPitchLimitMm; within = $false }
    $s = Read-CycleInteger $strokesText $feederPitchMinStrokes $feederPitchMaxStrokes "strokes"
    if (-not $s.ok) { $out.problem = $s.why; return $out }
    $p = Read-CycleNumber $pitchText 0.5 50 "tape pitch (mm)"
    if (-not $p.ok) { $out.problem = $p.why; return $out }
    $m = Read-CycleNumber $measuredText 0 10000 "measured advance (mm)"
    if (-not $m.ok) { $out.problem = $m.why; return $out }
    $n = [int]$s.value
    $pitch = [double]$p.value
    $measured = [double]$m.value
    $expected = $n * $pitch
    $err = $measured - $expected
    $perStroke = [Math]::Round($err / $n, 6)
    $out.valid = $true
    $out.strokes = $n
    $out.pitch_mm = $pitch
    $out.measured_mm = $measured
    $out.expected_mm = [Math]::Round($expected, 3)
    $out.error_mm = [Math]::Round($err, 3)
    $out.per_stroke_mm = $perStroke
    $out.within = ([Math]::Abs($perStroke) -le $feederPitchLimitMm)
    return $out
}

# Records one pitch test on feeder n: the verdict of Get-FeederPitchVerdict, written into that feeder's record in feeders.json with
# the values it was judged on, and the time. Refused with nothing written when a value is not valid, when the feeder number is not a
# feeder, when feeders.json cannot be read, or when the change would leave the file unreadable. Moves nothing and sends nothing.
function Invoke-FeederPitchRecord([string]$idText, [string]$strokesText, [string]$pitchText, [string]$measuredText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $v = Get-FeederPitchVerdict $strokesText $pitchText $measuredText
    if (-not $v.valid) { return (New-CycleProblem $v.problem "feeder_value") }
    $fd = [int]$id.value
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $key = [string]$fd
    $rec = $st.data.feeders[$key]
    if ($null -eq $rec) { $rec = New-FeederRecord }
    $rec.pitch_mm = $v.pitch_mm
    $rec.pitch_strokes = $v.strokes
    $rec.pitch_measured_mm = $v.measured_mm
    $rec.pitch_error_mm = $v.error_mm
    $rec.pitch_limit_mm = $v.limit_mm
    $rec.pitch_ok = $v.within
    $rec.pitch_at = (Get-Date).ToUniversalTime().ToString("o")
    $st.data.feeders[$key] = $rec
    $rb = Get-ReadBackProblem "feeders.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { return (New-CycleProblem $why "feeders_write") }
    $verdict = "within the limit"
    if (-not $v.within) { $verdict = "outside the limit" }
    $msg = "Feeder " + $fd + " pitch test: " + $v.strokes + " strokes at " + (Format-CycleNum $v.pitch_mm) + " mm, measured " + (Format-CycleNum $v.measured_mm) + " mm, error " + (Format-CycleNum $v.error_mm) + " mm (" + (Format-CycleNum $v.per_stroke_mm) + " mm a stroke): " + $verdict
    Write-Journal "config.changed" $msg @{ what = "feeder_pitch_test"; section = "feeders"; file = "feeders.json"; feeder = $fd; pitch_mm = $v.pitch_mm; strokes = $v.strokes; measured_mm = $v.measured_mm; error_mm = $v.error_mm; per_stroke_mm = $v.per_stroke_mm; limit_mm = $v.limit_mm; within = $v.within } "gantry"
    return (New-CycleSuccess $msg)
}

# --- the ruler window check (production-cycle plan step 5, 2026-10-25) -----------------------------------------------------------
# The operator brings nozzle N over the pick point of feeder F with the teach controls, reads with a ruler the offset between the
# nozzle tip and the pocket centre, and records dx and dy here. The server takes the radius of that offset, compares it with the
# limit, and writes the result into the feeder's record. Nothing here moves a machine: the record is a typed reading and the route
# sends nothing. ⚠ The server does not see the nozzle, the pocket or the ruler. ⚠ The limit is an ASSUMPTION, not measured on this
# machine: 0.50 mm. It is written with every result, so a later change of the limit does not rewrite an old one. The sign convention is
# the jog buttons' own: dx is positive to the right (X+), dy is positive forward (Y+). docs/SETUP-STATUS.md (feeder_window), and
# docs/CYCLE-DATA.md (the window_* fields).
$feederWindowLimitMm = 0.50
$feederWindowMaxOffsetMm = 10

# The verdict of one window check, as a pure function of the three values the operator gives: the nozzle (a whole number from 1 to the
# fitted count), and dx and dy in mm (-10 to 10). Returns @{ valid; problem; nozzle; dx_mm; dy_mm; error_mm; limit_mm; within }. error_mm
# is the radius of the offset. The radius is rounded to 1e-6 mm (a nanometre) before it is compared, so floating-point noise cannot push an offset that sits
# exactly on the limit over it; 0.5001 is still over. Writes nothing.
function Get-FeederWindowVerdict([string]$nozzleText, [string]$dxText, [string]$dyText) {
    $out = @{ valid = $false; problem = ""; nozzle = 0; dx_mm = 0.0; dy_mm = 0.0; error_mm = 0.0; limit_mm = $feederWindowLimitMm; within = $false }
    $nz = Read-CycleInteger $nozzleText 1 ([int]$headCfg.nozzle_count) "nozzle"
    if (-not $nz.ok) { $out.problem = $nz.why; return $out }
    $dx = Read-CycleNumber $dxText (-$feederWindowMaxOffsetMm) $feederWindowMaxOffsetMm "dx (mm)"
    if (-not $dx.ok) { $out.problem = $dx.why; return $out }
    $dy = Read-CycleNumber $dyText (-$feederWindowMaxOffsetMm) $feederWindowMaxOffsetMm "dy (mm)"
    if (-not $dy.ok) { $out.problem = $dy.why; return $out }
    $x = [double]$dx.value
    $y = [double]$dy.value
    $radius = [Math]::Round([Math]::Sqrt($x * $x + $y * $y), 6)
    $out.valid = $true
    $out.nozzle = [int]$nz.value
    $out.dx_mm = $x
    $out.dy_mm = $y
    $out.error_mm = $radius
    $out.within = ($radius -le $feederWindowLimitMm)
    return $out
}

# Records one window check on feeder n: the verdict of Get-FeederWindowVerdict, written into that feeder's record with the feeder's taught
# X and Y at that moment (window_x_mm, window_y_mm), so that a later teach of the feeder makes the check stale. Refused with nothing
# written when a value is not valid, when the feeder number is not a feeder, when feeders.json cannot be read, when the feeder has no
# taught X and Y, when the read-back fails, or when the write fails. Moves nothing and sends nothing.
function Invoke-FeederWindowRecord([string]$idText, [string]$nozzleText, [string]$dxText, [string]$dyText) {
    $id = Read-CycleInteger $idText 1 $cycleFeederCount "feeder"
    if (-not $id.ok) { return (New-CycleProblem $id.why "feeder_id") }
    $v = Get-FeederWindowVerdict $nozzleText $dxText $dyText
    if (-not $v.valid) { return (New-CycleProblem $v.problem "feeder_value") }
    $fd = [int]$id.value
    $st = Get-FeedersFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "feeders_file") }
    $key = [string]$fd
    $rec = $st.data.feeders[$key]
    if ($null -eq $rec) { $rec = New-FeederRecord }
    if (-not ((Test-FiniteNumber $rec.x_mm 2000) -and (Test-FiniteNumber $rec.y_mm 2000))) { return (New-CycleProblem ("feeder " + $fd + " has no taught X and Y") "feeder_not_taught") }
    $rec.window_nozzle = $v.nozzle
    $rec.window_dx_mm = $v.dx_mm
    $rec.window_dy_mm = $v.dy_mm
    $rec.window_error_mm = $v.error_mm
    $rec.window_limit_mm = $v.limit_mm
    $rec.window_ok = $v.within
    $rec.window_x_mm = [double]$rec.x_mm
    $rec.window_y_mm = [double]$rec.y_mm
    $rec.window_at = (Get-Date).ToUniversalTime().ToString("o")
    $st.data.feeders[$key] = $rec
    $rb = Get-ReadBackProblem "feeders.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { return (New-CycleProblem $why "feeders_write") }
    $verdict = "within the limit"
    if (-not $v.within) { $verdict = "outside the limit" }
    $msg = "Feeder " + $fd + " window check with nozzle " + $v.nozzle + ": offset " + (Format-CycleNum $v.dx_mm) + " mm in X and " + (Format-CycleNum $v.dy_mm) + " mm in Y, radius " + (Format-CycleNum $v.error_mm) + " mm against " + (Format-CycleNum $v.limit_mm) + " mm: " + $verdict
    Write-Journal "config.changed" $msg @{ what = "feeder_window_check"; section = "feeders"; file = "feeders.json"; feeder = $fd; nozzle = $v.nozzle; error_mm = $v.error_mm; limit_mm = $v.limit_mm; within = $v.within } "gantry"
    return (New-CycleSuccess $msg)
}

# --- hand readings of the air and vacuum gauges (production-cycle plan step 5, 2026-10-25) ---------------------------------------------
# The operator types what the gauge shows, with the unit the gauge shows. The server reads no pressure input, so a typed reading is NOT a
# sensed one: the stages air_pressure and vacuum stay not_sensed whatever is recorded (Get-SetupStatus says so in their detail). The
# value and the unit are stored exactly as typed. Nothing is converted and nothing is judged: no limit, no pass or fail.
# gauges.json is { version, air, vacuum }, each an object {value, unit, at} or null (docs/CYCLE-DATA.md).
$gaugeUnits = @{ air = @('bar', 'MPa', 'kPa', 'psi', 'kgf/cm2'); vacuum = @('kPa', 'mmHg', 'inHg', 'bar', 'psi') }
$gaugeValueMin = -1000
$gaugeValueMax = 1000

# One stored reading: {value, unit, at} with the unit a word of its gauge's list. Returns '' when valid, else the sentence.
function Test-GaugeReading($obj, [string]$kind) {
    if (-not (($obj -is [System.Collections.IDictionary]) -or ($obj -is [System.Management.Automation.PSCustomObject]))) { return "the reading is not an object" }
    $uk = Test-CycleKnownKeys $obj @('value', 'unit', 'at') ""
    if ($uk) { return $uk }
    $rq = Test-CycleRequired $obj @('value', 'unit', 'at') ""
    if ($rq) { return $rq }
    $checks = @(
        (Test-CycleField $obj 'value' 'number' $gaugeValueMin $gaugeValueMax),
        (Test-CycleChoice $obj 'unit' $gaugeUnits[$kind]),
        (Test-CycleField $obj 'at' 'text')
    )
    foreach ($c in $checks) { if ($c) { return $c } }
    return ""
}

# Checks gauges.json: an object of version 1 with the two kinds only, each null or a reading that passes Test-GaugeReading.
function Test-GaugesShape($d) {
    $uk = Test-CycleKnownKeys $d @('version', 'air', 'vacuum') ""
    if ($uk) { return $uk }
    foreach ($k in @('air', 'vacuum')) {
        $v = Get-CycleValue $d $k
        if ($null -eq $v) { continue }
        $why = Test-GaugeReading $v $k
        if ($why) { return ($k + ": " + $why) }
    }
    return ""
}

# gauges.json with both kinds present (null when none is recorded), and the value and unit as the file gives them.
function Complete-GaugesData($d) {
    $out = [ordered]@{ version = 1; air = $null; vacuum = $null }
    foreach ($k in @('air', 'vacuum')) {
        $v = Get-CycleValue $d $k
        # The time is written in its round-trip form (ConvertTo-CycleStored): a parsed ISO time is a DateTime, which a string cast would show in the culture.
        if ($null -ne $v) { $out[$k] = [ordered]@{ value = [double](Get-CycleValue $v 'value'); unit = [string](Get-CycleValue $v 'unit'); at = [string](ConvertTo-CycleStored (Get-CycleValue $v 'at')) } }
    }
    return $out
}

# gauges.json as the server reads it: data (complete), exists and problem. Nothing is written by reading it. A file that is there and
# cannot be read is refused and never replaced (Read-DataFile).
function Get-GaugesFileState {
    $r = Read-DataFile $gaugesFile "gauges.json"
    $out = @{ exists = $r.exists; data = (Complete-GaugesData $null); problem = $r.problem }
    if ($r.problem -ne "" -or $null -eq $r.data) { return $out }
    $why = Test-GaugesShape $r.data
    if ($why) { $out.problem = ("gauges.json is not read: " + $why + " - not replaced"); return $out }
    $out.data = Complete-GaugesData $r.data
    return $out
}

# The gauges as the page shows them: the two readings (or null) and the file's problem, '' when it was read.
function Get-GaugesView {
    $g = Get-GaugesFileState
    return [ordered]@{ air = $g.data.air; vacuum = $g.data.vacuum; problem = [string]$g.problem }
}

# One Persian sentence for a stage's detail: the last typed reading and its time, or that none is recorded, or that the file was not read.
# It says the reading is typed, not sensed, and that it changes no state. $problem is gauges.json's problem ('' when it was read).
function Get-GaugeReadingSentence($r, [string]$problem) {
    if ($problem -ne "") { return "خوانش دستی خوانده نشد (gauges.json)؛ فایل دست نزده شده است." }
    if ($null -eq $r) { return "هیچ خوانش دستی ثبت نشده است." }
    $when = [string]$r.at
    if ($when.Length -ge 16) { $when = $when.Substring(0, 16).Replace('T', ' ') }
    return "آخرین خوانش دستی: " + (Format-SetupNum $r.value) + " " + [string]$r.unit + " در " + (Format-SetupFa $when) + " (UTC). این عدد با دست نوشته شده، نه حسگر؛ وضعیت این مرحله را تغییر نمی‌دهد."
}

# The verdict of one typed reading: the kind (air or vacuum, exact words), the value (a number from -1000 to 1000), and the unit (one of the
# kind's list, case-sensitive). Returns @{ valid; problem; code; kind; value; unit }. Writes nothing.
function Get-GaugeVerdict([string]$kindText, [string]$valueText, [string]$unitText) {
    $out = @{ valid = $false; problem = ""; code = ""; kind = ""; value = 0.0; unit = "" }
    $k = [string]$kindText
    if (-not (($k -ceq 'air') -or ($k -ceq 'vacuum'))) { $out.problem = "the kind must be air or vacuum, not '" + (Limit-CycleText $kindText) + "'"; $out.code = "reading_kind"; return $out }
    $v = Read-CycleNumber $valueText $gaugeValueMin $gaugeValueMax "value"
    if (-not $v.ok) { $out.problem = $v.why; $out.code = "reading_value"; return $out }
    $u = [string]$unitText
    if (-not ($gaugeUnits[$k] -ccontains $u)) { $out.problem = ("the unit for " + $k + " must be one of " + ($gaugeUnits[$k] -join ", ") + ", not '" + (Limit-CycleText $unitText) + "'"); $out.code = "reading_unit"; return $out }
    $out.valid = $true
    $out.kind = $k
    $out.value = [double]$v.value
    $out.unit = $u
    return $out
}

# Records one typed reading: the verdict of Get-GaugeVerdict, written into gauges.json under its kind with the time. The previous reading of
# that kind is replaced; the other kind is kept as it was. Refused with nothing written when a value is not valid, when gauges.json cannot be
# read, when the read-back fails, or when the write fails. Moves nothing and sends nothing.
function Invoke-GaugeRecord([string]$kindText, [string]$valueText, [string]$unitText) {
    $v = Get-GaugeVerdict $kindText $valueText $unitText
    if (-not $v.valid) { return (New-CycleProblem $v.problem $v.code) }
    $st = Get-GaugesFileState
    if ($st.problem) { return (New-CycleProblem $st.problem "gauges_file") }
    $st.data[$v.kind] = [ordered]@{ value = $v.value; unit = $v.unit; at = (Get-Date).ToUniversalTime().ToString("o") }
    $rb = Get-ReadBackProblem "gauges.json" $st.data
    if ($rb) { return (New-CycleProblem $rb "readback_refused") }
    $why = Save-CycleFile $gaugesFile $st.data
    if ($why) { return (New-CycleProblem $why "gauges_write") }
    $msg = "Hand reading recorded: " + $v.kind + " " + (Format-CycleNum $v.value) + " " + $v.unit + ", typed from the gauge; the server reads no sensor and judges nothing"
    Write-Journal "config.changed" $msg @{ what = "hand_reading"; section = "setup"; file = "gauges.json"; kind = $v.kind; value = $v.value; unit = $v.unit } "machine"
    return (New-CycleSuccess $msg)
}

# --- the test placement report (production-cycle plan step 3, 2026-10-24) ---------------------------------------------------------
# After a run the operator measures where each part landed and enters the points, one line a part: ref,x_mm,y_mm[,rot_deg]. The report
# compares each point with the job's own CSV point for that ref, in the board's frame (x and y in mm, the rotation in degrees, the job's
# numbers as job.json holds them). Each part is judged against the limits the operator states, and a part with no point is not a pass.
# The parts compared are the ones the page places: top side and not skipped, as the page's plan leaves them out otherwise. Panel copies
# are not compared; the report covers the one board of the saved job. The measured file keeps the job's sha256, so a report of a job that
# has changed since says so and cannot pass.
# ⚠ The points are the operator's reading (a ruler, or a camera read that he transcribes): the server reads nothing on the board.
# Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of
# 106r on a Z lift is unproven. The report moves nothing and sends no command.

# The angle from b to a in degrees, in [-180, 180).
function Get-TestPlacementAngleDelta([double]$a, [double]$b) {
    $d = ($a - $b) % 360
    if ($d -ge 180) { $d = $d - 360 } elseif ($d -lt -180) { $d = $d + 360 }
    return $d
}

# The job's parts the report compares, read from job.json: {ref, x, y, rot} for each component on the top side that is not skipped, in the
# CSV's order. present: the job is there. sha: the sha256 of job.json's bytes. problem: the job cannot be read, has a part with no ref or
# no usable x or y, or names a ref twice (a point could not then say which part it is).
function Get-TestPlacementJobRows {
    $out = @{ present = $false; rows = @(); sha = ""; problem = "" }
    $job = Read-SetupJob
    if ($job.problem -ne "") { $out.problem = "job.json cannot be read"; return $out }
    if (-not $job.present) { return $out }
    $out.present = $true
    $out.sha = Get-RunFileSha256 $jobFile
    $rows = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($c in @($job.data.components)) {
        if ($null -eq $c -or $c.skip -eq $true -or [string]$c.side -eq "bottom") { continue }
        $ref = [string]$c.ref
        if ($ref -eq "") { $out.problem = "a part of the job has no ref"; return $out }
        if (-not ((Test-FiniteNumber $c.x 10000) -and (Test-FiniteNumber $c.y 10000))) { $out.problem = "the job's part " + $ref + " has no usable x or y"; return $out }
        if ($seen.ContainsKey($ref)) { $out.problem = "the job names " + $ref + " more than once, so a measured point could not say which part it is"; return $out }
        $seen[$ref] = $true
        $rot = 0.0
        if (Test-FiniteNumber $c.rot 360) { $rot = [double]$c.rot }
        [void]$rows.Add(@{ ref = $ref; x = [double]$c.x; y = [double]$c.y; rot = $rot })
    }
    $out.rows = @($rows)
    return $out
}

# The comparison, as a pure function. $jobRows as Get-TestPlacementJobRows gives them; $measured a hashtable ref -> @{ x; y; rot } with rot
# $null when no angle was read; $xyLimit in mm (the distance from the job's point) and $rotLimit in degrees (judged where an angle was read).
# Each row has a status: pass, fail or not_measured. A point whose ref the job does not hold is counted as unmatched, and then the report is
# not complete. Returns @{ rows; summary }.
function Get-TestPlacementReport($jobRows, $measured, [double]$xyLimit, [double]$rotLimit) {
    $rows = New-Object System.Collections.ArrayList
    $sumDx = 0.0; $sumDy = 0.0; $sumSq = 0.0; $maxDist = 0.0; $maxRot = 0.0
    $nMeasured = 0; $nPass = 0; $nFail = 0; $nNot = 0; $nRot = 0
    $jobRefs = @{}
    foreach ($j in @($jobRows)) {
        $jobRefs[[string]$j.ref] = $true
        $m = $measured[[string]$j.ref]
        if ($null -eq $m) {
            $nNot++
            [void]$rows.Add(@{ ref = $j.ref; target_x = $j.x; target_y = $j.y; target_rot = $j.rot; status = "not_measured" })
            continue
        }
        $dx = [double]$m.x - [double]$j.x
        $dy = [double]$m.y - [double]$j.y
        $dist = [Math]::Sqrt($dx * $dx + $dy * $dy)
        $drot = $null
        $rotOk = $true
        if ($null -ne $m.rot) {
            $drot = Get-TestPlacementAngleDelta ([double]$m.rot) ([double]$j.rot)
            $nRot++
            if ([Math]::Abs($drot) -gt $maxRot) { $maxRot = [Math]::Abs($drot) }
            $rotOk = ([Math]::Abs($drot) -le $rotLimit)
        }
        $ok = ($dist -le $xyLimit) -and $rotOk
        $nMeasured++
        if ($ok) { $nPass++ } else { $nFail++ }
        $sumDx += $dx; $sumDy += $dy; $sumSq += $dist * $dist
        if ($dist -gt $maxDist) { $maxDist = $dist }
        $status = "fail"
        if ($ok) { $status = "pass" }
        [void]$rows.Add(@{ ref = $j.ref; target_x = $j.x; target_y = $j.y; target_rot = $j.rot; measured_x = [double]$m.x; measured_y = [double]$m.y; measured_rot = $m.rot; dx = $dx; dy = $dy; dist = $dist; drot = $drot; status = $status })
    }
    $unmatched = @()
    foreach ($k in @($measured.Keys)) { if (-not $jobRefs.ContainsKey([string]$k)) { $unmatched += [string]$k } }
    $nUnmatched = @($unmatched).Count
    $complete = ($nNot -eq 0 -and $nUnmatched -eq 0)
    $summary = @{
        parts = @($jobRows).Count; measured = $nMeasured; pass = $nPass; fail = $nFail; not_measured = $nNot; unmatched = $nUnmatched
        complete = $complete; all_pass = ($complete -and $nFail -eq 0)
        mean_dx = $(if ($nMeasured -gt 0) { $sumDx / $nMeasured } else { $null })
        mean_dy = $(if ($nMeasured -gt 0) { $sumDy / $nMeasured } else { $null })
        rms = $(if ($nMeasured -gt 0) { [Math]::Sqrt($sumSq / $nMeasured) } else { $null })
        max_dist = $(if ($nMeasured -gt 0) { $maxDist } else { $null })
        rot_measured = $nRot; max_abs_drot = $(if ($nRot -gt 0) { $maxRot } else { $null })
        xy_limit = $xyLimit; rot_limit = $rotLimit; unmatched_refs = @($unmatched | Select-Object -First 20)
    }
    return @{ rows = @($rows); summary = $summary }
}

# The measured file's shape, as its reader checks it. '' when it is read, otherwise why it is refused.
function Test-TestPlacementShape($d) {
    if ($null -eq $d) { return "the file is empty" }
    if (-not (Test-FiniteNumber $d.version 1000) -or [double]$d.version -ne 1) { return "version is not 1" }
    if ([string]$d.job_sha256 -notmatch '^[0-9a-f]{64}$') { return "job_sha256 is not a sha256" }
    if (-not (Test-FiniteNumber $d.job_parts 100000)) { return "job_parts is not a number" }
    if ($null -eq $d.limits -or -not (Test-FiniteNumber $d.limits.xy_mm 5) -or [double]$d.limits.xy_mm -lt 0.005) { return "the xy limit is not from 0.005 to 5 mm" }
    if (-not (Test-FiniteNumber $d.limits.rot_deg 5) -or [double]$d.limits.rot_deg -lt 0.05) { return "the rotation limit is not from 0.05 to 5 degrees" }
    if ($null -eq $d.measured) { return "measured is missing" }
    $n = 0
    foreach ($m in @($d.measured)) {
        $n++
        if ($null -eq $m -or [string]$m.ref -eq "" -or -not (Test-FiniteNumber $m.x 10000) -or -not (Test-FiniteNumber $m.y 10000)) { return "point " + $n + " has no usable ref, x or y" }
        if ($null -ne $m.rot -and -not (Test-FiniteNumber $m.rot 360)) { return "point " + $n + " has an unusable rot" }
    }
    if ($n -gt $testPlacementMaxParts) { return "more than " + $testPlacementMaxParts + " points" }
    return ""
}

# test-placement.json as the server reads it: exists, data (null when missing or not read) and problem. Read-DataFile's rules: a file that
# is there and cannot be read is never replaced, and a missing one with a copy beside it is refused.
function Get-TestPlacementFileState {
    $r = Read-DataFile $testPlacementFile "test-placement.json"
    $out = @{ exists = $r.exists; data = $null; problem = $r.problem }
    if ($r.problem -ne "" -or $null -eq $r.data) { return $out }
    $why = Test-TestPlacementShape $r.data
    if ($why) { $out.problem = "test-placement.json is not read: " + $why + " - not replaced"; return $out }
    $out.data = $r.data
    return $out
}

# The operator's points as the text holds them: one line a part, ref,x_mm,y_mm or ref,x_mm,y_mm,rot_deg. A first line whose ref is "ref" (in
# any letter case) and whose x_mm is not a number is a header and is skipped, so a point named Ref with a number in x_mm is still a point;
# blank lines are skipped. Returns @{ ok; problem (naming the line); rows = @{ ref; x; y; rot } }, with rot $null when none was given. A ref
# may not contain a comma.
function ConvertFrom-TestPlacementCsv([string]$text) {
    $out = @{ ok = $false; problem = ""; rows = @() }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $style = [System.Globalization.NumberStyles]::Float
    $rows = New-Object System.Collections.ArrayList
    $lines = @(($text -replace "`r", "") -split "`n")
    $first = $true
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $lineNo = $i + 1
        $line = ([string]$lines[$i]).Trim()
        if ($line -eq "") { continue }
        $f = @($line -split "," | ForEach-Object { ([string]$_).Trim() })
        $isHeader = $false
        if ($first -and $f[0].ToLowerInvariant() -eq "ref") {
            $probe = 0.0
            $isHeader = ($f.Count -lt 2 -or -not [double]::TryParse($f[1], $style, $inv, [ref]$probe))
        }
        $first = $false
        if ($isHeader) { continue }
        if ($f.Count -lt 3 -or $f.Count -gt 4) { $out.problem = "line " + $lineNo + " has " + $f.Count + " fields; it must be ref,x_mm,y_mm or ref,x_mm,y_mm,rot_deg"; return $out }
        $ref = $f[0]
        if ($ref.Length -gt 64) { $out.problem = "line " + $lineNo + ": the ref is longer than 64 characters"; return $out }
        if ($ref -eq "") { $out.problem = "line " + $lineNo + ": the ref is empty"; return $out }
        $x = 0.0
        if (-not [double]::TryParse($f[1], $style, $inv, [ref]$x) -or -not (Test-FiniteNumber $x 10000)) { $out.problem = "line " + $lineNo + ": x_mm must be a number from -10000 to 10000, not '" + (Limit-CycleText $f[1]) + "'"; return $out }
        $y = 0.0
        if (-not [double]::TryParse($f[2], $style, $inv, [ref]$y) -or -not (Test-FiniteNumber $y 10000)) { $out.problem = "line " + $lineNo + ": y_mm must be a number from -10000 to 10000, not '" + (Limit-CycleText $f[2]) + "'"; return $out }
        $rot = $null
        if ($f.Count -eq 4) {
            $r = 0.0
            if (-not [double]::TryParse($f[3], $style, $inv, [ref]$r) -or -not (Test-FiniteNumber $r 360)) { $out.problem = "line " + $lineNo + ": rot_deg must be a number from -360 to 360, not '" + (Limit-CycleText $f[3]) + "'"; return $out }
            $rot = $r
        }
        if ($rows.Count -ge $testPlacementMaxParts) { $out.problem = "more than " + $testPlacementMaxParts + " points"; return $out }
        [void]$rows.Add(@{ ref = $ref; x = $x; y = $y; rot = $rot })
    }
    if ($rows.Count -eq 0) { $out.problem = "no points: the text is empty"; return $out }
    $out.ok = $true
    $out.rows = @($rows)
    return $out
}

# POST /api/test-placement/measure: the operator's points for the saved job, with the limits he states, written to test-placement.json with the
# job's sha256. Refused by name, with nothing written, when a limit is not a number in range, when no job is saved or it cannot be read or
# has no part the page places, when the text does not read, when a ref is listed twice or is not a part of the job (a point that matches
# nothing would be dropped without a word, so the whole text is refused), and when the file cannot be written or read back. Moves nothing.
function Invoke-TestPlacementMeasure([string]$text, [string]$xyText, [string]$rotText) {
    $xy = Read-CycleNumber $xyText 0.005 5 "the xy limit"
    if (-not $xy.ok) { return (New-CycleProblem $xy.why "placement_value") }
    $rot = Read-CycleNumber $rotText 0.05 5 "the rotation limit"
    if (-not $rot.ok) { return (New-CycleProblem $rot.why "placement_value") }
    $job = Get-TestPlacementJobRows
    if ($job.problem -ne "") { return (New-CycleProblem $job.problem "placement_job") }
    if (-not $job.present) { return (New-CycleProblem "no job is saved (job.json); save the job first" "placement_job") }
    if (@($job.rows).Count -eq 0) { return (New-CycleProblem "the saved job has no part the page places" "placement_job") }
    $csv = ConvertFrom-TestPlacementCsv $text
    if (-not $csv.ok) { return (New-CycleProblem $csv.problem "placement_csv") }
    $jobRefs = @{}
    foreach ($j in $job.rows) { $jobRefs[[string]$j.ref] = $true }
    $seen = @{}
    $unknown = @()
    foreach ($r in $csv.rows) {
        if ($seen.ContainsKey($r.ref)) { return (New-CycleProblem ("the ref " + $r.ref + " is listed twice") "placement_csv") }
        $seen[$r.ref] = $true
        if (-not $jobRefs.ContainsKey($r.ref)) { $unknown += $r.ref }
    }
    if (@($unknown).Count -gt 0) { return (New-CycleProblem ("not parts of the saved job: " + ((@($unknown) | Select-Object -First 5) -join ", ")) "placement_csv") }
    $points = New-Object System.Collections.ArrayList
    foreach ($r in $csv.rows) { [void]$points.Add(@{ ref = $r.ref; x = $r.x; y = $r.y; rot = $r.rot }) }
    $data = @{
        version = 1; at = (Get-Date).ToUniversalTime().ToString("o"); job_sha256 = $job.sha; job_parts = @($job.rows).Count
        limits = @{ xy_mm = $xy.value; rot_deg = $rot.value }; measured = @($points)
    }
    $rb = Test-TestPlacementShape $data
    if ($rb) { return (New-CycleProblem ("the change would leave test-placement.json unreadable (" + $rb + ")") "readback_refused") }
    $why = Save-CycleFile $testPlacementFile $data
    if ($why) { return (New-CycleProblem $why "placement_write") }
    $msg = "Test placement: " + $points.Count + " of " + @($job.rows).Count + " parts measured against the saved job, limits " + (Format-CycleNum $xy.value) + " mm and " + (Format-CycleNum $rot.value) + " degrees"
    Write-Journal "config.changed" $msg @{ what = "test_placement_measured"; section = "test_placement"; file = "test-placement.json"; measured = $points.Count; parts = @($job.rows).Count; xy_mm = $xy.value; rot_deg = $rot.value; job_sha256 = $job.sha } "gantry"
    return (New-CycleSuccess $msg)
}

# What the report page reads (GET /api/test-placement/report, and the checklist through Get-TestPlacementStage): the job's parts, the stored
# points and limits, and the report when both are there. why says which: ok; job (the job cannot be read); no_job; file (test-placement.json
# cannot be read); no_measurement. Reads only; moves nothing.
function Get-TestPlacementView([string]$message) {
    $job = Get-TestPlacementJobRows
    $fs = Get-TestPlacementFileState
    $out = @{
        success = $true; message = $message; why = ""; parts = @($job.rows).Count; job_present = $job.present; job_sha256 = $job.sha
        job_problem = $job.problem; file_exists = $fs.exists; file_problem = $fs.problem; measured_at = ""; job_matches = $false
        limits = $null; points = 0; report = $null
    }
    if ($job.problem -ne "") { $out.why = "job"; return $out }
    if (-not $job.present) { $out.why = "no_job"; return $out }
    if ($fs.problem -ne "") { $out.why = "file"; return $out }
    if ($null -eq $fs.data) { $out.why = "no_measurement"; return $out }
    $map = @{}
    foreach ($m in @($fs.data.measured)) {
        $rot = $null
        if ($null -ne $m.rot) { $rot = [double]$m.rot }
        $map[[string]$m.ref] = @{ x = [double]$m.x; y = [double]$m.y; rot = $rot }
    }
    $out.report = Get-TestPlacementReport $job.rows $map ([double]$fs.data.limits.xy_mm) ([double]$fs.data.limits.rot_deg)
    $out.why = "ok"
    $out.measured_at = [string]$fs.data.at
    $out.job_matches = ([string]$fs.data.job_sha256 -eq $job.sha)
    $out.limits = @{ xy_mm = [double]$fs.data.limits.xy_mm; rot_deg = [double]$fs.data.limits.rot_deg }
    $out.points = @($fs.data.measured).Count
    return $out
}

# The checklist's test_placement stage, from Get-TestPlacementView. done: the stored points cover every part the page places, every part is
# within the limits the operator stated, and the job is the one measured. partial: some part is not measured or out of its limit, a point
# matches no part, or the job has changed since. missing: no job, no measurement, or the file cannot be read. Read only.
function Get-TestPlacementStage($v) {
    $out = @{ state = "missing"; detail = ""; action = "" }
    $why = [string]$v.why
    if ($why -eq "job") { $out.detail = "فایل کار (job.json) خوانده نمی‌شود، پس جای قطعه‌ها با نقطهٔ CSV مقایسه نمی‌شود: " + $v.job_problem + "."; $out.action = "فایل کار را ببینید؛ سرور آن را جایگزین نمی‌کند."; return $out }
    if ($why -eq "no_job") { $out.detail = "کاری ذخیره نشده است، پس جای قطعه‌ها با نقطهٔ CSV مقایسه نمی‌شود."; $out.action = "کار را در زبانهٔ «📐 برد و چیدمان» بارگذاری و ذخیره کنید."; return $out }
    if ($why -eq "file") { $out.detail = "فایل اندازه‌گیری (test-placement.json) خوانده نمی‌شود: " + $v.file_problem + "."; $out.action = "فایل را ببینید؛ سرور آن را جایگزین نمی‌کند."; return $out }
    if ($why -eq "no_measurement") { $out.detail = "هنوز جای قطعه‌های کار اندازه‌گیری و ثبت نشده است."; $out.action = "بعد از یک اجرا، جای هر قطعه را در کارت «📏 اندازه‌گیری جای قطعه» زبانهٔ «⚡ اجرای خودکار» وارد کنید."; return $out }
    if ([int]$v.parts -eq 0) { $out.detail = "کار هیچ قطعه‌ای ندارد که صفحه بگذارد."; $out.action = "کار را بررسی کنید."; return $out }
    $s = $v.report.summary
    $n = Format-SetupNum $v.parts
    if ($s.all_pass -eq $true -and $v.job_matches -eq $true) {
        $out.state = "done"
        $out.detail = "همهٔ " + $n + " قطعهٔ کار اندازه‌گیری شده‌اند و در حد تعیین‌شده‌اند (" + (Format-SetupNum $s.xy_limit) + " mm و " + (Format-SetupNum $s.rot_limit) + " درجه)؛ اندازه‌گیری مربوط به همین کار است."
        return $out
    }
    $reasons = @()
    if ([int]$s.not_measured -gt 0) { $reasons += (Format-SetupNum $s.not_measured) + " قطعه اندازه‌گیری نشده" }
    if ([int]$s.fail -gt 0) { $reasons += (Format-SetupNum $s.fail) + " قطعه خارج از حد" }
    if ([int]$s.unmatched -gt 0) { $reasons += (Format-SetupNum $s.unmatched) + " نقطه به قطعه‌ای از کار نمی‌خورد" }
    if ($v.job_matches -ne $true) { $reasons += "کار از زمان اندازه‌گیری تغییر کرده است" }
    $out.state = "partial"
    $out.detail = "از " + $n + " قطعه: " + ($reasons -join "، ") + "."
    if ($v.job_matches -ne $true) { $out.action = "اندازه‌گیری را برای کار فعلی تکرار کنید." } else { $out.action = "قطعه‌های اندازه‌گیری‌نشده یا خارج از حد را دوباره اندازه بگیرید و ثبت کنید." }
    return $out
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
    if ($null -eq $rec -or $null -eq $rec.x_mm) { return (New-CycleProblem ("feeder " + $fd + " has no taught position yet - teach it first") "feeder_not_taught") }
    # Step S10b (section 5.1): under plc the move needs the token, which this route asks for before it.
    if (Test-GantryTokenMode) {
        $tkFeeder = Request-GantryToken
        if ($null -ne $tkFeeder) { return (New-CycleFailure ([string]$tkFeeder.text) ([string]$tkFeeder.code)) }
    }
    $refusal = Start-GantryMoveTo ([double]$rec.x_mm) ([double]$rec.y_mm) 0
    if ($null -ne $refusal) { return (New-CycleFailure ([string]$refusal.text) ([string]$refusal.code)) }
    $note = ""
    if ([string]$rec.datum_id -ne [string]$machineState.datum_id) { $note = " (taught under datum " + [string]$rec.datum_id + ", the current datum is " + [string]$machineState.datum_id + ")" }
    return (New-CycleSuccess ("Feeder " + $fd + ": the top camera is moving to the pocket at X " + (Format-CycleNum $rec.x_mm) + ", Y " + (Format-CycleNum $rec.y_mm) + " mm" + $note))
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
    if ($boardCount -gt 0) { $p = Get-BoardPlane $cs.data ([string]$machineState.datum_id); $plane = @{ problem = $p.problem; used = $p.used; untipped = $p.untipped; datum_mismatch = $p.datum_mismatch; why = $p.why } }
    return [ordered]@{
        file = "cycle.json"; exists = $cs.exists; problem = $cs.problem; cycle = $cs.data
        board = [ordered]@{ points = $boardCount; surface = $plane }
        feeders = $fv
        datum_id = [string]$machineState.datum_id; datum_source = [string]$machineState.datum_source
        z_timing_in_use = [ordered]@{ base_ms = [double]$zTimingCfg.base_ms; ms_per_mm = [double]$zTimingCfg.ms_per_mm; source = [string]$zTimingCfg.source }
        z_max_down_mm = [double]$headCfg.z_max_down_mm; z_pulses_per_mm = [double]$headCfg.z_pulses_per_mm; nozzle_count = [int]$headCfg.nozzle_count
        park = (Get-ParkReport)
        load_problems = [ordered]@{ cycle = [string]$script:cycleLoadProblem; feeders = [string]$script:feedersLoadProblem }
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
$machineState = [hashtable]::Synchronized(@{
    armed = $false
    armed_by = ""
    datum_set = $false
    datum_source = $null
    # Which datum the current gantry coordinates belong to, new at every Set-Datum, and when
    # it was taken (UTC). Provenance only: a gantry position stored in a calibration carries
    # it, so a position taken under an earlier Reset can be told apart. Nothing refuses on it.
    datum_id = $null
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

# Step S13 (docs/HEAD-BACKEND.md section 8.2, row 8; docs/SAFETY-RESIDUALS.md, step S13). Under a head-PLC backend the head row of link_up names the
# head PLC and its address, set here after the table is built, so the vendor board's row above is not edited and the vendor text never stands for the
# PLC. The status answer refreshes the status. A row that cannot be read is Unknown, never the vendor's text. A label only: it is not a safety
# indication, and the standing residuals of docs/SAFETY-RESIDUALS.md hold (the E-stop is single-channel and needs a person; no EDM; no guard interlock).
if ([string]$script:headBackend -and ([string]$script:headBackend -cne 'vendor-udp')) {
    $machineState.link_up[1] = @{ board = 'Head PLC (8-Z + 8-R + 8-Valves)'; ip = ''; port = 0; status = 'Unknown (head PLC row not read)' }
    if ($null -ne ${function:Get-HeadPlcLinkRow}) {
        try { $machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs)) } catch { }
    }
}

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

# Appends ONE line to air-runs.jsonl, the air-run ledger (docs/SETUP-STATUS.md). Called by the cycle executor's Write-AirRunLedger and by
# nothing else: the production route calls Add-ProductionRecord, which never reaches this file (test_production_counters.ps1 checks it). If the
# file ends without a line break (a write that was cut short), a break is written first, so that the new line is a line of its own. Returns
# @{ ok; error }; a path that is not set writes nothing and says so. Touches only that file. Sends nothing.
function Add-AirRunLedgerLine([string]$line) {
    $res = @{ ok = $false; error = "" }
    try {
        if ([string]$airRunsFile -eq "") { $res.error = "No air-run ledger file is set"; return $res }
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $lead = ""
        if (Test-Path -LiteralPath $airRunsFile) {
            $fs = [System.IO.File]::Open($airRunsFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                if ($fs.Length -gt 0) {
                    [void]$fs.Seek(-1, [System.IO.SeekOrigin]::End)
                    if ($fs.ReadByte() -ne 10) { $lead = "`n" }
                }
            } finally { $fs.Dispose() }
        }
        [System.IO.File]::AppendAllText($airRunsFile, ($lead + $line + "`n"), $utf8)
        $res.ok = $true
    } catch {
        $res.error = "the line was not written: " + (($_.Exception.Message -replace '\s+', ' ').Trim())
    }
    return $res
}

# ---- Production-cycle plan step 13: Z as a labelled belief, and the command-trust holes closed ------------------
# ---------------------------------------------------------------------------------------------------------------------------------
# The startup checklist (setup stages, step 1): a READ-ONLY status of every setup and calibration stage, so the operator can see what
# is done and what is missing (GET /api/setup/status; docs/SETUP-STATUS.md). It reads only the server's memory and the files the server
# already reads: $machineState, $gantryCfg, $homingCfg, $headCfg, nozzle-calibration.json (Read-CalibFile), feeders.json
# (Get-FeedersFileState), cycle.json (Get-CycleFileState), job.json (Read-SetupJob), production-counters.json (Read-SetupRunCounts) and the
# air-run ledger air-runs.jsonl (Read-SetupAirRuns: the dry run counts its complete lines, and nothing else).
# It writes nothing, changes no state, sends no UDP and no ZMC command, and takes no busy lock. It is served during a run (the busy
# allowlist) and during a homing or other wait (Test-StopRequested), as a status poll is. Nothing here reads production-log.jsonl: that
# file grows without limit, and reading it inside the stop poll would delay a STOP (docs/SETUP-STATUS.md, rule 9). The ledger is read whole,
# which is small: one line for each completed air run.
# A stage is done only on a value that was read and checked: a seed, a placeholder (focus 600), a camera matrix that is incomplete or
# degenerate, a datum that was not set by the home sensors, or a file that is absent is never done. Where the server holds nothing, the
# stage says so (not_sensed, not_built) instead of guessing. The head Z stage is never done: the boards acknowledge nothing, so a height
# is the server's belief.
# The text of a stage is Persian. The raw tokens (state names, datum sources, file keys, the English reasons the readers keep) stay in
# the code and in the journal; each action names the control the page shows, in the words the page uses for it.
# ⚠ Not a safety function. A "done" says that a record exists in the server or its files, not that the machine is in that state. The
# standing residuals, unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so
# a Z height and a vacuum are beliefs; air pressure and vacuum are not sensed; and the effect of 106r on a Z lift is unproven.

# The Persian digits (۰ to ۹) for the ASCII digits of a text, so a number in a Persian sentence reads as the page's numbers do.
function Format-SetupFa([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        if ($ch -ge [char]'0' -and $ch -le [char]'9') { [void]$sb.Append([char](0x06F0 + ([int]$ch - [int][char]'0'))) }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

# A number for a sentence: the invariant culture (a Persian-locale PC writes 12.5 as 12,5), Persian digits.
function Format-SetupNum($v) {
    if ($null -eq $v) { return (Format-SetupFa "0") }
    return (Format-SetupFa ([double]$v).ToString("0.###", [System.Globalization.CultureInfo]::InvariantCulture))
}

# A list of numbers for a sentence: the first $max, then how many more. "هیچ" when empty.
function Format-SetupList($items, [int]$max = 8) {
    $arr = @($items)
    if ($arr.Count -eq 0) { return "هیچ" }
    $shown = @()
    foreach ($x in @($arr | Select-Object -First $max)) { $shown += (Format-SetupFa ([string]$x)) }
    $text = ($shown -join "، ")
    if ($arr.Count -gt $max) { $text = $text + " و " + (Format-SetupFa ([string]($arr.Count - $max))) + " دیگر" }
    return $text
}

function New-SetupStage([string]$id, [string]$group, [string]$title, [string]$state, [string]$detail, [string]$action) {
    return [ordered]@{ id = $id; group = $group; title = $title; state = $state; detail = $detail; action = $action }
}

# done when all $total are good, partial when some are, missing when none (and when there is nothing to count).
function Get-SetupCountState([int]$good, [int]$total) {
    if ($total -gt 0 -and $good -ge $total) { return "done" }
    if ($good -gt 0) { return "partial" }
    return "missing"
}

# The note a stage puts in front of its detail when one of the files it reads is not read. The reader's own reason is English and is
# not repeated: the file's name is what the operator needs to find it, and the file is left as it is.
function Get-SetupFileNote([string]$name) {
    return ($name + " خوانده نشد و دست نزده شده است. ")
}

# How the gantry datum was set, as one Persian sentence. The three values are the ones Set-Datum is given: switch_home (the home sensors),
# mark (the reference mark) and corner_manual (by hand). Any other value, or none, is said to be unrecorded rather than guessed.
function Get-SetupDatumSentence([string]$source) {
    if ($source -ceq "switch_home") { return "مبدأ در این نشست با سنسورهای Home تنظیم شده است." }
    if ($source -ceq "mark") { return "مبدأ در این نشست از روی علامت مرجع دوربین بالا تنظیم شده است." }
    if ($source -ceq "corner_manual") { return "مبدأ در این نشست با دست تنظیم شده است (گانتری را دستی به گوشه برده‌اید)." }
    return "روش تنظیم مبدأ در این نشست ثبت نشده است."
}

# A nozzle's offset counts as MEASURED when the server's own offset_measured holds (calibrated true, the same test
# Get-NozzleBoardXy uses), both offsets are finite, and the source is not the factory seed ("factory file ... NOT measured").
# A calibrated nozzle whose offsets came from the factory file is therefore not measured.
function Test-SetupNozzleMeasured($r) {
    if ($null -eq $r) { return $false }
    if ($r.calibrated -ne $true) { return $false }
    if (-not ((Test-FiniteNumber $r.offset_x_mm 1000) -and (Test-FiniteNumber $r.offset_y_mm 1000))) { return $false }
    $src = [string]$r.offset_source
    if ($src.StartsWith("factory", [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $true
}

# A focus depth that was measured: a positive finite step count that is not the placeholder the seed writes (600, the seed in the
# calibration route, "focus_z_steps = 600"). The placeholder is named here, not read from the seed, because the seed is a literal.
function Test-SetupFocusReal($r, [double]$placeholder = 600) {
    if ($null -eq $r) { return $false }
    if (-not (Test-FiniteNumber $r.focus_z_steps 1000000)) { return $false }
    $v = [double]$r.focus_z_steps
    return ($v -gt 0 -and $v -ne $placeholder)
}

# How many of the required feeders have a field that was taught: what = 'taught' (x_mm and y_mm), 'depth' (pick_depth_mm, above 0 and
# no more than 50 mm) or 'kind' (kind pneumatic). A feeder with no record counts as not taught. Returns @{ good; total; bad (the numbers
# not taught) }.
function Get-SetupFeederTally([int[]]$required, $recs, [string]$what) {
    $good = 0
    $bad = @()
    foreach ($f in $required) {
        $r = $null
        if ($recs.ContainsKey($f)) { $r = $recs[$f] }
        $ok = $false
        if ($null -ne $r) {
            if ($what -eq 'taught') { $ok = ((Test-FiniteNumber $r.x_mm 2000) -and (Test-FiniteNumber $r.y_mm 2000)) }
            elseif ($what -eq 'depth') { $ok = ((Test-FiniteNumber $r.pick_depth_mm 50) -and ([double]$r.pick_depth_mm -gt 0)) }
            elseif ($what -eq 'kind') { $ok = ([string]$r.kind -ceq 'pneumatic') }
            elseif ($what -eq 'pitch') { $ok = (($r.pitch_ok -is [bool]) -and [bool]$r.pitch_ok) }
            elseif ($what -eq 'window') { $ok = ((Get-SetupWindowState $r) -eq 'ok') }
        }
        if ($ok) { $good++ } else { $bad += $f }
    }
    return @{ good = $good; total = $required.Count; bad = @($bad) }
}

# One feeder's ruler window check against its taught position (production-cycle plan step 5): 'never' when no check is recorded; 'stale'
# when the feeder was taught again after the check (its window_x_mm and window_y_mm are not its x_mm and y_mm, within 1e-6 mm), or when it has
# no taught position now; 'failed' when the check is recorded outside the limit at the current position; 'ok' only when it is recorded within
# the limit at the current position. Stale is read before failed: a check made at an older position is no answer for this one, either way.
function Get-SetupWindowState($r) {
    if ($null -eq $r -or -not ($r.window_ok -is [bool])) { return "never" }
    $taught = ((Test-FiniteNumber $r.x_mm 2000) -and (Test-FiniteNumber $r.y_mm 2000))
    $checked = ((Test-FiniteNumber $r.window_x_mm 2000) -and (Test-FiniteNumber $r.window_y_mm 2000))
    $same = $taught -and $checked -and ([Math]::Abs([double]$r.window_x_mm - [double]$r.x_mm) -le 1e-6) -and ([Math]::Abs([double]$r.window_y_mm - [double]$r.y_mm) -le 1e-6)
    if (-not $same) { return "stale" }
    if (-not [bool]$r.window_ok) { return "failed" }
    return "ok"
}

# job.json as the page saves it (/api/job/save). loaded: the file is there and parses to an object, whatever it holds (a saved board
# origin with no components is loaded). present: loaded and at least one component. Read only; the server holds no job in memory, so the
# saved file is the job it can see. Returns @{ loaded; present; data; problem; components }.
function Read-SetupJob {
    $out = @{ loaded = $false; present = $false; data = $null; problem = ""; components = 0 }
    if ([string]$jobFile -eq "" -or -not (Test-Path -LiteralPath $jobFile)) { return $out }
    try {
        $text = [System.IO.File]::ReadAllText($jobFile, [System.Text.Encoding]::UTF8)
        $d = $text | ConvertFrom-Json
        $out.data = $d
        $out.loaded = ($null -ne $d)
        $n = 0
        if ($null -ne $d -and $null -ne $d.components) { $n = @($d.components).Count }
        $out.components = $n
        $out.present = ($n -gt 0)
    } catch { $out.problem = "job.json is not readable" }
    return $out
}

# production-counters.json: the counts the production page shows (Get-ProductionCounters and Add-ProductionRecord use the same file).
# The checklist takes its run counts from this small file and not from production-log.jsonl, which grows without limit and would make the
# STOP poll slow when the route is served during a wait. So the counts are the ones since the last zeroing (/api/production/reset-counters),
# while the log is kept whole. docs/SETUP-STATUS.md, rule 9. Read only: a file that is there and cannot be read is not replaced, and its
# counts are then taken as none, with a problem text.
function Read-SetupRunCounts {
    $out = @{ exists = $false; production = 0; dry = 0; problem = "" }
    if ([string]$prodCountFile -eq "" -or -not (Test-Path -LiteralPath $prodCountFile)) { return $out }
    $out.exists = $true
    try {
        $d = [System.IO.File]::ReadAllText($prodCountFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($null -eq $d) { throw "empty" }
        $out.production = [int]$d.production.panels
        $out.dry = [int]$d.route_test.panels
    } catch {
        $out.production = 0
        $out.dry = 0
        $out.problem = "production-counters.json is not readable"
    }
    return $out
}

# air-runs.jsonl as the dry-run stage reads it: how many of its lines are COMPLETE air runs, that is, a line that parses as a JSON object
# with mode 'air', outcome 'complete' and a run_uid. A torn or foreign line is not counted. A file that is there and cannot be read answers
# with a problem text and no count. A file that is not there answers exists = false and no count. docs/SETUP-STATUS.md, rule 12.
# The read is INCREMENTAL (docs/SAFETY-RESIDUALS.md, 2026-10-24). This file is read inside the stop poll's wait, so its time must follow what
# was added, not the whole file. The server only appends to it, so the count of the bytes already read is kept in $script:airRunsCount
# together with a SHA-256 of those bytes. A read checks first that those bytes still hash the same, and then parses only the lines added
# since. If they do not (a hand edit, a replaced file), the whole file is counted again.
# The answer is always the count of the file as it is now. The first read of a long file is the slow one: it parses every line once.
$script:airRunsCount = $null

# The complete air-run lines in $text, and how many lines were parsed as JSON objects (the read's own measure, for the test). A line ends at a
# line feed, a carriage return or both, as StreamReader.ReadLine ended them before the incremental read.
function Get-AirRunLineCount([string]$text) {
    $complete = [int]0
    $parsed = [int]0
    foreach ($raw in ($text -split '[\r\n]')) {
        $t = $raw.Trim().TrimStart([char]0xFEFF).Trim()
        if (-not ($t.StartsWith("{") -and $t.EndsWith("}"))) { continue }
        $parsed = $parsed + 1
        try {
            $d = $t | ConvertFrom-Json
            if ([string]$d.mode -ceq 'air' -and [string]$d.outcome -ceq 'complete' -and [string]$d.run_uid -ne "") { $complete = $complete + 1 }
        } catch { }
    }
    return @{ complete = $complete; parsed = $parsed }
}

function Read-SetupAirRuns {
    $out = @{ exists = $false; complete = 0; problem = ""; parsed = 0 }
    if ([string]$airRunsFile -eq "" -or -not (Test-Path -LiteralPath $airRunsFile)) { $script:airRunsCount = $null; return $out }
    $out.exists = $true
    try {
        $bytes = [System.IO.File]::ReadAllBytes($airRunsFile)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $held = $script:airRunsCount
            $start = [int]0
            $base = [int]0
            if ($null -ne $held -and [int64]$held.offset -le [int64]$bytes.Length -and ([Convert]::ToBase64String($sha.ComputeHash($bytes, 0, [int]$held.offset)) -ceq [string]$held.digest)) {
                $start = [int]$held.offset
                $base = [int]$held.complete
            }
            # Whole lines only are kept: a last line with no terminator yet is counted for this answer and read again on the next one. A line
            # ends at a line feed or a carriage return (as ReadLine ends it), so a file with CR-only endings still advances the kept count.
            # A CR at the cut that is followed by a LF later is an empty line then, so no line is counted twice.
            $lastEnd = -1
            for ($i = $bytes.Length - 1; $i -ge $start; $i--) { if ($bytes[$i] -eq 10 -or $bytes[$i] -eq 13) { $lastEnd = $i; break } }
            $end = $start
            if ($lastEnd -ge $start) { $end = $lastEnd + 1 }
            $whole = Get-AirRunLineCount ([System.Text.Encoding]::UTF8.GetString($bytes, $start, $end - $start))
            $tail = @{ complete = 0; parsed = 0 }
            if ($bytes.Length -gt $end) { $tail = Get-AirRunLineCount ([System.Text.Encoding]::UTF8.GetString($bytes, $end, $bytes.Length - $end)) }
            $script:airRunsCount = @{ offset = [int64]$end; complete = $base + $whole.complete; digest = [Convert]::ToBase64String($sha.ComputeHash($bytes, 0, $end)) }
            $out.complete = $base + $whole.complete + $tail.complete
            $out.parsed = $whole.parsed + $tail.parsed
        } finally { $sha.Dispose() }
    } catch {
        $script:airRunsCount = $null
        $out.complete = 0
        $out.problem = "air-runs.jsonl is not readable"
    }
    return $out
}

# The stages of the startup checklist, in order, each @{ id; group; title; state; detail; action }. The five states are done, partial,
# missing, not_sensed and not_built. Every rule is written beside its stage below. Reads only (see the header of this section).
function Get-SetupStatus {
    $nozCount = [int]$headCfg.nozzle_count
    $stages = New-Object System.Collections.ArrayList

    # --- the files the stages read (each read is one the server already makes) ---
    $calRead = Read-CalibFile
    $calData = $calRead.data
    $calNote = ""
    if ([string]$calRead.problem -ne "") { $calNote = Get-SetupFileNote "nozzle-calibration.json" }
    $job = Read-SetupJob
    $jobNote = ""
    if ([string]$job.problem -ne "") { $jobNote = Get-SetupFileNote "job.json" }
    $runs = Read-SetupRunCounts
    $runNote = ""
    if ([string]$runs.problem -ne "") { $runNote = Get-SetupFileNote "production-counters.json" }
    $air = Read-SetupAirRuns
    $airNote = ""
    if ([string]$air.problem -ne "") { $airNote = Get-SetupFileNote "air-runs.jsonl" }
    $fs = Get-FeedersFileState
    $feedNote = ""
    if ([string]$fs.problem -ne "") { $feedNote = Get-SetupFileNote "feeders.json" }
    $cs = Get-CycleFileState
    $cycNote = ""
    if ([string]$cs.problem -ne "") { $cycNote = Get-SetupFileNote "cycle.json" }
    # The typed gauge readings (plan step 5). They are shown in the air and vacuum details and never change those stages' state.
    $gs = Get-GaugesFileState
    $gaugeProblem = [string]$gs.problem

    # --- nozzle records, for the fitted heads 1..nozzle_count (the server sends nothing to the others) ---
    $nozRec = @{}
    for ($n = 1; $n -le $nozCount; $n++) {
        $r = $null
        if ($null -ne $calData -and $null -ne $calData.nozzles) { $r = $calData.nozzles."$n" }
        $nozRec[$n] = $r
    }
    $measN = @(); $calN = @(); $focusRealN = @(); $wobN = @(); $phN = @(); $b3PhN = @()
    for ($n = 1; $n -le $nozCount; $n++) {
        $r = $nozRec[$n]
        if ($null -eq $r) { continue }
        if (Test-SetupNozzleMeasured $r) { $measN += $n }
        if ($r.calibrated -eq $true) {
            $calN += $n
            if (Test-SetupFocusReal $r) { $focusRealN += $n }
        }
        if (Test-FiniteNumber $r.wobble_um 1000) { $wobN += $n }
        # The zero-theta phase (step 4) is runout_phase_deg, written by the four-point runout test: a finite number within 360, the same bound
        # the save route applies. wobble_phase_deg is the B3 axis session's angle, another quantity (rule 15): it is counted apart, never here.
        if (Test-FiniteNumber $r.runout_phase_deg 360) { $phN += $n }
        if (Test-FiniteNumber $r.wobble_phase_deg 360) { $b3PhN += $n }
    }

    # --- the feeders the job names, or all of them ---
    $jobFeeders = @{}
    if ($job.present) {
        foreach ($c in @($job.data.components)) {
            if ($null -eq $c -or $null -eq $c.feeder) { continue }
            $f = 0
            try { $f = [int]$c.feeder } catch { $f = 0 }
            if ($f -ge 1 -and $f -le $cycleFeederCount) { $jobFeeders[$f] = $true }
        }
    }
    $req = @()
    $scope = ""
    if ($jobFeeders.Count -gt 0) {
        $req = @($jobFeeders.Keys | Sort-Object | ForEach-Object { [int]$_ })
        $scope = "فیدرهای این کار"
    } else {
        $req = @(1..$cycleFeederCount)
        $scope = "همهٔ فیدرها"
    }
    $feedRecs = @{}
    if ($fs.problem -eq "" -and $null -ne $fs.data -and $null -ne $fs.data.feeders) {
        foreach ($k in $fs.data.feeders.Keys) { $feedRecs[[int]$k] = $fs.data.feeders[$k] }
    }

    # ===== start =====

    # datum: done only when the datum was set by the home sensors (datum_source switch_home) AND the homing method is the switch. A datum
    # set any other way is partial, and its detail says how it was set. A datum not set is missing. (The source names are the values
    # Set-Datum writes: switch_home, mark, corner_manual.)
    $setDatum = ($machineState.datum_set -eq $true)
    $dsrc = [string]$machineState.datum_source
    $methodOk = ([string]$homingCfg.method -ceq "switch")
    if ($setDatum -and $dsrc -ceq "switch_home" -and $methodOk) {
        $st = "done"; $dt = "ابتدای گانتری با سنسورهای Home تعیین شده است و روش گانتری هم سنسور Home است."; $ac = ""
    } elseif ($setDatum) {
        $st = "partial"
        $dt = Get-SetupDatumSentence $dsrc
        if (-not $methodOk) { $dt = $dt + " روش گانتری روی «سنسور Home» نیست، پس سنسورها هنوز تأیید نشده‌اند." }
        $ac = "«بررسی سنسورها» را بزنید؛ با تأیید هر دو سنسور، روش گانتری به سنسور Home می‌رود. بعد «⟲ ریست» را بزنید تا گانتری با سنسورهایش روی مبدأ بیاید."
    } else {
        $st = "missing"; $dt = "ابتدای گانتری در این نشست تعیین نشده است؛ گانتری مبدأ معتبر ندارد."
        $ac = "«⟲ ریست» را بزنید؛ گانتری با سنسورهای Home خودش روی مبدأ می‌رود. اگر سنسورها هنوز بررسی نشده‌اند، اول «بررسی سنسورها» را بزنید."
    }
    $stages.Add((New-SetupStage "datum" "start" "ابتدای گانتری (Home)" $st $dt $ac)) | Out-Null

    # head_z: NEVER done. The boards acknowledge nothing, so a height is the server's belief: set by a head reset (101w, which homes each
    # nozzle on its own sensor) and by the operator's zero. missing when no fitted nozzle is known; partial otherwise, however many are.
    $homedAll = ($machineState.z_homed -eq $true)
    $unhomed = @()
    if ($null -ne $machineState.z_unhomed) { $unhomed = @($machineState.z_unhomed | ForEach-Object { [int]$_ }) }
    $knownZ = @(); $unknownZ = @()
    for ($n = 1; $n -le $nozCount; $n++) {
        if ($homedAll -and -not ($unhomed -contains $n)) { $knownZ += $n } else { $unknownZ += $n }
    }
    $st = "missing"
    if ($knownZ.Count -gt 0) { $st = "partial" }
    $beliefTxt = "این باور سرور است (از ریست هد و صفر دستی)، نه خوانش هد."
    if ($knownZ.Count -eq $nozCount) {
        $dt = "همهٔ نازل‌ها ارتفاع دارند، ولی " + $beliefTxt + " سرور پاسخ هد را برای ارتفاع نمی‌خواند."
    } else {
        $dt = (Format-SetupFa ([string]$knownZ.Count)) + " از " + (Format-SetupFa ([string]$nozCount)) + " نازل ارتفاع دارند، ولی " + $beliefTxt
        if ($unknownZ.Count -gt 0) { $dt = $dt + " نامشخص: " + (Format-SetupList $unknownZ) + "." }
    }
    $ac = "«⌂ ریست هد» را در زبانهٔ «🎯 هد و نازل‌ها» بزنید تا هر نازل روی سنسور بالای خودش Home شود؛ یا اگر همهٔ نازل‌ها را با چشم بالا دیده‌اید، «نازل‌ها بالا هستند» را بزنید."
    $stages.Add((New-SetupStage "head_z" "start" "ارتفاع Z نازل‌ها" $st $dt $ac)) | Out-Null

    # air_pressure: not sensed. The server reads no pressure input. A typed reading (gauges.json, plan step 5) is shown in the detail and never
    # makes the stage done or partial: a typed reading is not a sensed one.
    $airDt = "سرور حسگر فشار هوا را نمی‌خواند؛ فشار را روی منبع با دست بخوانید. " + (Get-GaugeReadingSentence $gs.data.air $gaugeProblem)
    $stages.Add((New-SetupStage "air_pressure" "start" "فشار هوا" "not_sensed" $airDt "فشار منبع هوا را روی منومتر بخوانید و در کارت «خوانش دستی گیج‌ها» ثبت کنید.")) | Out-Null

    # vacuum: not sensed. The belief is the server's commanded valve state (valves v_<n>), labelled as belief. Nothing in the repository
    # says how the vacuum sensor is wired, so the detail says only what the server does not read.
    $vOn = @()
    for ($n = 1; $n -le $nozCount; $n++) {
        if ($null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n") -and [bool]$machineState.valves["v_$n"]) { $vOn += $n }
    }
    $vDt = "حسگر خلأ نازل‌ها: سرور این حسگر را نمی‌خواند؛ وجود خلأ فقط فرمان است، نه خوانش."
    if ($vOn.Count -gt 0) { $vDt = $vDt + " باور سرور (فرمان داده‌شده، نه خوانش): " + (Format-SetupFa ([string]$vOn.Count)) + " نازل خلأ فرمان‌شده دارد." }
    else { $vDt = $vDt + " باور سرور (فرمان داده‌شده، نه خوانش): هیچ خلأی فرمان داده نشده." }
    $vDt = $vDt + " " + (Get-GaugeReadingSentence $gs.data.vacuum $gaugeProblem)
    $stages.Add((New-SetupStage "vacuum" "start" "خلأ نازل‌ها" "not_sensed" $vDt "پیش از برداشت، خلأ را روی گیج بخوانید و در کارت «خوانش دستی گیج‌ها» ثبت کنید؛ سرور آن را نمی‌خواند.")) | Out-Null

    # top_cal / bottom_cal: done when all four matrix entries are finite numbers AND the matrix is not degenerate: |det| at least 1.0, the
    # test the server applies to a camera matrix it is given (POST /api/topcam/cal). missing otherwise (no partial: a matrix is one fact).
    $camSpecs = @(
        @{ id = "top_cal"; pre = "cam_"; name = "دوربین بالا"; ac = "در زبانهٔ «🔬 کالیبره نازل»، بخش «۱) دوربین بالا و مقیاس گانتری با صفحه‌ی شیشه‌ای» را با «اجرای کالیبراسیون صفحه» انجام دهید." },
        @{ id = "bottom_cal"; pre = "bcam_"; name = "دوربین پایین"; ac = "در راهنمای کالیبراسیون نازل‌ها (زبانهٔ «🔬 کالیبره نازل») «الف) کالیبره‌ی دوربین پایین» را بزنید." }
    )
    foreach ($cam in $camSpecs) {
        $pre = [string]$cam.pre
        $cname = [string]$cam.name
        $keys = @(($pre + "xx"), ($pre + "xy"), ($pre + "yx"), ($pre + "yy"))
        $badN = @($keys | Where-Object { -not (Test-FiniteNumber ($gantryCfg[$_]) 1000000) }).Count
        $st = "missing"; $dt = ""
        if ($badN -gt 0) {
            $dt = "ماتریس " + $cname + " کامل نیست: " + (Format-SetupFa ([string]$badN)) + " از ۴ مقدار آن خالی است."
        } else {
            $xx = [double]$gantryCfg[$pre + "xx"]; $xy = [double]$gantryCfg[$pre + "xy"]
            $yx = [double]$gantryCfg[$pre + "yx"]; $yy = [double]$gantryCfg[$pre + "yy"]
            $det = $xx * $yy - $yx * $xy
            if ([Math]::Abs($det) -lt 1.0) {
                $dt = "ماتریس " + $cname + " ثبت شده، ولی بی‌اعتبار است: تغییرهای X و Y موازی یا خیلی کوچک‌اند (دترمینان " + (Format-SetupNum $det) + ")."
            } else {
                $st = "done"
                $dt = "مقیاس " + $cname + " ثبت شده: ۱ mm در X = (" + (Format-SetupNum $xx) + "، " + (Format-SetupNum $xy) + ") px؛ ۱ mm در Y = (" + (Format-SetupNum $yx) + "، " + (Format-SetupNum $yy) + ") px."
            }
        }
        $ac = ""
        if ($st -ne "done") { $ac = [string]$cam.ac }
        $stages.Add((New-SetupStage ([string]$cam.id) "start" ("کالیبراسیون " + $cname) $st $dt $ac)) | Out-Null
    }

    # ===== nozzle =====

    # top_link: done when nozzle-calibration.json has a top_link with numeric x_mm and y_mm (the imprint, written by step 1 of the
    # nozzle-calibration guide).
    $tl = $null
    if ($null -ne $calData) { $tl = $calData.top_link }
    if ($null -ne $tl -and (Test-FiniteNumber $tl.x_mm 1000) -and (Test-FiniteNumber $tl.y_mm 1000)) {
        $dt = "ایمپرینت ثبت شده: نازل ۱ نسبت به دوربین بالا، X " + (Format-SetupNum $tl.x_mm) + "، Y " + (Format-SetupNum $tl.y_mm) + " mm."
        $stages.Add((New-SetupStage "top_link" "nozzle" "ایمپرینت (نازل ۱ تا دوربین بالا)" "done" $dt "")) | Out-Null
    } else {
        $dt = $calNote + "ایمپرینت در فایل کالیبراسیون نیست؛ هنوز انجام نشده است."
        $stages.Add((New-SetupStage "top_link" "nozzle" "ایمپرینت (نازل ۱ تا دوربین بالا)" "missing" $dt "در زبانهٔ «🔬 کالیبره نازل»، راهنمای کالیبراسیون نازل‌ها، مرحلهٔ «۱) جای نازل ۱ با رد فشار» را تا آخر انجام دهید.")) | Out-Null
    }

    # nozzle_offsets: every fitted nozzle is MEASURED (Test-SetupNozzleMeasured). The factory values never count.
    $st = Get-SetupCountState $measN.Count $nozCount
    $dt = $calNote + (Format-SetupFa ([string]$measN.Count)) + " از " + (Format-SetupFa ([string]$nozCount)) + " نازل اندازه‌گیری شده (نازل‌های ۱ تا " + (Format-SetupFa ([string]$nozCount)) + "، همان‌هایی که سرور فرمان می‌دهد). مقدار فابریک اندازه‌گیری حساب نمی‌شود."
    $ac = ""
    if ($st -ne "done") { $ac = "آفست نازل‌ها را در راهنمای کالیبراسیون نازل‌ها (زبانهٔ «🔬 کالیبره نازل») اندازه بگیرید؛ مقدار فابریک حساب نمی‌شود." }
    $stages.Add((New-SetupStage "nozzle_offsets" "nozzle" "آفست نازل‌ها" $st $dt $ac)) | Out-Null

    # nozzle_focus: every CALIBRATED nozzle has a measured focus depth (not the placeholder 600). Only calibrated nozzles are counted: a
    # focus on an uncalibrated nozzle says nothing. No calibrated nozzle is missing, never done.
    $st = "missing"
    if ($calN.Count -gt 0) { $st = Get-SetupCountState $focusRealN.Count $calN.Count }
    if ($calN.Count -eq 0) {
        $dt = $calNote + "هیچ نازلی کالیبره نشده؛ عمق فوکوس همه همان ۶۰۰ گام جای‌گذار است، نه اندازه‌گیری."
    } else {
        $ph = @($calN | Where-Object { $focusRealN -notcontains $_ })
        $dt = $calNote + (Format-SetupFa ([string]$focusRealN.Count)) + " از " + (Format-SetupFa ([string]$calN.Count)) + " نازل کالیبره‌شده فوکوس اندازه‌گیری‌شده دارند. نازل‌هایی که هنوز ۶۰۰ (جای‌گذار) دارند: " + (Format-SetupList $ph) + "."
    }
    $ac = ""
    if ($st -ne "done") { $ac = "فوکوس هر نازل کالیبره‌شده را با دوربین پایین اندازه بگیرید؛ ۶۰۰ گام جای‌گذار است." }
    $stages.Add((New-SetupStage "nozzle_focus" "nozzle" "فوکوس نازل‌ها" $st $dt $ac)) | Out-Null

    # nozzle_runout: partial by rule. The four-point test exists (the nozzle guide's runout test); its figure is kept in nozzle-calibration.json
    # (the wobble value) when the calibration table is saved, but no checklist rule reads it or judges it.
    $dt = $calNote + "آزمون لنگی ۴ نقطه‌ای در صفحه هست؛ نتیجه‌اش با ذخیرهٔ جدول کالیبراسیون در فایل می‌ماند، ولی این چک‌لیست آن را قضاوت نمی‌کند و حدی برای لنگی ندارد. " + (Format-SetupFa ([string]$wobN.Count)) + " از " + (Format-SetupFa ([string]$nozCount)) + " نازل مقدار لنگی ثبت‌شده دارند."
    $stages.Add((New-SetupStage "nozzle_runout" "nozzle" "لنگی نازل‌ها" "partial" $dt "لنگی هر نازل را بعد از کالیبراسیون اندازه بگیرید و جدول را ذخیره کنید؛ حد قبولی لنگی هنوز تعریف نشده.")) | Out-Null

    # nozzle_theta (production-cycle plan step 4): the zero-theta phase from the four-point runout test (runout_phase_deg), RECORDED ONLY. Missing
    # when no fitted nozzle has one, partial when some do, and NEVER done: the phase's convention (its sign, and its frame against the R axis) is
    # not verified on the machine, and rotations still start from zero. Nothing here applies a phase to a rotation; the rotation commands are unchanged.
    # ⚠ The phase is the server's record of a camera reading, not a measured zero of the R axis.
    # wobble_phase_deg is the B3 axis session's angle (machine mm, at the R of its first view), another quantity. It is counted apart, and a file
    # holding only B3 values is missing. Whether the B3 writer should keep that field is an owner decision (docs/SETUP-STATUS.md, rule 15).
    $st = "missing"
    if ($phN.Count -gt 0) { $st = "partial" }
    $b3Note = ""
    if ($b3PhN.Count -gt 0) { $b3Note = " " + (Format-SetupFa ([string]$b3PhN.Count)) + " نازل مقدار فاز از «۳) محور چرخش نازل‌ها» (B3) دارند که اینجا شمرده نمی‌شود: آن زاویه در مختصات ماشین و در R نمای اول است، نه زاویهٔ این آزمون." }
    $dt = $calNote + (Format-SetupFa ([string]$phN.Count)) + " از " + (Format-SetupFa ([string]$nozCount)) + " نازل زاویهٔ زیرو ثبت‌شده دارند، از آزمون لنگی ۴ نقطه‌ای (جهت انحراف نوک از محور چرخش در R = ۰، در فریم تصویر دوربین)." + $b3Note + " به چرخش‌ها اعمال نمی‌شود، با محور R سنجیده نشده، و علامتش روی دستگاه تأیید نشده است. چرخش‌ها هنوز از صفر شروع می‌شوند، پس این مرحله «انجام شد» نمی‌شود."
    $ac = "در زبانهٔ «🔬 کالیبره نازل»، برای هر نازل جداگانه: «کالیبره» را بزنید، آزمون لنگی ۴ نقطه‌ای را اجرا کنید، نوک را با جوگ وسط تصویر بیاورید و با «💾 تایید و ذخیره کالیبراسیون» ذخیره کنید. ذخیرهٔ نازل ۲ تا ۸ فقط آفست همان نازل را از موقعیت فعلی گانتری می‌نویسد. ذخیرهٔ نازل ۱ مرکز دوربین پایین را جابه‌جا می‌کند و هیچ آفستی ثبت نمی‌کند."
    $stages.Add((New-SetupStage "nozzle_theta" "nozzle" "زیرو θ (چرخش R)" $st $dt $ac)) | Out-Null

    # ===== feeder =====

    # feeders_taught: X and Y in feeders.json for every required feeder. The scope is named once, and the count is the required number.
    $tally = Get-SetupFeederTally $req $feedRecs "taught"
    $st = Get-SetupCountState $tally.good $tally.total
    $dt = $feedNote + $scope + ": " + (Format-SetupNum $tally.good) + " از " + (Format-SetupNum $tally.total) + " فیدر موقعیت X و Y دارند."
    if ($tally.bad.Count -gt 0) { $dt = $dt + " بدون موقعیت: " + (Format-SetupList $tally.bad) + "." }
    $ac = ""
    if ($st -ne "done") { $ac = "موقعیت هر فیدر را در زبانهٔ «📦 فیدر و کانوایر» با «ثبت جای فیدر» ثبت کنید." }
    $stages.Add((New-SetupStage "feeders_taught" "feeder" "موقعیت فیدرها (X و Y)" $st $dt $ac)) | Out-Null

    # feeder_depth: pick_depth_mm above 0 and no more than 50 mm, for every required feeder. Never done (B6): the depth is recorded from the
    # commanded head height (Invoke-FeederDepth), which is a belief like head Z (B2). So partial when any feeder has a valid depth, missing
    # when none has, whatever the count.
    $tally = Get-SetupFeederTally $req $feedRecs "depth"
    $st = "missing"
    if ($tally.good -gt 0) { $st = "partial" }
    $dt = $feedNote + $scope + ": " + (Format-SetupNum $tally.good) + " از " + (Format-SetupNum $tally.total) + " فیدر عمق برداشت معتبر دارند؛ عمق باید بیشتر از ۰ و تا ۵۰ mm باشد."
    if ($tally.bad.Count -gt 0) { $dt = $dt + " بدون عمق معتبر: " + (Format-SetupList $tally.bad) + "." }
    $dt = $dt + " این عمق از ارتفاع باورشدهٔ نازل گرفته شده است، نه از خوانش هد؛ پس این مرحله «انجام شد» نمی‌شود."
    $ac = ""
    if ($st -ne "done") { $ac = "عمق برداشت هر فیدر را در زبانهٔ «📦 فیدر و کانوایر» با «ثبت عمق برداشت» ثبت کنید." }
    $stages.Add((New-SetupStage "feeder_depth" "feeder" "عمق برداشت فیدرها" $st $dt $ac)) | Out-Null

    # feeder_kind: kind pneumatic for every required feeder (the default is unknown).
    $tally = Get-SetupFeederTally $req $feedRecs "kind"
    $st = Get-SetupCountState $tally.good $tally.total
    $dt = $feedNote + $scope + ": " + (Format-SetupNum $tally.good) + " از " + (Format-SetupNum $tally.total) + " فیدر نوع پنوماتیک دارند."
    if ($tally.bad.Count -gt 0) { $dt = $dt + " هنوز نوعشان «نامعلوم» است: " + (Format-SetupList $tally.bad) + "." }
    $ac = ""
    if ($st -ne "done") { $ac = "نوع هر فیدر را در زبانهٔ «📦 فیدر و کانوایر» (ستون «نوع فیدر») روی «پنوماتیک» بگذارید." }
    $stages.Add((New-SetupStage "feeder_kind" "feeder" "نوع فیدرها (پنوماتیک)" $st $dt $ac)) | Out-Null

    # feeder_pitch: the tape pitch test passed for a required feeder (pitch_ok, recorded by Invoke-FeederPitchRecord). partial when some
    # passed, missing when none did, done when all did. The test is the operator's ruler against N strokes the page sent; the server
    # does not see the tape move (docs/SETUP-STATUS.md, feeder_pitch). feeder_window is the next stage.
    $tally = Get-SetupFeederTally $req $feedRecs "pitch"
    $st = Get-SetupCountState $tally.good $tally.total
    $dt = $feedNote + $scope + ": " + (Format-SetupNum $tally.good) + " از " + (Format-SetupNum $tally.total) + " فیدر آزمون گام نوار را گذرانده‌اند."
    if ($tally.bad.Count -gt 0) { $dt = $dt + " نگذرانده یا آزمایش‌نشده: " + (Format-SetupList $tally.bad) + "." }
    $dt = $dt + " گام و طول اندازه‌گیری‌شده با خط‌کش ثبت می‌شوند؛ سرور حرکت نوار را نمی‌بیند."
    $ac = ""
    if ($st -ne "done") { $ac = "در زبانهٔ «📦 فیدر و کانوایر»، فیدر را انتخاب کنید و در کارت «آزمون گام نوار» ضربه بفرستید، طول نوار را با خط‌کش بخوانید و ثبت کنید." }
    $stages.Add((New-SetupStage "feeder_pitch" "feeder" "گام نوار" $st $dt $ac)) | Out-Null
    # feeder_window (production-cycle plan step 5): the ruler window check passed for a required feeder at its CURRENT taught position
    # (Invoke-FeederWindowRecord, Get-SetupWindowState). A check made before the feeder was taught again is stale and does not count. The
    # check is the operator's ruler reading: the server does not see the nozzle, and its 0.50 mm limit is an assumption that is not yet
    # confirmed on this machine. The detail names each feeder that failed, is stale, or was never checked, and the nozzle each check used.
    $tally = Get-SetupFeederTally $req $feedRecs "window"
    $st = Get-SetupCountState $tally.good $tally.total
    $wNever = @(); $wStale = @(); $wFailed = @(); $wNoz = @()
    foreach ($f in $req) {
        $r = $null
        if ($feedRecs.ContainsKey($f)) { $r = $feedRecs[$f] }
        $ws = Get-SetupWindowState $r
        $label = Format-SetupFa ([string]$f)
        if ($ws -eq "never") { $wNever += $f; continue }
        $nzTxt = "نامعلوم"
        if (Test-CycleInteger $r.window_nozzle 1 12) { $nzTxt = Format-SetupFa ([string][int]$r.window_nozzle) }
        $label = $label + " (نازل " + $nzTxt + ")"
        $wNoz += $label
        if ($ws -eq "stale") { $wStale += $label } elseif ($ws -eq "failed") { $wFailed += $label }
    }
    $dt = $feedNote + $scope + ": " + (Format-SetupNum $tally.good) + " از " + (Format-SetupNum $tally.total) + " فیدر پنجرهٔ برداشت را با خط‌کش گذرانده‌اند. هر بررسی شعاع فاصلهٔ نوک و مرکز جیب را با حد " + (Format-SetupNum $feederWindowLimitMm) + " mm می‌سنجد؛ این حد فرض است و روی این ماشین تأیید نشده است."
    if ($wFailed.Count -gt 0) { $dt = $dt + " خارج از حد: " + (Format-SetupList $wFailed) + "." }
    if ($wStale.Count -gt 0) { $dt = $dt + " قدیمی (پس از یاد دادن دوبارهٔ موقعیت؛ دوباره بررسی شود): " + (Format-SetupList $wStale) + "." }
    if ($wNever.Count -gt 0) { $dt = $dt + " هنوز بررسی نشده: " + (Format-SetupList $wNever) + "." }
    if ($wNoz.Count -gt 0) { $dt = $dt + " نازل هر بررسی: " + (Format-SetupList $wNoz) + "." }
    $dt = $dt + " این بررسی خواندن خط‌کش توسط اپراتور است؛ سرور نازل و جیب را نمی‌بیند و هیچ حرکتی نمی‌فرستد."
    $ac = ""
    if ($st -ne "done") { $ac = "در زبانهٔ «📦 فیدر و کانوایر»، فیدر را انتخاب کنید، نازل را با ابزار یاد دادن روی جیب قطعه ببرید، فاصلهٔ نوک و مرکز جیب را با خط‌کش بخوانید (راست مثبت، جلو مثبت) و در کارت «پنجرهٔ برداشت با خط‌کش» ثبت کنید." }
    $stages.Add((New-SetupStage "feeder_window" "feeder" "پنجرهٔ برداشت با خط‌کش" $st $dt $ac)) | Out-Null

    # ===== board =====

    # board_origin: the saved job holds a board origin, and that origin was taken against the datum in force now. The origin is stored with
    # the datum id it was taken against (the page's «ثبت مبدأ برد»). done: an origin with a datum id equal to the machine's current one.
    # partial: an origin whose datum differs (a Reset or a new datum since), or one saved without a datum id. missing: no origin, or the file
    # is not read. A job with an origin and no components is loaded, so it is not "no job".
    $noJob = "کاری بارگذاری نشده است (job.json)."
    $originAction = "در زبانهٔ «📐 برد و چیدمان»، «📍 ثبت مبدأ برد = مرکز دوربین» را بزنید؛ مرکز دوربین بالا را روی نقطهٔ صفر CAD برد بگذارید."
    if ([string]$job.problem -ne "") {
        $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "missing" ($jobNote + "مبدأ برد خوانده نشد.") "فایل کار را بررسی کنید؛ سرور آن را دست نمی‌زند.")) | Out-Null
    } elseif (-not $job.loaded) {
        $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "missing" $noJob "فایل CSV برد را در زبانهٔ «📐 برد و چیدمان» بارگذاری کنید.")) | Out-Null
    } else {
        $o = $job.data.board_origin
        if ($null -ne $o -and (Test-FiniteNumber $o.x 1000000) -and (Test-FiniteNumber $o.y 1000000)) {
            $oid = ""
            if ($null -ne $o.datum_id) { $oid = [string]$o.datum_id }
            $cid = [string]$machineState.datum_id
            $here = "مبدأ برد ثبت شده: X " + (Format-SetupNum $o.x) + "، Y " + (Format-SetupNum $o.y) + " mm"
            # The origin this stage reports is the one SAVED in job.json. A new origin taken on the page (teachBoardOrigin) is in the page's
            # memory only: it reaches this stage when the job is saved, so the detail says so, in every state that reports an origin.
            $fromFile = "این همان مبدأی است که در فایل کار ذخیره شده؛ مبدأ تازه‌ای که روی صفحه ثبت شود، تا کار ذخیره نشود اینجا دیده نمی‌شود."
            if ($oid -ne "" -and $cid -ne "" -and $oid -ceq $cid) {
                $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "done" ($here + "؛ با مرجع فعلی گانتری ثبت شده است. " + $fromFile) "")) | Out-Null
            } elseif ($oid -eq "") {
                $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "partial" ($here + "، ولی بدون شناسهٔ مرجع ذخیره شده است؛ معلوم نیست با مرجع فعلی گانتری یکی است. " + $fromFile) $originAction)) | Out-Null
            } else {
                $now = "مرجع فعلی گانتری تعیین نشده است."
                if ($cid -ne "") { $now = "مرجع فعلی گانتری عوض شده است (ریست یا مرجع تازه)." }
                $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "partial" ($here + "، ولی با مرجع دیگری ثبت شده است؛ " + $now + " " + $fromFile) $originAction)) | Out-Null
            }
        } else {
            $stages.Add((New-SetupStage "board_origin" "board" "مبدأ برد" "missing" "مبدأ برد در کار ذخیره‌شده ثبت نشده است." $originAction)) | Out-Null
        }
    }

    # fiducials: optional. done when the saved job holds two fiducial marks; missing otherwise.
    $fidN = 0
    if ($job.loaded -and $null -ne $job.data.fiducials -and $null -ne $job.data.fiducials.marks) {
        foreach ($m in @($job.data.fiducials.marks | Select-Object -First 2)) {
            if ($null -ne $m -and (Test-FiniteNumber $m.x 1000000) -and (Test-FiniteNumber $m.y 1000000)) { $fidN++ }
        }
    }
    if (-not $job.loaded) {
        $stages.Add((New-SetupStage "fiducials" "board" "مارک‌های برد (فیدوشیال)" "missing" ("اختیاری؛ " + $noJob) "فایل CSV برد را در زبانهٔ «📐 برد و چیدمان» بارگذاری کنید.")) | Out-Null
    } else {
        $st = Get-SetupCountState $fidN 2
        $dt = "اختیاری؛ " + (Format-SetupFa ([string]$fidN)) + " از ۲ مارک در کار ثبت شده است."
        $ac = ""
        if ($st -ne "done") { $ac = "اگر برد روی ریل کج یا جابه‌جاست، دو مارک را بخوانید و برنامه را دوباره بسازید." }
        $stages.Add((New-SetupStage "fiducials" "board" "مارک‌های برد (فیدوشیال)" $st $dt $ac)) | Out-Null
    }

    # ===== run =====

    # dry_run (D3, 2026-10-24): done ONLY from the air-run ledger (air-runs.jsonl): at least one COMPLETE air run that the server wrote itself
    # when the executor's air run completed (Write-AirRunLedger). A route test posted from the page is never done, whatever it counts: the
    # counters' route_test panels are partial at most, and their detail says they do not count. An unreadable ledger is not done.
    # docs/SETUP-STATUS.md, rule 12.
    $airAction = "یک اجرای هوا را از «⚡ اجرای خودکار» کامل کنید؛ فقط اجراهای کامل‌شدهٔ سرور شمرده می‌شوند"
    $routeAction = "«شروع تست مسیر (دوربین روی هر قطعه)» در زبانهٔ «⚡ اجرای خودکار» فقط تست مسیر را ثبت می‌کند."
    if ([string]$air.problem -ne "") {
        $dt = $airNote + $runNote + "از دفتر اجرای هوا چیزی خوانده نشد، پس این مرحله «انجام شد» حساب نمی‌شود."
        $ac = "فایل را در پوشهٔ برنامه بررسی کنید؛ سرور آن را دست نمی‌زند."
        $stages.Add((New-SetupStage "dry_run" "run" "اجرای آزمایشی بدون قطعه" "missing" $dt $ac)) | Out-Null
    } elseif ($air.complete -gt 0) {
        $dt = $airNote + "اجرای هوای کامل‌شده روی سرور ثبت شده است: " + (Format-SetupNum $air.complete) + " اجرا. سرور این اجراها را خودش ثبت می‌کند؛ تست‌های ارسال‌شده از صفحه در این شمار نیستند."
        $stages.Add((New-SetupStage "dry_run" "run" "اجرای آزمایشی بدون قطعه" "done" $dt "")) | Out-Null
    } elseif ($runs.dry -gt 0) {
        $dt = $runNote + $airNote + "هیچ اجرای هوای کامل‌شده‌ای روی سرور ثبت نشده است. " + (Format-SetupNum $runs.dry) + " تست مسیر در شمارنده‌ها ثبت شده است؛ این تست‌ها شمرده نمی‌شوند."
        $ac = $airAction + " " + $routeAction
        $stages.Add((New-SetupStage "dry_run" "run" "اجرای آزمایشی بدون قطعه" "partial" $dt $ac)) | Out-Null
    } else {
        $dt = $runNote + $airNote + "هیچ اجرای هوای کامل‌شده‌ای روی سرور ثبت نشده است؛ این مرحله فعلاً «انجام شد» نمی‌شود."
        $stages.Add((New-SetupStage "dry_run" "run" "اجرای آزمایشی بدون قطعه" "missing" $dt $airAction)) | Out-Null
    }

    # test_placement (plan step 3): the stored measurement of where the parts landed, against the saved job (Get-TestPlacementStage). The run
    # count the counters hold comes first in the detail, as it always did; it does not make the stage done or partial.
    $tp = Get-TestPlacementStage (Get-TestPlacementView "")
    $dt = $runNote + (Format-SetupNum $runs.production) + " اجرای تولید از آخرین صفر شدن شمارنده‌ها ثبت شده است؛ " + $tp.detail
    $stages.Add((New-SetupStage "test_placement" "run" "اندازه‌گیری بعد از قرارگیری" $tp.state $dt $tp.action)) | Out-Null

    # first_run: cycle.json first_run_done for the three modes. done when all three are true (a first run of each mode), partial when some
    # are, missing when none. The file holds three flags, so "is true" is read as all three; see docs/SETUP-STATUS.md.
    $frd = $cs.data.first_run_done
    $modes = @(@{ k = "air"; fa = "حرکت هوایی" }, @{ k = "pick_to_reject"; fa = "برداشتن و دور ریختن" }, @{ k = "production"; fa = "تولید" })
    $doneModes = @(); $todoModes = @()
    foreach ($md in $modes) {
        $v = $false
        if ($null -ne $frd) { $v = ($frd[$md.k] -eq $true) }
        if ($v) { $doneModes += [string]$md.fa } else { $todoModes += [string]$md.fa }
    }
    $st = "missing"
    if ($todoModes.Count -eq 0) { $st = "done" } elseif ($doneModes.Count -gt 0) { $st = "partial" }
    $doneTxt = "هیچ"; if ($doneModes.Count -gt 0) { $doneTxt = $doneModes -join "، " }
    $todoTxt = "هیچ"; if ($todoModes.Count -gt 0) { $todoTxt = $todoModes -join "، " }
    $dt = $cycNote + "اولین اجرای کامل: " + $doneTxt + "؛ باقی‌مانده: " + $todoTxt + "."
    $ac = ""
    if ($st -ne "done") { $ac = "اولین اجرای هر حالت باقی‌مانده را در زبانهٔ «⚡ اجرای خودکار» انجام دهید، با دستتان روی دکمهٔ قطع اضطراری." }
    $stages.Add((New-SetupStage "first_run" "run" "اولین اجرای کامل" $st $dt $ac)) | Out-Null

    # Not "return ,@(...)": the caller takes @(Get-SetupStatus), and the unary comma would hand it one item, the whole list, so the
    # answer would be a list of one list. The stages are always 21, so the plain enumeration is the list.
    return $stages.ToArray()
}

# The counts per state of a stage list. A stage in a state that is not one of the five counts for nothing (the test catches that).
function Get-SetupSummary($stages) {
    $sum = [ordered]@{ total = 0; done = 0; partial = 0; missing = 0; not_sensed = 0; not_built = 0 }
    foreach ($st in @($stages)) {
        $sum.total = $sum.total + 1
        $s = [string]$st.state
        if ($s -ne "total" -and $sum.Contains($s)) { $sum[$s] = $sum[$s] + 1 }
    }
    return $sum
}

# The answer of GET /api/setup/status: {stages, summary, generated_at}. A failure in reading answers with no stages and a problem text
# (never an error key, which the page treats as a refusal). Read only. The exception's own words are left out of the answer, because they are
# English and this route writes nothing: not a file, not the journal (a journal entry is a file). The stages the page keeps are its last ones.
function Get-SetupStatusAnswer {
    $stages = @()
    $problem = ""
    try { $stages = @(Get-SetupStatus) } catch { $problem = "وضعیت راه‌اندازی خوانده نشد؛ هیچ چیزی تغییر نکرده است. دوباره به‌روزرسانی را بزنید." }
    # gauges: the two typed readings, for the setup tab's hand-reading card (plan step 5). A typed reading is not a stage's state.
    $ans = [ordered]@{ stages = $stages; summary = (Get-SetupSummary $stages); generated_at = (Get-Date).ToUniversalTime().ToString("o"); gauges = (Get-GaugesView) }
    if ($problem -ne "") { $ans.problem = $problem }
    return $ans
}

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
    # Step S10b (section 5.4): under plc the belief is the head PLC's, strict, from the ST count and the tickets (Test-NozzleBelievedDownPlc).
    if (Test-GantryTokenMode) { return (Test-NozzleBelievedDownPlc $noz) }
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

# A gantry move that Get-NozzleTravelProblem refuses (a nozzle believed down beyond the travel allowance) runs after that nozzle has been
# raised to its believed top, by the same Z UP the ▲▲ button sends (/api/head/z-to?mm=0) and the production cycle sends (cycle.ps1, z_up).
# Owner's decision, 2026-10-23: a head reset ran first. Owner's decision, 2026-10-24: the top button instead, because the reset also
# switches every vacuum off. Called only by the manual routes (/api/jog, and /api/moveto through Start-GantryMoveTo's switch), never by the
# cycle, a feeder visit or the bottom camera, which keep refusing as before. Returns $null when the move may proceed, else a refusal
# (New-ActuatorRefusal). In order:
#   a. no nozzle believed down now: $null, nothing sent;
#   b. a STOP pending or halting the machine, or the machine disarmed: that refusal, nothing sent;
#   c. a vacuum believed ON on any nozzle: raise_would_drop_part, nothing sent. Kept by the owner's decision of 2026-10-24 (a manual move
#      may not carry a held part; docs/SAFETY-RESIDUALS.md): the reset that made the check necessary is no longer used;
#   d. for each nozzle believed down: Move-NozzleZ to its believed top, the same primitive as the button and the cycle. A refusal from it, or
#      a frame that did not leave this PC, is raise_not_sent, and the gantry does not move (nozzles raised earlier in the same call stay up);
#   e. wait, serving STOP requests (Test-StopRequested), until every raised nozzle's busy window has passed: Get-BelievedDownNozzles counts a
#      nozzle as down inside its window (30 s at most);
#   f. a STOP that arrived during the raise: its own code (stop_pending or stop_halted);
#   g. a nozzle still believed down: raise_still_down;
#   h. $null: the caller's own checks and its MOVE follow.
# Every refusal says whether anything was sent. The gantry is not moved here.
# ⚠ Residuals: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
# drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing. The raise goes to the server's BELIEF of each height: a nozzle moved outside this software (by hand, or from the drive keypad) is
# raised only from where the server thinks it is, so it can stay down while the gantry moves. The head reset this rule used until 2026-10-24
# read the home sensors instead; that protection went with it, by the owner's choice (docs/SAFETY-RESIDUALS.md, 2026-10-24). The effect of
# 106r on a Z lift is unproven.
function Invoke-RaiseNozzlesForMove {
    $now = [double](Get-MonoMs)
    $down = @(Get-BelievedDownNozzles $now)
    if ($down.Count -eq 0) { return $null }
    $r = Get-StopRefusal
    if ($null -ne $r) { return $r }
    $r = Get-ArmedRefusal
    if ($null -ne $r) { return $r }
    $downText = $down -join ", "
    $on = @()
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
        if ($null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n") -and [bool]$machineState.valves["v_$n"]) { $on += $n }
    }
    if ($on.Count -gt 0) {
        return (New-ActuatorRefusal ("Nozzle down: " + $downText + ". A vacuum is believed on (nozzle " + ($on -join ", ") + "), and a manual move waits while one is on. Nothing was sent: close that vacuum first, which releases the part on it, then move.") "raise_would_drop_part")
    }
    $raising = @()
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) {
        if (Test-NozzleBelievedDown $n $now) { $raising += $n }
    }
    $waitUntil = 0.0
    foreach ($n in $raising) {
        $cur = [int]$machineState.z_heights["z_$n"]
        if ($cur -ne 0) {
            $why = [string](Move-NozzleZ $n (-$cur))
            if ($why -ne "") { return (New-ActuatorRefusal ("Nozzle down: " + $downText + ". Raising nozzle " + $n + " was refused: " + $why + " The gantry did not move.") "raise_not_sent") }
            $zs = $null
            if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
            if ($null -eq $zs -or -not [bool]$zs.left) { return (New-ActuatorRefusal ("Nozzle down: " + $downText + ". The Z frame for nozzle " + $n + " did not leave this PC, so the gantry did not move.") "raise_not_sent") }
        }
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        if ($null -ne $zs -and $null -ne $zs.busy_until_ms) { $waitUntil = [Math]::Max($waitUntil, [double]$zs.busy_until_ms) }
    }
    $stopAt = [double](Get-MonoMs) + 30000.0
    while (([double](Get-MonoMs)) -lt $waitUntil -and ([double](Get-MonoMs)) -lt $stopAt) {
        if ((Get-Command Test-StopRequested -ErrorAction SilentlyContinue) -and (Test-StopRequested)) { break }
        Start-Sleep -Milliseconds 50
    }
    $machineState.last = "Nozzle " + ($raising -join ", ") + " raised to its believed top before the move (Z up)."
    # A STOP is checked before the still-down test: a wait that a STOP cut short leaves the window open, and that must read as the STOP.
    $r = Get-StopRefusal
    if ($null -ne $r) { return (New-ActuatorRefusal ("A STOP arrived during the raise of nozzle " + ($raising -join ", ") + ". The gantry did not move. " + [string]$r.text) ([string]$r.code)) }
    $left = @(Get-BelievedDownNozzles ([double](Get-MonoMs)))
    if ($left.Count -gt 0) {
        return (New-ActuatorRefusal ("Nozzle down: " + ($left -join ", ") + ". Its raise was sent, but it is still believed down after its move, so the gantry did not move. If it was moved outside this software, its height is not known: set it with the head reset.") "raise_still_down")
    }
    return $null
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
    # Combined review fix (report item r1-24, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): the code of the last refusal is cleared first, so a refusal that has no code of its own
    # (the vendor texts, "Nozzle N is not fitted", the head-rebooted text) is never given the code of an earlier call. Get-NozzleZRefusalCode reads it after the call.
    $script:headPlcLastCode = ''
    if (-not $nozzleLetters.ContainsKey($noz) -or $noz -gt $headCfg.nozzle_count) { return "Nozzle $noz is not fitted" }
    if ($steps -eq 0) { return "" }
    if ($machineState.head_needs_reset) { return (Get-HeadRebootedText) }
    # Step S9b (docs/HEAD-BACKEND.md section 3.3, site 4): under a PLC backend the move is the head PLC's, in Move-NozzleZPlc. The vendor
    # body below is unchanged, and it runs only under vendor-udp.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { return (Move-NozzleZPlc $noz $steps) }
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

# ---- Step S9b: the head PLC's Z move (site 4), its R move (site 6) and the two ticks (docs/HEAD-BACKEND.md sections 2.3, 3.3, 4.1) -------
# Under plc-sim and plc-bench only. Each body sits inside the backend test, so under vendor-udp nothing here runs. A Z move is a typed op
# for Submit-HeadPlcOp: MOVE_ABS to the PLC count of a known Z, a bounded MOVE_REL up on an unknown one. A Z down (the host's steps greater
# than zero, which is the sign the vendor path also reads as down) goes through the Z-down gate of step S10b (Get-NozzleZDownTokenRefusal) before
# anything is recorded or submitted; the gate keys on that host step sign and not on the MOVE_ABS or MOVE_REL direction in the built op (HEAD-BACKEND
# section 5.2 says so). [Regression review fix, rank 1, docs/SAFETY-RESIDUALS.md, 2026-11-06: a request that is up by sign but builds a MOVE_ABS that descends meets the gate too, once the op is built.] The vendor record's height is written before the submit, at the deeper of the old and the target height
# (section 3.3, row 4). A refused submit leaves that belief until the next readback. Nothing is sent to any machine address.
# ⚠ Residuals, S9b: R by step count is unmeasured (17.778 steps per degree is the vendor's assumption, and the rig records -17.81, signed);
# the Z and R beliefs on the PLC are beliefs, corrected only at a count readback; suspect nozzles (section 4.5) and the CAPS speed clamp
# (section 3.2) are not applied, and the PLC's own limits (CFG_Z_LIMIT_LO and HI) are the only soft bound below and above the host's;
# a written-not-consumed SEQ stays refused for the life of the process. The host refusals here are not a safety function. The standing
# residuals hold: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock;
# racking (Y1 against Y2) is undetected.

# Move one nozzle's Z under the head PLC (site 4). Returns "" when the op was submitted, else the reason. The code of a refusal is kept
# in $script:headPlcLastCode. Only the stop gate (Get-StopRefusal), the link (Get-HeadBoardProblem) and the ARM belief are asked here; the
# vendor's gantry and feeder gate (Get-NozzleZDownRefusal) reads the ZMC, which is not in the path under the PLC.
function Move-NozzleZPlc([int]$noz, [int]$steps) {
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        try {
            $script:headPlcLastCode = ''
            if (([string]$script:headBackend -cne 'plc-sim') -and ([string]$script:headBackend -cne 'plc-bench')) {
                $script:headPlcLastCode = 'head_backend_refused'
                return ('head_backend_refused: head PLC is not wired under ' + [string]$script:headBackend + ' (plc-sim and plc-bench only). Nothing was sent.')
            }
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq $hl.st)) {
                $script:headPlcLastCode = 'head_plc_link_down'
                return 'Head board command not delivered: head_plc_link_down: no status has been read from the head PLC. Nothing was sent.'
            }
            if (-not [bool]$machineState.armed) {
                $script:headPlcLastCode = 'head_plc_not_armed'
                return 'Machine is DISARMED - arm first. Nothing was sent.'
            }
            $sr = Get-StopRefusal
            if ($null -ne $sr) { $script:headPlcLastCode = [string]$sr.code; return [string]$sr.text }
            $why = Get-HeadBoardProblem
            if ($why) { $script:headPlcLastCode = 'head_plc_link_down'; return ('Head board command not delivered: ' + [string]$why + '.') }
            # Step S10b (section 5.2): the Z-down gate for a move down, before anything is recorded or submitted.
            if ($steps -gt 0) {
                $zg = Get-NozzleZDownTokenRefusal $noz
                if ($null -ne $zg) { $script:headPlcLastCode = [string]$zg.code; return [string]$zg.text }
            }
            $plcPpm = Get-HeadPropertyValue $script:headPlcCfg 'z_pulses_per_mm'
            $mot = Get-HeadPropertyValue $script:headPlcCfg 'motion'
            $zSpeed = Get-HeadPropertyValue $mot 'z_speed'
            $zAccel = Get-HeadPropertyValue $mot 'z_accel'
            $unk = Get-HeadPropertyValue $script:headPlcCfg 'z_unknown_raise_max_mm'
            $curHost = [long]$machineState.z_heights["z_$noz"]
            # Combined review fix (r1 item 52): the depth bound is the one the CFG line is built from (Get-HeadPlcZLimitDepth: the host's z_max_down_mm, narrowed by plc.z_max_down_mm), or the
            # host's own number where that key is bad; nothing where the host has none. The builder refuses a target past it or above the top (z_travel_limit) before anything is recorded.
            $maxDown = $null
            $zl = Get-HeadPlcZLimitDepth $script:headPlcCfg $headCfg.z_max_down_mm
            if ([bool]$zl.ok) { $maxDown = [double]$zl.depth }
            elseif (($null -ne $headCfg.z_max_down_mm) -and ([double]$headCfg.z_max_down_mm -gt 0)) { $maxDown = [double]$headCfg.z_max_down_mm }
            $op = New-HeadPlcZMoveOp $noz ([long]$steps) $curHost $headCfg.z_pulses_per_mm $plcPpm $hl.st.fields $hl.tickets $zSpeed $zAccel $unk $maxDown
            if (-not [bool]$op.ok) { $script:headPlcLastCode = [string]$op.code; return [string]$op.why }
            # Regression review fix (rank 1, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: headplc"): the gate above keys on the sign of the request. A request to go up can still build an op that
            # descends (a MOVE_ABS whose target count is below the believed count, or whose host target is deeper than the vendor record's depth), and that descent skipped the gate. It runs now, before anything
            # is recorded or submitted; a request that is down by sign has met it already.
            if (-not ($steps -gt 0)) {
                $opDescends = $false
                if (([string]$op.op -ceq 'MOVE_ABS') -and [bool]$op.known) {
                    if ([long]@($op.deltas)[0] -lt 0) { $opDescends = $true }
                    if (($null -ne $op.hostTarget) -and ([long]$op.hostTarget -gt $curHost)) { $opDescends = $true }
                }
                if ($opDescends) {
                    $zg2 = Get-NozzleZDownTokenRefusal $noz
                    if ($null -ne $zg2) { $script:headPlcLastCode = [string]$zg2.code; return [string]$zg2.text }
                }
            }
            # The vendor record before the submit: the deeper of the old and the target height (section 3.3, row 4), with the busy window.
            $newHost = $curHost
            if ($null -ne $op.hostTarget) { $newHost = [Math]::Max($curHost, [long]$op.hostTarget) }
            Reset-GantryTravelIfClear ([double](Get-MonoMs))
            $machineState.z_heights["z_$noz"] = $newHost
            Set-NozzleZBelief $noz $steps $curHost ([bool]$op.known) $newHost $true
            $r = Submit-HeadPlcOp $op
            if (-not [bool]$r.ok) {
                $script:headPlcLastCode = [string]$r.code
                return ('Head PLC refused the Z move (' + [string]$r.code + '): ' + [string]$r.why + '.')
            }
            # Step S12b (section 2.4): the nozzle's newest Z ticket, which the executor's wait_z reads (Get-NozzleZWaitState).
            if ($null -eq $script:headPlcZTicket) { $script:headPlcZTicket = @{} }
            $script:headPlcZTicket[[string]$noz] = [long]$r.ticket
            # Combined review fix (report item r1-54): a Z-down COMMAND that was submitted is counted, as the vendor path counts one that left (a move up, or none, is not). A failing count never fails the move.
            if ($steps -gt 0) { try { [void](Add-JournalCount ("nozzle:" + $noz) "z_down_cmd") } catch { } }
            return ""
        } catch {
            $script:headPlcLastCode = 'head_plc_threw'
            return ('the head PLC call threw: ' + $_.Exception.Message)
        }
    }
    return 'head_backend_refused: the head PLC branch ran under the vendor backend. Nothing was sent.'
}

# The code of the refusal that Move-NozzleZ has just answered (report item r1-24), or '' when it answered none or the backend is vendor-udp, which sets no code. Move-NozzleZ still answers a string; the
# routes and the executor read the code here and pass it on, so that a refused Z move reaches the page, the journal and the run's fault with the code the head PLC branch gave it.
function Get-NozzleZRefusalCode {
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { return [string]$script:headPlcLastCode }
    return ''
}

# Step S9b (site 6): one R rotation under the head PLC, as Move-NozzleR answers it (@{ refusal; cmd; letter }). The R state moves only when the
# op was submitted, as the vendor path moves it only when its frame left. The R scale and the 17.778 are unmeasured (see the block above).
function Move-NozzleRPlc([int]$noz, [int]$steps, [string]$mode = 'step', [double]$deg = 0.0) {
    $letter = ""
    if ($nozzleLetters.ContainsKey($noz)) { $letter = $nozzleLetters[$noz].ToLower() }
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        try {
            if (([string]$script:headBackend -cne 'plc-sim') -and ([string]$script:headBackend -cne 'plc-bench')) {
                return @{ refusal = (New-ActuatorRefusal ('head_backend_refused: head PLC is not wired under ' + [string]$script:headBackend + ' (plc-sim and plc-bench only). Nothing was sent.') "head_backend_refused"); cmd = ""; letter = $letter }
            }
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq $hl.st)) {
                return @{ refusal = (New-ActuatorRefusal "Head board command not delivered: head_plc_link_down: no status has been read from the head PLC. Nothing was sent." "head_plc_link_down"); cmd = ""; letter = $letter }
            }
            if (-not [bool]$machineState.armed) {
                return @{ refusal = (New-ActuatorRefusal "Machine is DISARMED - arm first. Nothing was sent." "head_plc_not_armed"); cmd = ""; letter = $letter }
            }
            $sr = Get-StopRefusal
            if ($null -ne $sr) { return @{ refusal = $sr; cmd = ""; letter = $letter } }
            $why = Get-HeadBoardProblem
            if ($why) { return @{ refusal = (New-ActuatorRefusal ('Head board command not delivered: ' + [string]$why + '.') "head_plc_link_down"); cmd = ""; letter = $letter } }
            $rppd = Get-HeadPropertyValue $script:headPlcCfg 'r_pulses_per_deg'
            $mot = Get-HeadPropertyValue $script:headPlcCfg 'motion'
            $op = New-HeadPlcRMoveOp $noz ([long]$steps) $rppd (Get-HeadPropertyValue $mot 'r_speed') (Get-HeadPropertyValue $mot 'r_accel')
            if (-not [bool]$op.ok) { return @{ refusal = (New-ActuatorRefusal ([string]$op.why) ([string]$op.code)); cmd = ""; letter = $letter } }
            $r = Submit-HeadPlcOp $op
            if (-not [bool]$r.ok) {
                return @{ refusal = (New-ActuatorRefusal ('Head PLC refused the R move (' + [string]$r.code + '): ' + [string]$r.why + '.') ([string]$r.code)); cmd = ""; letter = $letter }
            }
            if ($mode -eq 'absolute') {
                $machineState.rotations["r_$noz"] = [Math]::Round($deg, 1)
            } else {
                $machineState.rotations["r_$noz"] = [double]($machineState.rotations["r_$noz"]) + ($steps / $script:HeadPlcRStepsPerDeg)
            }
            $machineState.r_steps["r_$noz"] = [int]$machineState.r_steps["r_$noz"] + $steps
            return @{ refusal = $null; cmd = ("head PLC MOVE_REL ticket " + [string]$r.ticket); letter = $letter }
        } catch {
            return @{ refusal = (New-ActuatorRefusal ('the head PLC call threw: ' + $_.Exception.Message) "head_plc_threw"); cmd = ""; letter = $letter }
        }
    }
    return @{ refusal = (New-ActuatorRefusal "head_backend_refused: the head PLC branch ran under the vendor backend. Nothing was sent." "head_backend_refused"); cmd = ""; letter = $letter }
}

# Step S9b (section 4.1): the Z heights of the vendor record, read back from the ST count for each nozzle whose COUNT_VALID is set and that has
# no move pending on its axis. Under plc-sim and plc-bench only, and only while the link is up with a fresh status. The tick calls it.
function Sync-HeadPlcZHeights {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq $hl.st)) { return }
            if ([string](Get-HeadPlcProblem ([double](Get-MonoMs))) -ne '') { return }
            $plcPpm = Get-HeadPropertyValue $script:headPlcCfg 'z_pulses_per_mm'
            $plan = Get-HeadPlcZSyncPlan $hl.tickets $hl.st.fields $headCfg.z_pulses_per_mm $plcPpm
            foreach ($row in @($plan)) {
                $n = [int]$row.nozzle
                if (($n -le [int]$headCfg.nozzle_count) -and [bool]$row.set) { $machineState.z_heights["z_$n"] = [long]$row.steps }
            }
        } catch { }
    }
}

# Step S9b (section 2.3): the tickets that a RESTART line with lost= takes to LOST, applied once, each with one head.plc_ticket row (section 8.4).
# Under plc-sim and plc-bench only. The tick calls it, after the link's pass.
function Apply-HeadPlcRestartLoss {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq $hl.restart)) { return }
            $rows = @(Set-HeadPlcRestartLoss $hl.restart $hl.tickets)
            foreach ($row in $rows) {
                $msg = 'head PLC ticket ' + [string]$row.ticket + ' LOST at a sidecar restart: ' + [string]$row.outcome + ' (result ' + [string]$row.result + ')'
                Write-Journal "head.plc_ticket" $msg $row ""
            }
        } catch { }
    }
}

# Step S9c (docs/HEAD-BACKEND.md section 8.4; docs/SAFETY-RESIDUALS.md, step S9c): writes the head.plc_ticket rows queued on the link, in
# the order they were queued (headplc.ps1: New-HeadPlcTicketRow and Add-HeadPlcTicketRow). Under plc-sim and plc-bench only. Sends nothing
# and moves nothing. The rows record the host's reading of what the sidecar reported, and they stop nothing. WARNING: not a safety
# function. The standing residuals of docs/SAFETY-RESIDUALS.md hold: no external device monitoring, no guard interlock, a single-channel
# E-stop that needs a person, and racking undetected.
function Apply-HeadPlcTicketRows {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq $hl.journal)) { return }
            $rows = @($hl.journal.ToArray())
            $hl.journal.Clear()
            foreach ($row in $rows) {
                $seqText = 'none'
                if ([long]$row.seq -ge 0) { $seqText = [string]$row.seq }
                $msg = 'head PLC ticket ' + [string]$row.ticket + ': ' + [string]$row.outcome + ' (op ' + [string]$row.op + ', seq ' + $seqText + ')'
                Write-Journal "head.plc_ticket" $msg $row ""
            }
        } catch { }
    }
}

# Step S11e (docs/HEAD-BACKEND.md section 4.5; docs/SAFETY-RESIDUALS.md, step S11e): writes the head.z_suspect rows that headplc.ps1 queued (a nozzle marked suspect, a mark
# cleared by a Reset declaration), in the order they were queued. Under plc-sim and plc-bench only. Sends nothing and moves nothing. WARNING: not a safety function.
# The standing residuals of docs/SAFETY-RESIDUALS.md hold: no external device monitoring, no guard interlock, a single-channel E-stop that needs a person, and racking
# undetected; residual 10 is narrowed by the suspect state and not closed.
function Apply-HeadPlcSuspectRows {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            if ($null -eq $journalSync) { return }
            if ($null -eq ${function:Take-HeadPlcSuspectRows}) { return }
            $rows = @(Take-HeadPlcSuspectRows)
            foreach ($row in $rows) { Write-JournalHeadZSuspect $row }
        } catch { }
    }
}

# Step S12b (docs/HEAD-BACKEND.md sections 2.4 and 4.1; docs/SAFETY-RESIDUALS.md, step S12b): what the executor's wait_z reads under a PLC backend.
# The dispatcher is here and not in cycle.ps1, so that cycle.ps1 names no function of headplc.ps1 (section 9.4). The answer is @{ state; code; text }:
# state 'wait' while the nozzle's newest Z ticket (recorded by Move-NozzleZPlc) is SUBMITTED, QUEUED, WRITING or ACKED, 'done' when it is DONE or none
# was recorded, and 'refused' (with a head_plc_ticket_* code and a text) when it ended REFUSED, EXPIRED, LOST or DROPPED, or when the check itself could not
# run (fail closed). Under vendor-udp it answers 'done' and reads nothing, and the executor does not call it there. Sends nothing and moves nothing.
# WARNING: not a safety function. A ticket state is what the sidecar reported, and DONE is the host's reading of ST. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing.
function Get-NozzleZWaitState([int]$noz) {
    $ans = @{ state = 'done'; code = ''; text = '' }
    if ([string]$script:headBackend -clike 'plc-*') {
        $ans.state = 'refused'
        $ans.code = 'head_plc_ticket_unreadable'
        $ans.text = ('The head PLC Z ticket of nozzle ' + [string]$noz + ' could not be read, so the move is not known to have finished. Nothing was sent.')
        if ($null -ne ${function:Get-HeadPlcZWaitState}) {
            try {
                $zid = [long]0
                if (($null -ne $script:headPlcZTicket) -and $script:headPlcZTicket.ContainsKey([string]$noz)) { $zid = [long]$script:headPlcZTicket[[string]$noz] }
                $zt = $null
                if ($null -ne $script:headLink) { $zt = $script:headLink.tickets }
                $w = Get-HeadPlcZWaitState $zt $zid ([double](Get-MonoMs))
                $ans.state = [string]$w.state
                $ans.code = ''
                $ans.text = ''
                if ($ans.state -ceq 'refused') {
                    $ans.code = [string]$w.code
                    $ans.text = ('The head PLC Z move of nozzle ' + [string]$noz + ' did not complete (' + [string]$w.why + '), so the lift may or may not have moved. Nothing more was sent.')
                }
            } catch { }
        }
    }
    return $ans
}

# Step S12b (section 4.1, the narrowing): the tick's derivation of head_needs_reset under plc-sim and plc-bench, from the newest ST and the link state
# and never from the vendor 6666 link_up word. The first status read is the baseline of BOOT_COUNT (the acknowledge path, the Reset dialog and ACKRESTART,
# is not written, so nothing moves the baseline afterwards and a later change stays set until the server restarts). It writes the flag, the time it was
# first set, the cause ($script:headPlcResetCause: boot_count, contract, latched or fault) and its text. Under vendor-udp it does nothing. Sends nothing.
# WARNING: not a safety function. It reads what the sidecar reported and refuses head motion for it; it stops no device. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; residual 8 is open.
function Update-HeadPlcNeedsReset {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            if (($null -eq $hl) -or ($null -eq ${function:Get-HeadPlcResetNeed})) { return }
            $need = Get-HeadPlcResetNeed $hl $script:headPlcBootAck
            if (($null -eq $script:headPlcBootAck) -and ([long]$need.boot -ge 0)) { $script:headPlcBootAck = [long]$need.boot }
            $was = [bool]$machineState.head_needs_reset
            $machineState.head_needs_reset = [bool]$need.need
            if ([bool]$need.need) {
                if ((-not $was) -or ($null -eq $machineState.head_restarted_at)) { $machineState.head_restarted_at = [DateTime]::UtcNow.ToString('o') }
            } else {
                $machineState.head_restarted_at = $null
            }
            $script:headPlcResetCause = [string]$need.cause
            $script:headPlcResetText = [string]$need.text
        } catch { }
    }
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
    if ($why) { $st.refusal = (New-ActuatorRefusal ([string]$why) (Get-NozzleZRefusalCode)); return $st }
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

# Step S13 (docs/HEAD-BACKEND.md section 3.3, site 7, and section 3.5): the answer the two blow routes (/api/head/valve with type=blow and
# /api/head/all-valves with action=blow_off) give under a head-PLC backend. The head PLC has no blow-off valve, so "use Purge" would point at a feature
# that is refused too (head_plc_no_purge). The vendor routes' own answer is not edited: it stays in front of vendor-udp. Sends nothing.
# A refusal is a host check, not a safety function: the standing residuals hold (single-channel E-stop that needs a person, no EDM, no guard interlock).
function New-HeadPlcBlowRouteRefusal {
    return (New-ActuatorRefusal 'Head PLC: no blow-off valve is fitted; the blow was not sent. Turn off "blow" for this run.' "head_plc_no_blow")
}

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
    # Step S10b (section 5.1): under plc the MOVE needs the token, which the caller has requested. Nothing is sent without it.
    if ((Test-GantryTokenMode) -and (-not (Test-GantryTokenHeld))) { return (New-GantryTokenRefusal ('the gantry token is not held for the MOVE on axis ' + [string]$axis)) }
    Zmc-Exec ("MOVE(" + $pulses + ")") | Out-Null
    if (Test-ZmcRefusedByToken) { return (New-GantryTokenRefusal ('the MOVE on axis ' + [string]$axis + ' was refused by the backstop')) }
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
# With $raiseFirst (plan step 22: /api/moveto only), a travel refusal first runs Invoke-RaiseNozzlesForMove, and the move goes on when that
# clears every nozzle. Without it (the cycle's call, a feeder visit, the bottom camera) the travel refusal stands, as before.
function Start-GantryMoveTo([double]$x, [double]$y, [double]$capMmS = 0, [bool]$raiseFirst = $false) {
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
    if ($why -and $raiseFirst) { $rr = Invoke-RaiseNozzlesForMove; if ($null -ne $rr) { return $rr }; $why = Get-NozzleTravelProblem $lenMm }
    if ($why) { return (New-ActuatorRefusal $why) }
    # Step S10b (section 5.1): under plc the move needs the token before its first profile write. With $raiseFirst the route asks here, after the
    # raise (Request-GantryToken waits). The cycle and the feeder visit ask before they call, and the cycle's move op has asked already.
    if (Test-GantryTokenMode) {
        if ($raiseFirst) {
            $tkRaise = Request-GantryToken
            if ($null -ne $tkRaise) { return $tkRaise }
        } elseif (-not (Test-GantryTokenHeld)) {
            return (New-GantryTokenRefusal 'the gantry token is not held for this move')
        }
    }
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
    # Step S9 (docs/HEAD-BACKEND.md section 3.3, site 5): under a PLC backend the valve is one masked VALVE_SET. The vendor frame is never built.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        return (Send-HeadPlcValve $noz $on)
    }
    $cmd = "00" + $noz + $(if ($on) { "k" } else { "q" })
    $sent = [bool](Send-Head-Udp $cmd)
    if ($sent) { $machineState.valves["v_$noz"] = $on }
    return $sent
}

# Step S9 (section 3.3, sites 5 and 5a). One nozzle's valve under plc-sim or plc-bench: a masked VALVE_SET, submitted and not waited for.
# The valve record follows the belief (Get-HeadPlcBelievedValveOn): a pending ON shows at once, and an OFF shows only once VALVE_STATE
# has read it. Returns $true when the write was submitted. A nozzle the PLC does not drive, or a backend that is not a PLC one, is $false.
function Send-HeadPlcValve([int]$noz, [bool]$on) {
    # Combined review fix (report item r1-53, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): the reason of a refusal is kept with its code (headPlcLastWhy, headPlcLastCode), and a
    # submitted write leaves a note naming what was sent (headPlcLastValveNote). Set-NozzleVacuum reads all three. They are cleared first, so nothing is read from an earlier call.
    $script:headPlcLastWhy = ''
    $script:headPlcLastCode = ''
    $script:headPlcLastValveNote = ''
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
        try {
            $vmask = [long](Get-HeadPlcValveMask $noz)
            if ($vmask -lt 0) {
                $script:headPlcLastCode = 'nozzle_not_on_plc'
                $script:headPlcLastWhy = 'nozzle ' + [string]$noz + ' is not on the head PLC (it counts nozzles 1 to 8)'
                return $false
            }
            $r = Submit-HeadPlcOp (New-HeadPlcValveOp $noz $on)
            if (-not [bool]$r.ok) { $script:headPlcLastCode = [string]$r.code; $script:headPlcLastWhy = [string]$r.why; return $false }
            $script:headPlcLastValveNote = 'head PLC VALVE_SET mask=0x' + $vmask.ToString('X2') + ' ticket ' + [string]$r.ticket
            Sync-HeadPlcValveBelief
            return $true
        } catch {
            $script:headPlcLastCode = 'head_plc_threw'
            $script:headPlcLastWhy = 'the head PLC call threw: ' + $_.Exception.Message
            return $false
        }
    }
    return $false
}

# The all-valves vacuum command under a PLC backend (docs/HEAD-BACKEND.md section 3.3, site 5a): one VALVE_SET over the effective nozzles (at most eight). It was inline in /api/head/all-valves and is a function
# since the combined review fixes (report items r1-53 and r1-54), so that the refusal's code and the count of the opens are tested. Returns @{ refusal; nozzles }: refusal is $null when the write was submitted.
# An open is counted per nozzle (vacuum_open_cmd), as the vendor path counts one per nozzle it sent. The text of a refusal is the one the route always gave; it now carries the op's code.
function Set-AllVacuumValvesPlc([bool]$on) {
    $why = ''
    $code = ''
    $sent = $false
    $nozzles = 0
    # The calls into headplc.ps1 sit inside the backend test and a try (test_head_backend_isolation.ps1 requires it of every one); the route calls this only under plc-sim and plc-bench.
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            $allOp = New-HeadPlcAllValvesOp $headCfg.nozzle_count $on
            $nozzles = [int]$allOp.nozzles
            $allRes = Submit-HeadPlcOp $allOp
            $sent = [bool]$allRes.ok
            $why = [string]$allRes.why
            $code = [string]$allRes.code
        } catch {
            $why = "the head PLC call threw: " + $_.Exception.Message
            $code = 'head_plc_threw'
        }
    } else {
        $why = 'the head PLC branch ran under the vendor backend. Nothing was sent'
        $code = 'head_backend_refused'
    }
    if (-not $sent) { return @{ refusal = (New-ActuatorRefusal ("Head PLC command not sent for the vacuum valves: " + $why + ".") $code); nozzles = $nozzles } }
    if ($null -ne ${function:Sync-HeadPlcValveBelief}) { Sync-HeadPlcValveBelief }
    if ($on) {
        for ($n = 1; $n -le $nozzles; $n++) { try { [void](Add-JournalCount ("nozzle:" + $n) "vacuum_open_cmd") } catch { } }
    }
    return @{ refusal = $null; nozzles = $nozzles }
}

# Step S9: the valve record of nozzles 1 to 8 from the belief, under plc-sim and plc-bench. The tick calls it after the link's pass.
function Sync-HeadPlcValveBelief {
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        try {
            if ($null -eq $script:headLink) { return }
            $fields = $null
            # Regression review fix (rank 7): the time the newest status was sampled (the server clock minus its age when written), for the rule that holds a LOST valve-ON
            # until a status newer than the loss exists. -1 where there is no status, which holds.
            $statusAt = -1.0
            if ($null -ne $script:headLink.st) {
                $fields = $script:headLink.st.fields
                $statusAt = [double]$script:headLink.st.recvMs - [double]$script:headLink.st.ageMs
            }
            for ($n = 1; $n -le 8; $n++) {
                $machineState.valves["v_$n"] = [bool](Get-HeadPlcBelievedValveOn $script:headLink.tickets $n $fields $statusAt)
            }
        } catch { }
    }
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
    # Report item r1-53: what the head PLC branch records for this call is read below, so nothing recorded by an earlier call may be read as this one's.
    $script:headPlcLastWhy = ''; $script:headPlcLastCode = ''; $script:headPlcLastValveNote = ''
    if (-not (Send-VacuumFrame $noz $on)) {
        # A STOP accepted after the gate above is the refusal: Send-VacuumFrame refuses an open under it, and the
        # answer must name the STOP, not a link fault. Nothing was sent in this call, so the text says so.
        if ($on) {
            $sr = Get-StopRefusal
            if ($null -ne $sr) { return $sr }
        }
        # Combined review fix (report item r1-53): under a PLC backend no datagram was built or sent, so the refusal says what the head PLC branch recorded, with its code, and does not call it a
        # datagram failure (a text that a pick run read as frame_not_sent). The words start as the all-valves refusal's do, which the journal's rule reads, and a nozzle the PLC does not drive
        # keeps the words of its own cause. The vendor text below is unchanged.
        if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
            $vwhy = [string]$script:headPlcLastWhy
            if ($vwhy -eq '') { $vwhy = 'the head PLC did not take the write' }
            return (New-ActuatorRefusal ("Head PLC command not sent for the vacuum valve of nozzle ${noz}: " + $vwhy + ". Nothing was sent.") ([string]$script:headPlcLastCode))
        }
        return (New-ActuatorRefusal "Head board command not delivered: the vacuum datagram for nozzle $noz could not be sent.")
    }
    if ($on) { [void](Add-JournalCount ("nozzle:" + $noz) "vacuum_open_cmd") }
    # Under a PLC backend the frame "00<n>k" was never built: the note names the write that was submitted (report item r1-53).
    $cmdNote = "Cmd: $cmd"
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $cmdNote = [string]$script:headPlcLastValveNote }
    $machineState.last = "Vacuum Nozzle ${noz}: " + $(if ($on) { "ON (Pick)" } else { "OFF" }) + " ($cmdNote)"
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
    # Step S9b (docs/HEAD-BACKEND.md section 3.3, site 6): under a PLC backend the rotation is the head PLC's, in Move-NozzleRPlc. The vendor
    # body below is unchanged, and it runs only under vendor-udp.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { return (Move-NozzleRPlc $noz $steps $mode $deg) }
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
    # Step S9 (section 3.3, site 7): the head PLC has no blow-off valve (head_plc_no_blow). Refused before any state is set or any frame built.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $script:headPlcLastWhy = 'head_plc_no_blow'; return $false }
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
    # Step S13 (docs/HEAD-BACKEND.md section 3.6, site 10; pending decision 14): under any backend but vendor-udp (the house test, so refused counts) the
    # upper lamp has no driver, because the vendor head board is out and the head PLC has no lamp output. Its part of the target is refused before the
    # port check, for an OFF as well as an ON, and nothing goes to the head. The lower lamp is not touched: for 'both' the gantry half runs below, with
    # its own port check, and the refusal is returned after it, saying so. Under vendor-udp none of this runs. A lamp is not a safety device, but a dark
    # upper lamp degrades vision. Standing residuals hold: single-channel E-stop that needs a person, no EDM, no guard interlock.
    $headNoDriver = ($wantHead -and [string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp')
    if ($headNoDriver) {
        if (-not $wantGantry) { return (New-ActuatorRefusal "Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. The lamp was not switched." "lamp_no_driver") }
        $wantHead = $false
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
    if ($headNoDriver) { return (New-ActuatorRefusal "Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. The lamp was not switched. The lower lamp's command was sent." "lamp_no_driver") }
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
    # Step S9 (section 3.3): under a PLC backend the purge needs the blow-off valve, which the head PLC does not have. Refused before the vacuum-off.
    if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { return (New-ActuatorRefusal "Head PLC: purge needs a blow-off valve, which is not on the head PLC; nothing was sent." "head_plc_no_purge") }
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
    # A new identity for every datum, even one taken at the same place: a Reset lands within the
    # homing repeatability, not on the same pulse, so a position from before it is not one from
    # after it. Provenance only.
    $machineState.datum_id = [guid]::NewGuid().ToString("N").Substring(0, 12)
    $machineState.datum_at = (Get-Date).ToUniversalTime().ToString("o")
    # How many limit reports the gantry board had made when this datum was set (step 21 review): a stop recovery forgives the reports made before
    # the datum of its Reset, which re-homed the gantry, and none after it. Memory only.
    $dlt = [long]0
    if ($null -ne $script:boardLimitTokens) { $dlt = [long]$script:boardLimitTokens }
    $script:datumLimitTokens = $dlt
    Write-Journal "datum.set" $source @{ source = $source; id = $machineState.datum_id; x_mm = $xMm; y_mm = $yMm } "gantry"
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

# Everything that stops /api/datum/home from being a real homing cycle, as a list of
# sentences. Empty list = it can run. This is what the UI shows instead of a button that
# would refuse, so it has to name the missing thing, not just say "not configured".
function Get-HomingBlockers {
    $why = @()
    if ($homingCfg.method -ne "switch") {
        $why += ("Homing stays off until the sensor check has seen each home sensor change its own input on this machine (X on input " + $homingCfg.x_datum_in + ", Y on input " + $homingCfg.y1_datum_in + "). The check moves nothing: press it, then hold a finger or a piece of paper in each sensor's slot when asked.")
        return $why
    }
    if ($null -eq $homingCfg.x_datum_in) { $why += "homing.x_datum_in is not set: no ZMC input is named for the X home switch." }
    if ($null -eq $homingCfg.y1_datum_in) { $why += "homing.y1_datum_in is not set: no ZMC input is named for the Y home switch." }
    if ($homingCfg.search_max_mm -le 0) { $why += "homing.search_max_mm must be positive: it is the only bound on a search that never finds its switch." }
    if (-not $homingCfg.x_input_confirmed) { $why += "The X home sensor has not been seen to change input $($homingCfg.x_datum_in) on this machine. Run the sensor check (it moves nothing)." }
    if (-not $homingCfg.y1_input_confirmed) { $why += "The Y home sensor has not been seen to change input $($homingCfg.y1_datum_in) on this machine. Run the sensor check (it moves nothing)." }
    if ($homingCfg.x_input_confirmed -and $null -eq $homingCfg.x_home_active_level) { $why += "The X home sensor was confirmed before its polarity was recorded. Run the sensor check once more (it moves nothing)." }
    if ($homingCfg.y1_input_confirmed -and $null -eq $homingCfg.y1_home_active_level) { $why += "The Y home sensor was confirmed before its polarity was recorded. Run the sensor check once more (it moves nothing)." }
    return $why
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
    # The head backend, for the door's runspace (docs/HEAD-BACKEND.md section 3.1). The guard there reads it.
    headBackend = $script:headBackend
    # The head PLC stop leg's type name (step S6). The door's runspace resolves it with -as [type] and compiles nothing.
    headPlcStopType = [string]$script:headPlcStopType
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
    # Combined review fix (report item r1-33): the answer to a stop (/api/stop sends the machine state as it stands) carries the legs of THIS stop. They were set only by the /api/status handler, so
    # a second press answered with the previous stop's legs until the next poll. The live table, as the status handler gives it; the verdict that arrives later reaches the next poll. Memory only.
    $machineState.stop_legs = $null
    try { if ($null -ne $script:lastStop) { $machineState.stop_legs = $script:lastStop.legs } } catch { $machineState.stop_legs = $null }
    $frames = @(); $notSent = @(); $notApplicable = @(); $zmcSent = $false
    if ($null -ne $script:lastStop) {
        foreach ($fr in @($script:lastStop.frames)) {
            # An entry marked not applicable (docs/HEAD-BACKEND.md section 3.1) is in neither list: it was never a frame this PC could send.
            if ($fr.na -eq $true) { $notApplicable += [string]$fr.f; continue }
            if ($fr.ok -eq $false) { $notSent += [string]$fr.f } else { $frames += [string]$fr.f }
            if ($fr.f -eq "RAPIDSTOP(2)") { $zmcSent = $true }
        }
    }
    # Step S6: under a PLC backend the text is built from the legs (docs/HEAD-BACKEND.md section 8.3). Under vendor-udp it is the vendor statement, unchanged.
    # The backend as New-StopLegs reads it: an empty value is vendor-udp there, so the text and the legs agree.
    $backendNow = 'vendor-udp'
    try { if ([string]$script:headBackend -ne '') { $backendNow = [string]$script:headBackend } } catch { }
    $vendorStop = ($backendNow -ceq 'vendor-udp')
    $headStateNow = 'NOT SENT'
    if ($vendorStop) {
    $machineState.last = "SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), " +
        $(if ($zmcSent) { "then RAPIDSTOP(2) and WDOG=0 to the ZMC. " } else { "and nothing to the ZMC, which is not connected. " }) +
        $(if ($notSent.Count) { "NOT SENT (this PC could not send them): " + ($notSent -join ", ") + ". " } else { "" }) +
        "WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving."
    } else {
        try { if (($null -ne $script:lastStop) -and ($null -ne $script:lastStop.legs)) { $headStateNow = [string]$script:lastStop.legs.head.st } } catch { }
        $gantryPart = 'no gantry board frame was left unsent, and the gantry board acknowledges nothing. '
        if ($notSent.Count) { $gantryPart = 'NOT SENT (this PC could not send them): ' + ($notSent -join ", ") + '. ' }
        $zmcPart = 'The ZMC is not connected, so nothing was sent to it. '
        if ($zmcSent) { $zmcPart = 'RAPIDSTOP(2) and WDOG=0 went to the ZMC. ' }
        $machineState.last = 'SOFTWARE STOP (head PLC): the head PLC leg is ' + $headStateNow + '. ' + $gantryPart + $zmcPart +
            "WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving."
    }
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
    # Step S6: under a PLC backend the head PLC write is listed in frames_not_sent when it did not leave this PC, and its leg is recorded.
    $journalNotSent = @($notSent)
    if (-not $vendorStop) {
        $journalData.head_plc_leg = [string]$headStateNow
        try { if (($null -ne $script:lastStop) -and (@($script:lastStop.legs.head.unsent) -contains 'STOP_REQ head PLC')) { $journalNotSent = @($journalNotSent) + 'STOP_REQ head PLC' } } catch { }
    }
    if ($journalNotSent.Count) { $journalData.frames_not_sent = $journalNotSent }
    if ($notApplicable.Count) { $journalData.frames_not_applicable = $notApplicable }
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
# status poll (the machine's, and the run's: GET /api/run/status, plan step 19), and the startup checklist (GET /api/setup/status, a read
# of memory and files; docs/SETUP-STATUS.md, not a safety function). A state-changing request that arrived before a STOP is
# refused; these are not. A path under /api/ is recognised whatever the case of its letters (Test-IsApiPath), so /API/jog is not
# mistaken for a page.
function Test-IsReadOnlyRequest($ctx) {
    if ([string]$ctx.Request.HttpMethod -ne "GET") { return $false }
    $path = [string]$ctx.Request.Url.AbsolutePath
    return ((-not (Test-IsApiPath $path)) -or ($path -eq "/api/status") -or ($path -eq "/api/run/status") -or ($path -eq "/api/setup/status"))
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
    # The head PLC link (docs/HEAD-BACKEND.md section 2.4, step S8). Under a PLC backend only: one drain of the link and the lease when one is due,
    # and a head-PLC cause found while the machine is armed ends the wait as a stop. Not a safety function; the residuals above hold.
    if ([string]$script:headBackend -and ([string]$script:headBackend -cne 'vendor-udp')) {
        $hpCause = ''
        if ($null -ne ${function:Step-HeadPlcLink}) { try { $hpCause = [string](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { $hpCause = '' } }
        if ($hpCause -ne '') {
            Enter-HeadPlcSafeState $hpCause
            return $true
        }
    }
    # A lease point (server.main_gap, docs/HEAD-BACKEND.md section 7.2, step S1): one call notes the time since the previous lease point (the
    # tick, this function, Wait-AxesIdle). Every wait that serves a STOP reaches this function on each pass, so each pass is counted once,
    # here. After the door check, so a STOP the door took returns before it. A measurement only: it sends nothing, changes no answer, and a
    # failure of it is swallowed here. ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it
    # is the only stop known to reach all three controllers; no EDM; no guard interlock; no controller or drive enforces a travel limit; racking
    # (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
    if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } }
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
    # The startup checklist is a read: answered during a wait as a status poll is (Get-SetupStatusAnswer). It changes nothing and is not
    # journaled, as a status poll is not. It reads the counter file and the air-run ledger, and never production-log.jsonl, so a long log does
    # not make the answer slower. The ledger is read incrementally (Read-SetupAirRuns): a steady read costs a hash of the bytes already
    # counted and a parse of the lines added since, and the first read after start parses it whole. Section L2 prints both on pwsh 7 and
    # asserts only that a read after one appended line is under half a second.
    # The time the answer takes is measured on pwsh 7 by scripts/test_setup_status.ps1 (sections L and L2), and is NOT measured on Windows
    # PowerShell 5.1. A STOP is never refused here: it is taken above, before this read. The order is pinned by section J of
    # scripts/test_setup_status.ps1: a STOP the second door accepted (Invoke-SentinelStopIfRequested, at the top of this function), a
    # STOP queued ahead of the read, and a STOP at the listener (Take-OneCompletedRequest) are each carried out with no counter read.
    # This branch is the one stop-path change the checklist makes, and it is recorded in docs/SAFETY-RESIDUALS.md (2026-10-24).
    # ⚠ Not a safety function.
    # ⚠ The standing residuals are unchanged, and this branch changes none of them (docs/SETUP-STATUS.md): the E-stop is single-channel
    # and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking
    # (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief.
    if (-not $isStop -and [string]$ctx.Request.HttpMethod -eq "GET" -and $path -eq "/api/setup/status") {
        try { Write-JsonTo $ctx.Response (Get-SetupStatusAnswer) } catch { try { $ctx.Response.Close() } catch { } }
        return $false
    }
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
# The text a wait gives when a STOP ended it (docs/HEAD-BACKEND.md section 2.4, step S8). When a head-PLC cause served the stop, the text names
# that cause; otherwise the caller's vendor text comes back unchanged. Under vendor-udp no cause is ever recorded. The head-PLC text is built in
# headplc.ps1 and is asked for only when that function is loaded.
function Get-ServedStopText([string]$vendorText, [string]$what) {
    if ([string]$script:stopServedCause -eq '') { return $vendorText }
    if ($null -ne ${function:Get-HeadPlcStoppedText}) {
        $hpText = ''
        try { $hpText = [string](Get-HeadPlcStoppedText $what) } catch { $hpText = '' }
        if ($hpText -ne '') { return $hpText }
    }
    return $vendorText
}

# A route's wait for a head-PLC ticket (docs/HEAD-BACKEND.md sections 2.4 and 12, decision 21; step S8). It waits for the ticket to reach untilState
# or to end, for at most boundMs, and it calls Test-StopRequested on every pass, so a STOP is served during the wait. Returns @{ state; stopped }:
# the state last received for the ticket, and whether a STOP ended the wait. A route that gets a state short of untilState answers that state,
# labelled as the last one received. Under a PLC backend only.
function Wait-HeadPlcTicket([long]$id, [string]$untilState, [int]$boundMs = 1500) {
    $stopped = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $reached = $true
        if ($null -ne ${function:Test-HeadPlcTicketReached}) {
            try { $reached = [bool](Test-HeadPlcTicketReached $id $untilState) } catch { $reached = $true }
        }
        if ($reached) { break }
        if ($sw.ElapsedMilliseconds -ge $boundMs) { break }
        if (Test-StopRequested) { $stopped = $true; break }
        Start-Sleep -Milliseconds 10
    }
    $state = 'REFUSED'
    if ($null -ne ${function:Get-HeadPlcTicketState}) {
        try { $state = [string](Get-HeadPlcTicketState $id) } catch { $state = 'REFUSED' }
    }
    return @{ state = $state; stopped = $stopped }
}

function Wait-IdleServingStop([int]$timeoutMs, [string]$what, [bool]$stopOnTimeout = $true) {
    $script:idleWaitOutcome = "idle"
    $script:stopServedCause = ''
    # The homing waits keep the text the journal files as a homing failure. A park, a camera move or a purge
    # is not a homing search, and the word 'homing' would be wrong for it.
    $stoppedText = $(if ($stopOnTimeout) { "Stopped by the operator during homing ($what)." } else { "The operator's STOP ended the wait for $what." })
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        # The queue is looked at before the axes are polled, so a ZMC that does not answer cannot hold back a
        # STOP that has arrived (production-cycle plan step 7, review).
        if (Test-StopRequested) { $script:idleWaitOutcome = "stopped"; return (Get-ServedStopText $stoppedText $what) }
        # The poll gets 100 ms, not the 1000 ms of an ordinary ZMC call (Zmc-Exec reads $script:zmcCallTimeoutMs).
        $script:zmcCallTimeoutMs = 100
        try { $idle = Test-AxesIdle } finally { $script:zmcCallTimeoutMs = $null }
        if ($idle) {
            # A STOP that arrived while the axes were polled is served before the caller moves anything.
            if (Test-StopRequested) { $script:idleWaitOutcome = "stopped"; return (Get-ServedStopText $stoppedText $what) }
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
    $script:stopServedCause = ''
    $maxMm = [Math]::Abs($homingCfg.sensor_escape_max_mm)
    $maxPulses = [int][Math]::Round($maxMm * $pulsesPerMm)
    Zmc-Exec "BASE($axis)" | Out-Null
    # Step S10b (section 5.1): under plc the escape MOVE needs the token. A denial returns its text before any wait (the caller answers with it).
    if (Test-GantryTokenMode) {
        $tkEscape = Request-GantryToken
        if ($null -ne $tkEscape) { return [string]$tkEscape.text }
    }
    Zmc-Exec ("MOVE(" + (-$ctrlDir * $maxPulses) + ")") | Out-Null
    if (Test-ZmcRefusedByToken) { $tkEscRef = New-GantryTokenRefusal 'the escape MOVE was refused by the backstop'; return [string]$tkEscRef.text }
    $timeoutMs = [int](($maxPulses / [Math]::Max(1, $homingCfg.search_speed)) * 1000) + 5000
    $r = Wait-HomeEdge $axis $datumIn $activeLevel $timeoutMs
    switch ($r.how) {
        "edge" { }
        "stopped" { return (Get-ServedStopText "Stopped by the operator during homing." "leaving the home sensor") }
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
        $v = Zmc-Exec ("?IN(" + $datumIn + ")")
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
        if (($polls % 4) -eq 0 -and (Zmc-Exec "?IDLE($axis)") -eq "-1") {
            # Report item g1-5: a creep that ran out while the input still reads blocked, with nothing moving, is what lost motor power looks like (see Stop-HomingSearch).
            if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'homing_creep_ended') } catch { } }
            return @{ how = "ended" }
        }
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
            $v = Zmc-Exec ("?IN(" + $a.input + ")")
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
    $script:stopServedCause = ''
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
            # Read the input RAW. An inversion left on by an earlier version of this server,
            # which homed with DATUM(), would read upside down.
            Zmc-Exec ("INVERT_IN(" + $a.input + ",OFF)") | Out-Null
            $raw = Zmc-Exec ("?IN(" + $a.input + ")")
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
        # Step S10b (section 5.1): under plc the search MOVEs below need the token, requested once before the first one. A denial answers at once.
        if (Test-GantryTokenMode) {
            $tkSearch = Request-GantryToken
            if ($null -ne $tkSearch) { return @{ err = [string]$tkSearch.text } }
        }
        $timeoutMs = 0
        for ($i = $axes.Count - 1; $i -ge 0; $i--) {
            $a = $axes[$i]
            $pulses = [int][Math]::Round([Math]::Abs($a.maxMm) * $a.ppm)
            Zmc-Exec ("BASE(" + $a.axis + ")") | Out-Null
            Zmc-Exec ("MOVE(" + ($a.dir * $pulses) + ")") | Out-Null
            if (Test-ZmcRefusedByToken) { $tkSearchRef = New-GantryTokenRefusal 'the search MOVE was refused by the backstop'; return @{ err = [string]$tkSearchRef.text } }
            $timeoutMs = [Math]::Max($timeoutMs, [int](($pulses / [Math]::Max(1, $homingCfg.search_speed)) * 1000) + 5000)
        }
        $r = Wait-HomeEdges $axes $axes[0].axis $timeoutMs
        $failed = @($axes | Where-Object { $_.axis -eq $r.axis }) | Select-Object -First 1
        switch ($r.how) {
            "edge" { }
            "stopped" { return @{ err = (Get-ServedStopText "Stopped by the operator during homing." "homing") } }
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
            if (Test-StopRequested) { return @{ err = (Get-ServedStopText "Stopped by the operator during homing." "homing") } }
            Set-AxisParams $a.axis ([ordered]@{ SPEED = $homingCfg.creep_speed })
            if (Test-GantryTokenMode) {
                $tkCreep = Request-GantryToken
                if ($null -ne $tkCreep) { return @{ err = [string]$tkCreep.text } }
            }
            Zmc-Exec ("MOVE(" + (-$a.dir * $escPulses) + ")") | Out-Null
            if (Test-ZmcRefusedByToken) { $tkCreepRef = New-GantryTokenRefusal 'the creep MOVE was refused by the backstop'; return @{ err = [string]$tkCreepRef.text } }
            $creepMs = [int](($escPulses / [Math]::Max(1, $homingCfg.creep_speed)) * 1000) + 5000
            $e = Wait-HomeEdge $a.axis $a.input $a.level $creepMs
            switch ($e.how) {
                "edge" { }
                "stopped" { return @{ err = (Get-ServedStopText "Stopped by the operator during homing." "homing") } }
                "ended" { return @{ err = ("Axis " + $a.axis + " is still on its home sensor after creeping " + $homingCfg.sensor_escape_max_mm + " mm off it. Either its flag is longer than that, or the sensor is stuck on.") } }
                "lost" { return @{ err = ("Axis " + $a.axis + ": the controller stopped answering while creeping off the home sensor - RAPIDSTOP sent.") } }
                default { return @{ err = ("Axis " + $a.axis + " did not leave its home sensor within " + [Math]::Round($creepMs / 1000) + " s - stopped.") } }
            }
            $err = Wait-IdleServingStop 5000 "stopping off the home sensor"
            if ($err) { return @{ err = $err } }
            # The same alarm bits that disarm the machine anywhere else end a home as a failure.
            $st = Zmc-Exec ("?AXISSTATUS(" + $a.axis + ")")
            if ($st -match '^\d+$' -and ([int]$st -band $axisAlarmMask) -ne 0) {
                # Report item g1-5: the alarm bits that disarm the machine anywhere else are also what a drive reports when its power was cut (see Stop-HomingSearch).
                if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'homing_axis_alarm') } catch { } }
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
# $rc, when given, is the ZMC's return code for a ZMC command (RAPIDSTOP(2), WDOG=0); it is kept as rc in that entry, and a board
# frame's entry has none (step S4, docs/HEAD-BACKEND.md section 6.1).
function Add-StopFrame($rec, [string]$f, $ok, $rc = $null) {
    if ($null -eq $rec) { return }
    try {
        $entry = [ordered]@{ f = $f; ms = [Math]::Round([double](Get-MonoMs) - [double]$rec.t0, 2); ok = $ok }
        if ($null -ne $rc) { $entry['rc'] = [int]$rc }
        [void]$rec.frames.Add($entry)
    } catch { }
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
    $rec = @{ t0 = [double]0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null; zmc = @{ rapid = $null; wdog = $null } }
    try { $rec.t0 = [double](Get-MonoMs) } catch { }
    return $rec
}

# The stop core's record of the ZMC's answer to one of its calls: 'rapid' for RAPIDSTOP(2), 'wdog' for WDOG=0. $rc is the return code
# the call left in $script:zmcLastRc, or $null when the call did not reach the controller (or threw). Only the last answer of each
# kind is kept: a 'zmc_first' stop calls RAPIDSTOP(2) twice. Never throws (step S4, docs/HEAD-BACKEND.md section 6.1).
function Set-StopZmcAnswer($rec, [string]$which, $rc) {
    if ($null -eq $rec) { return }
    try {
        if ($null -eq $rec['zmc']) { $rec['zmc'] = @{ rapid = $null; wdog = $null } }
        $rec['zmc'][$which] = @{ rc = $rc }
    } catch { }
}

# One ZMC call's words in a leg's reason: "RAPIDSTOP(2) returned 0", "... returned no code" or "... was not sent". Pure.
function Get-StopZmcCallText([string]$name, $ask) {
    if ($null -eq $ask) { return ($name + ' was not sent') }
    if ($null -eq $ask['rc']) { return ($name + ' returned no code (no answer, or the call threw)') }
    return ($name + ' returned ' + [string]([int]$ask['rc']))
}

# One leg's word for the console line and the journal row: ACK, SENT-NC or NOT SENT. Pure.
function Get-StopLegWord($st) {
    if ([string]$st -ceq 'ACKNOWLEDGED') { return 'ACK' }
    if ([string]$st -ceq 'SENT NOT CONFIRMED') { return 'SENT-NC' }
    return 'NOT SENT'
}

# The one-line summary of a stop's legs, for the server console and the journal's stop.legs row, for example
# "ZMC ACK, gantry SENT-NC, head SENT-NC (1/3)". "not recorded" when there are no legs. Pure.
function Get-StopLegsSummary($legs) {
    if ($null -eq $legs) { return 'not recorded' }
    return ('ZMC ' + (Get-StopLegWord ($legs.zmc.st)) + ', gantry ' + (Get-StopLegWord ($legs.gantry.st)) + ', head ' + (Get-StopLegWord ($legs.head.st)) + ' (' + [string]$legs.acknowledged + '/' + [string]$legs.total + ')')
}

# The per-leg outcome of one software stop, read from the stop core's record (docs/HEAD-BACKEND.md sections 6.1 and 6.4, step S4).
# It takes the frames that left this PC and the ZMC's return codes, and nothing else. It never throws, and it never reports a leg
# ACKNOWLEDGED that a return code does not show. Returns
#   @{ zmc = @{ st; why }; gantry = @{ st; why; unsent }; head = @{ st; why; unsent; verdict_ms; coalesced }; acknowledged; total; backend }
# where st is ACKNOWLEDGED, SENT NOT CONFIRMED or NOT SENT. Only the ZMC leg can be ACKNOWLEDGED, and only when RAPIDSTOP(2) and WDOG=0
# both returned 0. That shows that the ZMC executed the two commands; it does not show that an axis stopped. The gantry board and the
# vendor head board acknowledge nothing, so their legs are never ACKNOWLEDGED. unsent lists the frames that did not leave this PC.
# verdict_ms and coalesced belong to the head PLC leg (step S6) and are null here.
# Under a PLC backend the head leg is NOT SENT: the head PLC stop leg is not wired yet (steps S5 and S6, pending decision 16), and this
# step sends nothing to the PLC.
# [Superseded in place by step S6: under plc-sim and plc-bench the head leg is the outcome of the fire the stop recorded, read below.]
# Residuals, unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1
# against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach
# the head board's Z lifts (the effect of 106r is unproven).
function New-StopLegs($rec) {
    $backend = 'vendor-udp'
    try { if ([string]$script:headBackend -ne '') { $backend = [string]$script:headBackend } } catch { }
    $frames = @()
    try { if ($null -ne $rec) { $frames = @($rec.frames) } } catch { $frames = @() }

    # The ZMC. Set-StopZmcAnswer keeps each call's answer; a call that was never made leaves $null.
    $askRapid = $null; $askWdog = $null
    try { if ($null -ne $rec -and $null -ne $rec['zmc']) { $askRapid = $rec['zmc']['rapid']; $askWdog = $rec['zmc']['wdog'] } } catch { }
    $zst = 'NOT SENT'
    $zwhy = 'no ZMC command was recorded for this stop (the ZMC is not connected, or the stop had no record)'
    if (($null -ne $askRapid) -or ($null -ne $askWdog)) {
        $rapidOk = (($null -ne $askRapid) -and ($null -ne $askRapid['rc']) -and ([int]$askRapid['rc'] -eq 0))
        $wdogOk = (($null -ne $askWdog) -and ($null -ne $askWdog['rc']) -and ([int]$askWdog['rc'] -eq 0))
        if ($rapidOk -and $wdogOk) {
            $zst = 'ACKNOWLEDGED'
            $zwhy = 'RAPIDSTOP(2) and WDOG=0 both returned 0: the ZMC executed the two commands. That does not show that an axis stopped.'
        } else {
            $zst = 'SENT NOT CONFIRMED'
            $zwhy = (Get-StopZmcCallText 'RAPIDSTOP(2)' $askRapid) + '; ' + (Get-StopZmcCallText 'WDOG=0' $askWdog) + '.'
        }
    }

    # The gantry board: the feeder cancels and 101n, 102n and 106r. Every frame that did not leave is listed.
    $gFrames = @($frames | Where-Object { ([string]$_.f).EndsWith(' gantry', [System.StringComparison]::Ordinal) })
    $gUnsent = @($gFrames | Where-Object { $_.ok -eq $false } | ForEach-Object { [string]$_.f })
    $gst = 'NOT SENT'
    $gwhy = 'no gantry board frame was recorded for this stop'
    if ($gFrames.Count -gt 0) {
        if ($gUnsent.Count -gt 0) {
            $gwhy = [string]$gUnsent.Count + ' of ' + [string]$gFrames.Count + ' gantry board frames did not leave this PC'
        } else {
            $gst = 'SENT NOT CONFIRMED'
            $gwhy = 'all ' + [string]$gFrames.Count + ' gantry board frames left this PC; the gantry board acknowledges nothing'
        }
    }

    # The head board. Vendor: the 106r and the blow closes, each of which must have left this PC. Under a PLC backend (pending decision
    # 16) the head leg is the PLC's and is not wired until steps S5 and S6, so it is NOT SENT here, and nothing is sent to the PLC.
    $hst = 'NOT SENT'
    $hwhy = 'no head board frame was recorded for this stop'
    $hUnsent = @()
    # Step S6: under plc-sim and plc-bench the head leg is the outcome of the fire that this stop recorded as head_plc (New-StopLegs reads only
    # the record). A NOT_SENT fire lists its write as unsent; SENT and COALESCED wait for the verdict, which the tick reads.
    $headFire = $null
    try { if ($null -ne $rec) { $headFire = $rec['head_plc'] } } catch { $headFire = $null }
    $hcoalesced = $false
    # Combined review fix (g1 item 1): a fire that a latched (refused) backend made is read as the PLC mode it replaced made it.
    $fireBackend = $backend
    if ($backend -ceq 'refused') { $fireBackend = [string]$script:headBackendPre }
    if ($backend -cne 'vendor-udp') {
        if (($null -ne $headFire) -and (($fireBackend -ceq 'plc-sim') -or ($fireBackend -ceq 'plc-bench'))) {
            $fo = [string]$headFire.outcome
            if ($fo -ceq 'NOT_SENT') {
                $hwhy = 'the STOP_REQ write to the head PLC did not leave this PC: ' + [string]$headFire.why
                $hUnsent = @('STOP_REQ head PLC')
            } else {
                $hst = 'SENT NOT CONFIRMED'
                $hcoalesced = ($fo -ceq 'COALESCED')
                if ($hcoalesced) { $hwhy = 'the STOP_REQ write to the head PLC is queued for the link; the verdict is pending' }
                else { $hwhy = 'the STOP_REQ write to the head PLC left this PC; the verdict is pending' }
            }
        } elseif (($backend -ceq 'plc-t13') -or ($backend -ceq 'plc-machine')) {
            $hwhy = 'the head PLC stop leg is not fired under ' + $backend + ' (not wired for that backend, pending decision 16): nothing was sent to the PLC'
        } else {
            $hwhy = 'the head PLC stop leg is not wired yet (steps S5 and S6, pending decision 16): nothing was sent to the PLC'
        }
    } else {
        $hFrames = @($frames | Where-Object { (([string]$_.f).EndsWith(' head', [System.StringComparison]::Ordinal)) -and ($_.na -ne $true) })
        $hUnsent = @($hFrames | Where-Object { $_.ok -eq $false } | ForEach-Object { [string]$_.f })
        if ($hFrames.Count -gt 0) {
            if ($hUnsent.Count -gt 0) {
                $hwhy = [string]$hUnsent.Count + ' of ' + [string]$hFrames.Count + ' head board frames did not leave this PC'
            } else {
                $hst = 'SENT NOT CONFIRMED'
                $hwhy = 'all ' + [string]$hFrames.Count + ' head board frames left this PC; the head board acknowledges nothing'
            }
        }
    }

    $ack = 0
    if ($zst -ceq 'ACKNOWLEDGED') { $ack = $ack + 1 }
    if ($hst -ceq 'ACKNOWLEDGED') { $ack = $ack + 1 }
    return @{
        zmc = @{ st = $zst; why = $zwhy };
        gantry = @{ st = $gst; why = $gwhy; unsent = @($gUnsent) };
        head = @{ st = $hst; why = $hwhy; unsent = @($hUnsent); verdict_ms = $null; coalesced = $hcoalesced };
        acknowledged = $ack;
        total = 3;
        backend = $backend
    }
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
            # The call's return code, for the stop's legs (step S4). A call that did not reach the controller leaves none.
            $rc = $script:zmcLastRc
            Add-StopFrame $rec "RAPIDSTOP(2)" $null $rc
            Set-StopZmcAnswer $rec 'rapid' $rc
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
    # Combined review fix (report item g1-5, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"; docs/HEAD-BACKEND.md section 4.5): a homing search that fails because the ZMC stopped
    # answering, a fast approach ran out, or a search or a settle ran out of time is also what the loss of motor power looks like (the E-stop cuts the power path while the ZMC and the PLC stay
    # powered), so the E-stop proxy is told, as it is for the six events of Test-GantryHealth and Sync-Hardware-State: the fitted Z axes are marked suspect and the parked pair's declaration is
    # cleared. It stands before everything the stop does, sends nothing and waits for nothing. A GUESS ABOUT AN EVENT and not a reading of the E-stop: a search that ends because a sensor is stuck
    # looks the same, and leaves the Z axes suspect too (the next Reset asks for the declaration again). Behind the plc backend test, in a try, its result voided. An operator STOP is not an event.
    if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'homing_search_failed') } catch { } }
    $rec = New-StopRecord
    $rec.req = $script:journalReq
    Set-StopHalts 'homing_failed'
    # The head PLC stop leg (step S6): fired after Set-StopHalts and before the board frames, under plc-sim and plc-bench only.
    Invoke-StopHeadPlcFire $rec 'main'
    $zmcFirst = ([string]$script:stopOrder -eq 'zmc_first')
    if ($zmcFirst) { Send-StopRapid $rec }
    Send-StopBoardFrames $rec
    if (-not $zmcFirst) { Send-StopRapid $rec }
    $script:preStop = $rec
}
$script:preStop = $null

# The head PLC stop leg for one stop (step S6, docs/HEAD-BACKEND.md section 6.2): one Fire of the leg, kept in the stop's record as head_plc.
# Under plc-sim and plc-bench only: under any other backend it does nothing, and the head leg keeps the reading New-StopLegs gives it. The Fire
# is not waited for; its verdict reaches the record from the tick (Update-HeadPlcStopVerdict). Never throws.
# Not a safety function. The head PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are
# unauthenticated; its interlocks are not a safety function. ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ, and not
# that any axis stopped (residual 11 of docs/HEAD-BACKEND.md). The E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers. There is no external device monitoring (EDM) and no guard interlock.
function Invoke-StopHeadPlcFire($rec, [string]$src) {
    if ($null -eq $rec) { return }
    # Combined review fix (g1 item 1): a backend that the evidence latch refused still fires the leg it had open (headplc.ps1, $script:headBackendPre).
    $hbFire = [string]$script:headBackend
    if ($hbFire -ceq 'refused') { $hbFire = [string]$script:headBackendPre }
    if (($hbFire -cne 'plc-sim') -and ($hbFire -cne 'plc-bench')) { return }
    $fire = @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg is not loaded (headplc.ps1 did not load)' }
    if ($null -ne ${function:Invoke-HeadPlcStopFire}) {
        try { $fire = Invoke-HeadPlcStopFire $src } catch { $fire = @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg threw: ' + $_.Exception.Message } }
    }
    try { $rec['head_plc'] = $fire } catch { }
}

# ------------------------------------------------------------ the head PLC sidecar in the server (step S7b, docs/HEAD-BACKEND.md sections 2.1 to 2.6, 7.1 and 7.3)
#
# The sidecar's link is held here, on the main thread: its process, its ports and token, the thread whose id the lease must carry, the lease
# clock and the supervisor (headplc.ps1 holds the state, the pure functions and the process functions). Every function below runs under
# plc-sim and plc-bench only, and says so in its own test. The sidecar sends no beat, no ST and no write in this step, and it opens no
# connection to a PLC, so a start, a restart, a loss or a stop changes nothing the PLC sees. Not a safety function. The standing residuals
# hold: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-
# enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.

# The one TCP client of the sidecar (section 2.1). It is loopback only: the address is 127.0.0.1 and no other. The connect is bounded by
# timeoutMs, and the socket is non-blocking after it, so no later send waits. Returns the socket, or $null. headplc.ps1 names no socket
# class, so the client lives here.
function Connect-HeadLinkSocket([int]$port, [int]$timeoutMs) {
    $sock = $null
    try {
        $sock = New-Object -TypeName System.Net.Sockets.Socket -ArgumentList ([System.Net.Sockets.AddressFamily]::InterNetwork), ([System.Net.Sockets.SocketType]::Stream), ([System.Net.Sockets.ProtocolType]::Tcp)
        # Combined review fix (r1 item 40): not inheritable by a process started later (the sidecar is restarted by this process).
        if ($null -ne ${function:Set-HeadSocketNoInherit}) { try { [void](Set-HeadSocketNoInherit $sock) } catch { } }
        # Combined review fix (r1 item 42): no Nagle delay on the HL1 link, as on the stop leg and the PLC sockets. A small write behind an unacknowledged segment can wait for the delayed ACK
        # on Windows (up to about 200 ms), which would hold a STOPPED or REQ line behind a LEASE. The sidecar's accepted connection sets TCP_NODELAY too. Not measured on a Windows PC.
        try { $sock.NoDelay = $true } catch { }
        $ar = $sock.BeginConnect([System.Net.IPAddress]::Loopback, $port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($timeoutMs)) { $sock.Close(); return $null }
        $sock.EndConnect($ar)
        $sock.Blocking = $false
        return $sock
    } catch {
        if ($null -ne $sock) { try { $sock.Close() } catch { } }
        return $null
    }
}

# Starts the sidecar and its link (section 2.2), on the main thread: the process and its READY (headplc.ps1), the nudge port set on the stop leg
# after READY (SetNudgePort), the TCP connect, and the HELLO. $restart is $true for a restart the supervisor makes, which counts against the
# window, and $false for the first start at boot and for the operator's Reconnect. A failure at any step stops what was started, and is a loss
# for the supervisor, which schedules the next restart or stops. Under plc-sim and plc-bench only: under any other backend nothing runs.
function Start-HeadLinkSidecar([bool]$restart) {
    if (($script:headBackend -ceq 'plc-sim') -or ($script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            $now = Get-MonoMs
            if ($restart) { Register-HeadLinkRestart $hl.sup $now }
            # Combined review fix (r1 item 10): whatever the previous session left open ends LOST before a new sidecar (which knows none of it) is started. Stop-HeadLinkSidecar does the same; this
            # covers a start that follows no stop of this process's own.
            if ($null -ne ${function:Close-HeadPlcSessionTickets}) { try { [void](Close-HeadPlcSessionTickets $hl) } catch { } }
            # Combined review fix (r1 item 28): the same for the token state and the link's answers. A sidecar that is started knows no G and no TOK, so a TOK this state still had out, a G it still held and an
            # answer that was never read belong to a session that is over; kept, they refuse every gantry move with gantry_token until the server restarts. No frame is sent: the sidecar that held G is gone.
            $hl.linkUp = $false
            $hl.st = $null
            $hl.tokenAnswers = @{}
            if ($null -ne ${function:Reset-GantryTokenState}) { try { Reset-GantryTokenState } catch { } }
            $cfg = Read-HeadLinkConfig $hbFile
            $st = Start-HeadLinkProcess $scriptDir $cfg
            if (-not $st.ok) { [void](Register-HeadLinkLoss $hl.sup $now ([string]$st.why)); return }
            $hl.proc = $st.proc
            $hl.token = [string]$st.token
            $hl.tcp = [int]$st.tcp
            $hl.nudge = [int]$st.nudge
            $hl.mainTid = [int][Threading.Thread]::CurrentThread.ManagedThreadId
            $hl.lost = $false
            $hl.lastLeaseMs = -1.0
            $hl.leaseN = 0
            $leg = $script:HeadPlcStopLegType -as [type]
            if ($null -ne $leg) { $leg::SetNudgePort([int]$st.nudge) }
            $sock = Connect-HeadLinkSocket ([int]$st.tcp) ([int]$script:HeadLinkConnectMs)
            if ($null -eq $sock) {
                [void](Stop-HeadLinkSidecar 0)
                [void](Register-HeadLinkLoss $hl.sup $now 'the head PLC sidecar did not accept its HL1 connection within 2 s')
                return
            }
            $hl.sock = $sock
            $hl.inbuf = ''
            $hello = Get-HeadLinkHelloLine ([string]$st.token) $PID ([int]$hl.mainTid)
            $r = Send-HeadLinkLine $sock $hello
            if ($r -ne 'sent') {
                [void](Stop-HeadLinkSidecar 0)
                [void](Register-HeadLinkLoss $hl.sup $now ('the HELLO was not sent to the head PLC sidecar: ' + $r))
                return
            }
            $hl.sup.status = 'up'
            $hl.sup.why = ''
        } catch {
            $why = 'the head PLC sidecar did not start: ' + $_.Exception.Message
            try { [void](Stop-HeadLinkSidecar 0) } catch { }
            try { [void](Register-HeadLinkLoss $script:headLink.sup (Get-MonoMs) $why) } catch { }
        }
    }
}

# The tick's head PLC step (docs/HEAD-BACKEND.md sections 2.1 and 2.4; step S8). It runs once per tick, after Update-BoardReports. It drains the
# link and sends the lease when one is due, through Step-HeadPlcLink. A head-PLC cause that the drain finds while the machine is armed enters the
# safe state with that cause. Under plc-sim and plc-bench only. Not a safety function: the lease is a host-side rule the PLC does not see, and its
# absence is a watchdog trip only once G6 is passed (residual 11 of docs/HEAD-BACKEND.md). The standing residuals hold: the E-stop is
# single-channel and needs a person; there is no external device monitoring and no guard interlock; racking (Y1 against Y2) is undetected.
function Update-HeadPlcLink {
    if (($script:headBackend -cne 'plc-sim') -and ($script:headBackend -cne 'plc-bench')) { return }
    $cause = ''
    if ($null -ne ${function:Step-HeadPlcLink}) {
        try { $cause = [string](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { $cause = '' }
    }
    # Combined review fix (g1 item 33): the link and fault rows, armed or not, before the safe state's own row so that the evidence is written ahead of the stop it caused.
    if ($null -ne ${function:Write-JournalHeadPlcLinkRows}) { try { Write-JournalHeadPlcLinkRows ([bool]$machineState.armed) } catch { } }
    if (($cause -ne '') -and [bool]$machineState.armed) {
        Enter-HeadPlcSafeState $cause
    }
    # Step S9: the DONE rule over the newest ST, and the valve belief from the tickets and VALVE_STATE.
    if (($null -ne $script:headLink) -and ($null -ne $script:headLink.st) -and ($null -ne ${function:Update-HeadPlcDone})) {
        try { [void](Update-HeadPlcDone $script:headLink.tickets $script:headLink.st.fields $script:headLink) } catch { }
        if ($null -ne ${function:Sync-HeadPlcValveBelief}) { Sync-HeadPlcValveBelief }
    }
    # Step S9b: the RESTART line's tickets (applied once, each journalled), then the Z heights read back from the ST count (after the DONE sweep,
    # so a move that has just reached DONE is read back at once). Both sit behind the backend test in their own functions.
    if ($null -ne ${function:Apply-HeadPlcRestartLoss}) { Apply-HeadPlcRestartLoss }
    # Step S9c: the head.plc_ticket rows queued on the link (the DONE rows of the sweep above, and the REFUSED and EXPIRED rows of the
    # drain and of a failed REQ write), one journal row each, in the order they were queued. Behind the backend test in its own function.
    # Step S9d adds the LOST rows of the drain, the DONE rows of a RES st=DONE line, and the labelled row of a REFUSED or EXPIRED after a DONE.
    if ($null -ne ${function:Apply-HeadPlcTicketRows}) { Apply-HeadPlcTicketRows }
    # Combined review fix (r1 item 23): the old ended tickets are removed (above a size, and never the ones something still names: the newest per axis, the Z tickets that wait_z reads).
    if (($null -ne $script:headLink) -and ($null -ne ${function:Remove-HeadPlcOldTickets})) {
        try {
            $keepZ = @()
            if ($null -ne $script:headPlcZTicket) { $keepZ = @($script:headPlcZTicket.Values) }
            [void](Remove-HeadPlcOldTickets $script:headLink ([double](Get-MonoMs)) $keepZ)
        } catch { }
    }
    # Step S11e (section 4.5): the head.z_suspect rows queued by the suspect state and the E-stop proxy. Behind the backend test in its own function.
    if ($null -ne ${function:Apply-HeadPlcSuspectRows}) { Apply-HeadPlcSuspectRows }
    # Step S10b (section 5.1): the token's answers are read and a held G is released once the gantry is attested idle and settled. A lost link clears
    # the token state, since the sidecar that held G is gone or is being restarted. Both functions test the backend.
    if (($null -ne $script:headLink) -and (([bool]$script:headLink.lost) -or (-not [bool]$script:headLink.linkUp))) {
        if ($null -ne ${function:Reset-GantryTokenState}) { try { Reset-GantryTokenState } catch { } }
    }
    if ($null -ne ${function:Update-GantryTokenRelease}) { try { [void](Update-GantryTokenRelease) } catch { } }
    if ($null -ne ${function:Sync-HeadPlcZHeights}) { Sync-HeadPlcZHeights }
    # Step S12b (section 4.1): head_needs_reset, derived from the newest ST and the link state. It sits behind the backend test in its own function.
    if ($null -ne ${function:Update-HeadPlcNeedsReset}) { Update-HeadPlcNeedsReset }
}

# One pass of the head PLC link on the main thread (section 7.1, step S7b). It runs once per pass of the main loop, after the tick, and never
# inside a request's wait, so a request that waits sends no lease, as section 7.3 requires. It checks that the sidecar is running and that no
# HL1 send was lost, sends the lease when one is due, and runs the supervisor, which starts the sidecar again when its backoff has run out. A
# sidecar that is lost is stopped with BYE, and then killed. Under plc-sim and plc-bench only. Not a safety function: the lease is a host-side
# rule the PLC does not see, and its absence is a watchdog trip only once G6 is passed (residual 11 of docs/HEAD-BACKEND.md).
function Invoke-HeadLinkPass {
    if (($script:headBackend -ceq 'plc-sim') -or ($script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            $now = Get-MonoMs
            if ($hl.sup.status -ceq 'up') {
                $why = ''
                if (-not (Test-HeadLinkProcessAlive $hl.proc)) { $why = 'the head PLC sidecar exited' }
                elseif ($hl.lost) { $why = 'an HL1 send to the head PLC sidecar was lost' }
                elseif (-not (Test-HeadLinkMainThread ([int]$hl.mainTid) ([int][Threading.Thread]::CurrentThread.ManagedThreadId))) {
                    $why = 'the lease would leave a thread that is not the main thread'
                }
                # The lease is not sent here any more (step S8): Update-HeadPlcLink in the tick and Step-HeadPlcLink in each stop-serving
                # wait send it, and a lease that cannot be sent sets the lost flag that the check above reads.
                if ($why -ne '') {
                    # Combined review fix (r1 item 1): a sidecar that is gone while the machine is armed is a lost link, and the machine stops for it here, before the
                    # teardown, with the stop leg and the token revoke (HEAD-BACKEND.md section 2.8). The stop leg is connection #3 and does not need the sidecar.
                    # Without this the teardown cleared the evidence and the machine stayed armed with the heartbeat stopped. Disarmed, nothing is entered.
                    $linkArmed = $false
                    try { $linkArmed = [bool]$machineState.armed } catch { $linkArmed = $false }
                    if ($linkArmed -and ($null -ne ${function:Enter-HeadPlcSafeState})) {
                        try { Enter-HeadPlcSafeState 'head_plc_link_lost' } catch { Write-TickFault $_ "head_link_safe_state" }
                    }
                    [void](Stop-HeadLinkSidecar 0)
                    [void](Register-HeadLinkLoss $hl.sup $now $why)
                }
            }
            if ((Get-HeadLinkDueAction $hl.sup $now) -ceq 'restart') { Start-HeadLinkSidecar $true }
        } catch {
            Write-TickFault $_ "head_link"
        }
    }
}

# The operator's Reconnect (POST /api/head-plc/reconnect, section 2.6, step S7b). The route has already refused a run that is active or paused,
# and an armed machine. The sidecar that is running, if any, is stopped with BYE and the bounded kill, the supervisor's history is cleared (a new
# budget: departure 3 of docs/SAFETY-RESIDUALS.md, step S7b), and the sidecar is started at once. Under plc-sim and plc-bench only. Returns the
# supervisor's status, or 'none' under any other backend.
function Invoke-HeadLinkReconnect {
    if (($script:headBackend -ceq 'plc-sim') -or ($script:headBackend -ceq 'plc-bench')) {
        try {
            $hl = $script:headLink
            [void](Stop-HeadLinkSidecar ([int]$script:HeadLinkByeMs))
            Reset-HeadLinkSupervisor $hl.sup
            Start-HeadLinkSidecar $false
            return ([string]$hl.sup.status)
        } catch {
            return 'error'
        }
    }
    return 'none'
}

# The stop core. Returns nothing, whatever happens: a PowerShell function's pipeline output IS
# its return value, and its callers' returns are read (Test-EncoderLimits, Test-StopRequested).
function Invoke-Stop([string]$reason, [string]$cause = 'other', [string]$via = '') {
    $rec = $null
    # Production-cycle plan step 12: a gantry move awaited by the arrival read-back is forgotten first, before any stage
    # that could throw, so that no later tick judges that move once a stop has been taken.
    $script:gantryTarget = $null
    # Step S10b (section 5.1): a stop revokes the gantry token here, as the sidecar revokes its own. Under plc only, and no frame is sent.
    if ($null -ne ${function:Revoke-GantryTokenOnStop}) { try { Revoke-GantryTokenOnStop } catch { } }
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
    # The head PLC stop leg (step S6, docs/HEAD-BACKEND.md section 6.2, step 1): fired before RAPIDSTOP and the vendor boards, under plc-sim and
    # plc-bench only. Pending decision 16: a stop that the homing stop or the second door already fired fires again here.
    Invoke-StopHeadPlcFire $rec 'main'

    $zmcFirst = ([string]$script:stopOrder -eq 'zmc_first')
    if ($zmcFirst) { Send-StopRapid $rec }

    # 1. The vendor boards.
    Send-StopBoardFrames $rec

    # 2. The ZMC (Disable-Drives sends nothing while it is not connected).
    try { Disable-Drives $rec } catch { }
    # The stop's legs (step S4, docs/HEAD-BACKEND.md section 6.1): one outcome per controller, read from the record now that the ZMC's
    # calls have returned. A failure leaves them null, which the status and the journal report as not recorded.
    $legs = $null
    try { $legs = New-StopLegs $rec } catch { $legs = $null }
    # The sequence of the head PLC fire whose verdict the tick still has to read (step S6). -1 when there is none, or when the fire did not leave.
    $headSeq = -1
    try { $hp = $rec['head_plc']; if (($null -ne $hp) -and ([string]$hp.outcome -cne 'NOT_SENT')) { $headSeq = [int]$hp.seq } } catch { $headSeq = -1 }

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
    # One line for the stop's legs (step S4): what each controller answered, and how many acknowledged. An ACK is a return code, not a
    # stopped axis.
    try { [Console]::Out.WriteLine("STOP legs: " + (Get-StopLegsSummary $legs)) } catch { }
    try { $script:lastStop = @{ cause = $cause; via = $via; reason = $reason; frames = @($rec.frames); relink_skipped = [bool]$rec.relink_skipped; legs = $legs; head_seq = $headSeq } } catch { }
    # What was ASKED of the drives, after it was asked: nothing confirms they switched off.
    # follows_stop: this request already took a software stop (Invoke-SoftwareStop), so this
    # is the homing route ending on it ("Stopped by the operator ..."), the same press entering
    # the safe state a second time. The store counts it once. cause is the caller's, which the
    # store prefers to its own reading of the reason; frames is the stop's record.
    # Combined review fix (g1 item 34): the head.plc_ticket rows queued before this stop (a DONE seen inside the wait that served it) are written first, so the journal does not show a completion
    # that happened before the stop after the stop's own row. Behind the function guard and a try, and a no-op under vendor-udp.
    try { if ($null -ne ${function:Apply-HeadPlcTicketRows}) { Apply-HeadPlcTicketRows } } catch { }
    # Combined review fixes, group server (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"). Item g1-8: follows_stop is true only inside a numbered request (journalReq
    # above 0) that already took a software stop. The tick, the second door and the other scopes outside a request run with request number 0, and journalStopReq is left at 0 by a stop taken in
    # one of them, so the old comparison made every later safe state raised from the tick "follow" a stop, graded it a warning and kept it out of the stop counts. Item g1-9: the legs go into the
    # journal as a deep copy, one for each row: the live table stays in $script:lastStop, and the PLC's verdict, which edits it later, no longer changes a row that is queued but not yet written.
    Write-Journal "safe_state" $reason @{ feeders_cancelled = @($cancelled); zmc_connected = [bool]$controllerConnected; follows_stop = (([long]$script:journalReq -gt 0) -and ($script:journalStopReq -eq $script:journalReq)); cause = $cause; frames = @($rec.frames); relink_skipped = [bool]$rec.relink_skipped; legs = (Copy-JournalData $legs) } "machine"
    # The stop's legs as their own row, after its safe_state (step S4). Severity info, not stop: the v_stop view counts every stop-severity
    # row as a stop, and this row describes the stop that safe_state already records.
    # The row is a record. Its summary is made under a guard, so a summary that cannot be made cannot escape the stop core (the
    # frames have gone out already); the row is then written with a note in its place. The record stays the last statement.
    $legsText = '(summary not made)'
    try { $legsText = Get-StopLegsSummary $legs } catch { }
    Write-Journal "stop.legs" ("STOP legs: " + $legsText) @{ cause = $cause; legs = (Copy-JournalData $legs) } "machine"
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

# The safe state for a head-PLC cause (docs/HEAD-BACKEND.md sections 2.4 and 2.8; step S8b). It records the cause in data.cause and the text
# Get-HeadPlcSafeStateText gives. The cause names are written out here, each as a quoted constant, so that every Enter-SafeState names its
# cause as a constant (production-cycle plan step 5). Get-HeadPlcStepCause returns only the three names; a cause it did not name would be
# recorded as head_plc_fault. Not a safety function: the link is a host-side judgement on the PLC's reports, the PLC does not see the lease,
# and the standing residuals hold (the E-stop is single-channel and needs a person; there is no external device monitoring and no guard
# interlock; racking, Y1 against Y2, is undetected).
function Enter-HeadPlcSafeState([string]$cause) {
    $script:stopServedCause = $cause
    $text = ''
    if ($null -ne ${function:Get-HeadPlcSafeStateText}) {
        try { $text = [string](Get-HeadPlcSafeStateText $cause) } catch { $text = '' }
    }
    # Combined review fix (report item g1-17): the request that served this stop is marked, as Invoke-SoftwareStop marks its own, so that a route which goes on to enter the safe state again (the
    # head reset's "Stopped by the operator ...", the homing route's "homing_failed") is journalled as following a stop and not as a second one attributed to the operator. The second stop is still
    # FIRED (a stop is never skipped here; pending decision 16 stays open). Outside a request (the tick) the request number is 0 and the mark has no effect (see follows_stop in Invoke-Stop).
    if ($cause -ceq 'head_plc_link_lost') { Enter-SafeState $text "head_plc_link_lost"; $script:journalStopReq = $script:journalReq; return }
    if ($cause -ceq 'head_plc_watchdog') { Enter-SafeState $text "head_plc_watchdog"; $script:journalStopReq = $script:journalReq; return }
    Enter-SafeState $text "head_plc_fault"
    $script:journalStopReq = $script:journalReq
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
    # The head backend, copied from the stop table (docs/HEAD-BACKEND.md section 3.1). Read by the guard and by Invoke-SentinelDoor.
    $script:headBackend = $s.headBackend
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
        # Per board, for the legs line of the 202 answer (step S4). A head frame is one whose name ends in " head".
        if ($f.EndsWith(' head', [System.StringComparison]::Ordinal)) {
            $script:doorHeadCount = [int]$script:doorHeadCount + 1
            if (-not $ok) { $script:doorHeadNotSent = [int]$script:doorHeadNotSent + 1 }
        } else {
            $script:doorGantryCount = [int]$script:doorGantryCount + 1
            if (-not $ok) { $script:doorGantryNotSent = [int]$script:doorGantryNotSent + 1 }
        }
    }
    # One entry for a head frame that the backend does not send (docs/HEAD-BACKEND.md section 3.1). It is not a frame that left, it is
    # counted in neither doorFrameCount nor doorNotSentCount, and so the 202 answer counts no head frame.
    function Add-SentinelNotApplicable($rec, [string]$f) {
        $ms = [Math]::Round([double]$s.clock.Elapsed.TotalMilliseconds - [double]$rec.t0, 2)
        [void]$rec.frames.Add([ordered]@{ f = $f; ms = $ms; ok = $null; na = $true })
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
        # The head PLC stop leg, fired before $s.lock is taken (step S6, docs/HEAD-BACKEND.md section 6.2), under plc-sim and plc-bench only.
        # This runspace names no type and compiles nothing: stopSync.headPlcStopType carries the type's name, -as [type] finds the type, which
        # the main runspace compiled into this process. A failure is NOT_SENT with its reason, and nothing is waited for. Pending decision 16.
        $headFire = $null
        if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
            $headFire = @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg is not loaded in this process' }
            $legName = [string]$s.headPlcStopType
            if ($legName -ne '') {
                try {
                    $legClass = $legName -as [type]
                    if ($null -ne $legClass) {
                        $fireOut = [string]$legClass::Fire('door')
                        $fireSeq = $legClass::LatestSeq
                        $fireWhy = ''
                        if ($fireOut -ceq 'NOT_SENT') { $fireWhy = 'the STOP_REQ write did not leave this PC' }
                        $headFire = @{ outcome = $fireOut; seq = [int]$fireSeq; why = $fireWhy }
                    }
                } catch {
                    $headFire = @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg threw: ' + $_.Exception.Message }
                }
            }
        }
        $script:doorHeadFire = $headFire
        [System.Threading.Monitor]::Enter($s.lock)
        try {
            $s.requested = [long]$s.requested + 1
            $s.at = $t0
            $s.source = $source
            if ($null -eq $s.pending) {
                $s.pending = @{ t0 = $t0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = $null }
            }
            $rec = $s.pending
            if ($null -ne $headFire) { $rec['head_plc'] = $headFire }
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
            if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
                # Under a PLC backend this door sends neither the 106r nor the blow-close frames. One not_applicable entry stands for
                # the head frames (docs/HEAD-BACKEND.md section 3.1; pending decision 16, since the head stop leg is steps S5 and S6).
                # The entry records that the frame was not applicable. It never records that the frame was sent.
                Add-SentinelNotApplicable $rec 'head: not_applicable (head PLC)'
            } else {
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
    # The legs line of the 202 answer (docs/HEAD-BACKEND.md section 6.4, step S4), from the counts of this request's frames. The door sends
    # no ZMC command, so the ZMC leg reads NOT SENT here: the server carries the stop out and records the ZMC leg itself. Under a PLC
    # backend the head leg reads NOT SENT, because the head PLC stop leg is not wired yet (steps S5 and S6, pending decision 16) and this
    # door sends nothing to the PLC.
    function Get-SentinelLegsText {
        $head = ''
        if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
            if ($null -ne $script:doorHeadFire) {
                $fo = [string]$script:doorHeadFire.outcome
                if ($fo -ceq 'NOT_SENT') {
                    $head = 'head PLC NOT SENT (' + [string]$script:doorHeadFire.why + ')'
                } elseif ($fo -ceq 'COALESCED') {
                    $head = 'head PLC SENT NOT CONFIRMED (the STOP_REQ write is queued for the link; the verdict is pending)'
                } else {
                    $head = 'head PLC SENT NOT CONFIRMED (the STOP_REQ write left this PC; the verdict is pending)'
                }
            } else {
                $head = 'head PLC NOT SENT (the head PLC stop leg is not wired yet, so nothing was sent to it)'
            }
        } elseif ([int]$script:doorHeadCount -eq 0) {
            $head = 'head board NOT SENT (no head frame was sent)'
        } elseif ([int]$script:doorHeadNotSent -gt 0) {
            $head = 'head board NOT SENT (' + [string][int]$script:doorHeadNotSent + ' of ' + [string][int]$script:doorHeadCount + ' frames did not leave this PC)'
        } else {
            $head = 'head board SENT NOT CONFIRMED'
        }
        $gantry = ''
        if ([int]$script:doorGantryCount -eq 0) {
            $gantry = 'gantry board NOT SENT (no gantry frame was sent)'
        } elseif ([int]$script:doorGantryNotSent -gt 0) {
            $gantry = 'gantry board NOT SENT (' + [string][int]$script:doorGantryNotSent + ' of ' + [string][int]$script:doorGantryCount + ' frames did not leave this PC)'
        } else {
            $gantry = 'gantry board SENT NOT CONFIRMED'
        }
        return ('legs: ' + $head + '; ' + $gantry + '; ZMC NOT SENT (the door cannot reach the ZMC; the server carries the stop out).')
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
        $script:doorHeadCount = 0
        $script:doorHeadNotSent = 0
        $script:doorGantryCount = 0
        $script:doorGantryNotSent = 0
        Invoke-SentinelDoor $source
        # The answer says how many of the frames left this PC: a frame whose send failed is not reported as sent.
        $total = [int]$script:doorFrameCount
        $notLeft = [int]$script:doorNotSentCount
        $answer = "STOP accepted by the second stop door: its $total frames left this PC, and the server carries the stop out."
        if ($notLeft -gt 0) { $answer = "STOP accepted by the second stop door: $notLeft of its $total frames did not leave this PC, and the server carries the stop out." }
        # The legs of this request's frames (step S4): the head and gantry boards as the door sent them, and the ZMC, which the door never reaches.
        $answer = $answer + "`n" + (Get-SentinelLegsText)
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

# What the last write of machine-state.json held (without last_saved, which changes at every sync) and
# when it was written, on Get-MonoMs's clock.
$script:stateSaved = @{ json = $null; mono = $null }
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
        # Step S11e (docs/HEAD-BACKEND.md section 4.5): the E-stop proxy, keyed on this event and before the safe state. No I/O; a guess about an event, not a reading of the E-stop.
        if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'y2_unlinked') } catch { } }
        Enter-SafeState "Y2 is no longer linked to Y1 (LINK_AXIS(2)=$link2)" "y2_unlinked"
    } elseif (-not (Test-EncoderLimits)) {
        # Test-EncoderLimits has already put the machine in the safe state.
    } else {
        foreach ($ax in 0, 1, 2) {
            $st = Zmc-Exec "?AXISSTATUS($ax)"
            if ($st -match '^\d+') {
                if (([int]$st -band $axisAlarmMask) -ne 0) {
                    # Step S11e: the E-stop proxy, as above.
                    if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'axis_alarm') } catch { } }
                    Enter-SafeState ("Axis $ax alarm (AXISSTATUS=${st}: " + (Get-AxisStatusText $st) + ")") "axis_alarm"
                    break
                }
            }
        }
    }
}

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
            # Step S11e (docs/HEAD-BACKEND.md section 4.5): the E-stop proxy, keyed on this event and before the safe state. No I/O; a guess about an event, not a reading of the E-stop.
            if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'zmc_lost') } catch { } }
            Enter-SafeState "ZMC connection lost - machine disarmed, datum cleared. No stop reached the ZMC: use the E-stop if the gantry is still moving." "zmc_lost"
            Write-Journal "zmc.connection_lost" "ZMC connection lost: the server entered the safe state (stop frames to both vendor boards, machine disarmed); nothing reached the ZMC or its drives." @{ armed_left = [bool]$machineState.armed; gantry_was_enabled = $journalWasEnabled; shown = [string]$machineState.last; safe_state = $true } "zmc"
        } elseif ($machineState.gantry_enabled) {
            # Step S11e: the same event with gantry.zmc_lost_stops false; the proxy fires whatever the flag says. No I/O.
            if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'zmc_lost') } catch { } }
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
            # Step S11e: the E-stop proxy, keyed on the event (the ZMC stopped answering), whatever the flag says and before the safe state. No I/O.
            if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'zmc_not_answering') } catch { } }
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
        $restartWatch = $machineState.datum_set -or ($machineState.armed -and $gantryCfg.zmc_lost_stops -ne $false)
        if ($restartWatch -and ((Zmc-Exec "?*task") -match 'Task:0 Running')) {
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
            # Step S11e: the E-stop proxy, keyed on the event (the ZMC program restarted), whatever the flag says and before the safe state. No I/O.
            if (([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent 'zmc_restarted') } catch { } }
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
# The air-run ledger is counted once here, so the first checklist answer during a wait is incremental (Read-SetupAirRuns) and not the whole
# file parsed inside the stop poll. Reads only; a file that cannot be read is answered as a problem when a page asks, as before.
try { [void](Read-SetupAirRuns) } catch { }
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
        # The head PLC link's step (docs/HEAD-BACKEND.md section 2.1, step S8): under plc-sim and plc-bench, one drain and the lease, and a
        # head-PLC cause found while armed enters the safe state. Under vendor-udp it does nothing.
        if ($null -ne ${function:Update-HeadPlcLink}) { try { Update-HeadPlcLink } catch { try { Write-JournalException $_ "tick" "" } catch {} } }
        # A lease point (server.main_gap, docs/HEAD-BACKEND.md section 7.2, step S1): one call notes the time since the previous lease point
        # (a stop poll or an earlier tick). A measurement only: it sends nothing, changes no answer, and a failure of it is swallowed here.
        # ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only stop known to
        # reach all three controllers; no EDM; no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is
        # undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
        if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } }
        # Plan step 9: each step in its own block, so that one that throws does not stop the others. None of
        # them waits; the ZMC calls inside Invoke-Supervision take milliseconds.
        # Plan step 10: a STOP the second stop door accepted is carried out here if the loop has not yet; the door's
        # refusals are written to the journal; and the door's status is copied for the next status answer.
        try { Invoke-SentinelStopOutside } catch { Write-TickFault $_ "sentinel_stop" }
        try { Write-StopSentinelRefusals } catch { Write-TickFault $_ "sentinel_refusals" }
        try { Set-StopDoorStatus } catch { Write-TickFault $_ "stop_door_status" }
        # Step S6 (docs/HEAD-BACKEND.md section 6.2): the head PLC's verdict of the latest stop, once it is final, moves that stop's head leg, and
        # the tick writes one more stop.legs row with the legs as they now stand. Under plc-sim and plc-bench only. It sends nothing and waits for
        # nothing. Not a safety function: ACKNOWLEDGED shows that the PLC latched the stop, not that an axis stopped. Step S8b: an ACKNOWLEDGED
        # verdict is answered once with STOPACK (Send-HeadPlcStopAck, in headplc.ps1). The sidecar's parent-death STOP_REQ is pending decision 16,
        # not decided here, and is not sent from this tick.
        $hbVerdict = [string]$script:headBackend
        if ($hbVerdict -ceq 'refused') { $hbVerdict = [string]$script:headBackendPre }
        if (($null -ne ${function:Update-HeadPlcStopVerdict}) -and (($hbVerdict -ceq 'plc-sim') -or ($hbVerdict -ceq 'plc-bench'))) {
            try {
                $changedLegs = Update-HeadPlcStopVerdict
                if ($null -ne $changedLegs) {
                    $verdictText = '(summary not made)'
                    try { $verdictText = Get-StopLegsSummary $changedLegs } catch { }
                    try { [Console]::Out.WriteLine("STOP legs: " + $verdictText) } catch { }
                    $legsData = @{ cause = [string]$script:lastStop.cause; legs = (Copy-JournalData $changedLegs); head_verdict = 'final' }
                    # Combined review fix (r1 item 31): a frame that did not leave this PC is listed in this row too, as the stop's own row lists it.
                    try { if (@($changedLegs.head.unsent).Count -gt 0) { $legsData.frames_not_sent = @($changedLegs.head.unsent) } } catch { }
                    Write-Journal "stop.legs" ("STOP legs: " + $verdictText) $legsData "machine"
                }
            } catch { Write-TickFault $_ "head_plc_verdict" }
        }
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
        # Head-backend step S1: the minute's server.main_gap row, last of all, so that its copy and sort of the buffer are never paid for inside
        # a stop poll and the step before it is not held back. In a block of its own, in this tick's own style: a broken writer is recorded
        # here (Write-TickFault, at most once a minute). Looked up on the function drive. A measurement only: it sends nothing to any controller
        # and stops nothing. ⚠ Not a safety function. The standing residuals: the E-stop is single-channel and needs a person, and it is the only
        # stop known to reach all three controllers; no EDM; no guard interlock; no controller or drive enforces a travel limit; racking (Y1
        # against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
        try { if ($null -ne ${function:Write-MainGapRow}) { Write-MainGapRow } } catch { Write-TickFault $_ "main_gap" }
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
# /api/status; every /api/run/ route; and the read-only reads - the job, the production statistics, the nozzle calibration, the feeders,
# the cycle data, the Z log and the machine. Every other /api route is refused with the code run_busy and does nothing. The test is by
# PATH and by nothing else, ignoring case as the routes' own comparisons do, so a request cannot reach a route by the way it spells it,
# and the verb does not matter: the page POSTs some of the read-only routes, which answer the same to either. A path that is under
# /api and on no list is refused: a route added later is refused during a run until someone decides it may run.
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
    $readOnly = @("/api/job/load", "/api/production/stats", "/api/calibration/get", "/api/feeders", "/api/cycle/data", "/api/head/z-log", "/api/machine", "/api/setup/status")
    if ($readOnly -contains $path) { return $null }
    return @{ text = "Busy: a run is in progress - pause or stop it first"; code = "run_busy" }
}

# The head PLC sidecar (step S7b, docs/HEAD-BACKEND.md section 2.2): started once, here, before the request loop and after the stop leg, under
# plc-sim and plc-bench only. A failed start is a loss for the supervisor, which starts it again on its backoff, and the server runs on either
# way. Not a safety function: the sidecar sends no beat and no write in this step.
if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
    try { Start-HeadLinkSidecar $false } catch { }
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
                # The head backend (docs/HEAD-BACKEND.md section 1.6, step S3b): one field, the backend name the resolver gave, which the header
                # chip shows. A failure reports refused, which fails closed. Not a safety function, and it changes no backend.
                $machineState.head_backend = @{ backend = [string]$script:headBackend }
                if ($null -ne ${function:Get-HeadBackendStatus}) {
                    try { $machineState.head_backend = Get-HeadBackendStatus } catch { $machineState.head_backend = @{ backend = 'refused' } }
                }
                # Step S13 (section 8.2, row 8): under a head-PLC backend the link_up head row's status is refreshed from the link the tick keeps. A
                # failure leaves the row as it was set. Reads memory only and sends nothing; a label, not a safety indication.
                if ([string]$script:headBackend -and ([string]$script:headBackend -cne 'vendor-udp')) {
                    if ($null -ne ${function:Get-HeadPlcLinkRow}) {
                        try { $machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs)) } catch { }
                    }
                }
                # Step S11d (section 4.3, a subset of section 8.1's head_plc block): what the Reset dialog reads under a head-PLC backend: the PLC's state and
                # BOOT_COUNT, the unconfirmed command, the latched fault, each nozzle's count and what the Reset will do with it, the parked pair, and whether the
                # assisted raise is offered. Memory only; nothing is sent. A failure leaves it null, which the dialog reads as "the PLC's state cannot be shown".
                # A report of what the PLC said, not a measurement of any lift, valve or nozzle, and not a safety indication. Absent under vendor-udp.
                if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                    $machineState.head_plc = $null
                    try {
                        if ($null -ne ${function:Get-HeadPlcStatusBlock}) { $machineState.head_plc = Get-HeadPlcStatusBlock }
                    } catch { $machineState.head_plc = $null }
                }
                # The last stop's legs (docs/HEAD-BACKEND.md section 6.4, step S4): null until a stop has been taken since the server started.
                # Read from the record of the last stop only; nothing is sent to any controller here.
                $machineState.stop_legs = $null
                try { if ($null -ne $script:lastStop) { $machineState.stop_legs = $script:lastStop.legs } } catch { $machineState.stop_legs = $null }
                Send-Json $machineState
                continue
            }

            # 2. API: Machine Info
            if ($urlPath -eq "/api/machine") {
                $info = @{
                    controller = "ZMotion ZMC (IP $ZmcIp)"
                    gantry_controller = "${GantryIp}:1000"
                    head_controller = "${HeadIp}:2000"
                    gantry_mode = "ZMC software follow: axis 2 CONNECT to axis 1 (ratio from machine-state.json; racking not detected)"
                    limits = $cal
                    nozzles = 12
                    feeders = 80
                }
                # Step S13 (docs/HEAD-BACKEND.md section 8.2, row 7; docs/SAFETY-RESIDUALS.md, step S13): head_backend tells the operator console which head
                # it is talking to. nozzles keeps its vendor value 12. Under vendor-udp the field names the vendor board, no nozzle is parked, and
                # nozzles_effective is min(nozzle_count, 12). Under any other backend (the house test: refused counts) it is the PLC's, capped at eight, with
                # nozzles 5 and 7 parked (decision 17, option A), and head_controller names the PLC. If headplc.ps1 is absent or throws, the PLC cap and no
                # address are given, never the vendor's. A convenience of the page: the server enforces what it enforced before, and a page that is wrong,
                # stale or bypassed enforces nothing. Reads memory and one file; sends nothing. The standing residuals hold (single-channel E-stop that needs
                # a person, no EDM, no guard interlock, no controller enforces a limit, racking undetected).
                $hbKind = [string]$script:headBackend
                if ($hbKind -eq '') { $hbKind = 'vendor-udp' }
                $info.head_backend = @{ kind = $hbKind; host = [string]$HeadIp; port = 2000; nozzles_effective = [Math]::Max(0, [Math]::Min(12, [int]$headCfg.nozzle_count)); parked = @() }
                if ($hbKind -cne 'vendor-udp') {
                    $info.head_backend = @{ kind = $hbKind; host = ''; port = 0; nozzles_effective = [Math]::Max(0, [Math]::Min(8, [int]$headCfg.nozzle_count)); parked = @(5, 7) }
                    $info.head_controller = 'head PLC (no address: head backend ' + $hbKind + ')'
                    if ($null -ne ${function:Get-HeadPlcMachineInfo}) {
                        try {
                            $plcInfo = Get-HeadPlcMachineInfo $hbFile ([int]$headCfg.nozzle_count)
                            $info.head_backend = @{ kind = $hbKind; host = [string]$plcInfo.host; port = [int]$plcInfo.port; nozzles_effective = [int]$plcInfo.nozzles_effective; parked = @($plcInfo.parked) }
                            $info.head_controller = [string]$plcInfo.controller
                        } catch { }
                    }
                    # Combined review fix (g1 item 27): the recorded reason for a refused backend, so the console can say why. English text from the resolver; empty otherwise.
                    if (($hbKind -ceq 'refused') -and ($info.head_backend -is [hashtable])) { $info.head_backend.why = [string]$script:headBackendWhy }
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
                # Step S11 (docs/HEAD-BACKEND.md section 4.2): the head PLC's refusal, if Invoke-Arm left one, is answered with its check, and
                # nothing is enabled. It is cleared first, as the Reset route clears it. Under vendor-udp it is never set, and nothing changes.
                $script:armRefusal = ''
                $script:armRefusalSent = $false
                $script:headPlcArmCall = $null
                Invoke-Arm
                if ([string]$script:armRefusal -cne '') {
                    # Step S11c: the refusal's own code (head_plc_unresolved_command, head_plc_restart_unacknowledged, ...), and head_plc_not_armed when it carries none.
                    $armRefCode = ([string]$script:armRefusal).Split(':')[0]
                    if (-not [regex]::IsMatch($armRefCode, '^[a-z][a-z0-9_]*$')) { $armRefCode = "head_plc_not_armed" }
                    # new-gates-02: the sequence failed after ARM was written. The PLC may be ARMED; the answer says so, not that nothing was armed.
                    if ([bool]$script:armRefusalSent) {
                        Send-Refusal (Get-HeadArmSentRefusalText ([string]$script:armRefusal) $false) $armRefCode
                        continue
                    }
                    # r1-29: the PLC already reads ARMED (an earlier press armed it and its gantry half failed): the text says that, not that nothing was armed.
                    if (Test-HeadArmRefusalAlready ([string]$script:armRefusal)) {
                        Send-Refusal ("Arm did not take. The head PLC already reports ARMED, so this press did not arm it again: " + [string]$script:armRefusal + ". Nothing was enabled.") $armRefCode
                        continue
                    }
                    Send-Refusal ("Nothing was armed. The head PLC was not armed: " + [string]$script:armRefusal + ". Nothing was enabled.") $armRefCode
                    continue
                }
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
                if ($why) {
                    # Plan step 22 (owner, 2026-10-23; the top button instead, 2026-10-24): a nozzle believed down beyond the allowance is raised to its
                    # believed top first (Invoke-RaiseNozzlesForMove). Its refusal is the answer; otherwise the allowance is checked again.
                    $raised = Invoke-RaiseNozzlesForMove
                    if ($null -ne $raised) { Send-Refusal $raised.text $raised.code; continue }
                    $why = Get-NozzleTravelProblem $mm
                    if ($why) { Send-Refusal $why; continue }
                }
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
                # Step S10b (section 5.1): under plc the jog's MOVE needs the token. A denial is answered before the profile write and the MOVE.
                if (Test-GantryTokenMode) {
                    $tkJog = Request-GantryToken
                    if ($null -ne $tkJog) { Send-Refusal ([string]$tkJog.text) ([string]$tkJog.code); continue }
                }
                if ($true) {
                    if ($axis -eq "x") {
                        $pulses = $cal.x_sign * [int][Math]::Round($mm * $cal.pulses_per_mm_x)
                        Set-GantryProfile 0
                        Zmc-Exec "MOVE($pulses)"
                        if (Test-ZmcRefusedByToken) { $tkJogRef = New-GantryTokenRefusal 'the jog MOVE was refused by the backstop'; Send-Refusal ([string]$tkJogRef.text) ([string]$tkJogRef.code); continue }
                    } elseif ($axis -eq "y") {
                        $pulses = [int][Math]::Round($mm * $cal.pulses_per_mm_y)
                        Set-GantryProfile 1
                        Zmc-Exec "MOVE($pulses)"
                        if (Test-ZmcRefusedByToken) { $tkJogRef = New-GantryTokenRefusal 'the jog MOVE was refused by the backstop'; Send-Refusal ([string]$tkJogRef.text) ([string]$tkJogRef.code); continue }
                    }
                    $machineState.last = "Moving $axis by $mm mm (target: X=$targetX mm, Y=$targetY mm)"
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
                # Plan step 22: the switch lets a nozzle believed down be raised to its believed top first (Invoke-RaiseNozzlesForMove).
                $refusal = Start-GantryMoveTo $reqX $reqY 0 $true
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
                    # Step S10b (section 5.1): under plc the X MOVE needs the token. A denial answers before the profile write and the MOVE.
                    if (Test-GantryTokenMode) {
                        $tkParkX = Request-GantryToken
                        if ($null -ne $tkParkX) { Send-Refusal ([string]$tkParkX.text) ([string]$tkParkX.code); continue }
                    }
                    Set-GantryProfile 0 200
                    Zmc-Exec ("MOVE(" + ($cal.x_sign * [int][Math]::Round($dx * $cal.pulses_per_mm_x)) + ")") | Out-Null
                    if (Test-ZmcRefusedByToken) { $tkParkXRef = New-GantryTokenRefusal 'the park X MOVE was refused by the backstop'; Send-Refusal ([string]$tkParkXRef.text) ([string]$tkParkXRef.code); continue }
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
                    # Step S10b (section 5.1): under plc the Y MOVE needs the token, as the X MOVE did (the token is still held unless released).
                    if (Test-GantryTokenMode) {
                        $tkParkY = Request-GantryToken
                        if ($null -ne $tkParkY) { Send-Refusal ([string]$tkParkY.text) ([string]$tkParkY.code); continue }
                    }
                    Set-GantryProfile 1 120
                    Zmc-Exec ("MOVE(" + [int][Math]::Round($dy * $cal.pulses_per_mm_y) + ")") | Out-Null
                    if (Test-ZmcRefusedByToken) { $tkParkYRef = New-GantryTokenRefusal 'the park Y MOVE was refused by the backstop'; Send-Refusal ([string]$tkParkYRef.text) ([string]$tkParkYRef.code); continue }
                    # STOP is served during this wait; its answer follows the 300 ms WDOG wait (see above).
                    $parkErr = Wait-GantryServingStop 30000 "parking" "park Y"
                    if ($parkErr) {
                        if ($script:idleWaitOutcome -eq "stopped") { Send-Json $machineState; continue }
                        Enter-SafeState "Park: Y did not arrive within 30 s" "move_timeout"; Send-Json $machineState; continue
                    }
                }
                # Step S10b (section 5.1): the park waited for its arrival, so the token is released once the gantry has settled (under plc only).
                if (Test-GantryTokenMode) { [void](Release-GantryTokenIfSettled) }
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
                    $v = Zmc-Exec "?IN($n)"
                    # The controller answers -1 for on and 0 for off; anything else means the
                    # input does not exist on this unit, and is reported as such rather than as off.
                    if ($v -match '^-?\d+$') { $vals["in_$n"] = [int]$v } else { $vals["in_$n"] = $null }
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

                # Raw levels only. An inversion left on by an interrupted homing cycle would make the
                # recorded polarity upside down.
                Zmc-Exec ("INVERT_IN(" + $want + ",OFF)") | Out-Null

                if ($phase -eq "released") {
                    $v = Zmc-Exec "?IN($want)"
                    $lvl = $homingCfg[$levelKey]
                    $reply.check_state = $(if ($v -match '^-?\d+$' -and $null -ne $lvl -and [int]$v -ne [int]$lvl) { "released" } else { "held" })
                    Send-Json $reply
                    continue
                }

                $now = @{}
                for ($n = 0; $n -le 23; $n++) {
                    $v = Zmc-Exec "?IN($n)"
                    if ($v -match '^-?\d+$') { $now["$n"] = [int]$v }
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
                    # Step S11 (docs/HEAD-BACKEND.md section 4.2): under the head PLC the arm can be refused, and then nothing was armed or
                    # enabled. The refusal is cleared first, so an earlier press's refusal is not reported again. The check comes before the
                    # drive-state sync, so a refused arm does not reach the ZMC. Under vendor-udp the refusal is never set, and nothing changes.
                    $script:armRefusal = ''
                    $script:armRefusalSent = $false
                    # Step S11c (section 4.3): the dialog's answers travel on this request and are handed to the arm sequence for this one call, which checks each
                    # against ST at the moment of use. Under vendor-udp they are ignored.
                    $script:headPlcArmCall = $null
                    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                        $script:headPlcArmCall = @{ source = 'reset'; restart_ack = [string]$request.QueryString["restart_ack"]; stale_ack = [string]$request.QueryString["stale_ack"]; fault_seen = [string]$request.QueryString["fault_seen"] }
                    }
                    Invoke-Arm
                    if ([string]$script:armRefusal -cne '') {
                        $armRefCode = ([string]$script:armRefusal).Split(':')[0]
                        # new-gates-02: the sequence failed after ARM was written. The PLC may be ARMED; the answer says so, not that nothing was armed.
                        if ([bool]$script:armRefusalSent) {
                            Send-Refusal (Get-HeadArmSentRefusalText ([string]$script:armRefusal) $true) $armRefCode
                            continue
                        }
                        # r1-29: the PLC already reads ARMED (an earlier press armed it and its gantry half failed): the text says that, not that it was not armed.
                        if (Test-HeadArmRefusalAlready ([string]$script:armRefusal)) {
                            Send-Refusal ("Reset stopped before anything moved: the head PLC already reports ARMED, so this press did not arm it again: " + [string]$script:armRefusal + ". Nothing was enabled.") $armRefCode
                            continue
                        }
                        Send-Refusal ("Reset stopped before anything moved: the head PLC was not armed: " + [string]$script:armRefusal + ". Nothing was enabled.") $armRefCode
                        continue
                    }
                    Sync-Hardware-State
                    if (-not $machineState.gantry_enabled) {
                        # Either the arm could not enable it, or the first check after it took it down.
                        $whyNot = $(if ($script:armGantryMsg -like "Gantry NOT*") { $script:armGantryMsg } else { $machineState.last })
                        Send-Refusal ("Reset armed the machine but the gantry is not live. " + $whyNot)
                        continue
                    }
                }
                # Step S11d (section 4.3): the dialog's declarations travel on this request, stamped with its number, and are handed to Invoke-HeadInitPlc for the one
                # head reset that follows in this request. `declared` is the nozzles the operator looked at and ticked (digits joined by : or ,), r8_look is the
                # parked nozzles 5 and 7 ticked at their top stop. An answer is used only at the moment of use, and only if the PLC count does not already decide
                # (a nozzle with a valid count is raised or left by the PLC count, and its tick is ignored). Under vendor-udp they are ignored.
                $script:headPlcInitCall = $null
                if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                    $script:headPlcInitCall = @{ req = $script:journalReq; source = 'reset'; declared = [string]$request.QueryString["declared"]; r8_look = [string]$request.QueryString["r8_look"] }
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
                # Step S11d (section 4.2, step 7): under the head PLC the sweep does not begin while the reset failed or a nozzle is still undeclared. A failed head reset
                # does not stop the sweep under vendor-udp (below), but a PLC reset that was refused raised nothing, and a nozzle nobody has declared at the top could
                # be anywhere. The answer names each nozzle and what clears it (look, tick, press Reset). Nothing has moved on the gantry. The datum stays cleared.
                # Not a safety function: a person's tick is the declaration (decision 15, option A), and the standing residuals of docs/SAFETY-RESIDUALS.md hold.
                if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                    $hiStop = @{ code = "head_plc_check_failed"; text = "Reset stopped before the gantry moved: the head PLC reset's result could not be read. Nothing moved on the gantry." }
                    try {
                        if ($null -ne ${function:Get-HeadPlcInitStop}) { $hiStop = Get-HeadPlcInitStop $hi "Reset stopped before the gantry moved: " }
                    } catch { }
                    if ($null -ne $hiStop) {
                        $machineState.homing_active = $false
                        Send-Refusal ([string]$hiStop.text) ([string]$hiStop.code)
                        continue
                    }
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
                    @{ name = "x"; axis = 0; input = [int]$homingCfg.x_datum_in; dir = (Get-HomeCtrlDir "x"); level = $homingCfg.x_home_active_level; maxMm = [Math]::Min($homingCfg.search_max_mm, $cal.x_total_stroke_mm + 20); ppm = $cal.pulses_per_mm_x },
                    @{ name = "y"; axis = 1; input = [int]$homingCfg.y1_datum_in; dir = (Get-HomeCtrlDir "y"); level = $homingCfg.y1_home_active_level; maxMm = [Math]::Min($homingCfg.search_max_mm, $cal.y_total_stroke_mm + 20); ppm = $cal.pulses_per_mm_y }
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
                # Step S10b (section 5.1): under plc the stop-position MOVEs need the token. A denial enters homing_failed with its text, before any wait.
                if (Test-GantryTokenMode) {
                    $tkStop = Request-GantryToken
                    if ($null -ne $tkStop) { $tkErr = [string]$tkStop.text; Enter-SafeState $tkErr "homing_failed"; $machineState.homing_active = $false; Send-Refusal ([string]$tkStop.text) ([string]$tkStop.code); continue }
                }
                Set-GantryProfile 0
                Zmc-Exec ("MOVE(" + ($cal.x_sign * [int][Math]::Round(($stopX - $xNow) * $cal.pulses_per_mm_x)) + ")") | Out-Null
                if (Test-ZmcRefusedByToken) { $tkStopRef = New-GantryTokenRefusal 'the stop-position MOVE was refused by the backstop'; $tkErr = [string]$tkStopRef.text; Enter-SafeState $tkErr "homing_failed"; $machineState.homing_active = $false; Send-Refusal ([string]$tkStopRef.text) ([string]$tkStopRef.code); continue }
                Set-GantryProfile 1
                Zmc-Exec ("MOVE(" + [int][Math]::Round(($stopY - $yNow) * $cal.pulses_per_mm_y) + ")") | Out-Null
                if (Test-ZmcRefusedByToken) { $tkStopRefY = New-GantryTokenRefusal 'the stop-position MOVE was refused by the backstop'; $tkErr = [string]$tkStopRefY.text; Enter-SafeState $tkErr "homing_failed"; $machineState.homing_active = $false; Send-Refusal ([string]$tkStopRefY.text) ([string]$tkStopRefY.code); continue }
                $err = Wait-IdleServingStop 30000 "the move to the stop position"
                if ($err) { Enter-SafeState $err "homing_failed"; $machineState.homing_active = $false; Send-Refusal $err; continue }
                # Step S10b (section 5.1): the stop position waited for its arrival, so the token is released once the gantry has settled (under plc only).
                if (Test-GantryTokenMode) { [void](Release-GantryTokenIfSettled) }

                $machineState.homing_active = $false
                Sync-Hardware-State
                $machineState.home_past_mm = @{ x = $hx.past_mm; y = $hy.past_mm }
                $machineState.home_seconds = [Math]::Round($resetWatch.ElapsedMilliseconds / 1000.0, 1)
                $machineState.home_ms_per_read = $hg.ms_per_read
                $machineState.last = ("Homed on the sensors and stopped at X " + [Math]::Round($stopX, 2) + ", Y " + [Math]::Round($stopY, 2) + " mm (home corner X " + [Math]::Round($homeX, 2) + ", Y " + [Math]::Round($homeY, 2) + ") in " + $machineState.home_seconds + " s. Past the sensor before stopping: X " + $hx.past_mm + " mm, Y " + $hy.past_mm + " mm; " + $hg.ms_per_read + " ms per sensor read during the search. The gantry is homed, NOT squared - Y1 and Y2 moved together and nothing compared them." + $(if ($machineState.home_head_problem) { " ⚠ " + $machineState.home_head_problem } else { Get-HomingNozzleClause }))
                Write-Journal "homing.done" $machineState.last @{ seconds = $machineState.home_seconds; past_x_mm = $hx.past_mm; past_y_mm = $hy.past_mm; ms_per_read = $hg.ms_per_read; head_problem = [string]$machineState.home_head_problem; stop_x = $stopX; stop_y = $stopY; nozzle_basis = (Get-HomingNozzleBasis) } "gantry"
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
                if ($why) { Send-Refusal $why (Get-NozzleZRefusalCode); continue }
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
                if ($why) { Send-Refusal $why (Get-NozzleZRefusalCode); continue }
                $zmm = [Math]::Round([int]$machineState.z_heights["z_$noz"] / $headCfg.z_pulses_per_mm, 2)
                $machineState.last = "Head Z: nozzle $noz moved $steps steps -> " + $(if ($machineState.z_homed) { "$zmm mm below home" } else { "position unknown (not homed)" })
                Send-Json $machineState
                continue
            }

            # The operator has raised every nozzle to its top stop and says so: Z = 0 from here,
            # for every nozzle, including one the last head reset did not see reach its sensor.
            if ($urlPath -eq "/api/head/z-zero-here") {
                # Step S11 (docs/HEAD-BACKEND.md section 4.7; pending decision 20: the recommended option, not decided): under the head PLC the
                # route is refused before it sets any belief, because the Reset dialog is the one place that sets the PLC count.
                # Under vendor-udp the helper is not called at all. Under the head PLC a helper that is missing or throws refuses the route
                # (head_plc_check_failed), so nothing is set when the check could not run.
                $dzRefusal = $null
                if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
                    try { $dzRefusal = Get-HeadPlcDatumRouteRefusal $urlPath } catch { $dzRefusal = @{ code = 'head_plc_check_failed'; why = 'The head PLC check for this route could not run, so nothing was changed.' } }
                }
                if ($null -ne $dzRefusal) { Send-Refusal $dzRefusal.why $dzRefusal.code; continue }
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
                # Step S11 (docs/HEAD-BACKEND.md section 4.7): under the head PLC the route is refused, because it waits for the vendor head
                # board's z reports on UDP 6666, which a head PLC does not send. Nothing is moved.
                $dtRefusal = $null
                if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
                    try { $dtRefusal = Get-HeadPlcDatumRouteRefusal $urlPath } catch { $dtRefusal = @{ code = 'head_plc_check_failed'; why = 'The head PLC check for this route could not run, so nothing was moved.' } }
                }
                if ($null -ne $dtRefusal) { Send-Refusal $dtRefusal.why $dtRefusal.code; continue }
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
            # The startup checklist (setup stages, step 1): a read of memory and files, changes nothing, served during a run (the busy
            # allowlist) and during a wait (Test-StopRequested). Get-SetupStatus states what it cannot sense as not_sensed.
            if ($urlPath -eq "/api/setup/status" -and $method -eq "GET") { Send-Json (Get-SetupStatusAnswer); continue }
            if ($urlPath -eq "/api/cycle/data" -and $method -eq "GET") { Send-Json (Get-CycleView); continue }

            if ($urlPath -eq "/api/feeder/teach" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederTeach ([string]$request.QueryString["id"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/depth" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederDepth ([string]$request.QueryString["id"]) ([string]$request.QueryString["nozzle"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/set" -and $method -eq "POST") {
                $cr = Invoke-FeederSet ([string]$request.QueryString["id"]) (Get-CycleQueryValues $request.QueryString)
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/pitch" -and $method -eq "POST") {
                $cr = Invoke-FeederPitchRecord ([string]$request.QueryString["id"]) ([string]$request.QueryString["strokes"]) ([string]$request.QueryString["pitch"]) ([string]$request.QueryString["measured"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            # Plan step 5, the ruler window check: a typed reading recorded on the feeder. POST only; the route moves nothing and sends nothing.
            if ($urlPath -eq "/api/feeder/window" -and $method -eq "POST") {
                $cr = Invoke-FeederWindowRecord ([string]$request.QueryString["id"]) ([string]$request.QueryString["nozzle"]) ([string]$request.QueryString["dx"]) ([string]$request.QueryString["dy"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-CycleAnswer $cr.message)
                continue
            }
            # Plan step 5, the hand readings of the air and vacuum gauges: typed by the operator, stored as typed, never judged and never a sensed value.
            # POST only; the answer carries the two readings, so the page draws them without a second read.
            if ($urlPath -eq "/api/gauges/record" -and $method -eq "POST") {
                $cr = Invoke-GaugeRecord ([string]$request.QueryString["kind"]) ([string]$request.QueryString["value"]) ([string]$request.QueryString["unit"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json ([ordered]@{ success = $true; message = $cr.message; gauges = (Get-GaugesView) })
                continue
            }
            # Plan step 3, the test placement report. GET: the stored points against the saved job (a read; not on the busy gate's list, so
            # refused while a run runs). POST: the operator's points, one line a part, in the body, with the limits in the query (xy, rot).
            if ($urlPath -eq "/api/test-placement/report" -and $method -eq "GET") {
                Send-Json (Get-TestPlacementView "")
                continue
            }
            if ($urlPath -eq "/api/test-placement/measure" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $body = $reader.ReadToEnd()
                $cr = Invoke-TestPlacementMeasure $body ([string]$request.QueryString["xy"]) ([string]$request.QueryString["rot"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Send-Json (Get-TestPlacementView $cr.message)
                continue
            }
            if ($urlPath -eq "/api/feeder/visit" -and $method -eq "POST") {
                Sync-Hardware-State
                $cr = Invoke-FeederVisit ([string]$request.QueryString["id"])
                if (-not $cr.ok) { Send-Refusal $cr.text $cr.code; continue }
                Sync-Hardware-State
                Send-Json (Get-CycleAnswer $cr.message)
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
                # Step S11d (section 4.3): this route carries no tick. Any answers stamped for another request are not used (the stamp is the request number), and
                # none is stamped here, so under the head PLC this is "nothing ticked, nothing confirmed": the nozzles with a valid count are raised, and the rest are
                # undeclared. Under vendor-udp the line changes nothing.
                $script:headPlcInitCall = $null
                $hi = Invoke-HeadInit 30
                Write-JournalHeadReset $hi "api/head/z-home"
                # UDP 6666 not heard: the head reset refused before any frame. The page's code for this button is
                # head_reset_unbound, whose Persian names the head reset's own button, not Reset's (review of step 8).
                if ($hi.code -eq "board_reports_unbound") { Send-Refusal ([string]$hi.msg) "head_reset_unbound"; continue }
                if (-not $hi.ok) { Send-Refusal $hi.msg ([string]$hi.code); continue }
                # Step S11d: a head PLC reset that left a nozzle undeclared answers with nozzle_not_declared, as the homing route does (the nozzles it did raise stay raised).
                if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                    $hiStopZ = @{ code = "head_plc_check_failed"; text = "Head reset stopped: the head PLC reset's result could not be read. Nothing moved on the gantry." }
                    try {
                        if ($null -ne ${function:Get-HeadPlcInitStop}) { $hiStopZ = Get-HeadPlcInitStop $hi "Head reset stopped: " }
                    } catch { }
                    if ($null -ne $hiStopZ) { Send-Refusal ([string]$hiStopZ.text) ([string]$hiStopZ.code); continue }
                }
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
                if ($type -eq "blow" -and [string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $noBlow = New-HeadPlcBlowRouteRefusal; Send-Refusal $noBlow.text $noBlow.code; continue }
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
                if ($act -eq "blow_off" -and [string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $noBlow = New-HeadPlcBlowRouteRefusal; Send-Refusal $noBlow.text $noBlow.code; continue }
                if ($act -eq "blow_off") { Send-Refusal "Blow valve on/off is not offered (polarity unproven) - use Purge"; continue }
                if ($act -eq "vacuum_on") {
                    $r = Get-HeadOutputGate
                    if ($null -ne $r) { Send-Refusal $r.text $r.code; continue }
                }
                if (($act -eq "vacuum_on" -or $act -eq "vacuum_off") -and [string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
                    # Step S9 (section 3.3, site 5a): under a PLC backend, one VALVE_SET over the effective nozzles (at most eight).
                    $on = ($act -eq "vacuum_on")
                    # Report items r1-53 and r1-54: the submit, its refusal's code and the count of the opens are in Set-AllVacuumValvesPlc.
                    $allRes = Set-AllVacuumValvesPlc $on
                    if ($null -ne $allRes.refusal) { Send-Refusal $allRes.refusal.text $allRes.refusal.code; continue }
                    $allNozzles = [int]$allRes.nozzles
                    $machineState.last = "All " + [string]$allNozzles + " Vacuum Valves " + $(if ($on) { "OPEN" } else { "CLOSED" }) + " (one VALVE_SET)"
                    Send-Json $machineState
                    continue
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
            # The operator's Reconnect of the head PLC sidecar (step S7b, docs/HEAD-BACKEND.md section 2.6, POST /api/head-plc/reconnect). Refused with
            # head_plc_reconnect_busy while a run is active or paused, or the machine is armed (Get-HeadPlcReconnectRefusal). A running run is refused
            # earlier, by the busy allowlist (run_busy), since this route is on no allowlist. Under any other backend it is refused and does nothing.
            # Otherwise the sidecar is stopped with BYE and the bounded kill, the supervisor's history is cleared, and the sidecar is started again.
            # Not a safety function: the sidecar sends no beat and no write in this step. Residuals, unchanged: the E-stop is single-channel and
            # needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking
            # (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
            if ($urlPath -eq "/api/head-plc/reconnect") {
                if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
                    try {
                        $rr = Get-HeadPlcReconnectRefusal ([bool](Test-RunActive)) ([bool]$machineState.armed)
                        if ($null -ne $rr) { Send-Refusal $rr.text $rr.code; continue }
                        $hlStatus = [string](Invoke-HeadLinkReconnect)
                        Send-Json @{ ok = ($hlStatus -ceq 'up'); status = $hlStatus; backend = [string]$script:headBackend }
                    } catch {
                        Send-Refusal 'Reconnect failed: the head PLC sidecar could not be started (see the journal).' 'head_plc_reconnect_failed'
                    }
                    continue
                }
                Send-Refusal 'head_backend_refused: the head PLC is not wired under this backend, so there is no sidecar to reconnect.' 'head_backend_refused'
                continue
            }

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
                # Step S10b (section 5.1): under plc the vendor's parameter frames need the token, and are refused while the ZMC is connected, because it owns X and Y.
                if (Test-GantryTokenMode) {
                    if ([bool]$controllerConnected) { Send-Refusal "Gantry board init refused: the ZMC is connected and owns X and Y, so a parameter frame to the gantry board could command an axis it also commands. Nothing was sent." "gantry_board_zmc_owns_axes"; continue }
                    $tkInit = Request-GantryToken
                    if ($null -ne $tkInit) { Send-Refusal ([string]$tkInit.text) ([string]$tkInit.code); continue }
                }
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

            # API: Save / load the placement job (components, feeder / nozzle assignment, board origin)
            if ($urlPath -eq "/api/job/save" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $jsonBody = $reader.ReadToEnd()
                try { $jobParsed = $jsonBody | ConvertFrom-Json } catch { Send-Refusal "Job is not valid JSON"; continue }
                if (Test-Path $jobFile) { Copy-Item $jobFile ($jobFile + ".bak") -Force }
                [System.IO.File]::WriteAllText($jobFile, $jsonBody, (New-Object System.Text.UTF8Encoding($false)))
                Write-JournalJobSaved $jsonBody $jobParsed
                Send-Json @{ success = $true }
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

            if ($urlPath -eq "/api/job/load") {
                $response.ContentType = "application/json; charset=utf-8"
                $bytes = if (Test-Path $jobFile) { [System.IO.File]::ReadAllBytes($jobFile) } else { [System.Text.Encoding]::UTF8.GetBytes("{}") }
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
                if ($rd.problem) { Send-Refusal $rd.problem; continue }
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

            # 22b. API: Re-seed uncalibrated nozzle offsets from the factory head table.
            # Changes NOTHING on a nozzle the operator has measured: a measured offset is the
            # authority and the factory file is only its seed. Moves nothing, energises nothing.
            if ($urlPath -eq "/api/calibration/seed-from-factory" -and $method -eq "POST") {
                # Read and written through the same helpers as every other writer of the file: the
                # factory seeds are relative to nozzle 1, so they go into a nozzle_1-frame file only.
                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem; continue }
                $data = $rd.data
                if (-not $data) { Send-Refusal "No calibration file yet - open the calibration tab once so it is created"; continue }
                [void](Convert-CalibToNozzle1Frame $data)

                $seeded = @()
                $kept = @()
                for ($i = 1; $i -le $headCfg.nozzle_count; $i++) {
                    $nKey = "$i"
                    $n = $data.nozzles.$nKey
                    if (-not $n) { continue }
                    $src = [string]$n.offset_source
                    if ($n.calibrated -eq $true -or $src.StartsWith("imprint") -or $src.StartsWith("bottom camera")) {
                        $kept += $i
                        continue
                    }
                    if (-not $factoryNozzleOffsetsX.ContainsKey($i)) { continue }
                    # Add-Member: an entry saved without one of these fields would throw on assignment.
                    Add-Member -InputObject $n -NotePropertyName offset_x_mm -NotePropertyValue ([Math]::Round([double]$factoryNozzleOffsetsX[$i], 3)) -Force
                    Add-Member -InputObject $n -NotePropertyName offset_y_mm -NotePropertyValue ([Math]::Round([double]$factoryNozzleOffsetsY[$i], 3)) -Force
                    Add-Member -InputObject $n -NotePropertyName offset_source -NotePropertyValue (Get-FactoryOffsetSource $i) -Force
                    Add-Member -InputObject $n -NotePropertyName calibrated -NotePropertyValue $false -Force
                    $seeded += $i
                }
                Add-Member -InputObject $data -NotePropertyName last_updated -NotePropertyValue ((Get-Date).ToString("o")) -Force
                $why = Write-CalibFile $data
                if ($why) { Send-Refusal ("Calibration not saved: " + $why); continue }
                $machineState.last = "Nozzle offsets seeded from the factory file for " + $seeded.Count + " nozzle(s); " + $kept.Count + " measured nozzle(s) left untouched"
                Send-Json @{ success = $true; seeded = $seeded; kept_measured = $kept; message = $machineState.last }
                continue
            }

            # 23. API: Save Calibration Data
            # The page sends the whole file. Until 2026-10-18 it was written verbatim, so a body cut
            # short emptied the file. Now it must be a calibration (JSON with nozzles, in a frame this
            # server knows) before anything is written, and the old file is kept as .bak.
            # In the nozzle_1 frame nozzle 1's offset is 0 by definition: an imprint written there
            # (the old wizard's step 1) would shift every other nozzle by it, so it is refused.
            # This route writes the nozzle offsets the machine moves to, so the standing residuals hold for it as for apply-offsets (23b):
            # the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2
            # racking is undetected; no controller or drive enforces a travel limit; no vendor board acknowledges anything; the effect
            # of 106r on a Z lift is unproven; and the R-axis angle is commanded, not measured (register item 6, UnverifiedRotationFeedback).
            if ($urlPath -eq "/api/calibration/save" -and $method -eq "POST") {
                $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
                $jsonBody = $reader.ReadToEnd()
                $data = $null
                try { $data = $jsonBody | ConvertFrom-Json } catch { $data = $null }
                $frame = Get-CalibFrame $data
                if (-not $data -or -not $data.nozzles -or (@("nozzle_1", "top_camera_legacy") -notcontains $frame)) { Send-Refusal "Calibration not saved: not valid calibration JSON"; continue }
                if ($frame -eq "nozzle_1" -and $data.nozzles."1") {
                    $n1 = $data.nozzles."1"
                    $bad = $false
                    foreach ($v in @($n1.offset_x_mm, $n1.offset_y_mm)) {
                        if ($null -ne $v -and -not (Test-FiniteNumber $v 0)) { $bad = $true }
                    }
                    if ($bad) { Send-Refusal "Calibration not saved: nozzle 1 offset must be 0 - the imprint goes to top_link"; continue }
                }
                # The zero-theta phase (production-cycle plan step 4) is runout_phase_deg, from the four-point runout test; wobble_phase_deg is the
                # B3 axis session's angle, another quantity, which the page carries back unchanged. Where a nozzle has either, it must be a finite
                # number within 360. A null or an absent value passes this check and is written as sent: the body is saved whole, so a null
                # clears the stored phase, and an absent field leaves the file without one. The phases are recorded only; nothing applies them
                # to a rotation. The standing residuals of this route are named above it.
                $phaseBad = ""
                foreach ($pp in @($data.nozzles.PSObject.Properties)) {
                    $pv = $pp.Value
                    if ($null -eq $pv) { continue }
                    foreach ($phaseKey in "runout_phase_deg", "wobble_phase_deg") {
                        $phaseVal = $pv.PSObject.Properties[$phaseKey]
                        if ($null -eq $phaseVal -or $null -eq $phaseVal.Value) { continue }
                        if (-not (Test-FiniteNumber $phaseVal.Value 360)) { $phaseBad = "nozzle " + $pp.Name + " " + $phaseKey + " must be within 360"; break }
                    }
                    if ($phaseBad) { break }
                }
                if ($phaseBad) { Send-Refusal ("Calibration not saved: " + $phaseBad); continue }
                # A body still in the old frame (a page that read the file before it was converted)
                # is converted the same way before it is written.
                [void](Convert-CalibToNozzle1Frame $data)
                $why = Write-CalibFile $data
                if ($why) { Send-Refusal ("Calibration not saved: " + $why); continue }
                $machineState.last = "Nozzle calibration saved to disk"
                $res = @{ success = $true; message = "Calibration saved successfully" }
                Send-Json $res
                continue
            }

            # 23b. API: Apply measured offsets to nozzle-calibration.json (POST, JSON body):
            #   {record_id, offset_frame:"nozzle_1", datum_id,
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
                if ($rd.problem) { Send-Refusal ("Offsets not applied: " + $rd.problem); continue }
                if (-not $rd.exists) { Send-Refusal "Offsets not applied: there is no nozzle-calibration.json yet - open the calibration tab once so it is created"; continue }
                $data = $rd.data
                [void](Convert-CalibToNozzle1Frame $data)
                $now = (Get-Date).ToUniversalTime()
                $stamp = $now.ToString("yyyy-MM-dd'T'HH:mm", [Globalization.CultureInfo]::InvariantCulture)
                $rid = $null
                if (([string]$body.record_id).Trim()) { $rid = ([string]$body.record_id).Trim() }
                $did = $null
                if ($body.datum_id) { $did = [string]$body.datum_id }
                $applied = @()
                foreach ($it in $items) {
                    $nn = $it[0]
                    $v = $it[1]
                    $e = $data.nozzles."$nn"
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
                    $applied += $nn
                }
                if ($null -ne $bcc) {
                    Add-Member -InputObject $data -NotePropertyName bottom_camera_center -NotePropertyValue ([ordered]@{
                        x_mm = [double]$bcc.x_mm; y_mm = [double]$bcc.y_mm; set_by_operator = $true; frame = "nozzle_1"; datum_id = $did; source = $rid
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
                $machineState.last = "Offsets applied to nozzle-calibration.json: " + ($parts -join ", ") + $(if ($rid) { " (record " + $rid + ")" } else { "" })
                Send-Json @{ success = $true; nozzles = $applied; bottom_camera_center = ($null -ne $bcc); top_link = ($null -ne $tl); record_id = $rid; message = $machineState.last }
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
                if ($rd.problem) { Send-Refusal $rd.problem; continue }
                $cdata = $rd.data
                $cam = $null
                if ($cdata) { $cam = $cdata.bottom_camera_center }
                if (-not $cam -or $cam.set_by_operator -ne $true -or -not ((Test-FiniteNumber $cam.x_mm 1000) -and (Test-FiniteNumber $cam.y_mm 1000))) { Send-Refusal "Bottom camera centre not set by the operator yet - jog nozzle 1 over the camera and press 'set camera centre'"; continue }
                $nz = $cdata.nozzles."$noz"
                if (-not $nz -or -not ((Test-FiniteNumber $nz.offset_x_mm 1000) -and (Test-FiniteNumber $nz.offset_y_mm 1000))) { Send-Refusal "Nozzle $noz has no offset in nozzle-calibration.json"; continue }
                $zSteps = [int]$nz.focus_z_steps
                $nozCalibrated = ($nz.calibrated -eq $true)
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

                    # Step S10b (section 5.1): under plc the moves need the token. A denial is answered before the light, the wait and the nozzle.
                    if ((Test-GantryTokenMode) -and (([Math]::Abs($deltaX) -gt 0.005) -or ([Math]::Abs($deltaY) -gt 0.005))) {
                        $tkBc = Request-GantryToken
                        if ($null -ne $tkBc) { Send-Refusal ([string]$tkBc.text) ([string]$tkBc.code); continue }
                    }
                    if ([Math]::Abs($deltaX) -gt 0.005) {
                        $pulsesX = $cal.x_sign * [int][Math]::Round($deltaX * $cal.pulses_per_mm_x)
                        Set-GantryProfile 0 300
                        Zmc-Exec "MOVE($pulsesX)"
                        if (Test-ZmcRefusedByToken) { $tkBcRef = New-GantryTokenRefusal 'the bottom-camera MOVE was refused by the backstop'; Send-Refusal ([string]$tkBcRef.text) ([string]$tkBcRef.code); continue }
                    }
                    if ([Math]::Abs($deltaY) -gt 0.005) {
                        $pulsesY = [int][Math]::Round($deltaY * $cal.pulses_per_mm_y)
                        Set-GantryProfile 1 160
                        Zmc-Exec "MOVE($pulsesY)"
                        if (Test-ZmcRefusedByToken) { $tkBcRefY = New-GantryTokenRefusal 'the bottom-camera MOVE was refused by the backstop'; Send-Refusal ([string]$tkBcRefY.text) ([string]$tkBcRefY.code); continue }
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
                    # Step S10b (section 5.1): the arrival wait is over, so the token is released once settled, before the Z down (under plc only).
                    if (Test-GantryTokenMode) { [void](Release-GantryTokenIfSettled) }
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
                Send-Json $machineState
                continue
            }

            # 25. API: Set Bottom Camera Center Reference
            # The gantry position with NOZZLE 1 centred over the bottom camera: already the nozzle_1
            # frame's bottom_camera_center, so the meaning is unchanged. What changed 2026-10-18:
            # it refuses when there is no file, or one it cannot read, instead of writing a file
            # holding nothing but the centre over it; and it assigns through Add-Member, because
            # assigning a property a parsed file does not have throws.
            if ($urlPath -eq "/api/calibration/set-cam-center") {
                $curX = [double]$machineState.x
                $curY = [double]$machineState.y

                if (-not $machineState.datum_set) { Send-Refusal "No datum set in this session"; continue }
                $rd = Read-CalibFile
                if ($rd.problem) { Send-Refusal $rd.problem; continue }
                $cdata = $rd.data
                if (-not $cdata) { Send-Refusal "No calibration file yet - open the calibration tab once so it is created"; continue }
                [void](Convert-CalibToNozzle1Frame $cdata)
                Add-Member -InputObject $cdata -NotePropertyName bottom_camera_center -NotePropertyValue ([ordered]@{
                    x_mm = $curX; y_mm = $curY; set_by_operator = $true; frame = "nozzle_1"; datum_id = $machineState.datum_id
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

    # Step S11d (docs/HEAD-BACKEND.md section 4.2, step 10): the Reset window that a Reset route's arm leaves open for the init sequence is closed by that
    # sequence. This is the backstop for a request that left before the sequence ran (a refusal between the arm and the head reset): the window is closed after the
    # batch if it is still open, and the Reset route's answers are dropped. The sidecar's 60 s cap is behind it. Under plc-sim and plc-bench only; nothing is
    # sent but the lease line. Not a safety function; the standing residuals of docs/SAFETY-RESIDUALS.md hold.
    if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
        $script:headPlcInitCall = $null
        try {
            if ($null -ne ${function:Close-HeadPlcResetWindowIfOpen}) { [void](Close-HeadPlcResetWindowIfOpen) }
        } catch { }
    }
    # The tick: after every request taken in this pass. A failure in it is recorded, and the loop goes on.
    # Its records carry route 'tick' and request number 0 (Invoke-MachineTick sets them).
    try {
        Invoke-MachineTick
    } catch {
        $tickError = $_
        Write-JournalOutsideRequest "tick" { Write-JournalException $tickError "" "" }
    }
    # The head PLC link (step S7b, docs/HEAD-BACKEND.md section 7.1): once per pass, after the tick, so a request that waits sends no lease
    # (section 7.3). It sends the lease when one is due, checks the sidecar, and runs the supervisor. Under plc-sim and plc-bench only, and it
    # never throws. Not a safety function: the lease is a host-side rule that the PLC does not see (see the section above Connect-HeadLinkSocket).
    Invoke-HeadLinkPass
}
# With what Test-JournalRate still held back, so no ZMC execute error or cross-origin request
# goes uncounted.
Write-Journal "server.stop" "The server's request loop ended." @{ suppressed = (Get-JournalSuppressed) }
# The head PLC sidecar (step S7b, docs/HEAD-BACKEND.md section 7.3): BYE, a wait of at most HeadLinkByeMs for its exit, then the kill. Under
# plc-sim and plc-bench only. The stop leg's keeper is not disposed here: that is open in step S7b (section 7.3, step 3).
if (([string]$script:headBackend -ceq 'plc-sim') -or ([string]$script:headBackend -ceq 'plc-bench')) {
    try { [void](Stop-HeadLinkSidecar ([int]$script:HeadLinkByeMs)) } catch { }
}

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