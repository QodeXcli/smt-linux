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
