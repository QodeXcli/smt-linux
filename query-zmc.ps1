$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcQuery {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_Execute(IntPtr handle, string pszCommand, uint timeoutMs, StringBuilder pszResponse, uint uiResponseLen);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_Close(IntPtr handle);
}
"@

Add-Type -TypeDefinition $csharp
$h = [IntPtr]::Zero
[ZmcQuery]::ZMC_OpenEth("192.168.0.11", [ref]$h)

function Exec([string]$cmd) {
    $sb = New-Object System.Text.StringBuilder 4096
    [ZmcQuery]::ZMC_Execute($h, $cmd, 1000, $sb, 4096) | Out-Null
    return $sb.ToString().Trim()
}

# Read-only: an earlier version ran STOPTASK 0 here, which halts the controller's own program.
Write-Output "--- Controller Tasks ---"
Write-Output (Exec "?*task")

Write-Output "--- Globals ---"
Write-Output (Exec "?*global")

Write-Output "--- Subs ---"
Write-Output (Exec "?*sub")

Write-Output "--- Axis 0, 1, 2 ATYPE, DPOS, MPOS, AXIS_MODE, LINK_AXIS ---"
Write-Output (Exec "?ATYPE(0), ATYPE(1), ATYPE(2)")
Write-Output (Exec "?DPOS(0), DPOS(1), DPOS(2)")
Write-Output (Exec "?AXIS_MODE(0), AXIS_MODE(1), AXIS_MODE(2)")
Write-Output (Exec "?LINK_AXIS(0), LINK_AXIS(1), LINK_AXIS(2)")

[ZmcQuery]::ZMC_Close($h) | Out-Null
