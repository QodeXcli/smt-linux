$csharp = @"
using System;
using System.Runtime.InteropServices;

public class ZmcZarTest {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_MakeZar(string pszZpjFile, string pszZarFile, string pszPass, string pszSN);
}
"@
Add-Type -TypeDefinition $csharp
$zpj = "C:\Users\easygo\Desktop\smt-linux\autorun.zpj"
$zar = "C:\Users\easygo\Desktop\smt-linux\autorun.zar"
if (Test-Path $zar) { Remove-Item $zar }

$ret = [ZmcZarTest]::ZMC_MakeZar($zpj, $zar, "", "")
Write-Output "MakeZar ret: $ret, Zar Exists: $(Test-Path $zar), Length: $(if (Test-Path $zar) { (Get-Item $zar).Length } else { 0 })"
