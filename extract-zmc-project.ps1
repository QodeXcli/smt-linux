$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcExtract {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_UpZarToProject(IntPtr handle, string pszProjectFolder, string pszPass);

    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int ZMC_Close(IntPtr handle);
}
"@

Add-Type -TypeDefinition $csharp
$h = [IntPtr]::Zero
[ZmcExtract]::ZMC_OpenEth("192.168.0.11", [ref]$h)

$dest = "C:\Users\easygo\Desktop\smt-linux\extracted_zmc"
if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }

$ret = [ZmcExtract]::ZMC_UpZarToProject($h, $dest, "")
Write-Output "UpZarToProject result: $ret"
Get-ChildItem -Path $dest

[ZmcExtract]::ZMC_Close($h) | Out-Null
