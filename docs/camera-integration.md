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
⚠ That page is a **demonstration**, not the design: it is not connected to the machine, sends nothing to it and every number on it is invented (it carries a banner saying so; see
`docs/CYCLE-DATA.md`, «The bottom camera's centre … (H3)»). Treat it as a sketch of the operator side, never as evidence of how the machine behaves.

## Calibration — the open gap, and which model is authoritative

Each camera needs a pixel→machine transform. There are **two sources in the legacy data,
and they disagree** — record which one wins:

- **Authoritative: the HALCON `.tup` files** (`Mark.tup`, `xz.tup`, `xz0.tup`), each a
  2×3 `HomMat2D` affine, parsed by `smt_migration::tup`. Their scales (√|det| of the 2×2
  part, which the diagonal entries agree with) are **16.1 µm/px for Mark (proper rotation),
  29.2 µm/px for xz (proper rotation) and 36.3 µm/px for xz0 (mirrored, det < 0)**. Mark and
  xz0 are computed from the matrix entries that the tests in `smt-migration/src/tup.rs` assert
  (its only scale check is for xz0, at about 36 µm/px and within 5 µm/px). The xz figure is taken
  from the 0201 calibration plan: `xz.tup` itself is not in this repository, so it is not
  re-checked here. This is the model that closed the `xjsj.txt:distortion` migration gap,
  because it is a well-defined affine.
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
| `Mark.tup` (16.1 µm/px, proper rotation) | `TopMark` (fiducial) | name = fiducial **mark** | 2.4 µm sensor ÷ 16 µm/obj ⇒ ~0.15× mag, FOV ≈ 49×33 mm — plausible fiducial FOV |
| `xz.tup` (29.2 µm/px, proper rotation) | `BottomComponent` | one of two models ⇒ likely per-head/per-nozzle or initial-vs-tuned | 4.8 µm ÷ 29.2 µm/obj ⇒ ~0.16× mag, FOV ≈ 37×30 mm — plausible part FOV |
| `xz0.tup` (36.3 µm/px, mirrored) | `BottomComponent` | the other model; carries the large offset (18.15, −23.75) mm | 4.8 µm ÷ 36.3 µm/obj ⇒ ~0.13× mag, FOV ≈ 46×37 mm — plausible part FOV |

Until validated, corrections derived from any scale are **for observation, not motion**
(`CameraCalibration::is_authoritative()` == `scale_validated`) — the same discipline as an
unconfirmed link framing.

## Vision-calibration records, the nozzle frame, and the routine order (0201 plan, C8)

The calibration card runs four routines. Each one that finishes writes a **record**, and the
camera service keeps them in `vision-cal/` beside `camera_service.py`:

- `records/<kind>-<16 hex>.json`: one record, never overwritten; its id is the hash of the
  record without its id.
- `records/<id>.samples.json`: its measurements, whose sha256 the record holds.
- `active.json`: `{kind: id}`, the record each consumer uses.

| kind | made by (card block) | what it holds |
|---|---|---|
| `top_plate` | 1, glass plate | the top camera's scale and rotation, the gantry's scale and squareness; gives the `cam_preview` bridge |
| `bottom_map` | 2, nozzle 1's tip | the bottom camera's J, image px per commanded mm at the tip plane; gives the `bcam_preview` bridge |
| `nozzle_axes` | 3, the nozzles' axes | each nozzle's rotation axis, focus depth and runout, and the offsets proposed for `nozzle-calibration.json` |
| `r_cal` | R, the R test with a part | signed steps per degree of R, measured |

A part check (block 4) writes evidence (`pick_verify` or `pick_reject`) and no record, so it
activates nothing.

**Verdicts and activation.** An ok record is activated when it is finished. A warn record is
stored and waits for «فعال کن». A fail record is stored for the history and is never activated
(`fit_residual`). The history (`/api/v2/cal/history`, the card's «📜 تاریخچه‌ی کالیبراسیون»)
lists the 500 newest records, newest first, which is the most one answer carries; a record older
than those is not on the page. «فعال کن» on an older ok or warn record points `active.json`
back at it, which is a rollback; no record is deleted or edited. A record of a kind that has a
bridge posts its preview matrix to the server after activation (`/api/topcam/cal`, and
`?cam=bottom` for the bottom camera). Activating a `nozzle_axes` record does not touch the nozzle
file; «↩ دوباره ثبت در فایل نازل‌ها» does, through `/api/calibration/apply-offsets`. The page's job
log records each activation; the journal has no event for an activation.

Note, 2026-10-21 (merge of the 0201 track into the merged app): the last sentence above does not hold, and did not hold on the 0201
branch either: the journal service (`docs/JOURNAL.md`) watches `vision-cal/active.json`, so while that service runs each activation
or rollback is recorded as a `config.file_changed` event and a `vcal_activation` row, which the records hub's settings view lists
(`/api/vcal/history`); a write by «↩» to `nozzle-calibration.json` is a recorded file change in the same way. It is the service's file
watcher that sees the change, not an event the page or the camera service sends, so with the service stopped nothing records it,
and the journal has no event for the operator's confirm. The sentence is left as the 0201 track wrote it.

**The nozzle frame** (`offset_frame: "nozzle_1"`, described in `webui-server.ps1`):

- `off_1 = (0, 0)` and `off_n = axis_n − axis_1`, so nozzle 1 is the reference by definition.
- `bottom_camera_center` (bcc) is the gantry pose with nozzle 1's axis on the bottom image
  centre. The gantry position over the bottom camera for nozzle n is `bcc − off_n`.
- `top_link = (nozzle 1 axis) − (top camera centre ray) at board height`: the putty imprint, the
  one vector tying the nozzles to the top camera. It has a field of its own and is not an offset.
- The place target is built, as `G = T − top_link − off_n`: `Get-NozzleBoardXy` and the tip preview
  (`Invoke-TipPreview`) in `webui-server.ps1`, and `Get-RunGantryPoint` in `cycle.ps1` for the run plan. The
  `+ gantry_add` term of the earlier sketch is not applied by any code. A production cycle exists
  (`Start-Run` in `cycle.ps1`, `POST /api/run/start`, `docs/CYCLE.md`); it has run only against fixtures and a
  simulator, never on the machine, and the plan check still refuses `part_check: on`
  (`part_check_unavailable`), so no run checks a part with the bottom camera before it places it.
- That place is a **prediction** from the file. For nozzle 1 it rests on `top_link` alone (its offset is 0 by
  definition, reported as the reference nozzle, not as an unmeasured offset); for any other nozzle it also rests
  on that nozzle's offset, which is marked measured only when `calibrated` says so. `top_link` has no measured flag.
- A `focus_z_steps` written with an offset makes the nozzle calibrated. From then on
  move-to-bottom-cam lowers it to that depth on its own, open loop, and the head board does not
  acknowledge the Z move.

**The routine order.** Each block needs what is above it:

1. Block 1 (`top_plate`) needs nothing else. It raises any nozzle it believes is down, refuses to
   begin before a head reset has homed them, and leaves them up.
2. Block 2 (`bottom_map`) needs nozzle 1 hand-set over the bottom camera at its focus depth.
3. Block 3 (`nozzle_axes`) needs an active `bottom_map` (`no_bottom_map` otherwise) and nozzle 1
   at a hand-set depth (`ref_focus_not_set` otherwise). An ok result is written to the nozzle
   file, a warn result waits for its click, and a fail result is never written.
4. Block 4 (the part check) needs an active `bottom_map`, and a nozzle measured in block 3
   (`nozzle_not_measured` otherwise). ⟳ turns the part by the active `r_cal`, and runs the R test
   first when there is none.

The centring routines and the older wizards move by the active preview scales, which blocks 1
and 2 fit. Their gantry distances are the commanded ones: nothing here checks the pulses per mm
with a ruler. The nozzle-centre figure on the old studio still uses the unmeasured 3.75 µm/px
(`MICRONS_PER_PIXEL`), and its label says so.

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
