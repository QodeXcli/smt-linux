# Camera integration — HikRobot MVS direct in Linux (max power, no vendor MVS app)

> ⚠ **Host OS changed 2026-12-01 (owner): the machine host is now Windows 10 19044
> LTSC, not Linux** — it was reinstalled for the Delta drive software
> (ASDA-Soft is Windows-only), and WSL2 is impossible on this LTSC image (no
> `lxss.sys` / `LxssManager.dll`). The FFI crates therefore load the Windows
> DLLs natively (`MvCameraControl.dll`, `zmotion.dll`; see `smt-vision-ffi` /
> `smt-zmc-ffi` `sys.rs` for search order, calling convention, the LLP64 audit,
> and the Windows bindgen gate). The Linux SDK layout described below is kept
> for reference — it is what the driver was first written against, and it
> applies again if a Linux host is ever used. The "direct from the native C
> SDK, no MVS GUI, no `.NET` wrapper" decision is unchanged.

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
the MVS driver is implemented in the quarantined `smt-vision-ffi` crate (see "The FFI"
below), with the ZMC303X driver in `smt-zmc-ffi` and the MJPEG service in `smt-app`.
What is missing is only the SDK on the build host (for the bindgen layout diff) and a
calibration run; nothing in the architecture blocks.

## The two cameras (confirmed models, owner 2026-09)

| role in `smt_vision` | model | interface | sensor | resolution | pixel | shutter | trigger | rate |
|---|---|---|---|---|---|---|---|---|
| **`CameraId::BottomComponent`** — upward "fly-vision", part on the nozzle | **MV-CU013-A0UM** | **USB 3.0** | 1/2" CMOS | 1280×1024 (1.3 MP) | 4.8 µm | **global** | hardware + software | **201 fps** |
| **`CameraId::TopMark`** — downward on the gantry, PCB fiducials | **MV-CB060-10GM-S-W** | **GigE** | Sony IMX178 1/1.8" | 3072×2048 (6 MP) | 2.4 µm | rolling (board-level) | hardware + software | 19 fps (30 w/ compression) |

The pairing is not incidental — it is *why* each sensor was chosen, and it drives the
software:

- **Bottom = global shutter + hardware trigger + 201 fps.** This is the "fly vision"
  camera. It images the component while the head is **moving over it**; a global shutter
  freezes the part with zero motion smear, and a hardware trigger fires the exposure at
  the instant the nozzle crosses the camera. Rolling shutter here would shear a moving
  part — so this must stay hardware-triggered on the fly, never a leisurely software grab.
  **Owner-confirmed 2026-09-09: both cameras capture accurately while in motion** — so the
  pipeline must be built around triggered on-the-fly grabs, not stop-and-shoot; the whole
  cycle-time gain of this machine class depends on never stopping to image.
- **Top = rolling shutter, high resolution.** It reads PCB fiducials with the gantry
  **stopped**, so rolling shutter is fine, and the 6 MP / 2.4 µm sensor buys fiducial
  precision. Do not try to fly this camera.

## Device identity — as enumerated in MVS on the machine (2026-09)

The exact units, read off the MVS Device List. **Match cameras by serial number in the
FFI, never by enumeration order** — order is not stable across reboots/reconnects, the
serial is. These are the physical identifiers to bind `CameraId` to:

| `CameraId` | model | serial | bus id | firmware |
|---|---|---|---|---|
| `TopMark` (fiducial) | MV-CB060-10GM-S-W | **DA6699970** | MAC `34:BD:20:67:66:C5` | — |
| `BottomComponent` (fly) | MV-CU013-A0UM | **DA5607758** | GUID `2BDFA5607758` | V4.0.2 230926 |

The host PC has **four** NICs; replicate this layout on the Ubuntu host:

| subnet | purpose |
|---|---|
| `192.168.1.106` | STM32 controller — UDP control (ports 1000/6666, [udp-protocol.md](udp-protocol.md)) |
| `192.168.2.106` | **Head controller** — the machine's SECOND board: Z, R, vacuum/purge valves, feeders, UDP port **2000** (owner-confirmed 2026-09-12, pings at ttl 255). Not a camera |
| `192.168.3.106` | **GigE camera** — dedicated NIC (already wired this way by the vendor) |
| `192.168.31.x` | office LAN / SMB (host address withheld from the repository) |

⚠ **The GigE camera currently has no static IP.** MVS shows it on `169.254.198.102`
(link-local) with mask `255.255.0.0` — an APIPA fallback, not on the `192.168.3.x` NIC
subnet, which is why MVS flags it. On Ubuntu, give the camera a **persistent static IP on
`192.168.3.x`** (SDK IP configurator / `MV_GIGE_ForceIpEx`) so streaming is clean and the
address is deterministic.

### ⚠ Jumbo frames are not available on this host (measured 2026-09-12)

The camera NIC's `r8169` driver reports `maxmtu 6122`, so MTU 9000 cannot be set at all,
and a DF-ping sweep at 3000-6122 failed end to end while the NIC itself was at 6122 —
so the far side (switch or camera) is at 1500. MTU was reverted to 1500 and the camera
answers cleanly (0.33 ms, no loss).

⚠ One honest caveat on that test: it used ICMP with DF. Some industrial cameras refuse
large ICMP while still accepting large UDP, and GigE Vision runs on UDP — so a false
negative is possible. Read the camera's `GevSCPSPacketSize` in the Hikrobot tool (or the
switch's jumbo setting, if it is managed) to settle it.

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

### Illumination — LED ring light (installed)

A **two-colour (red + white) LED ring light** is installed (owner-confirmed 2026-09).
Illumination is part of the vision model, not an accessory: the `.shm` shape models and the
exposure were tuned under specific light, so a matcher run under the wrong colour/intensity
will score differently. Typical division of labour on this class of machine — **to confirm
during the calibration run**, not asserted:

- **red** tends to raise fiducial/pad contrast on a PCB (solder-mask vs copper) → the
  `TopMark` fiducial read;
- **white** is the general-purpose light for imaging a component body → the
  `BottomComponent` part read.

Two things must be pinned down during bring-up and recorded here:

1. **Which colour each camera uses**, and at what intensity — this belongs with each
   `.shm`/exposure so a capture is reproducible.
2. **How the light is switched** — if the controller drives it (a GPIO/relay, strobed in
   step with the fly-vision trigger) it is firmware + wiring work and its output must join
   the pin budget in [encoder-integration.md](encoder-integration.md); if it is always-on
   or hand-set, note that instead. Strobing the light with the hardware trigger is the
   higher-power option for fly-vision (a bright pulse at exposure beats continuous light).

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

Install path once on the machine's Linux host: the SDK unpacks to `/opt/MVS`
(`libMvCameraControl.so` under `/opt/MVS/lib/64`, headers under `/opt/MVS/include`,
samples under `/opt/MVS/Samples`, the IP configurator + a GUI under `/opt/MVS/bin`).

**Install steps** (download the Linux **x86_64** package from the HikRobot download centre —
`en.hikrobotics.com` → Service → Download → MVS → Linux):

```sh
# Debian/Ubuntu:
sudo dpkg -i MVS-*_x86_64_*.deb
# or the generic tarball:
tar -xzf MVS-*_x86_64_*.tar.gz && cd MVS-*/ && sudo ./setup.sh
# the installer sets MVCAM_COMMON_RUNENV and LD_LIBRARY_PATH in /etc/profile.d;
# re-login or:  source /etc/profile
```

**USB3 (bottom camera)** — the default usbfs buffer (16 MB) is too small for
1.3 MP @ 201 fps and drops frames; raise it, and make it persistent:

```sh
echo 1000 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb   # now
# persistent: add  usbcore.usbfs_memory_mb=1000  to the kernel cmdline (GRUB)
```

Non-root access needs the udev rules the installer ships (or run the host service as root).

**GigE (top camera)** — dedicated NIC on `192.168.3.x` (the vendor's layout above), off the
`192.168.1.x` control subnet:

```sh
sudo ip addr add 192.168.3.106/24 dev <nic>         # the camera NIC
sudo ip link set dev <nic> mtu 9000                 # jumbo frames
sudo sysctl -w net.core.rmem_max=33554432           # big receive buffer
sudo sysctl -w net.core.rmem_default=33554432
sudo sysctl -w net.ipv4.conf.<nic>.rp_filter=0      # don't reverse-path-drop GVSP
```

Then give the **camera** a persistent static IP on that subnet (e.g. `192.168.3.10`) — it
is currently on link-local `169.254.198.102` — with the `/opt/MVS/bin` IP Configurator or
`MV_GIGE_ForceIpEx` from a sample. Allow the GigE Vision UDP ports (GVCP 3956 + the GVSP
stream) through the firewall.

**Verify** both enumerate before writing any code: run a sample headless, e.g.
`/opt/MVS/Samples/64/C/GrabImage` (or the Python sample under
`/opt/MVS/Samples/64/Python`), or launch the GUI once. The Dev Guide is in `/opt/MVS/doc`.

### The FFI — implemented in the quarantined crates (`smt-vision-ffi`, `smt-zmc-ffi`)

The MVS camera driver lives in `smt-vision-ffi`, **not** in `smt_vision::ffi` (that
module is now documentation-only; its old `compile_error!` guard was removed when the
real crates landed, and `hikvision-halcon-ffi` is a no-op compatibility marker). The
driver implements the exact sequence below, with the additions the pure-Rust layer
requires:

```
MV_CC_EnumDevices → MV_CC_CreateHandle → MV_CC_OpenDevice → MV_CC_StartGrabbing
per frame: MV_CC_ClearImageBuffer (discard stale) → MV_CC_SetCommandValue "TriggerSoftware"
           → MV_CC_GetImageBuffer → … → MV_CC_FreeImageBuffer
```

plus `ExposureAuto`/`GainAuto` off and `PixelFormat=Mono8` on open, GigE packet size
via `GetOptimalPacketSize` (top camera only). Cameras are matched **by serial only**
(`DA6699970` top, `DA5607758` bottom), never by enumeration index.

⚠ **Not yet bindgen-verified.** The SDK is absent from the development VM, so the
`MV_CC_DEVICE_INFO` / `MV_FRAME_OUT` layouts in `smt-vision-ffi/src/sys.rs` are
hand-written from the public header and asserted in unit tests (serial offsets,
sizes). Before first use on the machine host, run the bindgen diff procedure in
that module's docs and fix any drift. The crates compile with no SDK present
(runtime `dlopen`) and fail loudly at `open()` time, naming the searched paths.

The ZMC303X motion driver lives in `smt-zmc-ffi` (`ZMC_OpenEth` / `ZMC_Execute` /
`ZMC_Close`, signatures from the repo's `.ps1` DllImports). It implements
`ZmcGantryMotion` over BASIC (`BASE(0,1)+MOVE`, `RAPIDSTOP`, `MPOS` polling) with
the dual-Y skew check **signed for the fitted `CONNECT(-1)` lock**:
`|MPOS(1) + MPOS(2)|`, not `|MPOS_Y1 − MPOS_Y2|` (the unsigned form reads ~2× the
Y position as skew). The 500 pulses/mm scale comes from the fitted `autorun.bas`,
not from a ruler — verify on-machine.

The dual-camera MJPEG service (`smt camera-service`, port 8082) lives in `smt-app`
behind `--features mvs-ffi,zmc-ffi` and replaces `camera_service.py` (streams,
snapshots, nozzle auto-centering, LED control via the three-controller topology
router). It commands no motion. Text overlays are omitted (no font rasterizer in
pure Rust); the same values are served as JSON (`/api/vision/nozzle-center`,
`/status`).

## Standards compliance & throughput (owner, 2026-09-10: use the full HikRobot standard)

The binding must follow the **HikRobot / GenICam stack to the letter** — not a minimal
"grab a frame" shim — so acquisition runs at full rate and in lock-step with motion for the
fastest possible pick-and-place:

- **GenICam SFNC** for every camera setting through the node map (`MV_CC_SetEnumValue` /
  `SetFloatValue` / `SetIntValue`): `PixelFormat`, `ExposureTime`/`ExposureAuto=Off` (fixed
  for deterministic timing), `Gain`, `AcquisitionMode=Continuous`, `TriggerMode`,
  `TriggerSource`, `AcquisitionFrameRate`. No magic registers.
- **Transport per bus:** the fiducial camera is **GigE Vision** (packet size to the NIC MTU
  via `GevSCPSPacketSize=8192` with jumbo frames, `GevSCPD` inter-packet delay tuned,
  resend enabled); the fly camera is **USB3 Vision** (raised `usbfs_memory_mb`, dedicated
  controller). Both through the one `libMvCameraControl`.
- **Hardware trigger for fly-vision** (`TriggerMode=On`, `TriggerSource=Line0`, debounced),
  fired by the controller as the nozzle crosses the camera — image on the move, never stop.
- **Zero-copy, callback acquisition:** register `MV_CC_RegisterImageCallBackEx` (or
  `GetImageBuffer`/`FreeImageBuffer`) and match on the frame; avoid `GetOneFrameTimeout`
  polling. Read frame timestamp/ID from **chunk data** so each frame ties to the exact
  motion state.
- **Throughput budget:** the fly camera is 201 fps global-shutter and the fiducial camera
  ~19 fps at 6 MP — size the pipeline so vision is never the cycle-time bottleneck; the
  alignment result must be ready before the head arrives at place.

These are recorded so the FFI is written to the standard the first time; the studio's
Camera tab (`webui/placement-studio.html`) already models the operator side of this
(per-head nozzle→camera calibration, fiducial teach, light, similarity, pixel scale).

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
