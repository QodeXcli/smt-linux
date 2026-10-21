# SMT Studio launcher: starts the camera service and the hardware server without console
# windows, opens the UI in its own app window, and stops both services when that window closes.
# Started from the "SMT Studio" desktop shortcut (see Install-Shortcut.ps1).

$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$logDir = Join-Path $root "logs"
New-Item -ItemType Directory -Force $logDir | Out-Null
$port = 8080
$ps32 = "$env:WINDIR\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"   # zmotion.dll is 32-bit
$pythonw = "C:\Python314\pythonw.exe"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Show-Error([string]$msg) {
    [System.Windows.Forms.MessageBox]::Show($msg, "SMT Studio", "OK", "Error") | Out-Null
}

# Small splash window so the operator sees that something is happening.
$splash = New-Object System.Windows.Forms.Form
$splash.FormBorderStyle = "None"
$splash.StartPosition = "CenterScreen"
$splash.Size = New-Object System.Drawing.Size(420, 120)
$splash.BackColor = [System.Drawing.Color]::FromArgb(13, 17, 23)
$splash.TopMost = $true
$label = New-Object System.Windows.Forms.Label
$label.Dock = "Fill"
$label.ForeColor = [System.Drawing.Color]::White
$label.Font = New-Object System.Drawing.Font("Segoe UI", 12)
$label.TextAlign = "MiddleCenter"
$splash.Controls.Add($label)
function Set-Splash([string]$t) { $label.Text = "SMT Studio`n$t"; $splash.Refresh() }
$splash.Show()

function Stop-Ours {
    # Only processes started from this folder: the hardware server and the camera service.
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='python.exe' OR Name='pythonw.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*$root*" -and
                       ($_.CommandLine -like "*webui-server.ps1*" -or $_.CommandLine -like "*camera_service.py*") } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Test-Up {
    try { (Invoke-WebRequest -UseBasicParsing "http://localhost:$port/api/status" -TimeoutSec 2).StatusCode -eq 200 } catch { $false }
}

# 1) A leftover instance from an earlier session holds the port and the ZMC connection.
Set-Splash "Stopping old instances..."
Stop-Ours
Start-Sleep -Milliseconds 500
$busy = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
if ($busy) {
    $splash.Close()
    Show-Error "Port $port is used by another program (PID $($busy[0].OwningProcess)). Close it and try again."
    exit 1
}

# 2) Camera service (optional: the UI works without it).
Set-Splash "Starting cameras..."
if (Test-Path $pythonw) {
    Start-Process -FilePath $pythonw -ArgumentList "`"$root\camera_service.py`"" -WorkingDirectory $root -WindowStyle Hidden `
        -RedirectStandardOutput "$logDir\camera.log" -RedirectStandardError "$logDir\camera.err.log" | Out-Null
}

# 3) Hardware server.
Set-Splash "Starting hardware server..."
$srv = Start-Process -FilePath $ps32 -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$root\webui-server.ps1`" -Port $port -NoBrowser" `
    -WorkingDirectory $root -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput "$logDir\server.log" -RedirectStandardError "$logDir\server.err.log"

$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Up)) {
    if ($srv.HasExited) {
        $splash.Close()
        Show-Error ("The hardware server stopped while starting.`n`n" + ((Get-Content "$logDir\server.err.log" -ErrorAction SilentlyContinue | Select-Object -First 8) -join "`n"))
        exit 1
    }
    if ($sw.Elapsed.TotalSeconds -gt 40) {
        $splash.Close()
        Show-Error "The hardware server did not answer within 40 s. See $logDir\server.log"
        Stop-Ours
        exit 1
    }
    Set-Splash ("Waiting for hardware server... " + [int]$sw.Elapsed.TotalSeconds + " s")
    Start-Sleep -Milliseconds 300
}

# 4) The UI in its own app window. A private profile makes the window its own process,
#    so closing it can be detected and the services stopped.
Set-Splash "Opening..."
$browser = @(
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
$profileDir = Join-Path $env:LOCALAPPDATA "SMT-Studio\browser-profile"

$splash.Close()
if ($browser) {
    $ui = Start-Process -FilePath $browser -PassThru -ArgumentList @(
        "--app=http://localhost:$port/index.html", "--user-data-dir=`"$profileDir`"",
        "--start-maximized", "--no-first-run", "--no-default-browser-check", "--disable-features=Translate")
    $ui.WaitForExit()
    # The window is gone: a STOP through the server's second stop door on Port+1 first (production-cycle plan step 10:
    # it does not wait for the server's main thread), then disarm (stops the ZMC axes and removes drive enable), then
    # stop services. A launcher that cannot reach the door still disarms. The launcher sends no Origin, and the door
    # accepts a request without one. WARNING: not a safety function. The standing residuals are unchanged: the E-stop
    # is single-channel, needs a person, and is the only stop known to reach all three controllers; there is no EDM,
    # no guard interlock, no controller-enforced travel limit, Y1/Y2 racking is undetected, the vendor boards
    # acknowledge nothing, and no software stop is proven to reach the head board's Z lifts (the effect of 106r on a
    # Z lift is unproven).
    try { Invoke-WebRequest -UseBasicParsing -Method Post "http://localhost:$($port + 1)/stop" -TimeoutSec 2 | Out-Null } catch {}
    try { Invoke-WebRequest -UseBasicParsing -Method Post "http://localhost:$port/api/arm?on=0" -TimeoutSec 5 | Out-Null } catch {}
    Stop-Ours
} else {
    Start-Process "http://localhost:$port/index.html"
}
