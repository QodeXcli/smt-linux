# Creates the "SMT Studio" shortcut on the desktop. Run once.
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$lnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "SMT Studio.lnk"
$sh = New-Object -ComObject WScript.Shell
$s = $sh.CreateShortcut($lnk)
$s.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
$s.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$root\Launch-SMT-Studio.ps1`""
$s.WorkingDirectory = $root
$s.IconLocation = "$env:WINDIR\System32\imageres.dll,109"
$s.Description = "SMT pick-and-place operator console"
$s.Save()
Write-Output "Shortcut created: $lnk"
