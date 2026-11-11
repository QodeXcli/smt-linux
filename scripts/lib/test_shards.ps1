# The shard plan of scripts/run_ps_tests.ps1 (combined review fix, report item r1-71, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests").
# Dot-source it:  . (Join-Path $PSScriptRoot 'lib/test_shards.ps1')
#
# Why: the whole suite ran one file after another in one CI step with a 45 minute bound, and its last hosted measurement (S11e, 76 files) was 38.4 minutes, with a local
# run of 41.9 minutes at 82 files. A runner that is slower than the one measured, or one test that needs more than its 300 s, ended in a cancelled job with no test output,
# which looks like a product failure. The suite is now split over a matrix of shards, and the slowest tests get a longer limit of their own.
#
# What it is: a pure plan. It runs nothing, sends nothing and opens no socket. Not a safety function.
#
# The weights are PLANNING numbers in seconds, rounded from the local full run of 2026-11-05 (the rust group's run, 82 files) for the files that took 30 s or more, and from
# single runs of that day for the files this group added or grew (test_head_plc_arm, test_head_plc_init, test_head_plc_simfidelity, test_run_shards and the four Python
# wrappers: head-plc 138 s, scripts 43 s, vision 101 s, camera 241 s). A file
# that is not in the table weighs the default. They are not timeouts and not measurements of any machine: they only decide which shard a file goes to, and the five largest
# are the five that get the long limit. A file that is renamed drops out of the table silently, so scripts/test_run_shards.ps1 fails if a name here is not a file.

$script:TestShardDefaultWeight = 12
$script:TestShardWeights = @{
    'scripts/test_python_camera.ps1'                 = 245
    'scripts/test_run_plan.ps1'                      = 160
    'scripts/test_head_plc_arm.ps1'                  = 150
    'scripts/test_cycle_pick_sweeps.ps1'             = 151
    'scripts/test_head_plc_python.ps1'               = 150
    'scripts/test_cycle_sim.ps1'                     = 135
    'scripts/test_head_plc_review.ps1'               = 128
    'scripts/test_cycle_place_stops.ps1'             = 125
    'scripts/test_cycle_sweeps.ps1'                  = 117
    'scripts/test_server_review.ps1'                 = 115
    'scripts/test_head_plc_init.ps1'                 = 112
    'scripts/test_head_plc_suspect.ps1'              = 102
    'scripts/test_head_plc_cycle.ps1'                = 105
    'scripts/test_cycle_place_sweeps_released.ps1'   = 98
    'scripts/test_cycle_place.ps1'                   = 95
    'scripts/test_cycle_place_sweeps.ps1'            = 89
    'scripts/test_cycle_faultk.ps1'                  = 84
    'scripts/test_head_plc_mutation.ps1'             = 67
    'scripts/test_stop_during_waits.ps1'             = 61
    'scripts/test_cycle_pick.ps1'                    = 60
    'scripts/test_python_vision.ps1'                 = 100
    'scripts/test_head_plc_simfidelity.ps1'          = 55
    'scripts/test_python_scripts.ps1'                = 45
    'scripts/test_run_shards.ps1'                    = 40
    'scripts/test_cycle_pause.ps1'                   = 52
    'scripts/test_cycle_guards.ps1'                  = 39
    'scripts/test_cycle_http.ps1'                    = 41
    'scripts/test_homing_sim.ps1'                    = 36
    'scripts/test_head_plc_link.ps1'                 = 36
    'scripts/test_stop_sentinel.ps1'                 = 12
}
# How many of the heaviest files get the long limit (run_ps_tests.ps1 -SlowTimeoutSec).
$script:TestShardSlowCount = 5

function Get-TestWeight([string]$label) {
    if ($script:TestShardWeights.ContainsKey($label)) { return [double]$script:TestShardWeights[$label] }
    return [double]$script:TestShardDefaultWeight
}

# Whether label a goes before label b: heavier first, then by name, ordinal (so that the order does not depend on the culture of the PowerShell that runs it).
function Test-TestBefore([string]$a, [string]$b) {
    $wa = Get-TestWeight $a
    $wb = Get-TestWeight $b
    if ($wa -ne $wb) { return ($wa -gt $wb) }
    return ([string]::CompareOrdinal($a, $b) -lt 0)
}

# The labels ('scripts/test_x.ps1') ordered heaviest first, ties by name. The order is a function of the labels and the table alone.
function Get-TestWeightOrder([string[]]$labels) {
    $list = New-Object System.Collections.ArrayList
    foreach ($l in @($labels)) { [void]$list.Add([string]$l) }
    $arr = $list.ToArray()
    for ($i = 1; $i -lt $arr.Count; $i++) {
        $x = $arr[$i]
        $j = $i - 1
        while (($j -ge 0) -and (Test-TestBefore $x $arr[$j])) { $arr[$j + 1] = $arr[$j]; $j = $j - 1 }
        $arr[$j + 1] = $x
    }
    return @($arr)
}

# The labels that get the long limit: the heaviest few of the labels given.
function Get-TestSlowSet([string[]]$labels) {
    $order = @(Get-TestWeightOrder $labels)
    $n = [Math]::Min([int]$script:TestShardSlowCount, $order.Count)
    if ($n -lt 1) { return @() }
    return @($order[0..($n - 1)])
}

# The plan: $count lists of labels, the heaviest first onto the lightest shard so far (the longest-processing-time rule), ties to the lowest index. A file is in exactly one
# shard. A count below 1 is 1. Each shard's list is returned in name order, which is the order the runner has always run them in.
function Get-TestShardPlan([string[]]$labels, [int]$count) {
    if ($count -lt 1) { $count = 1 }
    $load = New-Object 'double[]' $count
    $bins = @()
    for ($i = 0; $i -lt $count; $i++) { $bins += , (New-Object System.Collections.ArrayList) }
    foreach ($l in @(Get-TestWeightOrder $labels)) {
        $best = 0
        for ($i = 1; $i -lt $count; $i++) { if ($load[$i] -lt $load[$best]) { $best = $i } }
        [void]$bins[$best].Add([string]$l)
        $load[$best] = $load[$best] + (Get-TestWeight ([string]$l))
    }
    $plan = @()
    for ($i = 0; $i -lt $count; $i++) {
        $names = $bins[$i].ToArray()
        [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
        $plan += , @($names)
    }
    return , $plan
}

# The planned seconds of a list of labels.
function Get-TestPlanSeconds([string[]]$labels) {
    $t = 0.0
    foreach ($l in @($labels)) { $t = $t + (Get-TestWeight ([string]$l)) }
    return $t
}
