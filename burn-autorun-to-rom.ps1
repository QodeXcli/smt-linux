param([switch]$ConfirmWriteToControllerRom)

# Writes autorun.zpj into the ZMC's non-volatile memory: whatever it contains then runs
# every time the controller powers up, with or without this PC. Read autorun.bas first.
if (-not $ConfirmWriteToControllerRom) {
    Write-Output "Refusing: this permanently replaces the program stored in the ZMC."
    Write-Output "Back up the current one first (extract-zmc-project.ps1), then re-run with -ConfirmWriteToControllerRom."
    exit 1
}

$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcRomBurner {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_SetTimeOut(IntPtr handle, uint timeoutMs);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_MakeZarAndDown2(IntPtr handle, string pszZpjFile, string pszPass, string p4, string p5);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_Execute(IntPtr handle, string pszCommand, uint timeoutMs, StringBuilder pszResponse, uint uiResponseLen);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_Close(IntPtr handle);
}
"@

Add-Type -TypeDefinition $csharp

$ip = "192.168.0.11"
$zpj = "C:\Users\easygo\Desktop\smt-linux\autorun.zpj"

Write-Output "Connecting to ZMC at $ip..."
$handle = [IntPtr]::Zero
$ret = [ZmcRomBurner]::ZMC_OpenEth($ip, [ref]$handle)

if ($ret -ne 0 -or $handle -eq [IntPtr]::Zero) {
    Write-Output "Failed to connect to ZMC controller! Error: $ret"
    exit 1
}

Write-Output "Connected! Handle: $handle"
[ZmcRomBurner]::ZMC_SetTimeOut($handle, 60000)

Write-Output "Flashing autorun.zpj to ROM/Flash (Task 0 boot)..."
$retDown = [ZmcRomBurner]::ZMC_MakeZarAndDown2($handle, $zpj, $null, $null, $null)
Write-Output "ZMC_MakeZarAndDown2 return code: $retDown (0 = Success)"

# Query Task 0 state
$sb = New-Object System.Text.StringBuilder 1024
[ZmcRomBurner]::ZMC_Execute($handle, "?*task", 1000, $sb, 1024)
Write-Output "Active tasks on ZMC:"
Write-Output $sb.ToString()

# Query gantry lock status
[ZmcRomBurner]::ZMC_Execute($handle, "?AXIS_MODE(2), LINK_AXIS(2), ATYPE(2), WDOG", 1000, $sb, 1024)
Write-Output "Axis 2 status (AXIS_MODE, LINK_AXIS, ATYPE) and WDOG:"
Write-Output $sb.ToString()

[ZmcRomBurner]::ZMC_Close($handle) | Out-Null
Write-Output "Done!"
