@echo off
rem Kept for compatibility: the launcher is Launch-SMT-Studio.ps1 (or the "SMT Studio" desktop shortcut).
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0Launch-SMT-Studio.ps1"
