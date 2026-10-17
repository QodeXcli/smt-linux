$csharp = @"
using System;
using System.Runtime.InteropServices;

public class ZmcProjTest2 {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_MakeOneFileZpj(string pszZpjFile, string pszBasFile, int nTask);
}
"@
Add-Type -TypeDefinition $csharp
$zpj = "C:\Users\easygo\Desktop\smt-linux\autorun.zpj"
$bas = "C:\Users\easygo\Desktop\smt-linux\autorun.bas"
if (Test-Path $zpj) { Remove-Item $zpj }
$ret = [ZmcProjTest2]::ZMC_MakeOneFileZpj($zpj, $bas, 0)
Write-Output "Result: $ret, Exists: $(Test-Path $zpj)"
if (Test-Path $zpj) {
    Get-Content $zpj
}
