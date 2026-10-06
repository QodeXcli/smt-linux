# What arrived for the cameras, and what it unblocked

Date: 2026-10-05. Owner-supplied, with *"see whether these are any use"*.

> ## ✓✓ Closed the same day — the headers arrived
>
> Everything below the first two sections is the record of the blocker, kept because it is
> why the headers were asked for. **The headers then arrived** — `MvCameraControl.h`,
> `CameraParams.h`, `PixelType.h`, `MvErrorDefine.h`, `MvISPErrorDefine.h`,
> `ObsoleteCamParams.h`, `MvObsoleteInterfaces.h` — and the binding is written:
> **`smt-mvs-ffi`**, with `smt mvs-probe` as its read-only command and
> `smt_mvs_ffi::MvsSource` implementing `smt_ui::FrameSource`, so the console's two panes
> go live. See the closing section, *What the headers actually settled*, and
> `docs/SAFETY-RESIDUALS.md` 2026-10-05 (fifth).
>
> ✓ Two things on the "what would close this" list below turned out **not to be needed**:
> the Windows x64 `MvCameraControl.lib`, and a Rust JPEG encoder. Why, in that section.
>
> ⚠ To *run* it the Windows PC needs the MVS runtime installed and intact — not a
> hand-copied `MvCameraControl.dll`, which loads three further MVS libraries of its own. The
> machine's actual DLL also turned out to be an older build missing one function the binding
> first declared; see *What the machine's own DLL changed*.

**Short answer at the time: the `.so` is the right *kind* of file and carries no types; the
`.NET` files are the ones `CLAUDE.md` rules out. What was still needed was the `Includes`
folder.**

## What was supplied

| file | what it is | verdict |
|---|---|---|
| `libMvCameraControl.so.4.8.2.1` | the **native** MVS library, Linux x86-64, ELF, **stripped**, soname `libMvCameraControl.so`, md5 `d03f214a1432482a71a9fcd4e511dffd` | ✓ the right library, ⚠ no types, ⚠ wrong platform |
| `MvCameraControl.Net.dll` | the managed `.NET Standard 2.0` wrapper | ⛔ explicitly excluded by `CLAUDE.md` |
| `MvCameraControl.Net.xml` (×2, different builds) | its XML documentation, 4197 members | ⚠ useful prose, no layouts |
| `MvCameraControl.Net.deps.json` | the wrapper's `.NET` dependency manifest | ⛔ nothing for a Rust host |
| `MvCameraControlNetSamples_2019.sln` | the C# sample solution for Visual Studio 2019 | ⛔ nothing for a Rust host |
| `libMvSDKVersion.so` (later the same day) | a 6 KB Linux stub, stripped, exporting exactly `GetSDKVersion` and `GetSDKVersionString` | ⛔ reports the MVS installation's version string and nothing else. Not needed: the binding reads the version from `MV_CC_GetSDKVersion` in the main library |
| `MvCameraControl.dll` (later still) | the machine's **own** library: `PE32+ x86-64`, 446 736 bytes, md5 `e5d366f93b72c861ebc6b03048353472`, 135 `MV_CC_*` exports, GenICam `VC120` | ✓ right architecture and 13 of the 14 bound functions, ⚠⚠ an **older build** missing `MV_CC_SaveImageEx3`, which changed the binding — see below |

## ✓ Every symbol this project needs exists

`nm -D --defined-only` over the `.so` gives **308 exported symbols, all of them `MV_*`**,
and every entry point `smt-vision/src/ffi.rs` names is among them:

```
MV_CC_EnumDevices      MV_CC_CreateHandle     MV_CC_OpenDevice      MV_CC_StartGrabbing
MV_CC_GetImageBuffer   MV_CC_FreeImageBuffer  MV_CC_SetCommandValue MV_CC_SetEnumValue
MV_CC_ConvertPixelType MV_CC_StopGrabbing     MV_CC_CloseDevice     MV_CC_DestroyHandle
```

## ⛔ And it carries no type information at all

**Zero** of the 308 are C++-mangled (`_Z…`), so no parameter types are encoded anywhere in
the file, and the library is stripped — there is no DWARF to recover a struct from.

This is the same state the first `zmotion.dll` was in, and the same rule applies:
`docs/MOTION-CONTROLLER-SELECTION.md` §14 — *"Do not reconstruct signatures from `nm`. The
headers, or nothing."* It closed there when `zmotion.h` arrived, and it closes here the
same way.

⚠ **The camera API is a harder case than the motion one, not an easier one.** The whole of
`smt_link::zmc` needed four functions, two of which take only a `char*`. A camera needs
`MV_CC_EnumDevices(MV_CC_DEVICE_INFO_LIST*)` and
`MV_CC_GetImageBuffer(handle, MV_FRAME_OUT*, timeout)` — **structs**, with reserved arrays
and unions whose field order and padding decide whether a frame's width, height and pixel
format are read or whether garbage is. Those layouts live in `CameraParams.h` and in no
other file here.

## ⚠ The `.NET` wrapper is ruled out by the project brief, deliberately

`CLAUDE.md`, *Adaptations already decided*: bind the **native** MVS C SDK and the Halcon
C/C++ API by FFI — *"do not depend on the legacy `.NET` wrappers
(`MvCameraControl.Net.dll`, `halcondotnet.dll`)"*. The legacy vendor application was built
on exactly these, and the point of the rewrite is not to inherit that stack.

⚠ Its `.xml` is documentation, not a header: it names members and their C# parameter types
(`MV_FRAME_OUT_INFO_EX` and friends appear by name) but carries **no field offsets, no
array lengths and no packing**, which is precisely what a binding needs. The assembly
itself holds `[StructLayout]` attributes, so the layouts could in principle be read out of
it — that is a *reconstruction*, one source removed from the header, on structs whose
misreading silently corrupts every frame. The header is one folder away; this is not the
trade to make.

## ⚠ Platform: the `.so` is Linux and the machine PC is Windows

The machine PC was reinstalled with Windows on 2026-10-05, and the motion binding
(`smt-zmc-ffi`) targets `x86_64-pc-windows-msvc`. A Linux `.so` cannot be linked into that
host. The vision binding needs the **Windows x64** library beside its headers.

## What closed this — the headers, supplied 2026-10-05

| file | what it settled |
|---|---|
| `MvCameraControl.h` (3554 lines) | the entry points, with `extern "C"` at line 62 — which is also *why* all 308 exports are undecorated and could carry no type |
| `CameraParams.h` (⭐) | the structs nothing else here supplied: `MV_FRAME_OUT`, `MV_FRAME_OUT_INFO_EX`, `MV_CC_DEVICE_INFO_LIST`, `MV_SAVE_IMAGE_PARAM_EX3`, and the nine-armed `SpecialInfo` union |
| `PixelType.h` | `MvGvspPixelType` and the `MV_GVSP_PIX_*` / `MV_PIXEL_BIT_COUNT` encoding |
| `MvErrorDefine.h` | ~90 error codes across five ranges |
| `MvISPErrorDefine.h`, `ObsoleteCamParams.h`, `MvObsoleteInterfaces.h` | read; nothing in the binding depends on them. `ObsoleteCamParams.h`'s `MV_SAVE_IMAGE_PARAM_EX` is the *superseded* form of the save struct — `EX3` in `CameraParams.h` is the live one, and that is the one bound |

### ✓✓ What the headers actually settled, and two things that turned out unnecessary

**The import library is not needed.** `smt-mvs-ffi/src/raw.rs` links with
`#[link(name = "MvCameraControl", kind = "raw-dylib")]`, which builds the import table from
the declarations themselves. So the `Libraries\win64\MvCameraControl.lib` asked for above is
not required at build time; the `MvCameraControl.dll` the MVS installer already put on the
machine is enough at run time.

**No image-encoder dependency is needed either.** `MV_CC_SaveImageEx3` encodes a frame into a
**caller-owned buffer** rather than to a file, so the JPEG the console's MJPEG stream needs
comes out of the SDK's own encoder — which already knows every Bayer and packed-colour format
its own cameras produce. A pure-Rust encoder would have had to be taught them.

**The nine struct layouts are verified on Linux CI, not only on the machine.** A layout needs
no library to link against, so `smt_mvs_ffi::types` is deliberately *not* behind the Windows
`cfg`, and its size and alignment tests run everywhere. Each expected number is arithmetic
over the header written out in the test — `MV_FRAME_OUT_INFO_EX` is 256 bytes, the union is
604 — so a reviewer checks the binding against the header, not against whatever the compiler
produced.

### ⚠⚠ The trap the headers contain, written down because it reads backwards

Every 8-bit Bayer format — `BayerGR8`, `BayerRG8`, `BayerGB8`, `BayerBG8` — is built from
`MV_GVSP_PIX_MONO` (`PixelType.h` lines 55–58), because one Bayer pixel *is* one sample. So a
**colour camera on this machine reports the MONO class**, and code that branched on the class
to decide "is this picture colour" would get it exactly wrong. Nothing in the binding branches
on it: the format is passed through to the SDK's encoder, which knows. `smt_mvs_ffi::pixel`
carries the note and the test.

### ⚠⚠ And the question the headers could not answer: which camera is which

The SDK reports a model, a serial and an IP. It does not report **which way a camera is
pointing**, and this machine's two point in opposite directions — one down at the board
reading fiducials, one up at the nozzle reading the part. Bound the wrong way round, every
placement correction is inverted and **nothing downstream refuses it**: both pictures are
well-formed, both pixel scales are plausible, every proof is produced.

So a console pane is bound to a **serial number** and to nothing else — no default, no
fallback to enumeration order (not stable across a reboot), and no "with one camera it must be
the top one", because a single camera's direction is not derivable either. `smt mvs-probe`
prints the serials; the operator writes them into `smt.toml` under `[cameras]`. One serial on
both panes is reported as a mistake. `CLAUDE.md`'s rule against invented calibration applies
to identity as much as to numbers.

### ⚠⚠ What the machine's own DLL changed — checked against the export table, not only the header

The DLL the owner supplied is **not the version the headers describe**: 135 `MV_CC_*` exports
against the 4.8.2.1 library's 308, built on GenICam `VC120`. Thirteen of the fourteen declared
functions are in it; **`MV_CC_SaveImageEx3` is not**.

That is worth more than a version note, because `raw-dylib` resolves imports **when the process
loads**. An unsatisfied declaration does not surface as a camera pane with a readable reason —
it stops `smt.exe` starting at all, with a loader error naming a DLL rather than a function.
The binding now calls **`MV_CC_SaveImageEx2`**, exported by that DLL and by the current library
both.

⚠ Its cost is `unsigned short` dimensions and a 65 500 px/side JPEG cap
(`MvCameraControl.h` 2689). Both cameras here are 2448×2048, and an oversized frame is
**refused rather than narrowed**: 70 000 cast to `u16` wraps to 4464, and the SDK would hand
back a correctly encoded picture of the wrong thing. `MvSaveImageParamEx3` is kept, unused and
size-checked, so a newer runtime is one declaration away.

⚠⚠ The DLL also loads `GenApi_MD_VC120_v3_0.dll`, `GCBase_MD_VC120_v3_0.dll` and
`MvRender.dll`. So *"copy `MvCameraControl.dll` beside the exe"* — which this document and
`CLAUDE.md` both implied — is wrong, and both are corrected: **install MVS and leave its
runtime folder intact.**

**The rule this leaves behind:** a header says a function exists; an export table says *this*
library has it. For a `raw-dylib` binding both have to agree, and the one on the machine is the
one that decides.

### ⚠ Still open after this

- The per-camera **pixel scale** remains unvalidated: the migration recovered three scales for
  two cameras with no stated mapping, so every derived correction is non-authoritative.
  `smt_vision::nine_point` is what closes it, against a known target on the machine — not this
  binding.
- **Halcon** is untouched. `smt-vision`'s matcher is still behind its trait; the shape-model
  side needs the Halcon C/C++ headers the same way this needed the MVS ones.
- The **Linux `.so`** is still of no use to the Windows host, and the `.NET` wrappers are still
  excluded by the brief.

⚠⚠ Safety is unaffected by any of it. `SafetyResidual::AS_BUILT` is unchanged — single-channel
safety wiring, no external device monitoring, no guard interlock, and **the E-stop needs a
person**. A camera that cannot be reached is rendered as a panel of text saying so, never as a
blank image and never as a frozen last frame — and a camera whose stream *stops* now reports
why, rather than holding its last picture as though it were current.
