# Tests of the head PLC stop leg (docs/HEAD-BACKEND.md section 6.3; step S5): the C# class SmtHeadPlc.V1.HeadPlcStopLeg in
# headplc.ps1, its keeper, and the parity vectors of head-plc/host/stop_leg_vectors.txt.
#
# WHAT IT CHECKS, in order.
#  (1) The C# 5 source: plain ASCII with LF endings, no C# 6 feature, no lock statement and no untimed Monitor call, every
#      TryEnter with a timeout, the keeper a background thread, no Thread.Sleep except the test instrument's, the nudge sent
#      before the write in Fire, the constants (150 ms window, 20 ms gap, 1 s liveness, 50 ms resend), and the labels "pending
#      decision 16" and "not a safety function". Each of these checks is run on a mutant of the source that it must catch.
#  (2) The SHA-256 pin of that source, $sourcePin below. A change to the source changes the pin in the same commit.
#  (3) The source compiles with Add-Type, as C# 5.
#  (4) The constants the C# holds equal the header of stop_leg_vectors.txt, and the header's SHA-256 of plc_link.py is current.
#  (5) The parity vectors: each row is replayed through HeadPlcStopLeg.Verdict and must give the verdict and count the file
#      records. The file's rows are the same ones head-plc/host/test_head_stop_leg_vectors.py pins.
#  (6) Fire with no stop door connected: NOT_SENT, published at once; the nudge datagram text is STOPPED src=<door|main|unknown>
#      fire=<n> and is sent to the port set; an unknown source is recorded as unknown.
#  (7) Fire never waits for a reply: with the stop door connected and no keeper running, Fire returns SENT and publishes no
#      verdict. Against scripts/mock_plc_serve (head-plc/host/mock_plc_serve.py) on 127.0.0.1:
#        - the keeper's verdict is ACKNOWLEDGED, and its fire is the latest;
#        - a fire made while the send lock is held is COALESCED, and the keeper sends it once after the lock is freed;
#        - with the no_stop_latch injection the verdict is SENT NOT CONFIRMED, with the count moved.
#  (8) Against a loopback listener that never answers, under a fake clock (Step with a millisecond time of its own):
#        - no verdict inside the 150 ms window, and the window closes with SENT NOT CONFIRMED;
#        - exactly one resend (pending decision 16), and no later write;
#        - three unanswered liveness reads (D100, every 1 s, 250 ms timeout) mark the link down.
#  (9) Step S6 restates it: no .ps1 file except this one and headplc.ps1 names HeadPlcStopLeg]:: or the type's full name, so the
#      stop core, the homing stop and the second stop door reach the leg only through headplc.ps1's functions, and the door's worker
#      names neither the type nor Add-Type. [Superseded in place by step S6: the leg is called from webui-server.ps1 through headplc.ps1.]
#
# WHAT IT OPENS. Loopback sockets only (127.0.0.1), and one head-plc/host/mock_plc_serve.py process per mock case, started
# from this file and stopped at its end. Nothing is sent to any machine address, nothing is written to a PLC, nothing moves,
# and nothing is powered. The fake-clock cases pass their own times to Step.
#
#   pwsh -NoProfile -File scripts/test_head_plc_stop_leg.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_stop_leg.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. No PowerShell and no C# compiler was available
# where it was written: it was checked by reading and by the Python parity (test_head_stop_leg_vectors.py) only. It has not
# been run on either shell, and no result of it is claimed.
#
# WARNING. None of this is a safety function. A green run says that the C# matches its pin, compiles, replays the vectors and
# behaves as its loopback cases show. It says nothing about the head board, the stop path on the machine, or whether the PLC
# acts on a stop. ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ; it does not show that an axis stopped.
# The standing residuals are unchanged (docs/SAFETY-RESIDUALS.md, 2026-11-03, step S5): the E-stop is single-channel and needs
# a person, and nothing stops this machine automatically except software that may itself have failed; there is no external
# device monitoring and no guard interlock; no controller or drive enforces a travel limit; racking is undetected; the vendor
# boards acknowledge nothing; and the head leg of a software stop reaches no device in this step.

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'headplc.ps1')

# The SHA-256 of the C# source as headplc.ps1 holds it (the LF form, no final newline). Computed by
#   python3 -I head-plc/host/gen_stop_leg_vectors.py --source-pin
$sourcePin = '8a8dc56424f8eb8deb849686adeeb7aa7d32f12a17de4a9183fdc76cd84e14a6'

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}

# ------------------------------------------------------------ the source guard (pure: text in, problems out)
# Returns the problems the guard finds in the text of the C# source. An empty list means none was found.
function Get-StopLegSourceProblems([string]$src) {
    $problems = New-Object System.Collections.ArrayList
    if ($src -cmatch '[^\x00-\x7F]') { [void]$problems.Add('the source is not plain ASCII') }
    if ($src.Contains("`r")) { [void]$problems.Add('the source has a CR character') }
    foreach ($bad in @('=>', 'nameof', 'out var', '$"', '?.', '??', 'async ', 'await ')) {
        if ($src.Contains($bad)) { [void]$problems.Add('a C# 6 or later feature or a lambda: ' + $bad) }
    }
    if ($src -cmatch '\block\s*\(') { [void]$problems.Add('a lock statement, which waits without a timeout') }
    if ($src -cmatch 'Monitor\.Enter\s*\(') { [void]$problems.Add('Monitor.Enter, which waits without a timeout') }
    if ($src.Contains('.Join()')) { [void]$problems.Add('Join without a timeout') }
    $tries = [regex]::Matches($src, 'Monitor\.TryEnter\(')
    $timed = [regex]::Matches($src, 'Monitor\.TryEnter\(\w+, \w+\)')
    if ($tries.Count -lt 1) { [void]$problems.Add('no TryEnter at all') }
    if ($tries.Count -ne $timed.Count) { [void]$problems.Add('a TryEnter without a timeout argument') }
    if (-not $src.Contains('IsBackground = true')) { [void]$problems.Add('the keeper thread is not a background thread') }
    if ([regex]::Matches($src, 'Thread\.Sleep\(').Count -ne 1) { [void]$problems.Add('Thread.Sleep must occur once, in the test instrument only') }
    foreach ($req in @('public const int WindowMs = 150;', 'public const int GapMs = 20;', 'public const int LivenessMs = 1000;', 'public const int LivenessTimeoutMs = 250;', 'public const int LivenessMisses = 3;', 'public const int ResendNoReplyMs = 50;', 'public const int StopLatchedBit = 1;')) {
        if (-not $src.Contains($req)) { [void]$problems.Add('missing the constant: ' + $req) }
    }
    if (-not [regex]::IsMatch($src, 'pending decision 16', 'IgnoreCase')) { [void]$problems.Add('the pending decision 16 label is missing') }
    if (-not [regex]::IsMatch($src, 'not a safety function', 'IgnoreCase')) { [void]$problems.Add('the statement that this is not a safety function is missing') }
    # Combined review fix (r1 items 7 and 40): "connect now" is a flag and not the number 0; the sockets are made not inheritable; a close shuts down before it closes.
    if ($src -cmatch 'nextConnectMs\s*=\s*0\s*;') { [void]$problems.Add('nextConnectMs is set to 0 as "due now", which a negative TickCount never reaches') }
    if (-not [regex]::IsMatch($src, 'if \(!connectNow && unchecked\(now - nextConnectMs\) < 0\) return;')) { [void]$problems.Add('TryConnect does not test the connect-now flag before the clock') }
    if (-not [regex]::IsMatch($src, 'ProtocolType\.Tcp\);\s*NoInherit\(s\);')) { [void]$problems.Add('the stop door socket is not made not inheritable right after it is created') }
    if (-not [regex]::IsMatch($src, 'ProtocolType\.Udp\);\s*NoInherit\(u\);')) { [void]$problems.Add('the nudge socket is not made not inheritable right after it is created') }
    if (-not [regex]::IsMatch($src, 'private static void CloseQuiet\(Socket s\) \{\s*if \(s == null\) return;\s*try \{\s*s\.Shutdown\(SocketShutdown\.Both\);')) { [void]$problems.Add('CloseQuiet does not shut the socket down before it closes it') }
    $iNudge = $src.IndexOf('SendNudge(who, rec.Seq);')
    $iWrite = $src.IndexOf('if (SendLocked(rec.Frame))')
    if (($iNudge -lt 0) -or ($iWrite -lt 0) -or ($iNudge -gt $iWrite)) { [void]$problems.Add('the nudge must be sent before the write in Fire') }
    return $problems.ToArray()
}

# ------------------------------------------------------------ helpers for the loopback cases
function Find-HeadPython {
    foreach ($candidate in @('python3', 'python', 'C:\Python314\python.exe')) {
        $cmd = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $cmd) { continue }
        # one line: the version as 1000 * major + minor. No double quote in the code: 5.1 does not escape them in arguments.
        $probe = @(& $cmd.Source -I -c 'import sys; print(sys.version_info[0] * 1000 + sys.version_info[1])' 2>$null)
        $probeCode = $LASTEXITCODE
        $number = 0
        if (($probeCode -eq 0) -and ($probe.Count -ge 1) -and [int]::TryParse(([string]$probe[0]).Trim(), [ref]$number) -and ($number -ge 3008)) {
            return $cmd.Source
        }
    }
    return ''
}

function Start-StubPlc([string]$python, [string]$inject) {
    $mock = Join-Path (Join-Path (Join-Path $Root 'head-plc') 'host') 'mock_plc_serve.py'
    $argText = '-I "' + $mock + '"'
    foreach ($name in @($inject -split ' ' | Where-Object { $_ -ne '' })) { $argText = $argText + ' --inject ' + $name }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $python
    $psi.Arguments = $argText
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $line = ''
    $task = $proc.StandardOutput.ReadLineAsync()
    if ($task.Wait(8000)) { $line = [string]$task.Result }
    if ($line -cmatch '^MOCK READY port=([1-9][0-9]*)$') {
        return @{ Proc = $proc; Port = [int]$Matches[1] }
    }
    try { $proc.Kill() } catch { }
    throw ('the mock PLC did not start (its first line was: ' + $line + ')')
}

function Stop-StubPlc($stub) {
    if ($null -eq $stub) { return }
    try { $stub.Proc.StandardInput.Close() } catch { }
    if (-not $stub.Proc.WaitForExit(3000)) { try { $stub.Proc.Kill() } catch { } }
}

function Wait-Until([scriptblock]$cond, [int]$ms) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($ms)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (& $cond) { return $true }
        [System.Threading.Thread]::Sleep(10)
    }
    return $false
}

# The 12-byte requests a socket has received so far. Every request the stop leg sends is 12 bytes, so the split is exact.
$script:requestBytes = New-Object System.Collections.Generic.List[byte]
function Get-NewRequests($sock) {
    while ($sock.Available -gt 0) {
        $buf = New-Object byte[] 4096
        $n = $sock.Receive($buf, 0, $buf.Length, [System.Net.Sockets.SocketFlags]::None)
        for ($i = 0; $i -lt $n; $i++) { $script:requestBytes.Add($buf[$i]) }
    }
    $reqs = New-Object System.Collections.ArrayList
    $all = $script:requestBytes.ToArray()
    for ($i = 0; ($i + 12) -le $all.Length; $i += 12) {
        $rawHex = ''
        for ($k = 0; $k -lt 12; $k++) { $rawHex = $rawHex + ([int]$all[$i + $k]).ToString('x2') }
        [void]$reqs.Add(@{ Fc = [int]$all[$i + 7]; Addr = ([int]$all[$i + 8] * 256) + [int]$all[$i + 9]; Value = ([int]$all[$i + 10] * 256) + [int]$all[$i + 11]; Hex = $rawHex })
    }
    return ,$reqs.ToArray()
}

function Reset-Requests {
    $script:requestBytes = New-Object System.Collections.Generic.List[byte]
}

function Count-StopWrites($reqs) {
    return @($reqs | Where-Object { ($_.Fc -eq 6) -and ($_.Addr -eq 141) -and ($_.Value -eq 1) }).Count
}

function Count-StatusReads($reqs) {
    return @($reqs | Where-Object { ($_.Fc -eq 3) -and ($_.Addr -eq 100) }).Count
}

function New-Reading([bool]$ok, [int]$state, [int]$req, [int]$count) {
    return New-Object SmtHeadPlc.V1.Reading -ArgumentList @($ok, $state, $req, $count)
}

# ------------------------------------------------------------ (1) and (2): the source, its guard and its pin
$src = [string]$script:HeadPlcStopLegSource
$srcProblems = @(Get-StopLegSourceProblems $src)
Check ($srcProblems.Count -eq 0) 'the C# stop leg source passes its guard' (($srcProblems) -join '; ')

$real = $src
Check ((@(Get-StopLegSourceProblems ($real + "`n" + 'Monitor.Enter(sendLock);')).Count) -gt 0) 'the guard catches a Monitor.Enter'
Check ((@(Get-StopLegSourceProblems ($real + "`n" + 'var f = x => x;')).Count) -gt 0) 'the guard catches a lambda'
Check ((@(Get-StopLegSourceProblems ($real.Replace('SendNudge(who, rec.Seq);', ''))).Count) -gt 0) 'the guard catches a Fire that sends no nudge'
Check ((@(Get-StopLegSourceProblems ($real.Replace('Thread.Sleep(Ms);', 'Thread.Sleep(Ms); Thread.Sleep(1);'))).Count) -gt 0) 'the guard catches a second Thread.Sleep'
Check ((@(Get-StopLegSourceProblems ($real.Replace('Monitor.TryEnter(sendLock, KeeperLockMs)', 'Monitor.TryEnter(sendLock)'))).Count) -gt 0) 'the guard catches a TryEnter with no timeout'
Check ((@(Get-StopLegSourceProblems ($real.Replace('public const int GapMs = 20;', 'public const int GapMs = 25;'))).Count) -gt 0) 'the guard catches a changed gap'
Check ((@(Get-StopLegSourceProblems ($real.Replace('connectNow = true;', 'nextConnectMs = 0;'))).Count) -gt 0) 'the guard catches a connect-now that is the number 0 (r1 item 7)'
Check ((@(Get-StopLegSourceProblems ($real.Replace('NoInherit(s);', 'Thread.MemoryBarrier();'))).Count) -gt 0) 'the guard catches a stop door socket that is left inheritable (r1 item 40)'
Check ((@(Get-StopLegSourceProblems ($real.Replace('NoInherit(u);', 'Thread.MemoryBarrier();'))).Count) -gt 0) 'the guard catches a nudge socket that is left inheritable (r1 item 40)'
Check ((@(Get-StopLegSourceProblems ($real.Replace('s.Shutdown(SocketShutdown.Both);', 's.Blocking = false;'))).Count) -gt 0) 'the guard catches a close with no shutdown (r1 item 40)'

$srcHash = Get-HeadSha256Hex $src
Check ($srcHash -ceq $sourcePin) 'the C# source matches its pin' ('it hashes to ' + $srcHash + '; change the pin in the same commit')

# ------------------------------------------------------------ (3): it compiles as C# 5
$compiled = $false
try {
    if ($null -eq ('SmtHeadPlc.V1.HeadPlcStopLeg' -as [type])) {
        Add-Type -TypeDefinition $src -Language CSharp
    }
    $compiled = ($null -ne ('SmtHeadPlc.V1.HeadPlcStopLeg' -as [type])) -and ($null -ne ('SmtHeadPlc.V1.Reading' -as [type]))
} catch {
    'compile error: ' + $_.Exception.Message
}
# Combined review fix (report item r1-72, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"): this Add-Type is this PowerShell's own compiler. Under pwsh 7 it is
# Roslyn at the latest language version, so it does NOT show that the source is C# 5; only Windows PowerShell 5.1's csc is C# 5, and that has not been run. The language level
# is checked below with Roslyn at C# 5 (scripts/lib/csharp5.ps1).
Check $compiled 'the stop leg compiles with Add-Type (this PowerShell''s own compiler, not a C# 5 proof under pwsh 7)'

# ------------------------------------------------------------ (3b): the three C# here-strings are C# 5 (Roslyn at C# 5, warnings count), report item r1-72
. (Join-Path $PSScriptRoot 'lib/csharp5.ps1')
$zmcSrc = Get-ScriptHereStringSource (Join-Path $Root 'webui-server.ps1') '$csharp'
Check (($null -ne $zmcSrc) -and $zmcSrc.Contains('class ZmcHardware')) 'the ZmcHardware here-string of webui-server.ps1 is found as a constant string'
$c5Sources = @(
    @{ n = 'the stop leg (headplc.ps1, HeadPlcStopLegSource)'; t = [string]$src },
    @{ n = 'the NIC watcher (headplc.ps1, HeadNetWatchSource)'; t = [string]$script:HeadNetWatchSource },
    @{ n = 'ZmcHardware (webui-server.ps1, $csharp)'; t = [string]$zmcSrc }
)
foreach ($cs in $c5Sources) {
    $c5 = Get-CSharp5Check ([string]$cs.t)
    if ($c5.skipped) { Check $true ('C# 5 language level of ' + [string]$cs.n + ': skipped, ' + [string]$c5.why) }
    else { Check (@($c5.problems).Count -eq 0) ('C# 5 language level of ' + [string]$cs.n + ': parses and compiles at C# 5 with no error or warning') ((@($c5.problems) | Select-Object -First 3) -join ' | ') }
}
# The check is shown to catch what the substring list cannot: features of C# 6 and later that none of the eight substrings names. Roslyn is not on Windows PowerShell.
if (-not (Get-CSharp5Check 'class A { }').skipped) {
    $c6Cases = @(
        @{ n = 'an auto-property initialiser'; t = 'class A { public int X { get; } = 0; }' },
        @{ n = 'a read-only auto-property'; t = 'class A { public int X { get; } }' },
        @{ n = 'an exception filter'; t = 'class A { void F() { try { } catch (System.Exception e) when (e != null) { } } }' },
        @{ n = 'an expression-bodied member'; t = 'class A { int F() => 1; }' },
        @{ n = 'a string interpolation'; t = 'class A { string F(int x) { return $"{x}"; } }' },
        @{ n = 'nameof'; t = 'class A { string F() { return nameof(A); } }' },
        @{ n = 'an out variable'; t = 'class A { void F() { int.TryParse("1", out var v); } }' },
        @{ n = 'a null-conditional'; t = 'class A { int? F(string s) { return s?.Length; } }' },
        @{ n = 'a using static'; t = 'using static System.Math; class A { }' },
        @{ n = 'a tuple'; t = 'class A { (int, int) F() { return (1, 2); } }' },
        @{ n = 'a local function'; t = 'class A { void F() { int G() { return 1; } } }' }
    )
    foreach ($cc in $c6Cases) {
        $cr = Get-CSharp5Check ([string]$cc.t)
        Check (@($cr.problems).Count -ge 1) ('the C# 5 check catches ' + [string]$cc.n)
    }
    # Of those, the ones the old substring guard could not see (it names only =>, nameof, out var, $", ?., ??, async and await):
    $viaSubstrings = @(Get-StopLegSourceProblems 'class A { public int X { get; } = 0; }')
    Check (@($viaSubstrings | Where-Object { $_ -like 'a C# 6 or later feature*' }).Count -eq 0) 'the substring guard does not see an auto-property initialiser (the Roslyn check does)'
    $viaSubstrings2 = @(Get-StopLegSourceProblems 'class A { void F() { try { } catch (System.Exception e) when (e != null) { } } }')
    Check (@($viaSubstrings2 | Where-Object { $_ -like 'a C# 6 or later feature*' }).Count -eq 0) 'the substring guard does not see an exception filter (the Roslyn check does)'
    # The same feature put into the real source, so that the whole-source check is shown to catch it.
    $realMut1 = $src.Replace('namespace SmtHeadPlc.V1 {', 'namespace SmtHeadPlc.V1 { public sealed class Z5A { public int X { get; } = 0; }')
    Check (($realMut1 -cne $src) -and (@((Get-CSharp5Check $realMut1).problems).Count -ge 1)) 'mutant: an auto-property initialiser added to the stop leg source is caught by the C# 5 check'
    $realMut2 = $src.Replace('namespace SmtHeadPlc.V1 {', 'namespace SmtHeadPlc.V1 { public sealed class Z5B { void F() { try { } catch (System.Exception e) when (e != null) { } } }')
    Check (($realMut2 -cne $src) -and (@((Get-CSharp5Check $realMut2).problems).Count -ge 1)) 'mutant: an exception filter added to the stop leg source is caught by the C# 5 check'
    # ---- (3c) rank 34 (regression review, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): the compile is against THIS PowerShell's reference assemblies (.NET 8 under pwsh 7), so an
    # API the .NET Framework 4.x lacks compiles here and fails in Windows PowerShell 5.1's Add-Type on the machine PC, where the stop leg then does not start. scripts/lib/csharp5.ps1 reports the members
    # on its denylist and says in its header that nothing else is checked. Below: a case for every denylisted member (each reported, and nothing else wrong with the source), a control for each
    # near miss the Framework HAS (none reported), and mutants of the denylist and of the real source.
    $apiSrc = @'
using System;
using System.Collections.Generic;
public sealed class ApiCases {
    public bool C01(string s) { return s.Contains('x'); }
    public bool C02(string s) { return s.StartsWith('x'); }
    public bool C03(string s) { return s.EndsWith('x'); }
    public bool C04(string s) { return s.Contains("a", StringComparison.Ordinal); }
    public string[] C05(string s) { return s.Split("a", StringSplitOptions.None); }
    public string[] C06(string s) { return s.Split(',', StringSplitOptions.None); }
    public string C07() { return string.Join(',', new string[0]); }
    public string C08(string s) { return s.Replace("a", "b", StringComparison.Ordinal); }
    public int C09(string s) { return s.IndexOf('a', StringComparison.Ordinal); }
    public bool C10(Dictionary<int, int> d) { return d.TryAdd(1, 2); }
    public bool C11(Dictionary<int, int> d) { int v; return d.Remove(1, out v); }
    public int C12(Dictionary<int, int> d) { return d.GetValueOrDefault(1); }
    public bool C13(Queue<int> q) { int v; return q.TryDequeue(out v); }
    public bool C14(Queue<int> q) { int v; return q.TryPeek(out v); }
    public bool C15(Stack<int> st) { int v; return st.TryPop(out v); }
    public int C16() { return Math.Clamp(5, 1, 3); }
    public float C17() { return MathF.Abs(1f); }
    public int C18(byte[] b) { Span<byte> sp = b; return sp.Length; }
    public object C19() { return new Range(); }
    public int C20() { return new HashCode().ToHashCode(); }
    public int C21() { return Environment.ProcessId; }
    public int C22() { return Random.Shared.Next(); }
    public TimeSpan C23() { return System.Diagnostics.Stopwatch.GetElapsedTime(0L); }
    public string C24() { return Convert.ToHexString(new byte[0]); }
    public string C25() { return System.IO.Path.Join("a", "b"); }
    public object C26() { return System.Buffers.ArrayPool<byte>.Shared; }
    public int C27() { return System.Numerics.BitOperations.PopCount(1u); }
}
'@
    $apiExpect = @(
        @('C01', 'string.Contains(char)'), @('C02', 'string.StartsWith(char)'), @('C03', 'string.EndsWith(char)'),
        @('C04', 'string.Contains(string, System.StringComparison)'), @('C05', 'string.Split(string, System.StringSplitOptions)'),
        @('C06', 'string.Split(char, System.StringSplitOptions)'), @('C07', 'string.Join(char, '), @('C08', 'string.Replace(string, string, System.StringComparison)'),
        @('C09', 'string.IndexOf(char, System.StringComparison)'), @('C10', '.TryAdd('), @('C11', '.Remove(int, out int)'),
        @('C12', 'CollectionExtensions.GetValueOrDefault'), @('C13', '.TryDequeue('), @('C14', '.TryPeek('), @('C15', '.TryPop('),
        @('C16', 'System.Math.Clamp('), @('C17', 'System.MathF.'), @('C18', 'System.Span<byte>'), @('C19', 'System.Range'), @('C20', 'System.HashCode'),
        @('C21', 'System.Environment.ProcessId'), @('C22', 'System.Random.Shared'), @('C23', 'Stopwatch.GetElapsedTime('), @('C24', 'System.Convert.ToHexString('),
        @('C25', 'System.IO.Path.Join('), @('C26', 'System.Buffers.'), @('C27', 'System.Numerics.BitOperations')
    )
    $apiMarker = 'API not in the .NET Framework 4.x'
    $apiJoined = { param($c) ((@($c.problems) | ForEach-Object { [string]$_ }) -join "`n") }
    # The ids of the cases whose member the problems do not name.
    $apiMissed = { param($c) $j = & $apiJoined $c; @($apiExpect | Where-Object { -not $j.Contains([string]$_[1]) } | ForEach-Object { [string]$_[0] }) }

    $apiRes = Get-CSharp5Check $apiSrc
    $apiOther = @(@($apiRes.problems) | Where-Object { ([string]$_) -notlike ($apiMarker + '*') })
    Check ($apiOther.Count -eq 0) 'rank 34: the denylist cases compile at C# 5 with no diagnostic of their own, so each problem below is the denylist and nothing else' ((@($apiOther) | Select-Object -First 3) -join ' | ')
    $apiMissNow = @(& $apiMissed $apiRes)
    foreach ($ae in $apiExpect) {
        Check (-not ($apiMissNow -contains [string]$ae[0])) ('rank 34: the denylist reports ' + [string]$ae[0] + ' (' + [string]$ae[1] + ')')
    }
    # Every rule of the list is reached by at least one case: a pattern that no longer matches anything is a dead rule, and this names it.
    $apiJ = & $apiJoined $apiRes
    $deadRules = @($script:CSharp5ApiDenylist | Where-Object { -not $apiJ.Contains([string]$_.why) } | ForEach-Object { [string]$_.pat })
    Check ($deadRules.Count -eq 0) ('rank 34: every rule of the denylist (' + @($script:CSharp5ApiDenylist).Count + ') is reached by a case') ((@($deadRules) | Select-Object -First 3) -join ' | ')

    $apiCtl = @'
using System;
using System.Collections.Generic;
public sealed class ApiControls {
    public bool K01(string s) { return s.Contains("x"); }
    public bool K02(HashSet<char> h) { return h.Contains('x'); }
    public bool K03(Dictionary<int, int> d) { return d.ContainsKey(1); }
    public string[] K04(string s) { return s.Split(','); }
    public string[] K05(string s) { return s.Split(new char[] { ',' }); }
    public string[] K06(string s) { return s.Split(new string[] { "," }, StringSplitOptions.None); }
    public string K07(string s) { return s.Trim('x'); }
    public string K08() { return string.Join(",", new string[0]); }
    public int K09(string s) { return s.IndexOf("a", StringComparison.Ordinal); }
    public bool K10(Dictionary<int, int> d) { int v; return d.TryGetValue(1, out v); }
    public int K11(Queue<int> q) { return q.Dequeue(); }
    public int K12() { return Math.Max(1, 2); }
    public bool K13(string s) { return s.StartsWith("x", StringComparison.Ordinal); }
}
'@
    $ctlRes = Get-CSharp5Check $apiCtl
    Check (@($ctlRes.problems).Count -eq 0) 'rank 34 controls: string.Contains(string), HashSet<char>.Contains(char), ContainsKey, Split(char) and Split(char[]), Trim(char), TryGetValue and the like are what the Framework has, and none is reported' ((@($ctlRes.problems) | Select-Object -First 3) -join ' | ')

    # Mutants of the denylist, each put back after use. An emptied list reports no case; a rule whose pattern matches nothing leaves its cases unreported; a Split rule without its argument-count
    # condition reports Split(',') which the Framework does bind.
    $savedDeny = @($script:CSharp5ApiDenylist)
    try {
        $script:CSharp5ApiDenylist = @()
        $mutEmpty = Get-CSharp5Check $apiSrc
        Check ((@(& $apiMissed $mutEmpty)).Count -eq $apiExpect.Count) 'mutant: an emptied denylist reports none of the cases (so the case checks above fail on it)'
        $script:CSharp5ApiDenylist = @($savedDeny | ForEach-Object { if ([string]$_.pat -like '^string\.(Contains|StartsWith|EndsWith)*') { @{ pat = '^$'; why = [string]$_.why } } else { $_ } })
        $mutDead = Get-CSharp5Check $apiSrc
        $mutDeadMissed = @(& $apiMissed $mutDead)
        Check (($mutDeadMissed -contains 'C01') -and ($mutDeadMissed -contains 'C02') -and ($mutDeadMissed -contains 'C03') -and ($mutDeadMissed.Count -eq 3)) 'mutant: the string.Contains/StartsWith/EndsWith(char) rule matching nothing leaves exactly its three cases unreported' ($mutDeadMissed -join ',')
        $script:CSharp5ApiDenylist = @($savedDeny | ForEach-Object { if ($_.ContainsKey('minArgs')) { @{ pat = [string]$_.pat; why = [string]$_.why } } else { $_ } })
        $mutNoArgs = Get-CSharp5Check $apiCtl
        Check (@($mutNoArgs.problems).Count -ge 1) 'mutant: the Split(char) rule without its argument-count condition reports Split('','') which the Framework binds to Split(params char[]) (the control above fails on it)'
    } finally {
        $script:CSharp5ApiDenylist = $savedDeny
    }
    # The same member put into the real source, so that the whole-source check is shown to catch it.
    $realMut3 = $src.Replace('namespace SmtHeadPlc.V1 {', 'namespace SmtHeadPlc.V1 { public sealed class Z5C { bool F(string s) { return s.Contains(''x''); } }')
    $realMut3Res = Get-CSharp5Check $realMut3
    Check (($realMut3 -cne $src) -and (@(@($realMut3Res.problems) | Where-Object { ([string]$_) -like ($apiMarker + ': string.Contains(char)*') }).Count -eq 1)) 'mutant: string.Contains(char) added to the stop leg source is reported by the C# 5 check'
    $realMut4 = $src.Replace('namespace SmtHeadPlc.V1 {', 'namespace SmtHeadPlc.V1 { public sealed class Z5D { bool F(System.Collections.Generic.Dictionary<int, int> d) { return d.TryAdd(1, 2); } }')
    Check (($realMut4 -cne $src) -and (@(@((Get-CSharp5Check $realMut4).problems) | Where-Object { ([string]$_) -like ($apiMarker + '*TryAdd*') }).Count -eq 1)) 'mutant: Dictionary.TryAdd added to the stop leg source is reported by the C# 5 check'
}

if (-not $compiled) {
    "$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
    'failures: ' + $script:fails
    exit 1
}
$stopLeg = [SmtHeadPlc.V1.HeadPlcStopLeg]

# ------------------------------------------------------------ (4) the constants and the vectors' header
$constChecks = @(
    @('WindowMs', 150), @('GapMs', 20), @('PollCount', 8), @('StopLatchedBit', 1), @('ResendNoReplyMs', 50),
    @('LivenessMs', 1000), @('LivenessTimeoutMs', 250), @('LivenessMisses', 3), @('FireLockMs', 5), @('KeeperLockMs', 2),
    @('CloseLockMs', 50), @('BackoffMinMs', 500), @('BackoffMaxMs', 2000), @('RegStopReq', 141), @('IdxState', 4), @('IdxCount', 14)
)
foreach ($pair in $constChecks) {
    $got = [int]($stopLeg.GetField($pair[0]).GetValue($null))
    Check ($got -eq [int]$pair[1]) ('the constant ' + $pair[0] + ' is ' + $pair[1]) ('it is ' + $got)
}

$vecDir = Join-Path (Join-Path $Root 'head-plc') 'host'
$vecPath = Join-Path $vecDir 'stop_leg_vectors.txt'
$plcPath = Join-Path $vecDir 'plc_link.py'
$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$vecText = [System.IO.File]::ReadAllText($vecPath, $utf8Strict)
$plcText = [System.IO.File]::ReadAllText($plcPath, $utf8Strict)
$plcHash = Get-HeadSha256Hex $plcText
$hdrHash = [regex]::Match($vecText, '(?m)^# plc_link\.py sha256: ([0-9a-f]{64})\r?$')
Check ($hdrHash.Success -and ($hdrHash.Groups[1].Value -ceq $plcHash)) 'the vectors were written from the current plc_link.py' 'stale: regenerate with: python3 -I head-plc/host/gen_stop_leg_vectors.py --write'
$hdrWindow = [regex]::Match($vecText, '(?m)^# window_ms: ([0-9]+)\r?$')
$hdrGap = [regex]::Match($vecText, '(?m)^# gap_ms: ([0-9]+)\r?$')
$hdrBit = [regex]::Match($vecText, '(?m)^# stop_latched_bit: ([0-9]+)\r?$')
Check ($hdrWindow.Success -and ([int]$hdrWindow.Groups[1].Value -eq $stopLeg::WindowMs)) 'the vectors name the same window as the C#'
Check ($hdrGap.Success -and ([int]$hdrGap.Groups[1].Value -eq $stopLeg::GapMs)) 'the vectors name the same gap as the C#'
Check ($hdrBit.Success -and ([int]$hdrBit.Groups[1].Value -eq $stopLeg::StopLatchedBit)) 'the vectors name the same STOP_LATCHED bit as the C#'

# ------------------------------------------------------------ (4b) the frames: the whole twelve bytes of each request, against plc_link's transport (report item r1-74)
# Combined review fix (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"). Only the function code, the address and the value of the C# frames were compared
# before, so a changed unit id, protocol word or length in the C#, or in the Python transport and sidecar, was not seen. The vector file now carries the three requests as
# plc_link.ModbusTcpTransport builds them (head-plc/host/gen_stop_leg_vectors.py), and the C# builders and the bytes the C# writes to a socket are compared with them in every
# byte but the two transaction-id bytes.
$frameVec = @{}
foreach ($fm in [regex]::Matches($vecText, '(?m)^# frame_([a-z_]+): ([0-9a-f]{24})\r?$')) { $frameVec[$fm.Groups[1].Value] = $fm.Groups[2].Value }
Check (($frameVec.Count -eq 3) -and $frameVec.ContainsKey('stop_write') -and $frameVec.ContainsKey('status_read') -and $frameVec.ContainsKey('stop_req_read')) 'the vector file carries the three request frames (frame_stop_write, frame_status_read, frame_stop_req_read)'
# The bytes after the transaction id: ten bytes, twenty hex digits.
function Get-FrameTail([string]$hex) { if ($hex.Length -ne 24) { return '' }; return $hex.Substring(4) }
function Get-LegFrameHex($leg, [string]$kind, [int]$tid, [int]$addr, [int]$value) {
    $flags = [System.Reflection.BindingFlags]'NonPublic,Public,Static'
    $name = $(if ($kind -ceq 'write') { 'WriteFrame' } else { 'ReadFrame' })
    $mi = $leg.GetMethod($name, $flags)
    if ($null -eq $mi) { return '' }
    $bytes = [byte[]]$mi.Invoke($null, @([int]$tid, [int]$addr, [int]$value))
    $h = ''
    foreach ($b in $bytes) { $h = $h + ([int]$b).ToString('x2') }
    return $h
}
# The problems found in the frames a stop leg type builds: an empty list when each equals the vector in every byte but the transaction id.
function Get-FrameProblems($leg) {
    $probs = New-Object System.Collections.ArrayList
    $regStop = [int]($leg.GetField('RegStopReq').GetValue($null))
    $regStatus = [int]($leg.GetField('RegStatusStart').GetValue($null))
    $nStatus = [int]($leg.GetField('RegStatusCount').GetValue($null))
    $built = @{
        stop_write = (Get-LegFrameHex $leg 'write' 1 $regStop 1)
        status_read = (Get-LegFrameHex $leg 'read' 2 $regStatus $nStatus)
        stop_req_read = (Get-LegFrameHex $leg 'read' 3 $regStop 1)
    }
    foreach ($k in @('stop_write', 'status_read', 'stop_req_read')) {
        $want = [string]$frameVec[$k]
        $got = [string]$built[$k]
        if ((Get-FrameTail $got) -cne (Get-FrameTail $want)) { [void]$probs.Add($k + ': the C# builds ' + $got + ', plc_link builds ' + $want + ' (all but the transaction id must match)') }
    }
    return @($probs)
}
$frameProblems = @(Get-FrameProblems $stopLeg)
Check ($frameProblems.Count -eq 0) 'the C# WriteFrame and ReadFrame build the same twelve bytes as plc_link (unit, protocol, length, function, address, value; all but the transaction id)' ($frameProblems -join '; ')

# ------------------------------------------------------------ (5) the parity vectors, replayed through Verdict
$rows = 0
$rowFails = 0
foreach ($ln in ($vecText -split "`n")) {
    $line = $ln.TrimEnd("`r")
    if (($line -eq '') -or $line.StartsWith('#')) { continue }
    $f = @($line -split '\|' | ForEach-Object { $_.Trim() })
    if ($f.Count -ne 6) { $rowFails++; 'FAIL a vector row does not have six fields: ' + $line; continue }
    $rows++
    $readings = New-Object 'System.Collections.Generic.List[SmtHeadPlc.V1.Reading]'
    foreach ($tok in @($f[3] -split ' ' | Where-Object { $_ -ne '' })) {
        if ($tok -ceq 'x') {
            $readings.Add((New-Reading $false 0 0 0))
        } elseif ($tok -cmatch '^p([0-9]+)\.([0-9]+)$') {
            $readings.Add((New-Reading $false ([int]$Matches[1]) 0 ([int]$Matches[2])))
        } elseif ($tok -cmatch '^s([0-9]+)\.([0-9]+)\.([0-9]+)$') {
            $readings.Add((New-Reading $true ([int]$Matches[1]) ([int]$Matches[2]) ([int]$Matches[3])))
        } else {
            throw ('a bad poll token in ' + $f[0] + ': ' + $tok)
        }
    }
    $baseKnown = ($f[2] -ne 'none')
    $base = 0
    if ($baseKnown) { $base = [int]$f[2] }
    $out = $stopLeg::Verdict([int]$f[1], [bool]$baseKnown, [int]$base, $readings)
    $wantText = 'NC'
    if ($out.Verdict -ceq 'ACKNOWLEDGED') { $wantText = 'ACK' }
    $afterText = [string]$out.CountAfter
    if ($out.CountAfter -lt 0) { $afterText = 'none' }
    $ok = ($wantText -ceq $f[4]) -and ($afterText -ceq $f[5])
    if (-not $ok) { $rowFails++ }
    Check $ok ('vector ' + $f[0]) ('the C# gives ' + $wantText + ' ' + $afterText + ', the file says ' + $f[4] + ' ' + $f[5])
}
Check (($rows -ge 18) -and ($rowFails -eq 0)) ('the vectors replay: ' + $rows + ' rows, ' + $rowFails + ' not matched')

# ------------------------------------------------------------ the python of the loopback cases
$python = Find-HeadPython
Check ($python -ne '') 'a Python 3.8 or later is found for the mock PLC cases' 'tried python3, python and C:\Python314\python.exe'

# ------------------------------------------------------------ (6) no stop door: NOT_SENT at once, and the nudge
$stopLeg::Reset()
$probeUdp = New-Object System.Net.Sockets.UdpClient -ArgumentList 0
try {
    $probeUdp.Client.ReceiveTimeout = 2000
    $nudgePort = ([System.Net.IPEndPoint]$probeUdp.Client.LocalEndPoint).Port
    $stopLeg::SetNudgePort($nudgePort)
    $fireNone = $stopLeg::Fire('door')
    Check ($fireNone -ceq 'NOT_SENT') 'with no stop door the fire is NOT_SENT'
    Check ($stopLeg::LastOutcome.Verdict -ceq 'NOT SENT') 'the NOT_SENT verdict is published at once'
    $ep = New-Object System.Net.IPEndPoint -ArgumentList @([System.Net.IPAddress]::Any, 0)
    $bytes = $probeUdp.Receive([ref]$ep)
    $nudgeText = [System.Text.Encoding]::ASCII.GetString($bytes)
    Check ($nudgeText -ceq ('STOPPED src=door fire=' + $stopLeg::LatestSeq)) 'the nudge is sent, as STOPPED src=door fire=<n>, before the write is judged' ('it was: ' + $nudgeText)
    $fireBad = $stopLeg::Fire('bogus')
    $bytes2 = $probeUdp.Receive([ref]$ep)
    $nudgeText2 = [System.Text.Encoding]::ASCII.GetString($bytes2)
    Check (($fireBad -ceq 'NOT_SENT') -and ($nudgeText2 -ceq ('STOPPED src=unknown fire=' + $stopLeg::LatestSeq))) 'an unknown source is recorded as unknown' ('it was: ' + $nudgeText2)
    Check ($stopLeg::Nudges -ge 2) 'both nudges were counted as sent'
} catch {
    'FAIL (6) the nudge cases threw: ' + $_.Exception.Message
    $script:fails++
    $script:total++
} finally {
    $probeUdp.Close()
}

if ($python -ne '') {
    # ------------------------------------------------------------ (7) a fire does not wait; the keeper's verdicts on the mock
    $stub = $null
    try {
        $stopLeg::Reset()
        $stub = Start-StubPlc $python 'cleared_at_boot'
        $stopLeg::SetEndpoint('127.0.0.1', $stub.Port)
        $stopLeg::Step(0)
        Check ($stopLeg::LinkUp) 'the stop door connects to the mock PLC on 127.0.0.1'
        $fireNoKeeper = $stopLeg::Fire('door')
        Check ($fireNoKeeper -ceq 'SENT') 'with the door connected and no keeper running, the fire is SENT'
        Check (-not $stopLeg::WaitForVerdict(50)) 'Fire published no verdict: it read no reply and waited for none'
        Check (-not $stopLeg::KeeperRunning) 'no keeper thread was started for that check'
    } catch {
        'FAIL (7) the fire-without-keeper case threw: ' + $_.Exception.Message
        $script:fails++
        $script:total++
    } finally {
        $stopLeg::Reset()
        Stop-StubPlc $stub
    }

    try {
        $stub = Start-StubPlc $python 'cleared_at_boot'
        $stopLeg::Reset()
        $stopLeg::SetEndpoint('127.0.0.1', $stub.Port)
        $stopLeg::StartKeeper()
        Check (Wait-Until { [SmtHeadPlc.V1.HeadPlcStopLeg]::LinkUp } 3000) 'the keeper connects to the mock PLC'
        $fireOn = $stopLeg::Fire('door')
        Check (($fireOn -ceq 'SENT') -or ($fireOn -ceq 'COALESCED')) 'a fire on the mock is SENT or COALESCED' ('it was ' + $fireOn)
        $gotVerdict = $stopLeg::WaitForVerdict(3000)
        Check $gotVerdict 'the keeper publishes a verdict within 3 s'
        $v = $stopLeg::LastOutcome
        Check (($null -ne $v) -and ($v.Seq -eq $stopLeg::LatestSeq) -and ($v.Verdict -ceq 'ACKNOWLEDGED')) 'the mock latches the stop: ACKNOWLEDGED for the latest fire' ('verdict ' + $(if ($null -ne $v) { $v.Verdict } else { 'none' }))
        Check (($null -ne $v) -and ($v.CountAfter -ge 1)) 'the verdict carries the consumed count'
        [void]$stopLeg::StopKeeper()
    } catch {
        'FAIL (7) the keeper case threw: ' + $_.Exception.Message
        $script:fails++
        $script:total++
    } finally {
        $stopLeg::Reset()
        Stop-StubPlc $stub
    }

    try {
        $stub = Start-StubPlc $python 'cleared_at_boot'
        $stopLeg::Reset()
        $stopLeg::SetEndpoint('127.0.0.1', $stub.Port)
        $stopLeg::StartKeeper()
        [void](Wait-Until { [SmtHeadPlc.V1.HeadPlcStopLeg]::LinkUp } 3000)
        $before = $stopLeg::WritesSent
        $stopLeg::TestHoldSendLock(200)
        $fireHeld = $stopLeg::Fire('main')
        Check ($fireHeld -ceq 'COALESCED') 'a fire made while the send lock is held is COALESCED' ('it was ' + $fireHeld)
        $gotHeld = $stopLeg::WaitForVerdict(3000)
        Check $gotHeld 'the coalesced fire gets a verdict once the lock is free'
        $vHeld = $stopLeg::LastOutcome
        Check (($null -ne $vHeld) -and ($vHeld.Verdict -ceq 'ACKNOWLEDGED')) 'the coalesced stop is ACKNOWLEDGED'
        Check (($stopLeg::WritesSent - $before) -eq 1) 'the coalesced write went out exactly once' ('writes sent: ' + ($stopLeg::WritesSent - $before))
        [void]$stopLeg::StopKeeper()
    } catch {
        'FAIL (7) the coalesced case threw: ' + $_.Exception.Message
        $script:fails++
        $script:total++
    } finally {
        $stopLeg::Reset()
        Stop-StubPlc $stub
    }

    try {
        $stub = Start-StubPlc $python 'cleared_at_boot no_stop_latch'
        $stopLeg::Reset()
        $stopLeg::SetEndpoint('127.0.0.1', $stub.Port)
        $stopLeg::StartKeeper()
        [void](Wait-Until { [SmtHeadPlc.V1.HeadPlcStopLeg]::LinkUp } 3000)
        $stopLeg::Fire('door') | Out-Null
        $gotNc = $stopLeg::WaitForVerdict(3000)
        Check $gotNc 'with no_stop_latch the keeper still publishes a verdict'
        $vNc = $stopLeg::LastOutcome
        Check (($null -ne $vNc) -and ($vNc.Verdict -ceq 'SENT NOT CONFIRMED')) 'with no_stop_latch the verdict is SENT NOT CONFIRMED (the latch is not set)'
        Check (($null -ne $vNc) -and ($vNc.CountAfter -ge 1)) 'with no_stop_latch the count moved, and the verdict says so'
        [void]$stopLeg::StopKeeper()
    } catch {
        'FAIL (7) the no_stop_latch case threw: ' + $_.Exception.Message
        $script:fails++
        $script:total++
    } finally {
        $stopLeg::Reset()
        Stop-StubPlc $stub
    }
} else {
    'SKIP (7) the mock PLC cases need Python, and none was found'
}

# ------------------------------------------------------------ (8) the fake clock, and a listener that never answers
$lst = $null
try {
    $stopLeg::Reset()
    $lst = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
    $lst.Start()
    $lport = ([System.Net.IPEndPoint]$lst.LocalEndpoint).Port
    $stopLeg::SetEndpoint('127.0.0.1', $lport)
    $stopLeg::Step(0)
    Check ($stopLeg::LinkUp) 'the fake-clock stop door connects to the silent listener'
    $acc = $lst.AcceptSocket()
    Reset-Requests
    $fireSilent = $stopLeg::Fire('door')
    Check ($fireSilent -ceq 'SENT') 'the fake-clock fire is SENT'
    $silentSeq = $stopLeg::LatestSeq
    $stopLeg::Step(10)
    $inside = $false
    foreach ($t in @(30, 60, 90, 120, 150, 159)) {
        $stopLeg::Step($t)
        if ($stopLeg::WaitForVerdict(0)) { $inside = $true }
    }
    Check (-not $inside) 'no verdict inside the 150 ms window'
    Check ($stopLeg::Resends -eq 1) 'one resend after 50 ms with no reply (pending decision 16)' ('resends: ' + $stopLeg::Resends)
    $stopLeg::Step(160)
    Check ($stopLeg::WaitForVerdict(0)) 'the window closes with a verdict'
    $vSilent = $stopLeg::LastOutcome
    Check (($null -ne $vSilent) -and ($vSilent.Verdict -ceq 'SENT NOT CONFIRMED')) 'the window closes with SENT NOT CONFIRMED'
    Check (($null -ne $vSilent) -and ($vSilent.CountAfter -eq -1) -and ($vSilent.Seq -eq $silentSeq)) 'no count was read, and the verdict is for the fire that was sent'
    $stopLeg::Step(400)
    $stopLeg::Step(500)
    $reqsSilent = Get-NewRequests $acc
    Check ((Count-StopWrites $reqsSilent) -eq 2) 'exactly two STOP_REQ writes reached the door: the fire and its one resend' ('writes: ' + (Count-StopWrites $reqsSilent))
    Check ((Count-StatusReads $reqsSilent) -ge 8) 'the readback took its eight polls' ('STATUS reads: ' + (Count-StatusReads $reqsSilent))
    # Report item r1-74: the bytes the C# put on the socket, whole, against the frames plc_link builds (all but the transaction id, which must not be zero).
    $wireWrites = @($reqsSilent | Where-Object { $_.Fc -eq 6 })
    $wireStatus = @($reqsSilent | Where-Object { ($_.Fc -eq 3) -and ($_.Addr -eq 100) })
    $wireBad = New-Object System.Collections.ArrayList
    foreach ($wr in $wireWrites) { if ((Get-FrameTail ([string]$wr.Hex)) -cne (Get-FrameTail ([string]$frameVec['stop_write']))) { [void]$wireBad.Add('write ' + [string]$wr.Hex) } }
    foreach ($wr in $wireStatus) { if ((Get-FrameTail ([string]$wr.Hex)) -cne (Get-FrameTail ([string]$frameVec['status_read']))) { [void]$wireBad.Add('status read ' + [string]$wr.Hex) } }
    Check (($wireWrites.Count -ge 2) -and ($wireStatus.Count -ge 8) -and ($wireBad.Count -eq 0)) 'every STOP_REQ write and STATUS read the C# put on the socket equals the frame plc_link builds, in all but the transaction id' (($wireBad) -join '; ')
    $zeroTid = @(@($wireWrites) + @($wireStatus) | Where-Object { ([string]$_.Hex).Substring(0, 4) -ceq '0000' })
    Check ($zeroTid.Count -eq 0) 'no request on the wire has transaction id 0'
    $acc.Close()
} catch {
    'FAIL (8) the silent-listener case threw: ' + $_.Exception.Message
    $script:fails++
    $script:total++
} finally {
    $stopLeg::Reset()
    if ($null -ne $lst) { $lst.Stop() }
}

# ------------------------------------------------------------ (8b) three unanswered liveness reads mark the link down
$lst = $null
try {
    $stopLeg::Reset()
    $lst = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
    $lst.Start()
    $lport = ([System.Net.IPEndPoint]$lst.LocalEndpoint).Port
    $stopLeg::SetEndpoint('127.0.0.1', $lport)
    $stopLeg::Step(0)
    $acc = $lst.AcceptSocket()
    Reset-Requests
    $stopLeg::Step(250)
    Check ($stopLeg::LinkUp) 'one unanswered liveness read does not mark the link down'
    $stopLeg::Step(1000)
    $stopLeg::Step(1250)
    Check ($stopLeg::LinkUp) 'two unanswered liveness reads do not mark the link down'
    $stopLeg::Step(2000)
    $stopLeg::Step(2250)
    Check (-not ($stopLeg::LinkUp)) 'three unanswered liveness reads mark the link down'
    Check ($stopLeg::LastError -like '*liveness*') 'the link-down reason names the liveness reads'
    $reqsLive = Get-NewRequests $acc
    Check ((Count-StatusReads $reqsLive) -ge 3) 'the liveness reads were one second apart and read D100' ('D100 reads: ' + (Count-StatusReads $reqsLive))
    $acc.Close()
} catch {
    'FAIL (8b) the liveness case threw: ' + $_.Exception.Message
    $script:fails++
    $script:total++
} finally {
    $stopLeg::Reset()
    if ($null -ne $lst) { $lst.Stop() }
}

# ------------------------------------------------------------ (10) combined review fixes: a negative clock, the nudge sources, inheritance
# Items r1-7, r1-32 and r1-40 of docs/SAFETY-RESIDUALS.md (2026-11-05, headplc). Each check that depends on the C# text is also run on a variant of the source that has the old
# behaviour, compiled under a namespace of its own, and must fail there. Loopback only.
function ConvertTo-WrappedTick([long]$v) {
    return [int]((((($v + 2147483648) % 4294967296) + 4294967296) % 4294967296) - 2147483648)
}

function New-LegVariant([string]$from, [string]$to, [string]$tag) {
    $cnt = ([regex]::Matches($src, [regex]::Escape($from))).Count
    if ($cnt -ne 1) { throw ('the variant anchor occurs ' + $cnt + ' times: ' + $from) }
    $ns = 'SmtHeadPlc.' + $tag
    $text = $src.Replace($from, $to).Replace('namespace SmtHeadPlc.V1 {', 'namespace ' + $ns + ' {')
    Add-Type -TypeDefinition $text -Language CSharp -IgnoreWarnings
    return (($ns + '.HeadPlcStopLeg') -as [type])
}

# True when the stop door connects at a millisecond clock of int.MinValue / 2 (the second half of the 49.7-day cycle of Environment.TickCount).
function Test-NegativeClockConnect($leg) {
    $lst = $null
    $up = $false
    try {
        $leg::Reset()
        $lst = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
        $lst.Start()
        $lport = ([System.Net.IPEndPoint]$lst.LocalEndpoint).Port
        $leg::SetEndpoint('127.0.0.1', $lport)
        $leg::Step([int]([int]::MinValue / 2))
        $up = [bool]$leg::LinkUp
    } finally {
        $leg::Reset()
        if ($null -ne $lst) { $lst.Stop() }
    }
    return $up
}

# True when the nudge for each of the given sources reads STOPPED src=<want>.
function Get-NudgeSources($leg, [string[]]$names) {
    $got = @{}
    $udp = New-Object System.Net.Sockets.UdpClient -ArgumentList 0
    try {
        $udp.Client.ReceiveTimeout = 2000
        $leg::Reset()
        $leg::SetNudgePort(([System.Net.IPEndPoint]$udp.Client.LocalEndPoint).Port)
        $ep = New-Object System.Net.IPEndPoint -ArgumentList @([System.Net.IPAddress]::Any, 0)
        foreach ($n in $names) {
            [void]$leg::Fire($n)
            $b = $udp.Receive([ref]$ep)
            $t = [System.Text.Encoding]::ASCII.GetString($b)
            $m = [regex]::Match($t, '^STOPPED src=([a-z_]+) fire=[0-9]+$')
            $got[$n] = $(if ($m.Success) { $m.Groups[1].Value } else { '?' + $t })
        }
    } finally {
        $leg::Reset()
        $udp.Close()
    }
    return $got
}

try {
    # r1-7: the stop door connects at a negative clock, and the backoff compare survives the wrap at int.MaxValue.
    Check (Test-NegativeClockConnect $stopLeg) 'r1-7: the stop door connects when the millisecond clock is int.MinValue / 2 (a PC up 25 to 49.7 days)'
    $oldClock = New-LegVariant 'if (!connectNow && unchecked(now - nextConnectMs) < 0) return;' 'if (unchecked(now - nextConnectMs) < 0) return;' 'Mut71'
    Check (($null -ne $oldClock) -and (-not (Test-NegativeClockConnect $oldClock))) 'r1-7: (mutant) with the old test of the clock alone the stop door does not connect at that clock, and the check above kills it'

    $lst = $null
    try {
        $stopLeg::Reset()
        $lst = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
        $lst.Start()
        $lport = ([System.Net.IPEndPoint]$lst.LocalEndpoint).Port
        $stopLeg::SetEndpoint('127.0.0.1', $lport)
        $b0 = [int]::MaxValue - 1000
        $stopLeg::Step($b0)
        Check ($stopLeg::LinkUp) 'r1-7: the stop door connects at int.MaxValue - 1000'
        $acc = $lst.AcceptSocket()
        foreach ($d in @(250, 1000, 1250, 2000, 2250)) { $stopLeg::Step((ConvertTo-WrappedTick ([long]$b0 + $d))) }
        Check (-not $stopLeg::LinkUp) 'r1-7: three unanswered liveness reads mark the link down across the wrap of the clock'
        $stopLeg::Step((ConvertTo-WrappedTick ([long]$b0 + 2300)))
        $stopLeg::Step((ConvertTo-WrappedTick ([long]$b0 + 2400)))
        Check (-not $stopLeg::LinkUp) 'r1-7: ... and the backoff holds the reconnect for its 500 ms'
        $stopLeg::Step((ConvertTo-WrappedTick ([long]$b0 + 2900)))
        Check ($stopLeg::LinkUp) 'r1-7: ... and the stop door reconnects once the backoff has passed, across the wrap'
        $acc.Close()
    } finally {
        $stopLeg::Reset()
        if ($null -ne $lst) { $lst.Stop() }
    }

    # r1-32: the nudge of every fire site is one the sidecar accepts.
    $want = @{ door = 'door'; main = 'main'; resolve_stale = 'main'; arm_readback = 'main'; arm_unconfirmed = 'main'; arm_leg_down = 'main'; arm_error = 'main'; bogus = 'unknown' }
    $got = Get-NudgeSources $stopLeg @($want.Keys)
    $badNames = @()
    foreach ($k in $want.Keys) { if ([string]$got[$k] -cne [string]$want[$k]) { $badNames += ($k + ' -> ' + [string]$got[$k]) } }
    Check ($badNames.Count -eq 0) 'r1-32: the nudge for door, main and each internal fire source reads src=door or src=main, and an unlisted name stays unknown' (($badNames) -join '; ')
    $noMap = New-LegVariant 'if (src == "resolve_stale" || src == "arm_readback" || src == "arm_unconfirmed" || src == "arm_leg_down" || src == "arm_error") return "main";' '' 'Mut32'
    $gotOld = Get-NudgeSources $noMap @('resolve_stale', 'arm_readback')
    Check (($null -ne $noMap) -and ([string]$gotOld['resolve_stale'] -ceq 'unknown') -and ([string]$gotOld['arm_readback'] -ceq 'unknown')) 'r1-32: (mutant) with no mapping both internal sources are sent as unknown, which the sidecar drops, and the check above kills it'

    # ... and every source name a fire site in the code passes is in that list (a new site that is not listed fails here, not on a machine).
    $siteNames = @{}
    foreach ($fn in @('headplc.ps1', 'webui-server.ps1')) {
        $tk = $null
        $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $fn), [ref]$tk, [ref]$er)
        $cmds = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($c in $cmds) {
            $cn = [string]$c.GetCommandName()
            if (($cn -ceq 'Invoke-HeadPlcStopFire') -or ($cn -ceq 'Complete-HeadPlcArmFailure') -or ($cn -ceq 'Invoke-StopHeadPlcFire')) {
                $last = $c.CommandElements[$c.CommandElements.Count - 1]
                if ($last -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $siteNames[[string]$last.Value] = $true }
            }
        }
    }
    $unlisted = @($siteNames.Keys | Where-Object { -not $want.ContainsKey([string]$_) })
    Check (($siteNames.Count -ge 4) -and ($unlisted.Count -eq 0)) ('r1-32: every literal source a fire site passes is one the nudge test above covers (' + (($siteNames.Keys | Sort-Object) -join ', ') + ')') (($unlisted) -join ', ')

    # r1-40: the helper answers a bool on every platform and never throws; it can change the flag only on Windows.
    $sk = New-Object System.Net.Sockets.Socket -ArgumentList ([System.Net.Sockets.AddressFamily]::InterNetwork), ([System.Net.Sockets.SocketType]::Stream), ([System.Net.Sockets.ProtocolType]::Tcp)
    try {
        $ni = $stopLeg::NoInherit($sk)
        $onWindows = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
        Check (($ni -is [bool]) -and ($ni -eq $onWindows)) ('r1-40: NoInherit answers ' + $onWindows + ' here and does not throw (it can clear the inherit flag only on Windows, where this was not run)')
        Check (-not $stopLeg::NoInherit($null)) 'r1-40: NoInherit of no socket is false'
    } finally {
        $sk.Close()
    }
} catch {
    'FAIL (10) the combined review cases threw: ' + $_.Exception.Message
    $script:fails++
    $script:total++
} finally {
    $stopLeg::Reset()
}

# ------------------------------------------------------------ (10b) report item r1-74: the frame builders, one byte changed at a time (compiled under a namespace of their own)
$frameMutants = @(
    @{ n = 'a unit id of 2'; from = 'f[6] = 1;'; to = 'f[6] = 2;'; tag = 'Mut74a' },
    @{ n = 'a protocol word of 1'; from = 'f[3] = 0;'; to = 'f[3] = 1;'; tag = 'Mut74b' },
    @{ n = 'a length of 7'; from = 'f[5] = 6;'; to = 'f[5] = 7;'; tag = 'Mut74c' },
    @{ n = 'function code 4 for a read'; from = 'f[7] = 3;'; to = 'f[7] = 4;'; tag = 'Mut74d' },
    @{ n = 'function code 5 for a write'; from = 'f[7] = 6;'; to = 'f[7] = 5;'; tag = 'Mut74e' },
    @{ n = 'a register offset of 1 on the address'; from = 'f[9] = (byte)addr;'; to = 'f[9] = (byte)(addr + 1);'; tag = 'Mut74f' },
    @{ n = 'a status read of 23 words'; from = 'public const int RegStatusCount = 24;'; to = 'public const int RegStatusCount = 23;'; tag = 'Mut74g' },
    @{ n = 'a stop register of D140'; from = 'public const int RegStopReq = 141;'; to = 'public const int RegStopReq = 140;'; tag = 'Mut74h' }
)
foreach ($fv in $frameMutants) {
    $leg74 = $null
    $built74 = $true
    try { $leg74 = New-LegVariant ([string]$fv.from) ([string]$fv.to) ([string]$fv.tag) } catch { $built74 = $false }
    $found74 = @()
    if ($null -ne $leg74) { $found74 = @(Get-FrameProblems $leg74) }
    Check ($built74 -and ($null -ne $leg74) -and ($found74.Count -ge 1)) ('r1-74: (mutant) ' + [string]$fv.n + ' in the C# frames is caught by the whole-frame comparison') ((@($found74) | Select-Object -First 1) -join '')
}

# ------------------------------------------------------------ (9) step S6: only headplc.ps1 names the stop leg's type
$callers = @()
$leakers = @()
foreach ($pf in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.ps1')) {
    if (($pf.FullName -match '[\\/]\.git[\\/]') -or ($pf.Name -eq 'test_head_plc_stop_leg.ps1') -or ($pf.Name -eq 'headplc.ps1')) { continue }
    $pfText = [System.IO.File]::ReadAllText($pf.FullName)
    if ($pfText.Contains('HeadPlcStopLeg]::') -or $pfText.Contains('SmtHeadPlc.V1.HeadPlcStopLeg')) { $callers += $pf.Name }
    if ($pf.Name -eq 'webui-server.ps1') {
        $wStart = $pfText.IndexOf('$stopSentinelWorker = {')
        $wEnd = -1
        if ($wStart -ge 0) { $wEnd = $pfText.IndexOf("`n}`n", $wStart) }
        if (($wStart -lt 0) -or ($wEnd -lt 0)) { $leakers += 'the door worker was not found' }
        else {
            $wText = $pfText.Substring($wStart, $wEnd - $wStart)
            if ($wText.Contains('HeadPlcStopLeg') -or $wText.Contains('Add-Type')) { $leakers += 'the door worker names the type or Add-Type' }
        }
    }
}
Check ($callers.Count -eq 0) 'no other .ps1 file names the stop leg by its type (steps S5 and S6)' (($callers) -join ', ')
Check ($leakers.Count -eq 0) 'the second stop door worker names neither the leg type nor Add-Type (step S6)' (($leakers) -join ', ')

# ------------------------------------------------------------ the verdict
$stopLeg::Reset()
"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
if ($script:fails -gt 0) { exit 1 }
exit 0
