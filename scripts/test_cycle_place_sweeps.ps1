# Offline test of the STOP RECOVERY of a PRODUCTION run (production-cycle plan step 21, 2026-10-22): a STOP after EVERY op of a production run, then
# the vendor's reset and the run taken up again, on the machine simulator. The production counterpart of scripts/test_cycle_pick_sweeps.ps1.
#
# scripts/test_cycle_place.ps1 runs the place ops and the recovery one scenario at a time against scripts/sim/machine_sim.ps1 (the three
# controllers and a world with parts AND A BOARD, watched in their PHYSICAL state by monitors). This file sweeps one small production run - one
# board, two parts (feeder 3's two parts, on nozzles 1 and 2; nozzle 2's turned by R), 40 ops - and raises a STOP by the second door (Port+1)
# after each op k = 0 .. 39 (k = 0: before the first tick), then does what the operator does (the vendor's Reset: arm, head reset, datum), presses
# Resume, and requires every one of those recoveries to end with the same truth (scripts/lib/place_sweep.ps1 says what, judged on the model's
# board and not on the run's own claims): the run completes 2 of 2, no pad ever holds two parts, nothing is placed twice, nothing is lost, the held
# list equals the model's open vacuum valves, R is back at zero, and the journal, the checkpoint and the production record agree.
#
#   (1)  a dry run: the ops, the ticks, the ZMC calls, the head datagrams and the gantry datagrams of the run, and where it ends;
#   (2A) the stop after EVERY op (all 40, and before the first), the reset leaves the held parts on their nozzles (head_reset_keeps_held = true),
#        the recovery carries them to the reject station first: 2 of 2, one part on each pad, nothing lost;
#   (3)  how many of those stops left a nozzle physically down and how many left a part on a nozzle is PRINTED, not asserted: it is the residual.
#
# The two recoveries in which the RESET LETS THE PARTS GO - (2B) the operator took them off by hand and pressed 'the nozzles are empty', (2C)
# nobody touched the nozzles and the reset closed every vacuum - are in scripts/test_cycle_place_sweeps_released.ps1, at EVERY stop point after
# which a part is held (the split keeps each file inside the runner's 300 s). The stops by the operator's route, inside a primitive, across a
# server restart and twice are in scripts/test_cycle_place_stops.ps1.
#
# Every stop must satisfy the whole list of Get-SimStopProblems for a pick-mode run (scripts/sim/machine_sim.ps1), the held list must equal the
# dry run's ops (the nozzles whose vacuum_on has completed and whose vacuum_off has not), and the placed count must equal the vacuum_off ops
# that completed.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the executor,
# the stop core and the recovery do what they are written to do against that model; it measures nothing about the real machine: a part is a
# record in the model, nothing on the machine senses a vacuum, a part or its angle, and 'placed' means the vacuum was told to close at the place
# depth. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and the
# effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. Whether the vendor's 101w homes
# the lifts with the 00<n>q frames left out (head_reset_keeps_held) is hamed's to observe. The first real run happens only with hamed present
# and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_place_sweeps.ps1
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
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cycleplacesweep-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
. (Join-Path $PSScriptRoot 'lib/place_sweep.ps1')

# =====================================================================================================================
# (1) The dry run
# =====================================================================================================================
Initialize-PlaceSweep
$N = $script:N; $lateFrom = $script:lateFrom

# =====================================================================================================================
# (2) A STOP after each op, then recovery A
# =====================================================================================================================
for ($k = 0; $k -lt $N; $k++) {
    $script:sweepK = $k
    $script:sweepFired = $false
    $arm = {
        if ($script:sweepK -eq 0) { Invoke-SimDoorStop 'sweep' | Out-Null; $script:sweepFired = $true }
        else { $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' | Out-Null } } }
    }
    # After the last op that sends anything only the final boundary is left: the run may end 'completed' in the very step in which the door was raised.
    $late = ($k -ge $lateFrom)
    $res = Invoke-Recovery 'A' $arm @{} (-not $late) $k
    if (-not $script:sweepFired -and -not $res.late) { [void]$res.problems.Add("the door never fired") }
    Test-Scenario ("(2A) STOP by the second door " + (Get-OpText $k) + ", the reset leaves the held parts, the run is resumed: " + (Get-RecoveredText $res)) $res
}

# =====================================================================================================================
# (3) What the stops left behind (printed, not asserted: the residual)
# =====================================================================================================================
Check ($script:sumStops -eq $N) ("(3) the sweep ran " + $script:sumStops + " stop-and-recover scenarios (" + $script:sumRecovered + " recovered, " + $script:sumLate + " stops that came after the run had finished)")
"note: of the " + $script:sumStops + " stops, " + $script:sumDown + " left a nozzle physically below the surface-clear height and " + $script:sumHeld + " left a part on a nozzle 3 s later (a stop does not raise a nozzle and does not close a vacuum)"
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r, and nothing here says what the E-stop does to a nozzle that is down or to a part held on a vacuum that is left open. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
