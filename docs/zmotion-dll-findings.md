# `zmotion.dll` — what the binary says, and what it does not

The owner supplied `zmotion.dll` on 2026-10-05. This page records exactly what could be read
out of it, because the difference between *that* and a usable FFI binding is the whole point.

| fact | value |
|---|---|
| file | `zmotion.dll`, 1,156,608 bytes, `md5 7794f417143172a1f6562553cbbbdc59` |
| version resource | **`3.7.9.89`**, "zmotion DLL", "zmotion Dynamic Link Library" |
| format | **`PE32` — 32-bit, `i386`** |
| exports | **237 names, 232 of them `ZMC_*`** (ordinals 0–236) |
| C++ mangled names | **0** |
| `__stdcall` `@N` decoration | **0** |
| debug info / `.pdb` path | none |

## ⚠⚠ It is 32-bit, and that is an architectural decision, not a detail

`objdump -f` gives `architecture: i386`, and `file` gives `PE32 … Intel 80386`. A 32-bit DLL
can only be loaded into a 32-bit process. So a host that links this binary must itself be
32-bit — `i686-pc-windows-msvc`, not `x86_64`.

⚠ That collides with the rest of the machine. `CLAUDE.md` commits this project to binding the
**Hikvision MVS** C SDK and the **Halcon** C++ API by FFI; both ship 64-bit on Windows, and
Halcon's 32-bit line is long retired. One process cannot load a 32-bit motion DLL and a 64-bit
vision library.

Three ways out, in the order they should be considered:

1. ✓ **Get the 64-bit `zmotion.dll`.** Zmotion ships one — the Linux SDK this project already
   downloaded is 64-bit (`libzmotion.so`, 298 exports). This is the cheap answer and it keeps
   one process.
2. A **32-bit helper process** that owns the motion DLL and talks to the 64-bit host over a
   local socket. ⚠ It puts a process boundary and an IPC hop on the path a **stop** travels,
   which is the one path in this system that must not grow failure modes. If this route is
   ever taken, `smt_link::stop` gains a fourth thing that can fail to be reached.
3. A 32-bit host throughout. ⛔ Rejected: it would decide the vision architecture from a DLL
   choice, which is the wrong way round.

⚠ Note the export counts differ — 232 `ZMC_*` here against the Linux SDK's 298. Different
version, different build, possibly a different API surface. **Headers must match the binary
that ships**, so the version above (`3.7.9.89`) is what to ask for.

## ✓ The names this project needs all exist

Confirmed present in the export table:

| name | why it matters |
|---|---|
| `ZMC_OpenEth` | open the controller over Ethernet — the entry point |
| `ZMC_Close` | close it |
| `ZMC_DirectCommand` | **the console.** One ZBasic command string, one reply — the entire FFI surface `smt_link::zmc::ZmcConsole` needs |
| `ZMC_SetTimeOut` | a bounded wait, which `ZmcConsole::settle` needs to not block forever |
| `ZMC_GetDllVersion`, `ZMC_GetFirmWareInfo` | identity, for `ConfigurationProof` |
| `ZMC_GetErrcodeDescription`, `ZMC_GetError` | a controller error as text rather than a number |

And a few worth knowing about for later: `ZMC_ExecuteNoAck` (fire-and-forget, ⚠ **never** for a
stop — a stop that is not acknowledged is not a stop), `ZMC_Local_DirectCommand`,
`ZMC_GetAxisStates`, `ZMC_SetAxisEnable`, `ZMC_GetInAll` / `ZMC_GetOutAll` (the 24 inputs and 12
outputs), and a complete `ZMC_Modbus_{Get,Set}{0x,4x,IEEE,Long}` family.

## ⛔ What the binary does **not** give: a single signature

Every export is plain C with no decoration. Zero names are C++-mangled, so no parameter types
are encoded anywhere in the file; zero carry a `__stdcall` `@N` suffix, so not even the total
argument byte count is recoverable. There is no `.pdb` reference and no embedded header text.

`docs/MOTION-CONTROLLER-SELECTION.md` §14 wrote the rule before the file arrived, and the file
is exactly the case it described:

> ⚠⚠ **Do not reconstruct signatures from `nm`.** C symbols carry **no type information**:
> seeing `ZMC_OpenEth` in the export table says the name exists and nothing about its
> arguments. Guessing an FFI signature — an `int` where a pointer belongs, a missing
> out-parameter — on a library whose purpose is to command three servo drives is precisely the
> class of mistake this project refuses elsewhere. **The headers, or nothing.**

So the binding is **still not written**, and that is the correct outcome. A wrong signature on
`ZMC_DirectCommand` does not fail cleanly: it corrupts the stack of the call that commands a
gantry.

## What is still needed

`zmotion.h` and `zmcaux.h` from the **C/C++** SDK at version `3.7.9.89`, and the **64-bit**
`zmotion.dll` alongside them.

⚠ The C# package is not a substitute: its `Zmcaux.cs` is 132 lines with **zero `DllImport`
declarations**, so it carries no signatures either (§14 records the wrong turn already taken
once).

When the headers arrive the work is small and bounded, because `ZmcConsole` has one method:

```rust
impl ZmcConsole for ZmotionConsole {
    fn execute(&mut self, c: &ZmcCommand) -> Result<String, ZmcConsoleError> {
        // ZMC_DirectCommand(self.handle, c.render(), &mut buf, buf.len())
    }
    fn settle(&mut self) { std::thread::sleep(Duration::from_millis(1)); }
}
```

Nothing else in `smt-link` changes, and `smt zmc-dry-run` keeps working with no hardware.

## The full export table, as read

The 232 `ZMC_*` names, as `objdump -p` lists them:

```
ZMC_3FileRamDownBegin		 ZMC_ELcdDataGetEnd		  ZMC_GetZlibFileType
ZMC_3FileRamDownEnd		 ZMC_ELcdKeySet			  ZMC_GetZlibGlobalDefine
ZMC_3FileRamDownPart		 ZMC_ELcdMouseSet		  ZMC_GlobalArrayGet
ZMC_3FileRamDownPart_Bin	 ZMC_ELcdMouseSet2		  ZMC_GlobalVarGet
ZMC_3FileRamGetRemainSpace	 ZMC_ELcdOpen			  ZMC_HmiFileDecode
ZMC_ArrayReadf			 ZMC_ELcdSetFeature		  ZMC_HmiFileEncode
ZMC_ArrayWritef			 ZMC_ELcdVKeySet		  ZMC_JumpApp
ZMC_BreakAdd			 ZMC_EcatSdo_Recv		  ZMC_JumpZbios
ZMC_BreakClear			 ZMC_EcatSdo_Send		  ZMC_LocalRTManage
ZMC_BreakDel			 ZMC_EnumArray			  ZMC_Local_DirectCommand
ZMC_CalStringHash		 ZMC_EnumChildCard		  ZMC_Local_GetHmiInfo
ZMC_CallBack_AddCmd		 ZMC_EnumLabel			  ZMC_Local_GetHmiKeyState
ZMC_CallBack_Close		 ZMC_EnumLocal			  ZMC_Local_GetHmiVKeyState
ZMC_CallBack_GetChannels	 ZMC_EnumPara			  ZMC_Local_GetRegister
ZMC_CallBack_GetPtrRecv		 ZMC_EnumSub			  ZMC_Local_GetZvLatchInfo
ZMC_CallBack_GetPtrSend		 ZMC_EnumVar			  ZMC_Local_SetZvLatchInfo
ZMC_CallBack_InitDown		 ZMC_Execute			  ZMC_Local_SetZvLatchWrProtect
ZMC_CallBack_Setup		 ZMC_ExecuteGetReceive		  ZMC_Lock
ZMC_Callback_CheckBuff		 ZMC_ExecuteGetRemainBuffSpace	  ZMC_LowFormatNand
ZMC_Callback_CheckandWaitBuff	 ZMC_ExecuteNoAck		  ZMC_MakeMultiFileZpj
ZMC_Callback_WriteAck		 ZMC_ExecuteWaitDown		  ZMC_MakeOneFileZpj
ZMC_CancelOnline		 ZMC_FastOpen			  ZMC_MakeRealZpj
ZMC_Check3File			 ZMC_FindFirst3File		  ZMC_MakeRealZpjMem
ZMC_CheckFirmWare		 ZMC_FindFirstFile		  ZMC_MakeZar
ZMC_CheckProgramSyntax		 ZMC_FindNext3File		  ZMC_MakeZar2
ZMC_ClearLog			 ZMC_FindNextFile		  ZMC_MakeZarAndDown
ZMC_Close			 ZMC_FlashReadf			  ZMC_MakeZarAndDown2
ZMC_CustomCommand		 ZMC_FlashWritef		  ZMC_MakeZarAndRamRun
ZMC_CycleUpDisable		 ZMC_GerReceiveAndExecute	  ZMC_MakeZarAndRamRun2
ZMC_CycleUpEnable		 ZMC_GetAIn			  ZMC_MakeZlib
ZMC_CycleUpForceOnce		 ZMC_GetAxisFeatures		  ZMC_Modbus_Get0x
ZMC_CycleUpGetRecvTimes		 ZMC_GetAxisStates		  ZMC_Modbus_Get4x
ZMC_CycleUpReadBuff		 ZMC_GetAxises			  ZMC_Modbus_GetIEEE
ZMC_CycleUpReadBuffInt		 ZMC_GetChipId			  ZMC_Modbus_GetLong
ZMC_Delete3File			 ZMC_GetClientId		  ZMC_Modbus_Set0x
ZMC_DeleteFile			 ZMC_GetConnectString		  ZMC_Modbus_Set4x
ZMC_DirectCommand		 ZMC_GetConnectType		  ZMC_Modbus_SetIEEE
ZMC_Down3File			 ZMC_GetControllerIDDate	  ZMC_Modbus_SetLong
ZMC_Down3FileRam		 ZMC_GetCur3File		  ZMC_ModifyLocal
ZMC_DownFile			 ZMC_GetCurIpAddr		  ZMC_MultiLineN
ZMC_DownFirmWare		 ZMC_GetDaOut			  ZMC_Open
ZMC_DownMem3File		 ZMC_GetDllVersion		  ZMC_OpenCom
ZMC_DownMem3FileRam		 ZMC_GetErrcodeDescription	  ZMC_OpenEth
ZMC_DownMemFile			 ZMC_GetError			  ZMC_OpenEth2
ZMC_DownMemZar			 ZMC_GetFileState		  ZMC_OpenPci
ZMC_DownMemZarToRamAndRun	 ZMC_GetFirmWareInfo		  ZMC_Pause
ZMC_DownZar			 ZMC_GetHardId			  ZMC_PeakCom
ZMC_DownZarToRamAndRun		 ZMC_GetIn			  ZMC_ReadCmdBinPrefix
ZMC_DrivePara_GetExistList	 ZMC_GetInAll			  ZMC_ReadMessage
ZMC_DrivePara_GetGroupInfo	 ZMC_GetLocalRTState		  ZMC_RegisterRead
ZMC_DrivePara_GetInfo		 ZMC_GetMac			  ZMC_RegisterWrite
ZMC_ELcdClose			 ZMC_GetMaxLocalRTes		  ZMC_RemoveAll3Files
ZMC_ELcdCoderSet		 ZMC_GetMaxPciCards		  ZMC_ResetController
ZMC_ELcdDataCheck		 ZMC_GetOutAll			  ZMC_Resume
ZMC_ELcdDataCheckAndGetAll	 ZMC_GetOutput			  ZMC_ReturnDefault
ZMC_ELcdDataCheckAndGetAll2	 ZMC_GetProgress		  ZMC_RomZarDefault
ZMC_ELcdDataCheckAndGetAll32	 ZMC_GetSoftId			  ZMC_Run3FileRam
ZMC_ELcdDataGet			 ZMC_GetSoftVersion		  ZMC_RunZarFile
ZMC_ELcdDataGet2		 ZMC_GetState			  ZMC_SearchAndOpenCom
ZMC_ELcdDataGet32		 ZMC_GetStopPauseTaskid		  ZMC_SearchAndOpenEth
ZMC_ELcdDataGetAll		 ZMC_GetStringType		  ZMC_SearchEth
ZMC_ELcdDataGetAll2		 ZMC_GetSysSpecification	  ZMC_SetAutoUpCallBack
ZMC_ELcdDataGetAll2WithEvents	 ZMC_GetTaskStackState		  ZMC_SetAxisEnable
ZMC_ELcdDataGetAll32		 ZMC_GetTaskState		  ZMC_SetComCurID
ZMC_ELcdDataGetAll32WithEvents	 ZMC_GetTimeOut			  ZMC_SetComDefaultBaud
ZMC_ELcdDataGetAllWithEvents	 ZMC_GetTimeOutAutoClose	  ZMC_SetComDefaultID
ZMC_SetConnectSecureID		 ZMC_StepRun			  ZMC_UpFirmToMem
ZMC_SetControllerIDDate		 ZMC_Stop			  ZMC_UpLog
ZMC_SetCustomID			 ZMC_TempModBaud		  ZMC_UpLogToMem
ZMC_SetDaOut			 ZMC_TestSoftware		  ZMC_UpZar
ZMC_SetMac			 ZMC_UnLock			  ZMC_UpZarToMem
ZMC_SetOutAll			 ZMC_Up3File			  ZMC_UpZarToProject
ZMC_SetOutput			 ZMC_Up3FileToMem		  ZMC_WriteLog
ZMC_SetTimeOut			 ZMC_UpCurZpjToMem		  ZMC_ZVLatinImgGet
ZMC_SetTimeOutAutoClose		 ZMC_UpFile			  ZMC_ZVLatinImgGet2
ZMC_Signal_BasicP		 ZMC_UpFileToMem		  ZMC_ZVLatinImgGet32
ZMC_Signal_BasicV		 ZMC_UpFirmFile			  ZMC_ZVLatinImgGetInfo
ZMC_StartHardwareTest
```

The remaining five of the 237 are `DllCanUnloadNow`, `DllGetClassObject` and
`DllRegisterServer` — so the file is registrable as a COM server as well as a plain DLL,
⚠ which is not a route this project uses: COM would put an apartment and a marshalling
boundary on the motion path — plus `strlwr` and `strupr`, two C runtime string helpers that
leak out of the export table and mean nothing here.

---

## ✓ Closed the same day — 2026-10-05, the header and a 64-bit DLL

Everything above was read from the **32-bit** `zmotion.dll` `3.7.9.89`. Both blockers it
raised closed within the hour, and the binding this document said could not be written is
written: `smt-zmc-ffi`. See `docs/zmc-ffi.md` and `docs/SAFETY-RESIDUALS.md` (2026-10-05,
fourth).

| what arrived | md5 / version | what it closed |
|---|---|---|
| `github.com/lejoyke/ZMotionSDK`, head `dcc2929` | 64-bit `zauxdll.dll` `2.1.1.0`, `zmotion.dll` `4.8.6.62` | the 32-bit blocker; and `Zmcaux.cs`, a transcription of `zmcaux.h` |
| `zmotion.h` | 1681 lines, GB2312, 2024-10-22 | ⭐ **the signature blocker — the primary source itself** |
| `zmotion.dll` (64-bit) | `73a60f37fe0ff9befd8441ed611f2313`, `4.8.6.64`, `PE32+ x86-64` | the DLL the binding links against |
| `Zmcaux.cs` (vendor's own, namespace `cszmcaux`) | `ce474a7dcb4816876e967ddad2bd1908`, 327 `[DllImport]` | a cross-check |

### ✓ The four declarations, from the header

```c
int32 __stdcall ZMC_OpenEth(char *ipaddr, ZMC_HANDLE *phandle);                   // 230
int32 __stdcall ZMC_Close(ZMC_HANDLE handle);                                     // 295
int32 __stdcall ZMC_SetTimeOut(ZMC_HANDLE handle, uint32 timems);                 // 303
int32 __stdcall ZMC_DirectCommand(ZMC_HANDLE handle, const char *pszCommand,
                                  char *psResponse, uint32 uiResponseLength);     // 469
```

`typedef void* ZMC_HANDLE;` at line 86; `int32` / `uint32` are the header's own typedefs
for `signed int` / `unsigned int`; the whole file is wrapped in `extern "C"`.

✓ That last point **explains** the finding above rather than contradicting it: the 32-bit
DLL carried no mangled names because the library is plain C by design, which is exactly why
a symbol table could never have yielded a signature and why §14's rule was the right call.

### ⚠ What the earlier reading got wrong, and what it got right

- ✓ **Right**: every name this project needs exists; no type information is recoverable from
  the binary; a wrong signature on `ZMC_DirectCommand` corrupts the stack of the call that
  commands a gantry; 32-bit is incompatible with the 64-bit vision libraries `CLAUDE.md`
  commits to.
- ⚠ **Incomplete**: the export count. The 32-bit `3.7.9.89` has 237 exports (232 `ZMC_*`);
  the 64-bit `4.8.6.64` has 232 (229 `ZMC_*`). Different builds, different counts — the
  table above is not a correction of the one below, it is a different file.

### ⚠ The route this project did **not** take

The vendor's own `Zmcaux.cs` routes 324 of its 327 calls through `zauxdll.dll`, so the
auxiliary library is Zmotion's preferred C# path. `smt-zmc-ffi` binds `zmotion.dll`
directly: all four functions it needs are declared in `zmotion.h` and exported undecorated
by that one DLL, so the executable needs one file beside it rather than two, and every
signature comes from the primary source. `ZMC_ExecuteNoAck` (header line 424) is
deliberately **not** declared — a stop that is not acknowledged is not a stop.
