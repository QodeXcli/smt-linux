$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcFileUp {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_UpFile(IntPtr handle, string pszRemoteFile, string pszLocalFile);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_Execute(IntPtr handle, string pszCommand, uint timeoutMs, StringBuilder pszResponse, uint uiResponseLen);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_Close(IntPtr handle);
}
"@

Add-Type -TypeDefinition $csharp
$handle = [IntPtr]::Zero
$ret = [ZmcFileUp]::ZMC_OpenEth("192.168.0.11", [ref]$handle)

if ($ret -eq 0 -and $handle -ne [IntPtr]::Zero) {
    $sb = New-Object System.Text.StringBuilder 2048
    [ZmcFileUp]::ZMC_Execute($handle, "?DIR", 1000, $sb, 2048)
    Write-Output "ZMC Directory (?DIR):"
    Write-Output $sb.ToString()

    $localFile = "C:\Users\easygo\Desktop\smt-linux\MAIN_FROM_ZMC.BAS"
    $upRet = [ZmcFileUp]::ZMC_UpFile($handle, "MAIN.BAS", $localFile)
    Write-Output "ZMC_UpFile ret: $upRet, Exists: $(Test-Path $localFile)"
    if (Test-Path $localFile) {
        Write-Output "Downloaded MAIN.BAS size: $((Get-Item $localFile).Length) bytes"
    }

    [ZmcFileUp]::ZMC_Close($handle) | Out-Null
} else {
    Write-Output "Failed to connect to ZMC"
}
