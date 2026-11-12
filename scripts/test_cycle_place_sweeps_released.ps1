# Offline test of the STOP RECOVERY of a PRODUCTION run when the RESET LETS THE HELD PARTS GO (production-cycle plan step 21, 2026-10-22): a STOP
# after every op after which a part is held, then the vendor's reset with head_reset_keeps_held = false (the default: the head reset sends 00<n>q
# to every nozzle), and the run taken up again, on the machine simulator. The companion of scripts/test_cycle_place_sweeps.ps1 (recovery A, a
# stop after every op): the same dry run, the same stops, the same truth after the recovery (scripts/lib/place_sweep.ps1).
#
#   (1)  a dry run: the ops of one board of two parts (feeder 3's, on nozzles 1 and 2; nozzle 2's turned by R) and the stop points after which a
#        part is held;
#   (2B) at EVERY such stop point (no sampling: a stop that a coarse sample skips is a stop nobody has looked at) the operator takes every part
#        off its nozzle by hand and presses 'the nozzles are empty' (the run records the parts as removed, a part whose vacuum-off was in flight
#        excepted), the reset closes every vacuum, the recovery picks again: 2 of 2, one part on each pad, nothing lost;
#   (2C) at the same stop points nobody touches the nozzles, the reset closes every vacuum and the part falls where the head stands (the default,
#        which the page warns about before it lets Reset go). A part let go with the carriage at or near the place point is counted placed and
#        UNVERIFIED and never picked again (it may lie on the pad, SEATED when the nozzle was down, DROPPED on or beside it when the nozzle was still
#        up); a part let go on the way (the carriage cannot have been there yet) is counted lost and picked again. Whichever it is, NO PAD EVER HOLDS
#        TWO PARTS, and the books agree with the model (place_sweep.ps1 states the oracle);
#   (3)  how many of those stops left a nozzle physically down and how many left a part on a nozzle is PRINTED, not asserted: it is the residual.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the executor,
# the stop core and the recovery do what they are written to do against that model; it measures nothing about the real machine: a part is a
# record in the model, nothing on the machine senses a vacuum, a part or its angle, and 'placed' means the vacuum was told to close at the place
# depth. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and the
# effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. The model's legs are short
# (about 190 ms at the fastest motion level), so a stop during a move to the place point is within the recovery's margin of the arrival and is
# counted unverified; the leg that is long enough for the recovery to count the part lost is in scripts/test_cycle_place_stops.ps1. The first
# real run happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_place_sweeps_released.ps1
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
function Check-Clean($problems, [string]$what) {
    $list = @($problems | Where-Object { $null -ne $_ -and [string]$_ -ne "" })
    if ($list.Count -eq 0) { Check $true $what } else { Check $false ($what + " - " + ($list -join " | ")) }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cycleplacerel-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
. (Join-Path $PSScriptRoot 'lib/place_sweep.ps1')

# =====================================================================================================================
# (1) The dry run
# =====================================================================================================================
Initialize-PlaceSweep
$N = $script:N; $heldKs = $script:heldKs; $lateFrom = $script:lateFrom

# =====================================================================================================================
# (2) A STOP after every op after which a part is held, and the recoveries B and C
# =====================================================================================================================
$rel = 0
foreach ($k in @($heldKs)) {
    if ($k -ge $lateFrom) { continue }
    $script:sweepK = $k
    $arm = {
        if ($script:sweepK -eq 0) { Invoke-SimDoorStop 'sweep' | Out-Null; $script:sweepFired = $true }
        else { $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' | Out-Null } } }
    }
    foreach ($v in @('B', 'C')) {
        $script:sweepFired = $false
        $res = Invoke-Recovery $v $arm @{} $true $k
        if (-not $script:sweepFired -and -not $res.late) { [void]$res.problems.Add("the door never fired") }
        $rel++
        Test-Scenario ("(2" + $v + ") STOP by the second door " + (Get-OpText $k) + ", " + $(if ($v -ceq 'B') { "the operator takes the parts off and presses 'nozzles empty'" } else { "nobody touches the nozzles and the reset lets the parts go" }) + ", the run is resumed: 2 of 2, no pad holds two parts, the books agree with the model") $res
    }
}
Check ($rel -eq 2 * @($heldKs | Where-Object { $_ -lt $lateFrom }).Count -and $rel -ge 40) ("(2) every stop point after which a part is held was taken, in both recoveries: " + $rel + " scenarios for " + @($heldKs | Where-Object { $_ -lt $lateFrom }).Count + " stop points")

# =====================================================================================================================
# (3) What the stops left behind (printed, not asserted: the residual)
# =====================================================================================================================
Check ($script:sumStops -ge 40) ("(3) the sweep ran " + $script:sumStops + " stop-and-recover scenarios (" + $script:sumRecovered + " recovered, " + $script:sumLate + " stops that came after the run had finished)")
"note: of the " + $script:sumStops + " stops, " + $script:sumDown + " left a nozzle physically below the surface-clear height and " + $script:sumHeld + " left a part on a nozzle 3 s later (a stop does not raise a nozzle and does not close a vacuum)"
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r, and nothing here says what the E-stop does to a nozzle that is down or to a part held on a vacuum that is left open. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
