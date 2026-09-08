# Camera integration — HikRobot MVS direct in Linux (max power, no vendor MVS app)

The machine has **two HikRobot industrial cameras**. The factory currently drives them
through HikRobot's Windows **MVS** application; the decision (owner, 2026-09) is to drive
them **directly from Linux via the native MVS SDK** — no MVS GUI, no `.NET` wrapper — so
the host gets full frame rate, hardware triggering, and its own timing. `CLAUDE.md` is
explicit: bind the **native MVS C SDK** and Halcon C/C++ API, not
`MvCameraControl.Net.dll` / `halcondotnet.dll`.

This note records the confirmed hardware and the wiring/software plan so the FFI, the
firmware trigger, and the calibration are not re-derived. It is the camera counterpart to
[encoder-integration.md](encoder-integration.md). The software seams already exist —
`smt_vision::camera::Camera`, `ShapeMatcher`, `CameraCalibration`, `pipeline::align` — and
`smt_vision::ffi` documents the exact MVS call sequence behind an off-by-default feature.
What is missing is only the SDK on the build host and a calibration run; nothing in the
architecture blocks.

## The two cameras (confirmed models, owner 2026-09)

| role in `smt_vision` | model | interface | sensor | resolution | pixel | shutter | trigger | rate |
|---|---|---|---|---|---|---|---|---|
| **`CameraId::BottomComponent`** — upward "fly-vision", part on the nozzle | **MV-CU013-A0UM** | **USB 3.0** | 1/2" CMOS | 1280×1024 (1.3 MP) | 4.8 µm | **global** | hardware + software | **201 fps** |
| **`CameraId::TopMark`** — downward on the gantry, PCB fiducials | **MV-CB060-10GM** | **GigE** | Sony IMX178 1/1.8" | 3072×2048 (6 MP) | 2.4 µm | rolling (board-level) | hardware + software | 19 fps (30 w/ compression) |

The pairing is not incidental — it is *why* each sensor was chosen, and it drives the
software:

- **Bottom = global shutter + hardware trigger + 201 fps.** This is the "fly vision"
  camera. It images the component while the head is **moving over it**; a global shutter
  freezes the part with zero motion smear, and a hardware trigger fires the exposure at
  the instant the nozzle crosses the camera. Rolling shutter here would shear a moving
  part — so this must stay hardware-triggered on the fly, never a leisurely software grab.
- **Top = rolling shutter, high resolution.** It reads PCB fiducials with the gantry
  **stopped**, so rolling shutter is fine, and the 6 MP / 2.4 µm sensor buys fiducial
  precision. Do not try to fly this camera.

## Interface / electrical

Cameras are not wired to the STM32 the way the encoder is — they run to the **host PC**.
Two different buses:

1. **USB3 (bottom camera).** Use a real USB 3.0 (5 Gbps) port and the cable that shipped
   with it; USB3 Vision needs the bandwidth and a marginal cable drops frames silently.
   Camera power is over the bus. The MVS SDK talks USB3 Vision through the same
   `libMvCameraControl.so` as GigE.
2. **GigE (top camera).** Give it a **dedicated NIC** (or a dedicated port on a
   multi-port card), not shared with the control-plane UDP link to the controller
   (ports 1000/6666 — see [udp-protocol.md](udp-protocol.md)). Set the NIC MTU to
   **9000 (jumbo frames)** and raise the socket receive buffer, or 6 MP frames tear.
   GigE Vision uses its own IP; keep it off the `192.168.1.x` control subnet.

### The hardware trigger for fly-vision

The bottom camera's exposure should be fired by the **controller**, not the host, so the
part is captured at the exact fly-over position. That is one opto-isolated line from an
STM32 output (a spare GPIO / strobe) to the camera's trigger input (Line0), configured in
MVS as `TriggerMode=On`, `TriggerSource=Line0`. This is **firmware + wiring work for
Phase 4**, alongside the encoder reads — record the chosen GPIO in
[encoder-integration.md](encoder-integration.md)'s pin budget when it is picked, since the
free-timer/GPIO accounting lives there. Until then the camera can run software-triggered
(`MV_CC_SetCommandValue(handle, "TriggerSoftware")`) for bring-up and calibration.

## Software on Linux — the MVS SDK

The authoritative binding target is the **public MVS Linux SDK** from HikRobot (the same
`MvCameraControl.h` + `libMvCameraControl.so` for both GigE and USB3 Vision) — **not** the
Windows `MvCameraControl.Net.dll` found in the SMB share (`SMT/…`), which is the wrong
platform and the wrong (managed) layer. The SDK is **not present on this build host**
(`/opt/MVS` does not exist here) and no camera is attached here, so the FFI cannot be
compiled or verified from this box — it is on-target work, like the firmware board shell.

Install path once on the machine's Linux host: the SDK unpacks to `/opt/MVS`, with
`/opt/MVS/bin/libMvCameraControl.so` and headers under `/opt/MVS/include`. Add
`/opt/MVS/bin` to the loader path, and for GigE run its `MvGigEConfig` / set the NIC as
above.

### The FFI — already scaffolded, complete it on-target

`smt_vision::ffi` (behind the `hikvision-halcon-ffi` feature, off by default with a
`compile_error!` guard so it never ships empty) already documents the exact sequence a
real backend runs:

```
MV_CC_EnumDevices → MV_CC_CreateHandle → MV_CC_OpenDevice → MV_CC_StartGrabbing
per frame: (MV_CC_SetCommandValue "TriggerSoftware" | hardware trigger)
           → MV_CC_GetImageBuffer → … → MV_CC_FreeImageBuffer
```

Implement `camera::Camera` over these; keep every `unsafe` confined to `ffi.rs` and expose
only the safe trait, exactly as the `MockCamera` does. The struct layouts
(`MV_CC_DEVICE_INFO`, `MV_FRAME_OUT`) must come from the installed `MvCameraControl.h` —
generate them with `bindgen` rather than hand-typing, so the field layout is the SDK's, not
a guess. The matcher side loads the migrated `.shm` shape models via Halcon
`read_shape_model` / `find_shape_model`.

## Calibration — the open gap, and which model is authoritative

Each camera needs a pixel→machine transform. There are **two sources in the legacy data,
and they disagree** — record which one wins:

- **Authoritative: the HALCON `.tup` files** (`Mark.tup`, `xz.tup`, `xz0.tup`), each a
  2×3 `HomMat2D` affine, parsed by `smt_migration::tup`. Their diagonal scales are
  **≈ 0.016 mm/px (Mark) and ≈ 0.036 mm/px (xz/xz0)**. This is the model that closed the
  `xjsj.txt:distortion` migration gap, because it is a well-defined affine.
- **Not authoritative: the loose `xjsj.txt` scales** (1.5 / 6.4 / 14.4 mm/px) that
  `smt_vision::calibration` currently carries as `provisional`. These **do not reconcile**
  with the `.tup` scales (off by ~40–400×) and have no stated polynomial form. Treat them
  as suspect; the calibration run should reconcile or discard them in favour of the `.tup`
  affines.

**Leading `.tup`→camera hypothesis** (to confirm, this *is* the open gap — three legacy
scales, two cameras, no stated mapping; `CameraCalibration::scale_validated` stays `false`
until a known-size target is imaged on each camera):

| `.tup` | → camera | reasoning | self-consistency |
|---|---|---|---|
| `Mark.tup` (~0.016 mm/px) | `TopMark` (fiducial) | name = fiducial **mark** | 2.4 µm sensor ÷ 16 µm/obj ⇒ ~0.15× mag, FOV ≈ 49×33 mm — plausible fiducial FOV |
| `xz.tup` / `xz0.tup` (~0.036 mm/px) | `BottomComponent` | two models ⇒ likely per-head/per-nozzle or initial-vs-tuned; `xz0` carries the large offset (18.15, −23.75) | 4.8 µm ÷ 36 µm/obj ⇒ ~0.13× mag, FOV ≈ 46×37 mm — plausible part FOV |

Until validated, corrections derived from any scale are **for observation, not motion**
(`CameraCalibration::is_authoritative()` == `scale_validated`) — the same discipline as an
unconfirmed link framing.

## Dependencies / order of work

1. Install the MVS Linux SDK on the machine host; give the GigE camera a dedicated NIC +
   jumbo frames; verify both enumerate with the SDK's sample tools.
2. Complete `smt_vision::ffi` against the installed `MvCameraControl.h` (bindgen), enable
   the `hikvision-halcon-ffi` feature, implement `Camera` for both, software-triggered.
3. **Calibration run:** image a known-size target on each camera; set `mm_per_px`,
   `x_sign`, `y_sign`, and `scale_validated = true`; confirm the `.tup`→camera mapping and
   retire the loose `xjsj.txt` scales. Only now may vision corrections drive motion.
4. Wire the hardware trigger (STM32 → bottom camera Line0) and switch fly-vision to
   hardware trigger (**Phase 4**, with the firmware rewrite).

Steps 1–3 can proceed on the machine now; step 4 lands with the firmware.
