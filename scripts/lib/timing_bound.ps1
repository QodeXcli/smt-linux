# The wall-clock bound of the two tests that time a STOP across threads: scripts/test_stop_sentinel.ps1 and scripts/test_cycle_http.ps1
# (combined review fix, report item r1-68, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests").
# Dot-source it:  . (Join-Path $PSScriptRoot 'lib/timing_bound.ps1')
#
# Why: those tests asserted absolute figures (50 ms, 100 ms, 200 ms, 1 s) for a chain of threads: the POST, the door's runspace, the UDP send, the reader that stamps the
# arrival. On a busy runner the figures are not met although the ORDER of the frames is right, and the test goes red on a machine it says nothing about: 14 of 30 runs of the
# stop-sentinel test failed under load, and test_cycle_http took 4 min 24 s under single-core contention against a 300 s bound. A red job that does not mean the product
# is wrong teaches people to re-run it. The orderings stay the assertions. The figures become a bound that scales with how busy the machine is NOW, and the measured time is
# printed as an info: line, so that a slow machine is visible without being a failure.
#
# What it is: a pure function of numbers. It runs nothing, sends nothing and opens no socket. Not a safety function, and the bound it returns is a CI bound for a model on
# this computer, not a figure for the machine PC talking to three controllers.
#
# The rule: bound = min(cap, max(floor, factor * median(baseline samples))), with factor 30, floor 250 ms and cap 1000 ms. The baseline samples are the time of a trivial
# operation of the same kind (a loopback datagram, an HTTP status poll) taken just before the measurement, on the same machine, so a machine that is ten times slower than
# the one the tests were written on has a bound ten times wider, up to the cap. A baseline that could not be measured gives the cap, never a bound tighter than the cap.
#
# Regression review rank 20 (tests-04, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): on a quiet runner the 250 ms floor is the bound, so the scaling above is inert there, and a
# chain that takes 200 ms where it took 7 ms passed (the first-frame check went from 50 to 250 ms, the RAPIDSTOP(2) checks from 200 to 250 ms). One sample cannot be bound tightly, because one
# sample on a loaded runner is slow for reasons that say nothing about the chain. So the tight check is on the BEST of several measured STOPs: Get-TimingBoundMs is called with the factor, floor and cap
# of the tight check (10, a floor of ~60 ms, cap 1000) and Get-BestOfVerdict judges the set: the best sample under the tight bound, the worst under the cap, no measurement missing, and at least as many
# samples as asked for. A scheduler stall delays some samples; it does not delay all five by 200 ms, and a chain that is 200 ms slower does. The single-sample checks stay as they were (the
# 250 to 1000 ms bound is what a stall of a whole run is held to).

# [Re-review of fix chain 2, item 9 (tests-04): the best-of check bounds the CHAIN and not the wait for a poll. A STOP posted just before a poll tick is the best sample whatever the length of the poll, and a longer poll moved
# only the later samples. scripts/test_stop_sentinel.ps1 now posts its STOPs over a full poll, calls Get-BestOfVerdict with one sleep of 50 ms plus an allowance as the worst cap (not 1000 ms), and reads the period of the poll
# off the gaps between its IDLE queries. The rank 20 sentence "a chain that is 200 ms slower does" is about the chain; the poll has its own two checks there.]

# The median of the values that are not negative (a negative sample is a failed measurement, as -1 is in the tests); 0 when there are none.
function Get-TimingMedianMs([double[]]$values) {
    $v = @($values | Where-Object { $_ -ge 0 })
    if ($v.Count -eq 0) { return 0.0 }
    $a = [double[]]$v
    [System.Array]::Sort($a)
    $n = $a.Length
    if (($n % 2) -eq 1) { return [double]$a[[int](($n - 1) / 2)] }
    return ([double]$a[[int]($n / 2) - 1] + [double]$a[[int]($n / 2)]) / 2.0
}

# The bound in ms for a time measured across threads, from baseline samples in ms. No usable sample gives the cap.
function Get-TimingBoundMs([double[]]$samplesMs, [double]$factor = 30.0, [double]$floorMs = 250.0, [double]$capMs = 1000.0) {
    $usable = @($samplesMs | Where-Object { $_ -ge 0 })
    if ($usable.Count -eq 0) { return $capMs }
    $b = $factor * (Get-TimingMedianMs $usable)
    if ($b -lt $floorMs) { $b = $floorMs }
    if ($b -gt $capMs) { $b = $capMs }
    return [double]$b
}

# The verdict on the measured times (ms) of several STOPs through the same chain: ok when there are at least $minSamples of them, none is a failed measurement (a negative value is a frame that never
# arrived, which is a failure and not a slow frame), the best is under $tightBoundMs and the worst under $worstCapMs. Returns best, worst, n and a sentence in why (empty when ok). Pure: it measures nothing.
function Get-BestOfVerdict([double[]]$measuredMs, [double]$tightBoundMs, [double]$worstCapMs = 1000.0, [int]$minSamples = 3) {
    $v = @($measuredMs)
    $n = $v.Count
    $failed = @($v | Where-Object { $_ -lt 0 }).Count
    $usable = @($v | Where-Object { $_ -ge 0 })
    $best = -1.0
    $worst = -1.0
    if ($usable.Count -gt 0) {
        $best = [double]($usable | Measure-Object -Minimum).Minimum
        $worst = [double]($usable | Measure-Object -Maximum).Maximum
    }
    $why = ''
    if ($n -lt $minSamples) { $why = 'only ' + $n + ' measured STOP(s), ' + $minSamples + ' are needed' }
    elseif ($failed -gt 0) { $why = [string]$failed + ' of ' + $n + ' measurements got no frame at all' }
    elseif ($best -ge $tightBoundMs) { $why = 'even the best of ' + $n + ' took ' + [Math]::Round($best, 1) + ' ms, the tight bound is ' + [Math]::Round($tightBoundMs, 1) + ' ms' }
    elseif ($worst -ge $worstCapMs) { $why = 'the worst of ' + $n + ' took ' + [Math]::Round($worst, 1) + ' ms, the cap is ' + [Math]::Round($worstCapMs, 1) + ' ms' }
    return [pscustomobject]@{ ok = ($why -eq ''); best = $best; worst = $worst; n = $n; why = $why }
}
