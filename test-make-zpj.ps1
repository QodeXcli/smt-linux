$csharp = @"
using System;
using System.Runtime.InteropServices;

public class ZmcProj {
    [DllImport(@"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
    public static extern int ZMC_MakeOneFileZpj(string pszBasFile, string pszZpjFile);
}
"@
Add-Type -TypeDefinition $csharp
$ret = [ZmcProj]::ZMC_MakeOneFileZpj("C:\Users\easygo\Desktop\smt-linux\autorun.bas", "C:\Users\easygo\Desktop\smt-linux\autorun.zpj")
Write-Output "MakeOneFileZpj ret: $ret, Exists: $(Test-Path 'C:\Users\easygo\Desktop\smt-linux\autorun.zpj')"
if (Test-Path 'C:\Users\easygo\Desktop\smt-linux\autorun.zpj') {
    Get-Content 'C:\Users\easygo\Desktop\smt-linux\autorun.zpj'
}
