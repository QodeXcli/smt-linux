# The camera binding: `smt-mvs-ffi`

Date: 2026-10-05. Companion to `docs/zmc-ffi.md`, and the same shape: a vendor DLL, a
header-derived binding in a crate of its own, and one read-only command to run first.

## What it is

| crate / command | what it does |
|---|---|
| `smt-mvs-ffi` | the FFI binding to Hikvision's `MvCameraControl`, and `MvsSource`, which implements `smt_ui::FrameSource` |
| `smt mvs-probe` | lists the cameras this host can see and **opens none of them** |
| `smt console` | the operator console; its two camera panes are now live where the hardware and the configuration allow it |

It is the **second** of two crates permitted to contain `unsafe`. `smt-mvs-ffi/Cargo.toml`
reproduces every workspace lint and overrides `unsafe_code = "forbid"`, adding
`unsafe_op_in_unsafe_fn = "deny"`. The other is `smt-zmc-ffi`. `cargo clippy --workspace`
still forbids `unsafe` everywhere else.

## Where the signatures come from

`docs/MOTION-CONTROLLER-SELECTION.md` §14: **"Do not reconstruct signatures from `nm`. The
headers, or nothing."** The owner supplied `MvCameraControl.h`, `CameraParams.h`,
`PixelType.h`, `MvErrorDefine.h`, `MvISPErrorDefine.h`, `ObsoleteCamParams.h` and
`MvObsoleteInterfaces.h` on 2026-10-05, after the stripped `.so` proved the rule's point —
308 exports, zero types. Every declaration in `src/raw.rs` and every field in `src/types.rs`
carries its header line number, and each name was checked against the library's own symbol
table.

The headers are not vendored into this repository. They are kept at
`/mnt/project-files/hikvision-sdk/`.

### ⚠⚠ The two cameras are not the same kind — one GigE, one USB

Owner, 2026-10-05. That is the real case on this machine, not an edge case, and it has two
consequences the binding handles:

- `enumerate()` asks for `MV_GIGE_DEVICE | MV_USB_DEVICE` together, so both appear in one
  list, and `smt mvs-probe` labels each row with its transport. ✓ A person reading the probe
  can tell them apart at a glance, which makes step 2 below easier than it would be with two
  identical cameras.
- ⚠ **Only the GigE camera has a stream packet size, and leaving it at the default is how a
  pane goes black.** `MV_CC_GetOptimalPacketSize` is unsupported on USB3 and CameraLink
  (`MvCameraControl.h` 2173–2186), so the binding calls it for GigE only, between
  `MV_CC_OpenDevice` and `MV_CC_StartGrabbing`, and applies the answer to
  `GevSCPSPacketSize`. The chain it breaks: a default packet size on a busy or
  jumbo-capable link drops packets → a dropped packet makes a torn frame → this crate
  **discards** a torn frame rather than showing it → the operator sees a pane that is simply
  black with no stated cause. Tuning it is non-fatal: a camera streaming at its own default
  is worth having, so a failure is recorded as a caveat (`MvsSource::caveat`) and reported,
  not raised.
- ⚠ Transport is a typed `Transport`, not a string, because two code paths now branch on it
  and a mistyped string comparison would fail *silently* — by not tuning the GigE camera.

⚠⚠ **And the mixture does not make the panes auto-bindable.** Being able to tell the cameras
apart is not knowing which way either one points. The serial rule below is unchanged, and a
test asserts that a GigE/USB pair with no configuration still refuses to bind either pane.

### Fifteen declarations, not 308

`MV_CC_GetSDKVersion`, `MV_CC_EnumDevices`, `MV_CC_CreateHandle`, `MV_CC_OpenDevice`,
`MV_CC_CloseDevice`, `MV_CC_DestroyHandle`, `MV_CC_StartGrabbing`, `MV_CC_StopGrabbing`,
`MV_CC_GetImageBuffer`, `MV_CC_FreeImageBuffer`, `MV_CC_SaveImageEx2`,
`MV_CC_SetEnumValueByString`, `MV_CC_SetCommandValue`, `MV_CC_SetIntValueEx`,
`MV_CC_GetOptimalPacketSize`.

Each one not declared is another width to get wrong for no gain, and cannot be reached from
this workspace at all.

## What the operator does

### 1. Install the MVS runtime on the Windows PC

- ✓ **No `.lib` is needed.** `raw.rs` links with `kind = "raw-dylib"`, which builds the
  import table from the declarations, so there is nothing to link against at build time.
- ✓ **No JPEG encoder is needed.** `MV_CC_SaveImageEx2` encodes into a buffer this crate
  owns.

⚠⚠ **Corrected 2026-10-05: `MvCameraControl.dll` on its own is not enough.** This document
used to say the DLL had to be "findable at run time — on `PATH`, or beside `smt.exe`", which
reads as *copy that one file*. The owner then supplied the machine's actual DLL and its own
import table settles it: it loads **`GenApi_MD_VC120_v3_0.dll`, `GCBase_MD_VC120_v3_0.dll`
and `MvRender.dll`** (besides the Windows `KERNEL32` / `ADVAPI32` / `WS2_32` / `WINMM`).
Copying one file out of an MVS installation produces a load failure at startup with no
useful message.

So: **install MVS and leave its runtime folder intact**, and let `smt.exe` find it — the
installer puts it on `PATH` (typically
`C:\Program Files (x86)\MVS\Runtime\Win64_x64`). Do not hand-copy DLLs.

⚠⚠ **And the export table is version-dependent, which is a load-time failure, not a
run-time one.** The DLL the owner supplied is an **older build**: 135 `MV_CC_*` exports
where the 4.8.2.1 library has 308, linked against GenICam `VC120`. It does **not export
`MV_CC_SaveImageEx3`**, which the first draft of this binding declared. With `raw-dylib`,
imports are resolved **when the process loads**, so a declaration the runtime does not
satisfy does not fail on first use — it stops `smt.exe` starting at all.

The binding therefore calls **`MV_CC_SaveImageEx2`**, exported by that DLL *and* by the
current library. ⚠ Its one cost: `unsigned short` dimensions, and the header caps JPEG at
65 500 px per side. Both cameras here are 2448×2048, and `grab_jpeg` **refuses** a larger
frame rather than narrowing it — a wrapped width encodes cleanly and shows the wrong thing.
`MvSaveImageParamEx3` is kept in `types.rs`, unused and size-checked, so moving to `Ex3` on
a newer runtime is one declaration and one struct.

⚠ For the **GigE** camera, the host NIC must be on a subnet that reaches it, or it will not
enumerate at all. This PC already carries several addresses for the controllers
(`192.168.0.100` for the ZMC, `192.168.1.106` and `192.168.2.106` for the vendor boards); the
camera's subnet is one more, and Claude does not change Windows network settings.

### 2. Read the serial numbers

```
smt --config smt.toml mvs-probe
```

Read-only: `MV_CC_GetSDKVersion` and `MV_CC_EnumDevices`, nothing else. No handle is
created, no device opened, no stream started, no frame taken — so it cannot take a camera
away from MVS or from the vendor software, and it changes nothing.

It prints each camera's transport, model, serial, IP and operator-assigned name, and then
what to do next.

### 3. Say which camera is which

```toml
[cameras]
top_mark_serial         = "..."   # the DOWNWARD camera, reads the PCB fiducials
bottom_component_serial = "..."   # the UPWARD camera, sees the part on the nozzle
```

### 4. Open the console

```
smt --config smt.toml console
```

## ⚠⚠ The one thing this binding refuses to guess

The SDK reports a model, a serial and an IP. It does not report **which way a camera is
pointing**. This machine's two point in opposite directions, and bound the wrong way round
every placement correction is inverted — with **nothing downstream to refuse it**, because
both pictures are well-formed, both pixel scales are plausible and every proof is produced.
The gantry would simply place parts in mirrored error.

So a pane is bound to a **serial number** and to nothing else:

- no default;
- no fallback to enumeration order, which is not stable across a reboot;
- no "with only one camera it must be the top one" — a single camera's direction is not
  derivable either;
- one serial on both panes is reported as a mistake, because it would show the same camera
  twice and silently mean the nozzle is never looked at.

An unconfigured pane reports that it is unconfigured and lists the serials it can see.
`CLAUDE.md`'s rule against invented calibration is applied to *identity*, not only to
numbers. The decision lives in `smt_mvs_ffi::device::plan_pane`, deliberately outside the
Windows `cfg` and with no `unsafe`, so it is tested on every host including CI.

## ⚠ Two more refusals on the frame path

- A frame with `nLostPacket != 0` is **discarded**, never shown. A torn frame read as whole
  puts a fiducial in the wrong place.
- `MV_OK` with a null buffer or a zero length is a **failed grab**, not an empty picture.

⚠ And a pane whose stream fails reports **why** instead of holding its last frame. `smt-ui`'s
camera rule — *a pane that is not live renders as text saying why, not a blank or frozen
image* — now survives a mid-run failure, not only a cold start.

## ⚠⚠ The trap in `PixelType.h`

Every 8-bit Bayer format is built from `MV_GVSP_PIX_MONO` (lines 55–58), because one Bayer
pixel is one sample. **A colour camera therefore reports the MONO class**, and code that
branched on the class to decide "is this colour" would get it backwards. Nothing here
branches on it; the format goes to the SDK's encoder, which knows.

## ⚠ What a camera does not grant

`SafetyResidual::AS_BUILT` is unchanged: **single-channel safety wiring, no external device
monitoring, no guard interlock**, and **the E-stop needs a person**. A camera adds no safety
function and takes none away.

A picture also grants no authority. `smt_vision::pipeline::align` refuses to call a
correction authoritative while the per-camera pixel scale is unvalidated — which it is on
this machine, because the migration recovered three scales for two cameras with no stated
mapping. `smt_vision::nine_point` is what closes that, against a known target on the
machine. This binding cannot bypass it.

Opening a camera does write one GenICam node, `TriggerMode = Off`, so the live view is
continuous. That is a camera setting; nothing on the machine moves because of it.

See `docs/SAFETY-RESIDUALS.md` 2026-10-05 (fifth), `docs/hikvision-sdk-findings.md` and
`docs/operator-console.md`.
