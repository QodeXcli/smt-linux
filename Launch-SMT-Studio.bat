@echo off
setlocal enabledelayedexpansion
title SMT Studio Pro - Industrial System Launcher
cd /d "C:\Users\easygo\Desktop\smt-linux"

color 0B
echo ====================================================================
echo       SMT Studio Pro - Industrial Desktop Controller Launcher
echo ====================================================================
echo.

echo [1/3] Checking Dual-Camera Vision Service (Port 8082)...
netstat -ano | findstr :8082 | findstr LISTENING >nul
if %errorlevel% neq 0 (
    echo       Starting Vision Service (Top GigE + Bottom Fly Cam)...
    start /b "" "C:\Python314\python.exe" "C:\Users\easygo\Desktop\smt-linux\camera_service.py"
) else (
    echo       Camera Vision Service is already active on Port 8082.
)

echo.
echo [2/3] Checking Hardware Backend Server (Port 8080)...
netstat -ano | findstr :8080 | findstr LISTENING >nul
if %errorlevel% neq 0 (
    echo       Starting 32-bit ZMC303X + Head/Gantry UDP Hardware Bridge...
    start /b "" "C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -File "C:\Users\easygo\Desktop\smt-linux\webui-server.ps1" -NoBrowser
) else (
    echo       Hardware Backend is already active on Port 8080.
)

echo.
echo       Waiting for hardware interface and camera streams to initialize...
set /a attempts=0

:WAIT_LOOP
set /a attempts+=1
if !attempts! geq 25 (
    echo.
    echo [ERROR] Backend server took too long to respond on port 8080.
    echo Please check network connection to ZMC controller (192.168.0.11).
    pause
    exit /b 1
)

"C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe" -Command "try { $r = (Invoke-WebRequest -Uri 'http://localhost:8080/api/status' -UseBasicParsing -TimeoutSec 1).StatusCode; if ($r -eq 200) { exit 0 } else { exit 1 } } catch { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    <nul set /p=.
    ping -n 2 127.0.0.1 >nul
    goto WAIT_LOOP
)

echo.
echo       [OK] Hardware Bridge and Vision Servers are Online!
echo.
echo [3/3] Launching SMT Studio Pro Desktop Application...

if exist "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" (
    start "" "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" --app="http://localhost:8080/index.html" --window-size=1600,1000
    goto LAUNCH_DONE
)

if exist "C:\Program Files\Microsoft\Edge\Application\msedge.exe" (
    start "" "C:\Program Files\Microsoft\Edge\Application\msedge.exe" --app="http://localhost:8080/index.html" --window-size=1600,1000
    goto LAUNCH_DONE
)

if exist "C:\Program Files\Google\Chrome\Application\chrome.exe" (
    start "" "C:\Program Files\Google\Chrome\Application\chrome.exe" --app="http://localhost:8080/index.html" --window-size=1600,1000
    goto LAUNCH_DONE
)

start "" "http://localhost:8080/index.html"

:LAUNCH_DONE
echo.
echo ====================================================================
echo       SMT Studio Pro Application Started Successfully!
echo ====================================================================
timeout /t 3 /nobreak >nul
exit
