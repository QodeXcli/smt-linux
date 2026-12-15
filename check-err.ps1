$csharp = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public class ZmcErr {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_GetErrcodeDescription(int errcode, StringBuilder sb, int len);
}
"@
Add-Type -TypeDefinition $csharp
$sb = New-Object System.Text.StringBuilder 1024
[ZmcErr]::ZMC_GetErrcodeDescription(20011, $sb, 1024)
Write-Output ("Error 20011: " + $sb.ToString())
[ZmcErr]::ZMC_GetErrcodeDescription(20010, $sb, 1024)
Write-Output ("Error 20010: " + $sb.ToString())
