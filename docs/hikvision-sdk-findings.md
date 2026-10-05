# What arrived for the cameras, and why it does not yet unblock them

Date: 2026-10-05. Owner-supplied, with *"see whether these are any use"*.

**Short answer: the `.so` is the right *kind* of file and carries no types; the `.NET`
files are the ones `CLAUDE.md` rules out. What is still needed is the `Includes` folder.**

## What was supplied

| file | what it is | verdict |
|---|---|---|
| `libMvCameraControl.so.4.8.2.1` | the **native** MVS library, Linux x86-64, ELF, **stripped**, soname `libMvCameraControl.so`, md5 `d03f214a1432482a71a9fcd4e511dffd` | ✓ the right library, ⚠ no types, ⚠ wrong platform |
| `MvCameraControl.Net.dll` | the managed `.NET Standard 2.0` wrapper | ⛔ explicitly excluded by `CLAUDE.md` |
| `MvCameraControl.Net.xml` (×2, different builds) | its XML documentation, 4197 members | ⚠ useful prose, no layouts |
| `MvCameraControl.Net.deps.json` | the wrapper's `.NET` dependency manifest | ⛔ nothing for a Rust host |
| `MvCameraControlNetSamples_2019.sln` | the C# sample solution for Visual Studio 2019 | ⛔ nothing for a Rust host |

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

## What would close this

From an MVS installation on the Windows PC — usually
`C:\Program Files (x86)\MVS\Development\`:

- `Includes\MvCameraControl.h` — the entry points
- `Includes\CameraParams.h` — ⭐ the structs, which is the part nothing else here supplies
- `Includes\PixelType.h` — the pixel-format enumeration
- `Includes\MvErrorDefine.h` — the error codes
- `Libraries\win64\MvCameraControl.lib` and `MvCameraControl.dll`

With those, an `MvsSource` implements `smt_ui::FrameSource`, the console's two panes go
live, and nothing above them changes: `/api/stream/{id}` and the MJPEG writer are already
in place (`docs/operator-console.md`).

⚠⚠ Safety is unaffected either way. `SafetyResidual::AS_BUILT` is unchanged, and a camera
that cannot be reached is rendered as a panel of text saying so — never as a blank image
and never as a frozen last frame.
