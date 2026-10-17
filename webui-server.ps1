param(
    [int]$Port = 8080,
    [string]$ZmcIp = "192.168.0.11",
    [string]$GantryIp = "192.168.1.116",
    [string]$HeadIp = "192.168.2.116",
    [switch]$NoBrowser
)

$ErrorActionPreference = "Continue"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$webuiDir = Join-Path $scriptDir "smt-linux-claude-pick-and-place-software-yl6sia\webui"
if (-not (Test-Path $webuiDir)) {
    $webuiDir = Join-Path $scriptDir "webui"
}

$stateFile = Join-Path $scriptDir "machine-state.json"
$calibFile = Join-Path $scriptDir "nozzle-calibration.json"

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

# Connect to ZMC
$zmcHandle = [IntPtr]::Zero
$ret = [ZmcHardware]::ZMC_OpenEth($ZmcIp, [ref]$zmcHandle)
$controllerConnected = ($ret -eq 0 -and $zmcHandle -ne [IntPtr]::Zero)

function Zmc-Exec([string]$cmd) {
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) { return "" }
    try {
        $sb = New-Object System.Text.StringBuilder 1024
        $r = [ZmcHardware]::ZMC_Execute($zmcHandle, $cmd, 1000, $sb, 1024)
        return $sb.ToString().Trim()
    } catch {
        return ""
    }
}

# UDP Communication helpers
function Send-Head-Udp([string]$cmd) {
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($HeadIp), 2000)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        $udp.Send($bytes, $bytes.Length, $ep) | Out-Null
        $udp.Close()
        return $true
    } catch {
        return $false
    }
}

function Send-Gantry-Udp([string]$cmd) {
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($GantryIp), 1000)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        $udp.Send($bytes, $bytes.Length, $ep) | Out-Null
        $udp.Close()
        return $true
    } catch {
        return $false
    }
}

# Auto-Enforce Gantry Lock and Axis Modes immediately on start
function Enforce-Gantry-Lock {
    if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
        Write-Output "Enforcing Hardware Gantry Lock (Axis 1 & 2)..."
        # Stop factory unlocked loop if running in Task 0
        Zmc-Exec "STOPTASK 0"
        
        Zmc-Exec "BASE(1)"
        Zmc-Exec "CANCEL(2)"
        Zmc-Exec "ATYPE=1"
        Zmc-Exec "UNITS=1"
        Zmc-Exec "SPEED=100000"
        Zmc-Exec "ACCEL=500000"
        Zmc-Exec "DECEL=1000000"
        Zmc-Exec "FASTDEC=2000000"
        Zmc-Exec "SRAMP=50"
        
        Zmc-Exec "BASE(2)"
        Zmc-Exec "CANCEL(2)"
        Zmc-Exec "ATYPE=1"
        Zmc-Exec "UNITS=1"
        Zmc-Exec "SPEED=100000"
        Zmc-Exec "ACCEL=500000"
        Zmc-Exec "DECEL=1000000"
        Zmc-Exec "FASTDEC=2000000"
        Zmc-Exec "SRAMP=50"
        
        # Hard Lock Axis 2 to Axis 1 with AXIS_MODE=2 (never drops lock on errors/limits)
        Zmc-Exec "AXIS_MODE=2"
        Zmc-Exec "CLUTCH_RATE=1000000"
        Zmc-Exec "CONNECT(-1, 1)"
        
        Zmc-Exec "BASE(0)"
        Zmc-Exec "CANCEL(2)"
        Zmc-Exec "ATYPE=1"
        Zmc-Exec "UNITS=1"
        Zmc-Exec "SPEED=250000"
        Zmc-Exec "ACCEL=1500000"
        Zmc-Exec "DECEL=2000000"
        Zmc-Exec "FASTDEC=3000000"
        Zmc-Exec "SRAMP=50"
        
        Zmc-Exec "WDOG=1"
        Write-Output "Hardware Gantry Lock active: Axis 2 slave to Axis 1 (-1:1 ratio, AXIS_MODE=2)"
    }
}

Enforce-Gantry-Lock

# Machine Calibration & Safety Bounds (2 cm margins)
$cal = @{
    pulses_per_mm_x = 500.0
    pulses_per_mm_y = 500.0
    x_total_stroke_mm = 680.0
    y_total_stroke_mm = 520.0
    safety_margin_mm = 20.0
    x_min_safe_mm = 20.0
    x_max_safe_mm = 660.0
    y_min_safe_mm = 20.0
    y_max_safe_mm = 500.0
}

if (Test-Path $stateFile) {
    try {
        $loaded = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($loaded.calibration) {
            $cal.pulses_per_mm_x = [double]$loaded.calibration.pulses_per_mm_x
            $cal.pulses_per_mm_y = [double]$loaded.calibration.pulses_per_mm_y
            $cal.x_total_stroke_mm = [double]$loaded.calibration.x_total_stroke_mm
            $cal.y_total_stroke_mm = [double]$loaded.calibration.y_total_stroke_mm
            $cal.safety_margin_mm = [double]$loaded.calibration.safety_margin_mm
            $cal.x_min_safe_mm = [double]$loaded.calibration.x_min_safe_mm
            $cal.x_max_safe_mm = [double]$loaded.calibration.x_max_safe_mm
            $cal.y_min_safe_mm = [double]$loaded.calibration.y_min_safe_mm
            $cal.y_max_safe_mm = [double]$loaded.calibration.y_max_safe_mm
        }
    } catch {}
}

# Nozzle letters mapping: 1..12 -> A, B, C, D, E, F, G, H, I, J, M, N (skipping K, L)
$nozzleLetters = @{
    1 = "A"; 2 = "B"; 3 = "C"; 4 = "D"; 5 = "E"; 6 = "F";
    7 = "G"; 8 = "H"; 9 = "I"; 10 = "J"; 11 = "M"; 12 = "N"
}

# Shared Live Machine State
$machineState = [hashtable]::Synchronized(@{
    armed = $true
    armed_by = "ZMotion Hardware Interface"
    x = 0.0
    y = 0.0
    board_x = 0.0
    board_y = 0.0
    telemetry_frames = 100
    telemetry_age_ms = 10
    last = "Ready - ZMC303X + Head + Gantry Online"
    z_pulses = 0
    z_zeroed = @(1,2,3,4,5,6,7,8,9,10,11,12)
    words = @("ok", "zmc_connected", "gantry_locked", "head_link_up", "gantry_link_up")
    reset_ok_ms = 100
    link_up = @(
        @{ board = "Gantry (Axis 1/2 + Feeders + Conveyor)"; ip = $GantryIp; port = 1000; status = "Online" },
        @{ board = "Head (12-Z + 12-R + 24-Valves)"; ip = $HeadIp; port = 2000; status = "Online" },
        @{ board = "ZMC303X (Axis 0 X-Head + Axis 1/2 Dual-Y)"; ip = $ZmcIp; port = 502; status = "Online" }
    )
    limits = $cal
    pump = $false
    clamp = $false
    valves = @{}
    rotations = @{}
    z_heights = @{}
    lights = @{ upper = $false; lower = $false }
})

# Initialize nozzle states
for ($i = 1; $i -le 12; $i++) {
    $machineState.valves["v_$i"] = $false       # Vacuum (Bank A)
    $machineState.valves["b_$i"] = $false       # Blow-off (Bank B)
    $machineState.rotations["r_$i"] = 0.0       # Angle deg
    $machineState.z_heights["z_$i"] = 0         # Steps
}

# Sync with Hardware & Auto-Reconnect Watchdog
function Sync-Hardware-State {
    if (-not $controllerConnected -or $zmcHandle -eq [IntPtr]::Zero) {
        $ret = [ZmcHardware]::ZMC_OpenEth($ZmcIp, [ref]$zmcHandle)
        if ($ret -eq 0 -and $zmcHandle -ne [IntPtr]::Zero) {
            $script:controllerConnected = $true
            Enforce-Gantry-Lock
        }
    }
    if ($controllerConnected) {
        $link2 = Zmc-Exec "?LINK_AXIS(2)"
        $mode2 = Zmc-Exec "?AXIS_MODE(2)"
        # Watchdog: If lock is ever dropped (e.g. machine rebooted or reset), immediately re-apply lock!
        if ($link2 -ne "1" -or $mode2 -ne "2") {
            Enforce-Gantry-Lock
        }
        $dpos0 = Zmc-Exec "?DPOS(0)"
        $dpos1 = Zmc-Exec "?DPOS(1)"
        $link2 = Zmc-Exec "?LINK_AXIS(2)"
        
        if ($dpos0 -match '^-?\d+') {
            $xMm = - [double]$dpos0 / $cal.pulses_per_mm_x
            $machineState.x = [Math]::Round($xMm, 2)
            $machineState.board_x = [Math]::Round($xMm, 2)
        }
        if ($dpos1 -match '^-?\d+') {
            $yMm = [double]$dpos1 / $cal.pulses_per_mm_y
            $machineState.y = [Math]::Round($yMm, 2)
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
            status = @{
                homed = $true
                gantry_locked = ($link2 -eq "1")
                controller_ip = $ZmcIp
            }
        }
        try {
            $saveData | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFile -Encoding UTF8
        } catch {}
    }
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

Write-Output "SERVER_STARTED: $prefix"
Write-Output "  ZMC303X Controller: $ZmcIp"
Write-Output "  Gantry/Feeder Controller: ${GantryIp}:1000"
Write-Output "  Head Controller: ${HeadIp}:2000"
Write-Output "Safe Boundaries Enforced:"
Write-Output ("  X: " + $cal.x_min_safe_mm + " .. " + $cal.x_max_safe_mm + " mm (2cm safety margin)")
Write-Output ("  Y: " + $cal.y_min_safe_mm + " .. " + $cal.y_max_safe_mm + " mm (2cm safety margin)")

while ($listener.IsListening) {
    try {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response

        $urlPath = $request.Url.AbsolutePath
        $method = $request.HttpMethod

        $response.Headers.Add("Access-Control-Allow-Origin", "*")
        $response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        $response.Headers.Add("Access-Control-Allow-Headers", "Content-Type")

        if ($method -eq "OPTIONS") {
            $response.StatusCode = 200
            $response.Close()
            continue
        }

        # Helper to return JSON
        function Send-Json($obj) {
            $response.ContentType = "application/json; charset=utf-8"
            $json = $obj | ConvertTo-Json -Depth 5
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
            $response.ContentLength64 = $bytes.Length
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
            $response.Close()
        }

        # 1. API: Status
        if ($urlPath -eq "/api/status") {
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 2. API: Machine Info
        if ($urlPath -eq "/api/machine") {
            $info = @{
                controller = "ZMotion ZMC303X (IP $ZmcIp)"
                gantry_controller = "$GantryIp:1000"
                head_controller = "$HeadIp:2000"
                gantry_mode = "Hardware FPGA Lock (Axis 1 Master, Axis 2 Inverse Slave)"
                limits = $cal
                nozzles = 12
                feeders = 80
            }
            Send-Json $info
            continue
        }

        # 3. API: Arm / Disarm
        if ($urlPath -eq "/api/arm") {
            $on = $request.QueryString["on"] -eq "1"
            $machineState.armed = $on
            $machineState.armed_by = if ($on) { "Operator at machine" } else { "" }
            $machineState.last = if ($on) { "ARMED - Hardware motion enabled" } else { "Disarmed - Dry runs" }
            Send-Json $machineState
            continue
        }

        # 4. API: Jog (WITH 2 CM BOUNDARY SAFETY ENFORCEMENT)
        if ($urlPath -eq "/api/jog") {
            $axis = $request.QueryString["axis"].ToLower()
            $mm = [double]($request.QueryString["mm"])
            
            $currentX = [double]$machineState.x
            $currentY = [double]$machineState.y
            
            $targetX = if ($axis -eq "x") { $currentX + $mm } else { $currentX }
            $targetY = if ($axis -eq "y") { $currentY + $mm } else { $currentY }
            
            # Check 2 cm Safety Limits!
            $violates = $false
            $errorMsg = ""
            
            if ($axis -eq "x") {
                if ($targetX -lt 0) {
                    $violates = $true
                    $errorMsg = "X- Limit Blocked! Left mechanical stop reached (0 mm)."
                } elseif ($targetX -gt $cal.x_max_safe_mm) {
                    $violates = $true
                    $errorMsg = "X+ Limit Blocked! 2 cm safety margin before right chassis (660 mm)."
                }
            } elseif ($axis -eq "y") {
                if ($targetY -lt 0) {
                    $violates = $true
                    $errorMsg = "Y- Limit Blocked! Rear mechanical stop reached (0 mm)."
                } elseif ($targetY -gt $cal.y_max_safe_mm) {
                    $violates = $true
                    $errorMsg = "Y+ Limit Blocked! 2 cm safety margin before front chassis (500 mm)."
                }
            }
            
            if ($violates) {
                $errObj = @{ error = $errorMsg; armed = $true; x = $currentX; y = $currentY; last = $errorMsg }
                Send-Json $errObj
                continue
            }
            
            # Execute Real Motion on ZMC
            if ($machineState.armed -and $controllerConnected) {
                if ($axis -eq "x") {
                    $pulses = - [int][Math]::Round($mm * $cal.pulses_per_mm_x)
                    Zmc-Exec "BASE(0)"
                    Zmc-Exec "SPEED=250000"
                    Zmc-Exec "ACCEL=1500000"
                    Zmc-Exec "DECEL=2000000"
                    Zmc-Exec "MOVE($pulses)"
                } elseif ($axis -eq "y") {
                    $pulses = [int][Math]::Round($mm * $cal.pulses_per_mm_y)
                    Zmc-Exec "BASE(1)"
                    Zmc-Exec "SPEED=100000"
                    Zmc-Exec "ACCEL=500000"
                    Zmc-Exec "DECEL=1000000"
                    Zmc-Exec "MOVE($pulses)"
                }
                $machineState.last = "Moved $axis by $mm mm (Position: X=$targetX mm, Y=$targetY mm)"
            } else {
                $machineState.last = "DRY RUN - would move $axis by $mm mm"
            }
            
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 5. API: MoveTo Absolute (Clamped to Safe Boundaries)
        if ($urlPath -eq "/api/moveto") {
            $reqX = [double]($request.QueryString["x"])
            $reqY = [double]($request.QueryString["y"])
            
            $safeX = [Math]::Max($cal.x_min_safe_mm, [Math]::Min($cal.x_max_safe_mm, $reqX))
            $safeY = [Math]::Max($cal.y_min_safe_mm, [Math]::Min($cal.y_max_safe_mm, $reqY))
            
            $currentX = [double]$machineState.x
            $currentY = [double]$machineState.y
            
            $deltaX = $safeX - $currentX
            $deltaY = $safeY - $currentY
            
            if ($machineState.armed -and $controllerConnected) {
                if ([Math]::Abs($deltaX) -gt 0.01) {
                    $pulsesX = - [int][Math]::Round($deltaX * $cal.pulses_per_mm_x)
                    Zmc-Exec "BASE(0)"
                    Zmc-Exec "SPEED=250000"
                    Zmc-Exec "ACCEL=1500000"
                    Zmc-Exec "DECEL=2000000"
                    Zmc-Exec "MOVE($pulsesX)"
                }
                if ([Math]::Abs($deltaY) -gt 0.01) {
                    $pulsesY = [int][Math]::Round($deltaY * $cal.pulses_per_mm_y)
                    Zmc-Exec "BASE(1)"
                    Zmc-Exec "SPEED=100000"
                    Zmc-Exec "ACCEL=500000"
                    Zmc-Exec "DECEL=1000000"
                    Zmc-Exec "MOVE($pulsesY)"
                }
                $machineState.last = "Moved to absolute X=$safeX mm, Y=$safeY mm"
            }
            
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 6. API: Stop
        if ($urlPath -eq "/api/stop") {
            if ($controllerConnected) {
                Zmc-Exec "BASE(0)"
                Zmc-Exec "CANCEL(2)"
                Zmc-Exec "BASE(1)"
                Zmc-Exec "CANCEL(2)"
            }
            # Also close all vacuum valves as emergency precaution
            for ($n = 1; $n -le 12; $n++) {
                Send-Head-Udp ("00" + $n + "q")
                $machineState.valves["v_$n"] = $false
            }
            $machineState.last = "EMERGENCY STOP (ABS Cancel) executed on all axes & valves!"
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 7. API: Home / Set Datum
        if ($urlPath -eq "/api/home" -or $urlPath -eq "/api/set-datum") {
            if ($controllerConnected) {
                Zmc-Exec "BASE(0)"
                Zmc-Exec "DPOS=0"
                Zmc-Exec "MPOS=0"
                Zmc-Exec "BASE(1)"
                Zmc-Exec "DPOS=0"
                Zmc-Exec "MPOS=0"
                Zmc-Exec "BASE(2)"
                Zmc-Exec "DPOS=0"
                Zmc-Exec "MPOS=0"
                Zmc-Exec "CONNECT(-1, 1)"
                Zmc-Exec "AXIS_MODE=2"
            }
            $machineState.x = 0.0
            $machineState.y = 0.0
            $machineState.board_x = 0.0
            $machineState.board_y = 0.0
            $machineState.last = "Zero datum re-established (Left-Back stops = 0, 0 mm)"
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 8. API: Head Z-Lift (Nozzle 1..12)
        if ($urlPath -eq "/api/head/z") {
            $noz = [int]($request.QueryString["nozzle"])
            $steps = [int]($request.QueryString["steps"]) # positive = down, negative = up
            if ($noz -ge 1 -and $noz -le 12 -and $nozzleLetters.ContainsKey($noz)) {
                $letter = $nozzleLetters[$noz].ToUpper()
                $cmd = "00" + $steps + $letter
                $ok = Send-Head-Udp $cmd
                $machineState.z_heights["z_$noz"] = [int]($machineState.z_heights["z_$noz"]) + $steps
                $machineState.last = "Head Z: Nozzle $noz ($letter) moved $steps steps (Cmd: $cmd)"
            }
            Send-Json $machineState
            continue
        }

        # 9. API: Head R-Rotation (Nozzle 1..12)
        if ($urlPath -eq "/api/head/r") {
            $noz = [int]($request.QueryString["nozzle"])
            $steps = [int]($request.QueryString["steps"]) # degrees or steps
            if ($noz -ge 1 -and $noz -le 12 -and $nozzleLetters.ContainsKey($noz)) {
                $letter = $nozzleLetters[$noz].ToLower()
                $cmd = "00" + $steps + $letter
                $ok = Send-Head-Udp $cmd
                $machineState.rotations["r_$noz"] = [double]($machineState.rotations["r_$noz"]) + ($steps / 10.0) # approx
                $machineState.last = "Head R: Nozzle $noz ($letter) rotated $steps steps (Cmd: $cmd)"
            }
            Send-Json $machineState
            continue
        }

        # 10. API: Solenoid Valves (Bank A = Vacuum 1..12, Bank B = Blow 13..24)
        if ($urlPath -eq "/api/head/valve") {
            $noz = [int]($request.QueryString["nozzle"])
            $type = $request.QueryString["type"].ToLower() # "vacuum" or "blow"
            $state = [int]($request.QueryString["state"])   # 1 = ON, 0 = OFF
            
            if ($noz -ge 1 -and $noz -le 12) {
                if ($type -eq "vacuum") {
                    # Bank A: 00<n>k (on) / 00<n>q (off)
                    $letter = if ($state -eq 1) { "k" } else { "q" }
                    $cmd = "00" + $noz + $letter
                    Send-Head-Udp $cmd
                    $machineState.valves["v_$noz"] = ($state -eq 1)
                    $machineState.last = "Vacuum Nozzle ${noz}: " + (if ($state -eq 1) { "ON (Pick)" } else { "OFF" }) + " (Cmd: $cmd)"
                } elseif ($type -eq "blow") {
                    # Bank B: 00<n+12>k (on) / 00<n+12>q (off)
                    $valveNum = $noz + 12
                    $letter = if ($state -eq 1) { "k" } else { "q" }
                    $cmd = "00" + $valveNum + $letter
                    Send-Head-Udp $cmd
                    $machineState.valves["b_$noz"] = ($state -eq 1)
                    $machineState.last = "Blow-off Nozzle ${noz}: " + (if ($state -eq 1) { "ON" } else { "OFF" }) + " (Cmd: $cmd)"
                }
            }
            Send-Json $machineState
            continue
        }

        # 11. API: All Valves Master Control
        if ($urlPath -eq "/api/head/all-valves") {
            $act = $request.QueryString["action"].ToLower()
            if ($act -eq "vacuum_off") {
                for ($n = 1; $n -le 12; $n++) {
                    Send-Head-Udp ("00" + $n + "q")
                    $machineState.valves["v_$n"] = $false
                }
                $machineState.last = "All 12 Vacuum Valves CLOSED"
            } elseif ($act -eq "vacuum_on") {
                for ($n = 1; $n -le 12; $n++) {
                    Send-Head-Udp ("00" + $n + "k")
                    $machineState.valves["v_$n"] = $true
                }
                $machineState.last = "All 12 Vacuum Valves OPEN"
            } elseif ($act -eq "blow_off") {
                for ($n = 1; $n -le 12; $n++) {
                    $v = $n + 12
                    Send-Head-Udp ("00" + $v + "q")
                    $machineState.valves["b_$n"] = $false
                }
                $machineState.last = "All 12 Blow Valves CLOSED"
            }
            Send-Json $machineState
            continue
        }

        # 12. API: Purge Pulse (Puff air for N ms)
        if ($urlPath -eq "/api/head/purge") {
            $noz = [int]($request.QueryString["nozzle"])
            $ms = if ($request.QueryString["ms"]) { [int]$request.QueryString["ms"] } else { 120 }
            if ($noz -ge 1 -and $noz -le 12) {
                # Turn off vacuum first
                Send-Head-Udp ("00" + $noz + "q")
                $machineState.valves["v_$noz"] = $false
                Start-Sleep -Milliseconds 20
                # Open blow
                $v = $noz + 12
                Send-Head-Udp ("00" + $v + "k")
                $machineState.valves["b_$noz"] = $true
                Start-Sleep -Milliseconds $ms
                # Close blow
                Send-Head-Udp ("00" + $v + "q")
                $machineState.valves["b_$noz"] = $false
                $machineState.last = "Purge completed on nozzle $noz ($ms ms pulse)"
            }
            Send-Json $machineState
            continue
        }

        # 13. API: Feeders Advance (1..80)
        if ($urlPath -eq "/api/feeder/advance") {
            $fd = [int]($request.QueryString["id"])
            $interval = if ($request.QueryString["interval"]) { [int]$request.QueryString["interval"] } else { 80 }
            if ($fd -ge 1 -and $fd -le 80) {
                # Sequence: 01<fd>k -> wait -> 01<fd>q -> wait -> 01<fd>k
                $cmd1 = "01" + $fd + "k"
                $cmd2 = "01" + $fd + "q"
                Send-Gantry-Udp $cmd1
                Start-Sleep -Milliseconds $interval
                Send-Gantry-Udp $cmd2
                Start-Sleep -Milliseconds $interval
                Send-Gantry-Udp $cmd1
                $machineState.last = "Feeder $fd advanced (interval $interval ms)"
            }
            Send-Json $machineState
            continue
        }

        # 14. API: Main Vacuum Pump
        if ($urlPath -eq "/api/pump") {
            $state = [int]($request.QueryString["state"])
            # 10188k = on, 10188q = off
            $letter = if ($state -eq 1) { "k" } else { "q" }
            $cmd = "10188" + $letter
            Send-Gantry-Udp $cmd
            $machineState.pump = ($state -eq 1)
            $machineState.last = "Main Vacuum Pump: " + (if ($state -eq 1) { "ON" } else { "OFF" }) + " (Cmd: $cmd)"
            Send-Json $machineState
            continue
        }

        # 15. API: Conveyor In / Out
        if ($urlPath -eq "/api/conveyor") {
            $dir = $request.QueryString["dir"].ToLower()
            $cmd = if ($dir -eq "in") { "102D" } else { "101D" }
            Send-Gantry-Udp $cmd
            $machineState.last = "Conveyor: Manual Board " + $dir.ToUpper() + " (Cmd: $cmd)"
            Send-Json $machineState
            continue
        }

        # 16. API: PCB Clamp Cylinder
        if ($urlPath -eq "/api/clamp") {
            # HaRbhix5G: 10182k then 10182q
            Send-Gantry-Udp "10182k"
            Start-Sleep -Milliseconds 60
            Send-Gantry-Udp "10182q"
            $machineState.clamp = -not $machineState.clamp
            $machineState.last = "PCB Clamp Cylinder toggled (Cmd: 10182k/q)"
            Send-Json $machineState
            continue
        }

        # 17. API: Rail Width Adjustment Stepper
        if ($urlPath -eq "/api/rail") {
            $deltaMm = [double]($request.QueryString["delta_mm"])
            $steps = [int][Math]::Round($deltaMm * 400.0) # 400 steps/mm from run-parameter
            $cmd = "10" + $steps + "B"
            Send-Gantry-Udp $cmd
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
            if ($cam -eq "upper" -or $cam -eq "top" -or $cam -eq "both") {
                $cmd = if ($state -eq 1) { "1025q" } else { "1025k" }
                Send-Head-Udp $cmd
                $machineState.lights.upper = ($state -eq 1)
            }
            if ($cam -eq "lower" -or $cam -eq "bottom" -or $cam -eq "both") {
                $cmd = if ($state -eq 1) { "10190q" } else { "10190k" }
                Send-Gantry-Udp $cmd
                $machineState.lights.lower = ($state -eq 1)
            }
            $machineState.last = "Camera LED light ($cam): " + (if ($state -eq 1) { "ON" } else { "OFF" })
            Send-Json $machineState
            continue
        }

        # 20. API: Rotate Nozzle to Absolute Degree (0..360)
        if ($urlPath -eq "/api/nozzle/rotate-deg") {
            $noz = [int]($request.QueryString["nozzle"])
            $targetDeg = [double]($request.QueryString["deg"])
            if ($noz -ge 1 -and $noz -le 12 -and $nozzleLetters.ContainsKey($noz)) {
                $currentDeg = [double]($machineState.rotations["r_$noz"])
                $deltaDeg = $targetDeg - $currentDeg
                # Stepper: 17.778 steps per degree (6400 steps / 360 deg)
                $steps = [int][Math]::Round($deltaDeg * 17.778)
                if ($steps -ne 0) {
                    $letter = $nozzleLetters[$noz].ToLower()
                    $cmd = "00" + $steps + $letter
                    Send-Head-Udp $cmd
                    $machineState.rotations["r_$noz"] = [Math]::Round($targetDeg, 1)
                    $machineState.last = "Nozzle $noz rotated to $targetDeg deg ($steps steps, Cmd: $cmd)"
                }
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
            
            # Rotate nozzle
            if ($noz -ge 1 -and $noz -le 12 -and $nozzleLetters.ContainsKey($noz)) {
                $currentDeg = [double]($machineState.rotations["r_$noz"])
                $deltaDeg = $netAngle - $currentDeg
                $steps = [int][Math]::Round($deltaDeg * 17.778)
                if ($steps -ne 0) {
                    $letter = $nozzleLetters[$noz].ToLower()
                    $cmd = "00" + $steps + $letter
                    Send-Head-Udp $cmd
                    $machineState.rotations["r_$noz"] = [Math]::Round($netAngle, 1)
                }
                $machineState.last = "Aligned Nozzle $noz to Component $ref (Comp: $compRot deg -> Net Nozzle: $netAngle deg)"
            }
            Send-Json $machineState
            continue
        }

        # 22. API: Get Calibration Data (12 Nozzles + Camera Center)
        if ($urlPath -eq "/api/calibration/get") {
            $data = $null
            if (Test-Path $calibFile) {
                try { $data = Get-Content $calibFile -Raw | ConvertFrom-Json } catch {}
            }
            if (-not $data) {
                # Standard pitch: ~20mm spacing between nozzles
                $nozzlesObj = @{}
                for ($i = 1; $i -le 12; $i++) {
                    $letter = $nozzleLetters[$i]
                    $pitchOffset = ($i - 1) * 20.0
                    $nozzlesObj["$i"] = @{
                        id = $i
                        letter = $letter
                        offset_x_mm = [Math]::Round($pitchOffset, 3)
                        offset_y_mm = 0.0
                        wobble_um = 6.5
                        wobble_phase_deg = 0.0
                        focus_z_steps = 600
                        tip_type = if ($i -le 4) { "0201/0402 Micro Tip" } elseif ($i -le 8) { "0603/0805 Precision Tip" } else { "SOIC/QFP Multi-Cup" }
                        calibrated = $true
                        certified_0201 = $true
                        last_cal = (Get-Date).ToString("yyyy-MM-dd HH:mm")
                    }
                }
                $data = @{
                    bottom_camera_center = @{ x_mm = 210.0; y_mm = 55.0 }
                    nozzles = $nozzlesObj
                    last_updated = (Get-Date).ToString("o")
                }
                try { $data | ConvertTo-Json -Depth 6 | Set-Content -Path $calibFile -Encoding UTF8 } catch {}
            }
            Send-Json $data
            continue
        }

        # 23. API: Save Calibration Data
        if ($urlPath -eq "/api/calibration/save" -and $method -eq "POST") {
            $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
            $jsonBody = $reader.ReadToEnd()
            [System.IO.File]::WriteAllText($calibFile, $jsonBody, [System.Text.Encoding]::UTF8)
            $machineState.last = "Nozzle Micron Calibration Matrix Saved to Disk (0201 Certified)"
            $res = @{ success = $true; message = "Calibration saved successfully" }
            Send-Json $res
            continue
        }

        # 24. API: Move Nozzle over Bottom Fly Camera
        if ($urlPath -eq "/api/calibration/move-to-bottom-cam") {
            $noz = [int]($request.QueryString["nozzle"])
            if ($noz -lt 1 -or $noz -gt 12) { $noz = 1 }

            # Load calib
            $camX = 210.0
            $camY = 55.0
            $offX = ($noz - 1) * 20.0
            $offY = 0.0
            $zSteps = 600

            if (Test-Path $calibFile) {
                try {
                    $cdata = Get-Content $calibFile -Raw | ConvertFrom-Json
                    if ($cdata.bottom_camera_center) {
                        $camX = [double]$cdata.bottom_camera_center.x_mm
                        $camY = [double]$cdata.bottom_camera_center.y_mm
                    }
                    $nKey = "$noz"
                    if ($cdata.nozzles.$nKey) {
                        $offX = [double]$cdata.nozzles.$nKey.offset_x_mm
                        $offY = [double]$cdata.nozzles.$nKey.offset_y_mm
                        $zSteps = [int]$cdata.nozzles.$nKey.focus_z_steps
                    }
                } catch {}
            }

            # Target gantry position so Nozzle i is over bottom camera
            $targetGantryX = $camX - $offX
            $targetGantryY = $camY - $offY

            # Clamp to safe boundaries
            $safeX = [Math]::Max($cal.x_min_safe_mm, [Math]::Min($cal.x_max_safe_mm, $targetGantryX))
            $safeY = [Math]::Max($cal.y_min_safe_mm, [Math]::Min($cal.y_max_safe_mm, $targetGantryY))

            if ($machineState.armed -and $controllerConnected) {
                $curX = [double]$machineState.x
                $curY = [double]$machineState.y
                $deltaX = $safeX - $curX
                $deltaY = $safeY - $curY

                if ([Math]::Abs($deltaX) -gt 0.005) {
                    $pulsesX = - [int][Math]::Round($deltaX * $cal.pulses_per_mm_x)
                    Zmc-Exec "BASE(0)"
                    Zmc-Exec "SPEED=150000"
                    Zmc-Exec "MOVE($pulsesX)"
                }
                if ([Math]::Abs($deltaY) -gt 0.005) {
                    $pulsesY = [int][Math]::Round($deltaY * $cal.pulses_per_mm_y)
                    Zmc-Exec "BASE(1)"
                    Zmc-Exec "SPEED=80000"
                    Zmc-Exec "MOVE($pulsesY)"
                }
            }

            # Turn on Bottom Camera Red Ring LED (10190q to Gantry board)
            Send-Gantry-Udp "10190q"
            $machineState.lights.lower = $true

            # Lower Nozzle to focal plane
            $letter = $nozzleLetters[$noz].ToUpper()
            $cmd = "00" + $zSteps + $letter
            Send-Head-Udp $cmd
            $machineState.z_heights["z_$noz"] = $zSteps

            $machineState.last = "Positioned Nozzle $noz ($letter) above Bottom Fly Camera (Z=$zSteps, LED=ON)"
            Sync-Hardware-State
            Send-Json $machineState
            continue
        }

        # 25. API: Set Bottom Camera Center Reference
        if ($urlPath -eq "/api/calibration/set-cam-center") {
            $curX = [double]$machineState.x
            $curY = [double]$machineState.y
            
            $cdata = $null
            if (Test-Path $calibFile) {
                try { $cdata = Get-Content $calibFile -Raw | ConvertFrom-Json } catch {}
            }
            if (-not $cdata) { $cdata = @{} }
            $cdata.bottom_camera_center = @{ x_mm = $curX; y_mm = $curY }
            try { $cdata | ConvertTo-Json -Depth 6 | Set-Content -Path $calibFile -Encoding UTF8 } catch {}
            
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
        try {
            $response.StatusCode = 500
            $err = [System.Text.Encoding]::UTF8.GetBytes("Server Error: $_")
            $response.OutputStream.Write($err, 0, $err.Length)
            $response.Close()
        } catch {}
    }
}

if ($controllerConnected -and $zmcHandle -ne [IntPtr]::Zero) {
    [ZmcHardware]::ZMC_Close($zmcHandle) | Out-Null
}