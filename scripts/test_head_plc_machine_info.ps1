# Step S13 (docs/HEAD-BACKEND.md section 8.2, rows 7 and 8; docs/SAFETY-RESIDUALS.md, step S13; pending decision 14): the head_backend field of
# /api/machine and the head row of link_up under a head-PLC backend. Nothing here sends to any machine address, opens a socket or starts a process:
# the functions are loaded from their files by their syntax trees, the route bodies run against stubs, and the only file read is a temporary
# head-backend.json that this test writes and removes.
#
#   (1) Get-HeadPlcAddress: the host is the plc.host literal IPv4 address or '', the port is a whole number from 1 to 65535 or 0, a file that cannot
#       be read gives '' and 0, the answer is kept per path (a failure too), and another path is read afresh.
#   (2) Get-HeadPlcMachineInfo: under plc-sim, plc-bench, plc-t13 and plc-machine it carries the address and 'head PLC <host>:<port>'; under refused
#       (and any other kind) it reads no file and carries '' and 0; the nozzle count is capped at eight; parked is 5 and 7 (decision 17, option A).
#   (3) Get-HeadPlcLinkRow: Up only for a fresh status on a link that is up, Link down for no link, a stale status or a link that is down, Contract
#       refused for a bad contract (before Up), and Not started for plc-t13, plc-machine and refused whatever link state is left over. It never says
#       the vendor boards' "Unknown (UDP, unacknowledged)".
#   (4) The /api/machine route body, run against stubs: under vendor-udp (and with no backend set) head_backend names the vendor board at port 2000
#       with the count capped at twelve and nothing parked; under every other backend (the house test: refused counts, a different case counts) it
#       is the PLC's, capped at eight, with 5 and 7 parked, and head_controller names the PLC. If Get-HeadPlcMachineInfo is missing or throws, the
#       PLC cap and no address are given, never the vendor's. nozzles stays 12.
#   (5) The link_up head row block that runs after the table is built: under vendor-udp the vendor row is not touched; under any other backend it
#       is the head PLC row, Unknown when the function is missing or throws; and the status route refreshes it once, behind the backend test and the
#       function guard, in a try, before the answer is sent.
#   (6) A mutant for each check that a one-line edit of the code can defeat: the text is edited and the checks must fail.
#
# WARNING A green run says that the host code does what it intends against these stubs. A field and a row are labels for an operator, not safety
# indications: Up does not mean that a stop reaches a device, a nozzle is where it is believed to be, or anything is enforced. The standing residuals
# are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
# acknowledge nothing; the effect of 106r on a Z lift is unproven; a Z height under the head PLC is a belief, not a measurement.
#
#   pwsh -NoProfile -File scripts/test_head_plc_machine_info.ps1                                   (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_machine_info.ps1   (the machine PC)
param([string]$ServerPath = '', [string]$HeadPath = '')
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($ServerPath)) { $ServerPath = Join-Path $Root 'webui-server.ps1' }
if ([string]::IsNullOrEmpty($HeadPath)) { $HeadPath = Join-Path $Root 'headplc.ps1' }

$script:fails = 0
$script:total = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}
function Read-Tree([string]$path) {
    $tk = $null
    $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $n = 0
    if ($null -ne $er) { $n = @($er).Count }
    return [pscustomobject]@{ Tree = $tree; Errors = $n }
}
function Get-TopFnText($tree, [string]$name) {
    $hits = @($tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $name) })
    if ($hits.Count -ne 1) { return '' }
    return [string]$hits[0].Extent.Text
}
function Get-TopAssignText($tree, [string]$left) {
    $hits = @($tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($_.Left.Extent.Text -ceq $left) })
    if ($hits.Count -ne 1) { return '' }
    return [string]$hits[0].Extent.Text
}
function Get-Once([string]$text, [string]$needle) {
    return (($text.Length - $text.Replace($needle, '').Length) / [Math]::Max(1, $needle.Length))
}

$srvParsed = Read-Tree $ServerPath
$hpParsed = Read-Tree $HeadPath
Check (($srvParsed.Errors -eq 0) -and ($hpParsed.Errors -eq 0)) '(0) webui-server.ps1 and headplc.ps1 parse with no error'

# The head functions the three S13 functions call, in one text. Each must be defined once.
$hpNames = @('Get-HeadPropertyValue', 'Test-HeadIpv4Literal', 'Get-HeadPlcEffectiveNozzleCount', 'Test-HeadPlcStStale', 'Get-HeadPlcProblem', 'Get-HeadPlcAddress', 'Get-HeadPlcMachineInfo', 'Get-HeadPlcLinkRow')
$hpParts = New-Object System.Collections.ArrayList
$hpMissing = New-Object System.Collections.ArrayList
foreach ($nm in $hpNames) {
    $t = Get-TopFnText $hpParsed.Tree $nm
    if ($t -eq '') { [void]$hpMissing.Add($nm) } else { [void]$hpParts.Add($t) }
}
$hpText = ($hpParts.ToArray()) -join "`n"
$parkedAssign = Get-TopAssignText $hpParsed.Tree '$script:HeadPlcParkedNozzles'
Check (($hpMissing.Count -eq 0) -and ($parkedAssign -ne '')) '(0) the head functions and the parked-nozzle list are each defined once in headplc.ps1' ($hpMissing -join ', ')
Check ($parkedAssign -ceq '$script:HeadPlcParkedNozzles = @(5, 7)') '(0) the parked nozzles are 5 and 7 (decision 17, option A)' $parkedAssign

# The commands the three S13 functions call: a fixed set, and none of them sends, writes, waits or starts anything.
$s13Calls = New-Object System.Collections.ArrayList
foreach ($nm in @('Get-HeadPlcAddress', 'Get-HeadPlcMachineInfo', 'Get-HeadPlcLinkRow')) {
    $fnAst = @($hpParsed.Tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $nm) })
    if ($fnAst.Count -eq 1) {
        foreach ($c in @($fnAst[0].FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            [void]$s13Calls.Add([string]$c.GetCommandName())
        }
    }
}
$wantCalls = @('ConvertFrom-Json', 'Get-HeadPlcAddress', 'Get-HeadPlcEffectiveNozzleCount', 'Get-HeadPlcMachineInfo', 'Get-HeadPlcProblem', 'Get-HeadPropertyValue', 'New-Object', 'Test-HeadIpv4Literal')
$gotCalls = @($s13Calls.ToArray() | Sort-Object -Unique)
Check ((($gotCalls -join ',') -ceq ($wantCalls -join ',')) -and ($hpParts.Count -eq $hpNames.Count)) '(0) the three S13 functions call only the read-only helpers and the JSON reader' ('got: ' + ($gotCalls -join ', '))

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('s13info_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
function Write-Hb([string]$name, [string]$text, [bool]$bom = $false) {
    $p = Join-Path $tmp $name
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($bom)))
    return $p
}
$script:headBackend = ''
$script:headLink = $null
$script:headPlcInfoCache = $null
function New-Link([bool]$up, [bool]$contractBad, [double]$ageMs, [double]$recvMs) {
    return @{ linkUp = $up; contractBad = $contractBad; st = @{ ageMs = $ageMs; recvMs = $recvMs } }
}
function Get-Json($o) { return (ConvertTo-Json -InputObject $o -Depth 6 -Compress) }

# ---- (1)(2)(3) the three functions, by value, against a given text of them ----
function Invoke-InfoCases([string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    . ([scriptblock]::Create($fnText))
    . ([scriptblock]::Create($parkedAssign))
    $good = Write-Hb 'good.json' '{"schema":1,"head":{"backend":"plc-bench"},"plc":{"host":"192.0.2.50","port":5465}}'
    $addrCases = @(
        @{ n = 'a literal address and a port'; path = $good; h = '192.0.2.50'; p = 5465 },
        @{ n = 'a UTF-8 BOM'; path = (Write-Hb 'bom.json' '{"schema":1,"head":{"backend":"plc-bench"},"plc":{"host":"192.0.2.51","port":5466}}' $true); h = '192.0.2.51'; p = 5466 },
        @{ n = 'a host name is not a literal'; path = (Write-Hb 'a1.json' '{"plc":{"host":"plc.local","port":5465}}'); h = ''; p = 5465 },
        @{ n = 'an octet above 255'; path = (Write-Hb 'a2.json' '{"plc":{"host":"192.0.2.300","port":5465}}'); h = ''; p = 5465 },
        @{ n = 'a host that is a number'; path = (Write-Hb 'a3.json' '{"plc":{"host":5,"port":5465}}'); h = ''; p = 5465 },
        @{ n = 'port 0'; path = (Write-Hb 'a4.json' '{"plc":{"host":"192.0.2.50","port":0}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'port 65536'; path = (Write-Hb 'a5.json' '{"plc":{"host":"192.0.2.50","port":65536}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'port 65535'; path = (Write-Hb 'a6.json' '{"plc":{"host":"192.0.2.50","port":65535}}'); h = '192.0.2.50'; p = 65535 },
        @{ n = 'port 1'; path = (Write-Hb 'a7.json' '{"plc":{"host":"192.0.2.50","port":1}}'); h = '192.0.2.50'; p = 1 },
        @{ n = 'a negative port'; path = (Write-Hb 'a8.json' '{"plc":{"host":"192.0.2.50","port":-5}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'a fractional port'; path = (Write-Hb 'a9.json' '{"plc":{"host":"192.0.2.50","port":5465.5}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'a port that is text'; path = (Write-Hb 'a10.json' '{"plc":{"host":"192.0.2.50","port":"abc"}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'no port'; path = (Write-Hb 'a11.json' '{"plc":{"host":"192.0.2.50"}}'); h = '192.0.2.50'; p = 0 },
        @{ n = 'no plc object'; path = (Write-Hb 'a12.json' '{"schema":1}'); h = ''; p = 0 },
        @{ n = 'plc is not an object'; path = (Write-Hb 'a13.json' '{"plc":"192.0.2.50"}'); h = ''; p = 0 },
        @{ n = 'not JSON'; path = (Write-Hb 'a14.json' '{not json'); h = ''; p = 0 },
        @{ n = 'an empty file'; path = (Write-Hb 'a15.json' ''); h = ''; p = 0 },
        @{ n = 'no file'; path = (Join-Path $tmp 'absent.json'); h = ''; p = 0 },
        @{ n = 'a directory where a file is expected'; path = $tmp; h = ''; p = 0 }
    )
    foreach ($c in $addrCases) {
        $script:headPlcInfoCache = $null
        $a = $null
        try { $a = Get-HeadPlcAddress $c.path } catch { [void]$bad.Add('address [' + $c.n + '] threw: ' + $_.Exception.Message); continue }
        if (([string]$a.host -cne [string]$c.h) -or ([int]$a.port -ne [int]$c.p)) { [void]$bad.Add('address [' + $c.n + ']: got ' + [string]$a.host + ' / ' + [string]$a.port) }
    }
    # Kept per path: a failure is kept too, and the same path is not read again; another path is read afresh.
    $script:headPlcInfoCache = $null
    $keep = Join-Path $tmp 'keep.json'
    [System.IO.File]::WriteAllText($keep, '{broken', (New-Object System.Text.UTF8Encoding($false)))
    $first = Get-HeadPlcAddress $keep
    [System.IO.File]::WriteAllText($keep, '{"plc":{"host":"192.0.2.60","port":6000}}', (New-Object System.Text.UTF8Encoding($false)))
    $second = Get-HeadPlcAddress $keep
    if (([string]$first.host -cne '') -or ([string]$second.host -cne '') -or ([int]$second.port -ne 0)) { [void]$bad.Add('address: a path that failed is read again within one run') }
    $other = Get-HeadPlcAddress $good
    if (([string]$other.host -cne '192.0.2.50') -or ([int]$other.port -ne 5465)) { [void]$bad.Add('address: another path is not read afresh') }
    $again = Get-HeadPlcAddress $good
    if ([string]$again.host -cne '192.0.2.50') { [void]$bad.Add('address: the answer for a path is lost on the second call') }

    # Machine info, by kind.
    foreach ($k in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine')) {
        $script:headBackend = $k
        $script:headPlcInfoCache = $null
        $i = Get-HeadPlcMachineInfo $good 12
        if (([string]$i.kind -cne $k) -or ([string]$i.host -cne '192.0.2.50') -or ([int]$i.port -ne 5465) -or ([string]$i.controller -cne 'head PLC 192.0.2.50:5465') -or ([int]$i.nozzles_effective -ne 8)) { [void]$bad.Add('info [' + $k + ']: ' + (Get-Json $i)) }
        if (((Get-Json @($i.parked)) -cne '[5,7]')) { [void]$bad.Add('info [' + $k + ']: parked is not 5 and 7') }
    }
    foreach ($k in @('refused', 'vendor-udp', '', 'serial')) {
        $script:headBackend = $k
        $script:headPlcInfoCache = $null
        $i = Get-HeadPlcMachineInfo $good 12
        $want = 'head PLC (no address: head backend ' + $k + ')'
        if (([string]$i.host -cne '') -or ([int]$i.port -ne 0) -or ([string]$i.controller -cne $want) -or ($null -ne $script:headPlcInfoCache)) { [void]$bad.Add('info [' + $k + ']: a kind with no PLC address reads no file and carries none: ' + (Get-Json $i)) }
    }
    $script:headBackend = 'plc-sim'
    $script:headPlcInfoCache = $null
    $noAddr = Get-HeadPlcMachineInfo (Join-Path $tmp 'absent.json') 6
    if (([string]$noAddr.host -cne '') -or ([int]$noAddr.port -ne 0) -or ([string]$noAddr.controller -cne 'head PLC (no address: head backend plc-sim)') -or ([int]$noAddr.nozzles_effective -ne 6)) { [void]$bad.Add('info [plc-sim, no file]: ' + (Get-Json $noAddr)) }
    foreach ($pair in @(@(12, 8), @(9, 8), @(8, 8), @(7, 7), @(1, 1), @(0, 0), @(-2, 0))) {
        $script:headPlcInfoCache = $null
        $i = Get-HeadPlcMachineInfo $good $pair[0]
        if ([int]$i.nozzles_effective -ne [int]$pair[1]) { [void]$bad.Add('info: ' + [string]$pair[0] + ' nozzles gave ' + [string]$i.nozzles_effective + ', want ' + [string]$pair[1]) }
    }
    return @($bad.ToArray())
}
function Invoke-RowCases([string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    . ([scriptblock]::Create($fnText))
    . ([scriptblock]::Create($parkedAssign))
    $good = Join-Path $tmp 'good.json'
    $now = 10000.0
    $rowBoard = 'Head PLC (8-Z + 8-R + 8-Valves)'
    $linkCases = @(
        @{ n = 'no link started'; link = $null; want = 'Link down (no fresh status)' },
        @{ n = 'a fresh status on a link that is up'; link = (New-Link $true $false 20 ($now - 50)); want = 'Up (fresh status)' },
        @{ n = 'a status just inside the window'; link = (New-Link $true $false 100 ($now - 190)); want = 'Up (fresh status)' },
        @{ n = 'a stale status'; link = (New-Link $true $false 20 ($now - 400)); want = 'Link down (no fresh status)' },
        @{ n = 'a link that is down'; link = (New-Link $false $false 20 ($now - 50)); want = 'Link down (no fresh status)' },
        @{ n = 'no status yet'; link = @{ linkUp = $true; contractBad = $false; st = $null }; want = 'Link down (no fresh status)' },
        @{ n = 'a bad contract on a fresh link'; link = (New-Link $true $true 20 ($now - 50)); want = 'Contract refused (the PLC program does not match this software)' },
        @{ n = 'a bad contract on a link that is down'; link = (New-Link $false $true 20 ($now - 50)); want = 'Contract refused (the PLC program does not match this software)' }
    )
    foreach ($k in @('plc-sim', 'plc-bench')) {
        $script:headBackend = $k
        foreach ($c in $linkCases) {
            $script:headLink = $c.link
            $script:headPlcInfoCache = $null
            $r = $null
            try { $r = Get-HeadPlcLinkRow $good $now } catch { [void]$bad.Add('row [' + $k + ', ' + $c.n + '] threw: ' + $_.Exception.Message); continue }
            if (([string]$r.status -cne [string]$c.want) -or ([string]$r.board -cne $rowBoard) -or ([string]$r.ip -cne '192.0.2.50') -or ([int]$r.port -ne 5465)) { [void]$bad.Add('row [' + $k + ', ' + $c.n + ']: ' + (Get-Json $r)) }
        }
    }
    foreach ($k in @('plc-t13', 'plc-machine', 'refused')) {
        $script:headBackend = $k
        foreach ($c in @($linkCases[1], $linkCases[0], $linkCases[6])) {
            $script:headLink = $c.link
            $script:headPlcInfoCache = $null
            $r = Get-HeadPlcLinkRow $good $now
            if (([string]$r.status -cne ('Not started (head backend ' + $k + ')')) -or ([string]$r.board -cne $rowBoard)) { [void]$bad.Add('row [' + $k + ', ' + $c.n + ']: ' + (Get-Json $r)) }
        }
    }
    foreach ($k in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused')) {
        $script:headBackend = $k
        $script:headLink = (New-Link $true $false 20 ($now - 50))
        $script:headPlcInfoCache = $null
        $r = Get-HeadPlcLinkRow $good $now
        if ([string]$r.status -like '*UDP*') { [void]$bad.Add('row [' + $k + ']: carries the vendor boards statement: ' + [string]$r.status) }
    }
    $script:headLink = $null
    return @{ bad = @($bad.ToArray()) }
}
$fnBad = @(Invoke-InfoCases $hpText)
Check ($fnBad.Count -eq 0) '(1)(2) Get-HeadPlcAddress and Get-HeadPlcMachineInfo answer every case' ($fnBad -join '; ')
$rowBad = @((Invoke-RowCases $hpText).bad)
Check ($rowBad.Count -eq 0) '(3) Get-HeadPlcLinkRow answers every link state under every backend' ($rowBad -join '; ')

# ---- (4) the /api/machine route body ----
function Get-RouteBody([string]$path) {
    $n = $srvParsed.Tree.FindAll({ param($x) ($x -is [System.Management.Automation.Language.IfStatementAst]) -and ($x.Clauses[0].Item1.Extent.Text -ceq ('$urlPath -eq "' + $path + '"')) }, $true) | Select-Object -First 1
    if ($null -eq $n) { return '' }
    $t = [string]$n.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
$machineBody = Get-RouteBody '/api/machine'
$statusBody = Get-RouteBody '/api/status'
Check (($machineBody -ne '') -and ($statusBody -ne '')) '(4) the /api/machine and /api/status routes are found in webui-server.ps1'
$script:sent = $null
function Send-Json($o, $depth = 0) { $script:sent = $o }
function Invoke-MachineRoute([string]$body, [string]$fnText, [string]$mode, [string]$backend, [int]$count) {
    $script:headBackend = $backend
    $script:headPlcInfoCache = $null
    $script:sent = $null
    $ZmcIp = '192.0.2.3'
    $GantryIp = '192.0.2.1'
    $HeadIp = '192.0.2.2'
    $cal = @{ x = 1 }
    $headCfg = @{ nozzle_count = $count }
    $hbFile = Join-Path $tmp 'good.json'
    if ($mode -ceq 'real') {
        . ([scriptblock]::Create($fnText))
        . ([scriptblock]::Create($parkedAssign))
    }
    if ($mode -ceq 'throws') { function Get-HeadPlcMachineInfo([string]$p, $n) { throw 'stub: the machine info is not readable' } }
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($body)) })
    return $script:sent
}
function Invoke-MachineCases([string]$body, [string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    $keys = 'host,kind,nozzles_effective,parked,port'
    foreach ($b in @('', 'vendor-udp')) {
        foreach ($pair in @(@(12, 12), @(14, 12), @(6, 6), @(0, 0))) {
            $o = Invoke-MachineRoute $body $fnText 'real' $b $pair[0]
            $hb = $o.head_backend
            $gotKeys = (@($hb.Keys) | Sort-Object) -join ','
            if (($null -eq $hb) -or ([string]$hb.kind -cne 'vendor-udp') -or ([string]$hb.host -cne '192.0.2.2') -or ([int]$hb.port -ne 2000) -or ([int]$hb.nozzles_effective -ne [int]$pair[1]) -or (@($hb.parked).Count -ne 0) -or ($gotKeys -cne $keys)) { [void]$bad.Add('[' + $b + ', ' + [string]$pair[0] + '] vendor head_backend: ' + (Get-Json $hb)) }
            if (([string]$o.head_controller -cne '192.0.2.2:2000') -or ([int]$o.nozzles -ne 12) -or ([string]$o.gantry_controller -cne '192.0.2.1:1000')) { [void]$bad.Add('[' + $b + '] vendor controller fields changed: ' + [string]$o.head_controller) }
        }
    }
    foreach ($k in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'serial', 'Vendor-UDP')) {
        foreach ($pair in @(@(12, 8), @(6, 6), @(0, 0))) {
            $o = Invoke-MachineRoute $body $fnText 'real' $k $pair[0]
            $hb = $o.head_backend
            if (($null -eq $hb) -or ([string]$hb.kind -cne $k) -or ([int]$hb.nozzles_effective -ne [int]$pair[1]) -or ((Get-Json @($hb.parked)) -cne '[5,7]')) { [void]$bad.Add('[' + $k + ', ' + [string]$pair[0] + '] plc head_backend: ' + (Get-Json $hb)) }
            $wantHost = '192.0.2.50'
            $wantPort = 5465
            $wantCtrl = 'head PLC 192.0.2.50:5465'
            if (@('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine') -cnotcontains $k) { $wantHost = ''; $wantPort = 0; $wantCtrl = 'head PLC (no address: head backend ' + $k + ')' }
            if (([string]$hb.host -cne $wantHost) -or ([int]$hb.port -ne $wantPort) -or ([string]$o.head_controller -cne $wantCtrl)) { [void]$bad.Add('[' + $k + '] plc address or controller: ' + (Get-Json $hb) + ' / ' + [string]$o.head_controller) }
            if (([int]$o.nozzles -ne 12) -or ([string]$o.gantry_controller -cne '192.0.2.1:1000')) { [void]$bad.Add('[' + $k + '] nozzles or the gantry controller changed') }
        }
    }
    $o = Invoke-MachineRoute $body $fnText 'real' 'refused' 12
    if (([string]$o.head_backend.host -cne '') -or ([int]$o.head_backend.port -ne 0) -or ([string]$o.head_controller -cne 'head PLC (no address: head backend refused)')) { [void]$bad.Add('[refused] carries an address: ' + (Get-Json $o.head_backend)) }
    foreach ($mode in @('absent', 'throws')) {
        foreach ($k in @('plc-sim', 'refused')) {
            foreach ($pair in @(@(12, 8), @(6, 6))) {
                $o = Invoke-MachineRoute $body $fnText $mode $k $pair[0]
                $hb = $o.head_backend
                if (($null -eq $hb) -or ([string]$hb.kind -cne $k) -or ([string]$hb.host -cne '') -or ([int]$hb.port -ne 0) -or ([int]$hb.nozzles_effective -ne [int]$pair[1]) -or ((Get-Json @($hb.parked)) -cne '[5,7]') -or ([string]$o.head_controller -cne ('head PLC (no address: head backend ' + $k + ')'))) { [void]$bad.Add('[' + $mode + ', ' + $k + ', ' + [string]$pair[0] + '] the fallback is the PLC cap and no address: ' + (Get-Json $hb) + ' / ' + [string]$o.head_controller) }
            }
        }
    }
    return @($bad.ToArray())
}
$mBad = @(Invoke-MachineCases $machineBody $hpText)
Check ($mBad.Count -eq 0) '(4) /api/machine: head_backend and head_controller under every backend, with the function present, missing and throwing' ($mBad -join '; ')
Check ((Get-Once $machineBody 'Get-HeadPlcMachineInfo $hbFile ([int]$headCfg.nozzle_count)') -eq 1) '(4) the route asks the function once, with the file and the configured count'

# ---- (5) the link_up head row block, and the status route's refresh ----
$linkBlocks = @($srvParsed.Tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.IfStatementAst]) -and ($_.Clauses[0].Item1.Extent.Text -ceq "[string]`$script:headBackend -and ([string]`$script:headBackend -cne 'vendor-udp')") -and ([string]$_.Extent.Text).Contains('Head PLC (8-Z + 8-R + 8-Valves)') })
Check ($linkBlocks.Count -eq 1) '(5) the link_up head row block is one top-level if on the house test' ('found ' + $linkBlocks.Count)
$linkBlockText = ''
if ($linkBlocks.Count -eq 1) { $linkBlockText = [string]$linkBlocks[0].Extent.Text }
function Get-VendorLinkUp { return @(@{ board = 'Gantry board (Feeders + Conveyor + Pump)'; ip = '192.0.2.1'; port = 1000; status = 'Unknown (UDP, unacknowledged)' }, @{ board = 'Head board (12-Z + 12-R + 24-Valves)'; ip = '192.0.2.2'; port = 2000; status = 'Unknown (UDP, unacknowledged)' }) }
function Get-MonoMs { return 10000 }
function Invoke-LinkBlock([string]$blockText, [string]$fnText, [string]$mode, [string]$backend) {
    $script:headBackend = $backend
    $script:headPlcInfoCache = $null
    $script:headLink = (New-Link $true $false 20 9950)
    $hbFile = Join-Path $tmp 'good.json'
    $machineState = @{ link_up = (Get-VendorLinkUp) }
    if ($mode -ceq 'real') {
        . ([scriptblock]::Create($fnText))
        . ([scriptblock]::Create($parkedAssign))
    }
    if ($mode -ceq 'throws') { function Get-HeadPlcLinkRow([string]$p, [double]$n) { throw 'stub: the row is not readable' } }
    . ([scriptblock]::Create($blockText))
    return $machineState.link_up
}
function Invoke-LinkBlockCases([string]$blockText, [string]$fnText) {
    $bad = New-Object System.Collections.ArrayList
    $vendorHead = 'Unknown (UDP, unacknowledged)'
    foreach ($b in @('', 'vendor-udp')) {
        $rows = @(Invoke-LinkBlock $blockText $fnText 'real' $b)
        if (($rows.Count -ne 2) -or ([string]$rows[1].board -cne 'Head board (12-Z + 12-R + 24-Valves)') -or ([string]$rows[1].status -cne $vendorHead) -or ([int]$rows[1].port -ne 2000) -or ([string]$rows[0].status -cne $vendorHead)) { [void]$bad.Add('[' + $b + '] the vendor rows are touched: ' + (Get-Json $rows)) }
    }
    foreach ($k in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused', 'serial')) {
        $rows = @(Invoke-LinkBlock $blockText $fnText 'real' $k)
        $want = 'Not started (head backend ' + $k + ')'
        if (@('plc-sim', 'plc-bench') -ccontains $k) { $want = 'Up (fresh status)' }
        if (($rows.Count -ne 2) -or ([string]$rows[1].board -cne 'Head PLC (8-Z + 8-R + 8-Valves)') -or ([string]$rows[1].status -cne $want) -or ([string]$rows[0].status -cne $vendorHead) -or ([string]$rows[0].board -cne 'Gantry board (Feeders + Conveyor + Pump)')) { [void]$bad.Add('[' + $k + '] the head row: ' + (Get-Json $rows)) }
    }
    foreach ($mode in @('absent', 'throws')) {
        $rows = @(Invoke-LinkBlock $blockText $fnText $mode 'plc-sim')
        if (($rows.Count -ne 2) -or ([string]$rows[1].board -cne 'Head PLC (8-Z + 8-R + 8-Valves)') -or ([string]$rows[1].status -cne 'Unknown (head PLC row not read)') -or ([int]$rows[1].port -ne 0) -or ([string]$rows[1].ip -cne '')) { [void]$bad.Add('[' + $mode + '] the head row is not the Unknown PLC row: ' + (Get-Json $rows)) }
    }
    return @($bad.ToArray())
}
$lBad = @(Invoke-LinkBlockCases $linkBlockText $hpText)
Check ($lBad.Count -eq 0) '(5) the link_up head row block: untouched under vendor-udp, the PLC row under every other backend, Unknown if it cannot be read' ($lBad -join '; ')

# The status route: one refresh, behind the house test and the function guard, in a try, before the answer.
function Test-StatusRefresh([string]$body) {
    $call = 'try { $machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs)) } catch { }'
    if ((Get-Once $body $call) -ne 1) { return 'the refresh call is not in the route exactly once' }
    $iCall = $body.IndexOf($call)
    $iGuard = $body.LastIndexOf('if ($null -ne ${function:Get-HeadPlcLinkRow}) {', $iCall)
    $iTest = $body.LastIndexOf("if ([string]`$script:headBackend -and ([string]`$script:headBackend -cne 'vendor-udp')) {", $iCall)
    $iSend = $body.IndexOf('Send-Json $machineState', $iCall)
    if ($iGuard -lt 0) { return 'the function guard is missing before the call' }
    if (($iTest -lt 0) -or ($iTest -gt $iGuard)) { return 'the house test is missing or comes after the guard' }
    if (($iCall - $iTest) -gt 400) { return 'the house test is not the block of the call' }
    if ($iSend -lt 0) { return 'the answer is not sent after the refresh' }
    return ''
}
$stRes = Test-StatusRefresh $statusBody
Check ($stRes -eq '') '(5) /api/status refreshes the head row once, behind the house test and the function guard, in a try, before the answer' $stRes

# ---- (6) mutants ----
$mutants = @(
    @{ n = 'machine route: the house test only names plc-sim'; kind = 'route'; from = "if (`$hbKind -cne 'vendor-udp') {"; to = "if (`$hbKind -ceq 'plc-sim') {" },
    @{ n = 'machine route: the fallback cap is twelve'; kind = 'route'; from = '[Math]::Min(8, [int]$headCfg.nozzle_count)'; to = '[Math]::Min(12, [int]$headCfg.nozzle_count)' },
    @{ n = 'machine route: the fallback parks nothing'; kind = 'route'; from = 'parked = @(5, 7) }'; to = 'parked = @() }' },
    @{ n = 'machine route: the controller text is not taken from the function'; kind = 'route'; from = '$info.head_controller = [string]$plcInfo.controller'; to = '$info.head_controller = $info.head_controller' },
    @{ n = 'machine route: the fallback controller text is dropped'; kind = 'route'; from = "`$info.head_controller = 'head PLC (no address: head backend ' + `$hbKind + ')'"; to = '' },
    @{ n = 'machine route: no backend set is not read as vendor-udp'; kind = 'route'; from = "if (`$hbKind -eq '') { `$hbKind = 'vendor-udp' }"; to = '' },
    @{ n = 'machine route: nozzles is no longer 12'; kind = 'route'; from = 'nozzles = 12'; to = 'nozzles = 8' },
    @{ n = 'machine route: the vendor port is wrong'; kind = 'route'; from = 'host = [string]$HeadIp; port = 2000;'; to = 'host = [string]$HeadIp; port = 1000;' },
    @{ n = 'machine route: the PLC fields are not taken from the function'; kind = 'route'; from = 'host = [string]$plcInfo.host; port = [int]$plcInfo.port;'; to = "host = ''; port = 0;" },
    @{ n = 'address: the kept answer is not used'; kind = 'fn'; from = 'if (($null -ne $c) -and ([string]$c.path -ceq $hbPath)) { return $c }'; to = 'if ($false) { return $c }' },
    @{ n = 'address: any host is taken'; kind = 'fn'; from = 'if (Test-HeadIpv4Literal $hv) { $h = $hv }'; to = '$h = $hv' },
    @{ n = 'address: the port range is open at the top'; kind = 'fn'; from = '($pn -le 65535)'; to = '($pn -le 70000)' },
    @{ n = 'address: a negative port is accepted'; kind = 'fn'; from = '($pn -ge 1)'; to = '($pn -ge -100)' },
    @{ n = 'info: every kind gets an address'; kind = 'fn'; from = "if (@('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine') -ccontains `$kind) {"; to = 'if ($true) {' },
    @{ n = 'info: the cap is twelve'; kind = 'fn'; from = 'if ($n -gt 8) { return 8 }'; to = 'if ($n -gt 12) { return 12 }' },
    @{ n = 'info: nothing is parked'; kind = 'fn'; from = 'parked = @($script:HeadPlcParkedNozzles)'; to = 'parked = @()' },
    @{ n = 'row: a bad contract is read as a link down'; kind = 'fn'; from = "elseif (`$why -clike 'head_plc_contract*') {"; to = 'elseif ($false) {' },
    @{ n = 'row: every backend has a link'; kind = 'fn'; from = "if ((`$kind -ceq 'plc-sim') -or (`$kind -ceq 'plc-bench')) {"; to = 'if ($true) {' },
    @{ n = 'row: a problem is read as Up'; kind = 'fn'; from = "if (`$why -ceq '') { `$status = 'Up (fresh status)' }"; to = "if (`$true) { `$status = 'Up (fresh status)' }" },
    @{ n = 'link block: the house test only names plc-sim'; kind = 'link'; from = "-cne 'vendor-udp')) {"; to = "-ceq 'plc-sim')) {" },
    @{ n = 'link block: the unread row says the vendor text'; kind = 'link'; from = "status = 'Unknown (head PLC row not read)'"; to = "status = 'Unknown (UDP, unacknowledged)'" },
    @{ n = 'link block: the call is not in a try'; kind = 'link'; from = 'try { $machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs)) } catch { }'; to = '$machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs))' },
    @{ n = 'status route: the refresh is dropped'; kind = 'status'; from = 'try { $machineState.link_up[1] = Get-HeadPlcLinkRow $hbFile ([double](Get-MonoMs)) } catch { }'; to = '' },
    @{ n = 'status route: the function guard is dropped'; kind = 'status'; from = 'if ($null -ne ${function:Get-HeadPlcLinkRow}) {'; to = 'if ($true) {' },
    @{ n = 'status route: the house test is dropped'; kind = 'status'; from = "if ([string]`$script:headBackend -and ([string]`$script:headBackend -cne 'vendor-udp')) {"; to = 'if ($true) {' }
)
foreach ($m in $mutants) {
    $src = ''
    if ($m.kind -eq 'route') { $src = $machineBody } elseif ($m.kind -eq 'fn') { $src = $hpText } elseif ($m.kind -eq 'link') { $src = $linkBlockText } else { $src = $statusBody }
    $nHit = Get-Once $src $m.from
    Check ($nHit -eq 1) ('(6) mutant "' + $m.n + '" applies to exactly one place') ('found ' + $nHit)
    if ($nHit -ne 1) { continue }
    $mut = $src.Replace($m.from, $m.to)
    $caught = @()
    try {
        if ($m.kind -eq 'route') { $caught = @(Invoke-MachineCases $mut $hpText) }
        elseif ($m.kind -eq 'fn') {
            $caught = @(Invoke-InfoCases $mut) + @((Invoke-RowCases $mut).bad)
            if ($caught.Count -eq 0) {
                $mutFull = $mut
                $caught = @(Invoke-MachineCases $machineBody $mutFull)
            }
        }
        elseif ($m.kind -eq 'link') { $caught = @(Invoke-LinkBlockCases $mut $hpText) }
        else { $r = Test-StatusRefresh $mut; if ($r -ne '') { $caught = @($r) } }
    } catch { $caught = @('threw: ' + $_.Exception.Message) }
    Check ($caught.Count -gt 0) ('(6) mutant "' + $m.n + '" is caught') 'every case still passed'
}

try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch { }
'checks: ' + $script:total + ', failures: ' + $script:fails
if ($script:fails -gt 0) { exit 1 }
exit 0
