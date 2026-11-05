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
- A future place target would be `G = T − (top_link + off_n) + gantry_add`. This is not built:
  there is no pick-and-place cycle yet.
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

## فوکوس خودکار نوک نازل — automatic nozzle-tip focus (session kind `focus`, 2026-10-23)

**Why it exists.** The calibration card's tip search reported «نوک نازل نامعلوم ... پیدا نشد» and «تصویر ... ثابت نشد». The bottom camera has no
focus motor: the only thing that changes how sharply it sees a tip is the nozzle's own Z (the object distance). So the autofocus is a
**Z move**: one nozzle goes through a short window of depths, a detection-free sharpness score is read at each, and the nozzle is left at the
sharpest one. It needs no tip detection, no bottom map, no J, no offset, no part, no feeder and no cycle, and **the gantry does not move and no
nozzle turns** (the plan holds only `light`, `z`, `wait` and `measure` ops; `Session.check_pose` holds the gantry to the pose the session began
at). The operator first lowers the nozzle by hand over the bottom camera to where the tip is roughly visible, as for block 2: that commanded Z
(`z_ref`) is the reference of the window.

> **Everything below about the score, its noise and the peak error was studied on SIMULATED frames only. No frame of this machine's camera has
> ever been scored, no datagram went to any machine address, and every Z height is a command, not a reading** (the boards acknowledge nothing).
> Numbers marked *decision* are choices, not measurements.

### What a run does

1. The lower lamp is turned on. Every other nozzle the status believes is down is **raised to 0 first and waited for**.
2. The **first move of the chosen nozzle is UP**, to the top of the window, and `_wait_ms` (300 ms + `z_ms_per_mm` × the mm moved, 100 ms/mm by
   default, never shorter) is waited. Then the first measure.
3. At each depth the service takes three fresh frames (`FOCUS_FRAMES`, the bottom camera's settle count), scores each (`vision_core.focus_stats`),
   and `vision_core.focus_depth` gives the depth's **median score**, the largest noise sigma, the largest clipped fraction, the mean and the spread.
   The frames must agree (see *settling*) or the run ends there.
4. The nozzle then goes **one step (0.25 mm) deeper, monotonically**, and the next depth is measured. The descent **stops after two consecutive
   falls of the score, or at the bottom of the window, whichever comes first**. A fall is a score more than `max(10 % of the best, 4 × the larger
   sigma)` under the best so far; a recovery resets the count.
5. A peak that stands clear is estimated by a parabola on 1/S² through the three depths around the best (`focus_peak`), and the estimate is **never
   deeper than the deepest depth already scanned**. The nozzle makes **one move UP** to it (a whole Z step) and a score read there must be about what
   the scan saw at its best depth (`focus_verify`: at least `s_peak − max(10 % of s_peak, 4 × the larger sigma)`).
6. A **verdict** that blocks (every `fail` reason of the table below: the scan ran to its end, or the verify depth was scored and refused) ends the scan with **one
   restore move to `z_ref`**, the depth the operator set, and the finish answer says which check blocked. An end **in the middle of the run** (a depth whose frames
   do not settle, a stale camera, a gantry that moved, a command the server refused or did not answer, STOP, cancel, a lost service) sends **no restore**: see
   *Where the nozzle is left*.

### The envelope (all *decision*, none of it measured)

Depths are mm below home (+ deeper), **as commanded**, in whole Z steps (a multiple of 1/`z_pulses_per_mm`; at 100 pulses/mm a step is 25 pulses).

| | |
|---|---|
| window `[lo, hi]` relative to `z_ref` | default `[-2.0, +0.5]` mm; `lo` from -2.0 to -0.5, `hi` from 0.25 to 1.0: the existing B3 decisions (`AXES_WINDOW_UP_MAX_MM`, `AXES_WINDOW_DOWN_MAX_MM`), reused and not relaxed. **The nozzle is never sent deeper than `z_ref` + 1.0 mm.** |
| top | `max(z_ref + lo, one step)`: never the home position |
| bottom | `z_ref + hi`, **cut at the host's deepest Z** when the status carries it (`z_cfg.z_max_down_mm`, 42 mm in the checked configuration; the page sends it with a focus begin only): `envelope.focus.z_max_mm` and `bottom_clamped` say so. A hand-set depth already past it is refused: the restore could not be sent. The PowerShell host refuses a step past that limit (`Move-NozzleZ`); **no controller or drive does** |
| `max_depths` | `1 + floor((bottom − top) / step)`; 11 for the default window |
| `max_z_moves` | `max_depths + 2` (first move up, each deeper depth, the return, the restore); 13 for the default window. A running plan that would exceed it ends the run with `focus_move_budget` (a guard against a bug in this code: tested by making it trip, and by a hostile rig) |
| room above | at least two steps between top and `z_ref`, and two between top and bottom (`focus_window_too_short`, 409, detail `{room_mm, need_mm, z_ref_mm, top_mm, bottom_mm, z_max_mm}`; the second condition also fails when the limit cuts the bottom to less than that, and the refusal is made when the hand-set depth is itself past the limit) |
| whole steps | `top` is `z_ref + lo` rounded **toward** `z_ref` (a top of 199.5 steps is 199, never 200) and `bottom` is `z_ref + hi` rounded toward `z_ref` too, so the window never leaves what was asked. A move is accepted only if its millimetres, rounded to a millionth as they are sent, are a whole step within 0.5e-6 x `z_pulses_per_mm` steps (a scale of 33.3 pulses/mm is legal; the check used to be tighter than the rounding it follows and stopped such a run in the middle) |

For a nozzle set at 6.0 mm and the default window: top 4.0, bottom 6.5, 11 depths, at most 13 Z moves, and never a move of another nozzle after the bootstrap.
`z_scale_unknown` (409) when the status carries no `z_cfg.z_pulses_per_mm` (it is never assumed to be 100). `ref_focus_not_set` when no head reset has homed the
nozzles or the nozzle is at 0; `nozzle_unhomed` when the last reset did not home it; `bad_request` for a nozzle outside 1..12, a window outside the ranges
above, `z_ms_per_mm` outside 0..2000, a status without `limits` or `x`/`y`.

### Where the nozzle is left (a belief: commanded, never measured)

- **ok**: at the estimate (`result.peak_mm`, `left_at_mm`). The page leaves it there, so blocks 2 and 3 take it as the hand-set depth. That is a new way for
  their depth to be set, by this routine instead of a hand, and it is still a command.
- **fail** (a verdict of the scan or of the verify depth, not an error): at `z_ref`, after the restore move (`left_at_mm = z_ref_mm`, `left_at_basis: "commanded"`).
- **not_settled, camera_stale, pose_mismatch, a refused or unanswered command, a Z the server believes elsewhere than the page sent it (`focus_server_z`), a lost service,
  STOP, cancel**: **wherever the last SENT move left it**, up to the bottom of the window (hand-set depth + 0.5 mm at the defaults, never more than + 1.0 mm). Nothing is
  sent back. These are the ends the operator is most likely to meet (`not_settled` was the owner's own first error), and they were the ones the confirm used to leave out.
  The page's confirm, the block's note and the service's `left_at` text now say so before the run, and the end text says where the nozzle is and how far from the hand-set depth.
  **A second run takes the depth the first one left as its own hand-set depth** (the status believes it there): three runs that each ended `not_settled` at the last depth
  moved the third window 1.5 mm below the original depth. The page keeps in memory where the last run left a nozzle (`VCAL.focusLeft`) and warns in the next confirm; reloading the page forgets it.
  The effect of `106r` on a lift is unproven, so a stop may not reach a Z lift at all.
- **Not done, open for hamed:** a restore sent by the page after a mid-run end. It would send a Z move after a camera or pose failure, and when the nozzle is above the
  hand-set depth it is a move DOWN, which the server refuses while the ZMC is lost, the gantry moves or a feeder stroke is queued. It is a decision about the direction of a move.
- **A lost first UP datagram.** The window and the 1.0 mm cap are on what is SENT. The server turns each absolute depth into steps relative to its own belief and the boards
  acknowledge nothing, so if the first move (up to 2.0 mm at the defaults, the largest) is lost, every real depth is that much deeper than every belief: up to hand-set depth + 2.5 mm
  in reality while the page's numbers say + 0.5. The confirm states the size of the first move and this. **Not built, open for hamed:** comparing the head's own position
  report with the commanded height after the first UP, before descending (the lift reports its position, `docs/udp-protocol.md` §10.19; nothing reads it for a decision).

### Settling (R5)

Per depth the frames' spread (`(max − min) / mean` of the scores) must be at most `focus_settle_tol(sigma, score) = max(0.03, 5 σ / score)`: the 3 % floor
at the peak, wider far from focus where the score is small against its noise, so a still nozzle in a blurred picture is not called "not settled" (in the simulation a fixed
3 % refused at least 5 of 40 still triples taken far from focus, and the noise-aware tolerance at most 1: the test `scripts/test_focus_metric.py::t11_settle_rule`, seed 51, asserts exactly those two bounds). A depth that does not settle ends the run: `not_settled`,
`detail {cam, t, spread, tol, what: "focus"}`, the nozzle at its last sent depth. There is no retry loop. A frame the session will judge unusable (dark, no
signal) counts as settled at once, so the run ends on that frame instead of waiting for frames that will never agree.

### Contract

The wire contract is `scripts/fixtures/focus_session_contract.json` (the page is written against it, `scripts/test_camera_v2.py` checks the service against it in
both directions). In short:

- `POST /api/v2/session/begin {kind: "focus", params: {nozzle?, window_mm?, z_ms_per_mm?}, status}` → `{ok, session_id, kind, disposition: "report", record_kind: null,
  executor: null, cam: "bottom", stage: "bootstrap", steps, next_i, envelope}`; `envelope.focus` carries `nozzle, z_ref_mm, z_ref_steps, window_rel_mm, window_abs_mm,
  step_mm, max_depths, max_z_moves, raised, left_at` and `envelope.z_max` the window's bottom. `steps` is the lamp, the raises, the first move up, its wait and the first
  measure (`what: "focus"`, `cam: "bottom"`, `frames: 3`, `stage: "scan"`, with the depth in `z_mm`).
- `POST .../sample {i, status}` → `{ok, live, replace_remaining}`. `live` is `{stage, nozzle, z_mm, rel_mm, score, sigma, mean, sat, spread, tol, depth_k, depth_max, best_mm,
  falls}` (+ `estimate_mm, method` once the scan is done, `need, verify_ok` at the verify depth, `failed` and `failed_detail` on a failure: the reason and the same numbers the finish will carry, so
  that the page can still say them when the restore that follows is refused or the finish never comes). `replace_remaining` is the next step only: one Z move, its
  wait and the next measure; or, at the end of the scan, the one move to the estimate, its wait and the verify measure; or, after a failure, the restore move and its wait.
  The service plans one depth at a time; the page executes and checks each re-plan against the envelope before it runs.
- `POST .../finish` → `{ok: true, kind: "focus", disposition: "report", verdict: "ok" | "fail", reason, detail, result}`. **A focus fail is still `ok: true`**: the report was made;
  the verdict says what blocked it. Nothing is stored and no record is made. (The report branch of the service used to hard-code `reason: null, detail: {}`; it now passes the
  session's own. `part_verify`'s answer is byte-identical to before: `verdict: "report"`, `reason: null`, `detail: {}`, no evidence ids, tested both ways.)
- `GET /api/v2/focus?cam=bottom&frames=3` → `{ok, cam, score, sigma, mean, sat, sig_n, roi, frames, spread, tol, resolved, settled, ...}`: the live score for the monitor «پایش تیزی», so the
  operator can focus **by hand** when no tip is detected. It sends nothing and holds no state, and it **never** refuses for "not settled" (`settled: false` comes back beside the
  number). `resolved` is true when the score is above zero and at least 4 sigma (`FocusParams.noise_k`): a number that stands clear of its own noise. Where it is false (a
  textureless field, a tip out of view) the settle tolerance is infinite and `spread <= tol` would read true of noise, so **`settled` is null there**; the monitor says the score is below its noise. `focus_dark` (`detail {cam, mean, min}`) and `focus_no_signal` when there is nothing to score. **It is not held to a calibration record's camera or image size**
  (`check_identity=False`, as every session is): a score needs no bottom map, and an active record whose camera or size no longer matches (`camera_changed`, `image_size_changed`)
  must not stop the one tool that works without one. `/api/v2/tip`, which does need the record, still refuses in that case; `scripts/test_camera_v2.py` checks both, and a
  mutant that leaves the identity check on in the focus route is caught by it. (The test run itself found this: an 8 x 8 frame on the route answered `image_size_changed`
  against the active bottom map instead of `focus_no_signal`.)

### The verdicts

`detail` always has `nozzle, direction, z_ref_mm, left_at_mm, window_abs_mm, best_mm, depth_k, depth_max`, and the numbers the check that blocked compared.

| reason | the check that blocked | numbers in `detail` |
|---|---|---|
| `focus_dark` | the mean of the middle of the picture under 8 grey levels | `mean, min, z_mm` |
| `focus_no_signal` | a frame whose score is not a finite number, or one that cannot be scored at all (`why`: `not_finite`, `unusable_frame`). A curve that is about 0 at every depth is **not** this: it ends as `focus_flat` | `mean, z_mm, why` |
| `focus_flat` | the scores vary by less than 10 σ over the whole window: Z not moving, no tip, a field with no texture, a covered lens, or the window is all far field | `range, need, need_k, sigma, max_score` |
| `focus_peak_above_window` | the best depth is the first | `top_mm`, `direction: "up"` |
| `focus_peak_below_window` | the best is the last depth, or the score never fell after it before the window ended | `bottom_mm`, `direction: "down"` |
| `focus_low_prominence` | the best is under 1.15 × the first score, or under 8 σ above it | `ratio, need_ratio, sigma_units, need_sigma` |
| `focus_saturated` | more than 99.5 % of the middle is clipped at the best depth | `sat, max` |
| `focus_exposure_unstable` | the **trend** of the picture's mean over the depths (a least-squares line, first depth to last, as a fraction of the average) is over 15 %, or its **jitter** round that line (the residuals' range) is over 50 %: the scores are not comparable (both *decisions*; the study simulated ±10 %, and the real lamp's flicker is unknown). A flicker that merely alternates has a trend near 0 and is judged by the looser jitter limit: the score divides by the mean squared and is hardly moved by it (`t14`, `t14b`, measured) | `drift, max, jitter, jitter_max, which` (`which`: `trend` or `jitter`) |
| `focus_verify_failed` | the score at the estimate is under what the scan saw at its best | `need, got, depth_mm` (and `result.verify`) |
| `focus_move_budget` | an error of this code, not of the nozzle: a re-plan broke a Z rule (the `why` names it) | `why, ...` (abort) |

**`detail.direction` is a hint only** ('up' for a peak above the window, 'down' for below): in one simulation of 60 below-window cases, made while the study was written, 6 came out labelled above-window. **That count is observed once and is not pinned by any test** (its script is not kept in this repository; the tests pin only the direction labels of a few fixed curves). Nothing moves on it.
Two deviations from the fixture are deliberate and are the same in every fail run: `result.reason` carries the reason (the fixture's example has it null), and on
`focus_verify_failed` `result.verify` is the measurement that failed (`ok: false`) where the fixture says null; both are listed in the builder's deviation note and the page is
tolerant of both.

### How to read the curve (R12: read it, do not trust the peak)

The result carries `depths_mm`, `scores`, `sigmas`, `means` and `sats` for every depth scanned, and `mean_drift_rel` and `mean_jitter_rel` (the two brightness figures above). A good run is a single clear lobe: scores rising from the top, one peak well above
its neighbours and their σ, and falling twice after it. Look at the curve before believing the number:

- **The peak of the score is the depth where the picture's fine structure is strongest. It need not be the tip's face.** A second plane that is also sharp in the picture (the
  ring of the nozzle's body, the rim of the bore) and is in focus nearer the top of the window can be taken for the tip: in the study's stress case (a second plane with about a third
  of the tip face's contrast, in focus 1 to 2 mm above the face) **12 to 33 of 51 alignments were wrong, and the verify step does not catch it** (the study that preceded this work; it is not kept in this repository). Two lobes in the curve,
  or a lobe much wider than a step or two, mean this.
- **A broad peak.** A lens that is forgiving gives a peak a few steps wide; the study found a peak of about 1.4 mm FWHM in 96 % of in-window sweeps, 2.1 mm in 77 % (wide window) or 45 % (narrow
  one), 2.8 mm in 37 %. The real width of this lens is unknown. A peak that cannot be bracketed fails with `focus_low_prominence` or `focus_peak_below_window`, never (in the tables) with a wrong depth.
- **Reading (b) of the owner's photo 2 cannot be excluded**: the small bright ring is the tip and the large dark disc a defocused body. If so, the score's maximum may belong to
  the body's edge. Compare the depth found with a look from the side, and with the live score (`GET /api/v2/focus`) moved by hand.
- **The tip must be near the middle of the picture**: the score looks at the central 60 % of the raw frame, and beyond 0.30 of the frame size from the centre the scan fails `focus_flat`.
- **The settle test is blind to a nozzle still ringing in the early depths**, far from the peak (the study: nothing flagged 2 mm off focus even at 2 px of motion blur). Let the Z lift finish and the picture stop moving before pressing the button.
- A curve with `focus_exposure_unstable` or `focus_saturated` is not comparable at all: fix the exposure (a fixed exposure, the lamp steady) before anything else. The score is comparable only within one sweep at a pinned exposure; hot pixels and a black-level offset were studied only as far as the simulation modelled them.

### The page (`webui/index.html`, block «۲-الف) فوکوس خودکار نوک نازل» in the calibration card)

- **The form.** A nozzle selector (1 to the fitted count, drawn when the tab opens; a nozzle chosen that is no longer fitted is refused, never replaced by nozzle 1; a nozzle the last
  head reset did not home keeps the existing warning), the window fixed in the page (`VCAL_FOCUS_WINDOW_MM = [-2.0, +0.5]`, not an input), the button, and a pointer to the monitor «پایش تیزی»
  (which is in block 2, beside the tip check). **The Z wait is not a field of this block:** the page reads `#vcalZMsPerMm` of block 2 (100 to 2000 ms, default 100), so changing it there
  changes the waits here, and the confirm now states the value in use. It goes through the same `vcalRun` as every other kind: `begin {kind: "focus", params: {nozzle, window_mm, z_ms_per_mm},
  status, calib: null}`, one confirm, the ops, `finish`. **The status of a focus begin also carries `z_cfg.z_max_down_mm`** (the host's deepest Z); other kinds do not forward it.
  **A Z scale that is not a multiple of 4 pulses/mm** makes the page refuse the whole feature before any motion (its 0.25 mm step is then not a whole number of steps): a decision, and the shipped 100 pulses/mm is unaffected.
- **One confirm** (`vcalFocusConfirmLines`) says: R does not turn and, of the Z axes, only that nozzle's is stepped through the window, and **right under it** whether other nozzles are raised to 0
  first (the status believes them down) or not (the first line used to say «only that nozzle moves» and the next one that others are raised); its current depth as a **commanded** belief; the
  top and the bottom of the search and how far each is from the depth the operator set (and, if the host's limit cut the bottom, that it did); the sent depth is never more than 1.0 mm below the
  operator's, a statement about commands; the first move UP and its size, with what a lost datagram does (see *Where the nozzle is left*); then deeper step by step, stopping after two falls or at the
  bottom, then one move up to the estimate; that **a scene that gives no signal still runs the whole window** (a *decision*: no early stop); the Z wait in use (block 2's) and that the board reports
  no end of motion; the other nozzles whose height is unknown, which the plan cannot account for; **the two cases of where the nozzle ends** (a verdict restores, a mid-run end does not); a warning
  when the previous run left this nozzle away from the depth the operator set; the lamp; hand on the E-stop; the standing residuals. **No gantry speed line**: the run moves no gantry axis.
- **Every plan and every re-plan is checked by the page before an op runs** (`vcalFocusSetup` for the envelope the service confirmed, against the page's own belief and constants: the service may
  be stricter than the page, never looser; `vcalFocusPlanCheck`; `vcalFocusBudget`): only `light`, `z`, `wait`, `measure`; each z inside the window and a multiple of 1/ppm; no `moveto`, no `r`; the
  first z of the chosen nozzle is up; its z never deeper than `z_max` (the bottom, the host's limit included); at most `max_z_moves` Z commands in all (the page counts the ones it sent); and the order is
  scan, then at most one estimate with its verify, then the restore: **a scan step after the verify is refused (`focus_after_verify`)**. Before each Z command a `GET session/<id>` (another
  window cancelling the session ends the run before the next move); before each sample a fresh `/api/status`, **and the page compares the Z the server holds for the nozzle with the last depth it
  sent (`focus_server_z`, within half a step and the page's tolerance)**: a mismatch ends the run, because the next depth would be filed under a depth the nozzle is not believed at. ⚠ What that
  catches is a Z moved by anyone else during the run (another window, the Z buttons); it does **not** catch a lift that did not move, because the server's `z_heights` is what it COMMANDED, recorded
  even when the frame never left the PC. A Z command whose answer is missing is said to be unconfirmed, and the nozzle may or may not have moved.
  The service and the page enforce the same rules independently, and **neither is a controller or drive limit.**
- **Live**: the line (stage, nozzle, the depth SENT, depth k of the maximum, the score, the best so far, the falls), tiles, and a score-versus-depth curve with the best ringed, the estimate dashed
  and the depth the operator set dotted. The scores are shown x 10000 and only mean something against each other within one run.
- **The progress line** says «مرحله k (حداکثر M فرمان Z)» with M from the envelope: the plan is re-made after every sample, so a total taken from the plan's length grew (7 of 9, then 8 of 11) and looked like a fault.
- **The end** (`vcalFocusFinish`): ok says the peak, the best measured depth, how many depths and Z commands, the verify score against its need and the brightness trend and jitter, and that a peak does not
  prove it is the tip; for nozzle 1 it says that blocks 2 and 3 take this depth as their hand-set depth, for any other nozzle that it belongs to that nozzle and blocks 2 and 3 use nozzle 1's own.
  fail says which check blocked with its figures (`visionFa`; one ⛔ mark per line) and where the nozzle is **and how far from the depth the operator set** (every branch of `vcalFocusWhere`). **When the
  restore after a failing verdict is itself refused or goes unanswered, both are said: the service's verdict first, then the refused restore** (the verdict used to be lost). **The count of Z commands is the page's own**;
  a different figure from the service, or a different last depth, is said as a warning and the page's is the one used. **An «ok» is checked against its own figures before it is believed**
  (`vcalFocusOkCheck`: at least three scan depths and a series that pairs up, the peak inside the confirmed window, the verify score at least its need, the brightness trend and jitter inside their limits); a
  disagreement ends with `focus_ok_inconsistent` and the nozzle stays at the last commanded depth. After an ok the page asks the tip detector once, as a look: it is informational and never blocks or moves anything,
  and the previous run's tip line is cleared when a new run starts, so no old number stays under a new verdict.
- **The monitor «پایش تیزی»**: a toggle that, once a second while the calibration tab is open and no session is running, asks `GET /api/v2/focus?cam=bottom&frames=3` and prints the score, the largest so
  far in this session and the share of it, whether the reading settled (and «below its own noise» where `resolved` is false), the brightness and the saturated share. It sends nothing to the machine. Its line
  and its running maximum are cleared when the tab is left and when any calibration session starts (a maximum from before a nozzle or lamp change made «now 100 %» misleading), and its errors are worded for a monitor that
  reads again by itself (context `sharp`), not «press the button again».

### How the Python plan and the page are proven to fit (and what that proof is)

`scripts/fixtures/focus_service_answers.json` holds the **real answers of `camera_service.v2_dispatch`** to the requests the page sends (the page's own params and its own status keys), recorded
from `FakeRig` runs by section 9 of `scripts/test_camera_v2.py`: the ok run, one run per fail reason (8), the seven refusals at begin, the five refusals in the middle of a run and the five answers of
the live route. Nothing in it is typed by hand and the session id is masked. `test_camera_v2.py` **fails when the file is out of date** (floats within a relative 1e-3, the clock and counter keys
by type only), and `FOCUS_REGEN_WIRE=1 python3 -I scripts/test_camera_v2.py` rewrites it. `scripts/test_vcal_page.mjs` feeds those answers, unchanged, to the **real page code** and proves:

- every op the Python plan emits is one the page executes, **with exactly its fields** (a list of the fields the page reads per op kind: an unknown extra field fails until a person reads it), and the
  commands the page then sends are the plan's, in order, with the Z at four decimals and the lamp on;
- every reason code the service answers (19 in these answers) has Persian text in the page, with the answer's own figures in Persian digits and no English id in the words;
- every field the page reads from the envelope, from each sample's `live` and from the finish exists in the real answers, and in the ok run is a finite number (each name in that list is found in the
  page's focus functions, so the list cannot rot); and the status keys the service reads (found by experiment) are all keys the page sends;
- the page's defaults (Z wait, window, nozzle) are the params the recorded runs were made with.

The same replay drives a **model of the machine server's guards** (`psServer`, taken from `webui-server.ps1`, read only; each guard line the model relies on is checked to still be in that file, and
its constants are parsed from it, not typed): the nozzle number must be homed and known; a Z is refused outside 0 to 42 mm; **every Z DOWN, including the restore after a failure, needs a connected
ZMC, an idle gantry and no feeder stroke queued; a STOP refuses a Z in both directions and the lamp ON**; the timing model is 300 ms + 100 ms per mm, `assumed`. Results: no op of any recorded run is refused
by that model; the lamp, the raises of the other nozzles and the first move up are accepted; the waits of the plan (325 ms for a 0.25 mm step at the default Z wait) are not shorter than the model's, so the sample never
comes before the lift is believed done. What the server **would** refuse: under a STOP, the lamp's ON (the first command; nothing is sent after it and the session is cancelled); a deeper step, or the restore to the hand-set depth
(a move DOWN, because the scan's top is above it), when the ZMC is not connected, the gantry is moving or a feeder stroke is queued, in which case **the nozzle stays at the last depth sent** (up to 1.0 mm
below the hand-set one) and the page says so; an unhomed nozzle, in either direction (the service refuses it at begin too).

**This is a proof between two pieces of this repository's code, not of the machine.** The recorded answers come from the author's simulated rig; the server model is the author's reading of `webui-server.ps1`
(the PowerShell suite, which runs that file, is run separately); no browser loaded the page; no datagram or request went to a machine address.

### Standing residuals (they hold for every Z move above, and nothing here softens them)

The E-stop is single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the window is
host software and the page's validator, nothing else); the boards acknowledge nothing, so every Z height is what was SENT; no software stop is proven to reach the head board's Z
lifts, and the effect of `106r` on a Z lift is unproven. **A nozzle this routine leaves down stays down until somebody raises it.** `docs/SAFETY-RESIDUALS.md`, 2026-10-23.

### What is simulated and what is not verified

Simulated (the author's rig, `scripts/vision_synth.py` `FakeRig`: a bright ring with a known focus depth and a known blur per mm): the metric's gain invariance, its noise cancellation,
the fall rule, the peak error, the settle rule, the plan, the restore after every failure, the budget. **Not verified, because it needs the machine:** any real frame; the real lens's depth
of field and the width of its peak; exposure behaviour (a fixed exposure is assumed, and the camera's auto exposure is not ruled out); the distance from the focus depth to the bottom
camera's window (the existing 1.0 mm decision is carried forward as it is); backlash in the lift and its real travel for a commanded step; whether the peak is the tip face or another plane;
reading (b) of photo 2; what a stop does to a Z lift (`106r`); and the page's behaviour with the live service over HTTP and in a browser (the page was run in a Node harness with fake `fetch`, fed the recorded
answers; the service was driven in-process and the HTTP layer was not exercised).

### The first real run

Speed level 1, a hand on the E-stop, a side view of the nozzle if one can be had, and an exposure that does not change between depths. Run it once with the nozzle well clear of the glass:
the bottom of the window is at most 1.0 mm under the depth you set, so set that depth by hand with that in mind. Read the curve and compare the depth with what you see; if the curve has
two lobes or one very wide one, believe neither. Repeat it twice: the same nozzle, set again by hand at a slightly different depth, should find the same peak within a step; if it does not,
the peak is not the tip or the lift has backlash, and either way it is a finding, not a calibration. The monitor «پایش تیزی» (`/api/v2/focus`) is the check by hand.

### Tests (the Python tests are run by hand, not by CI; `run_ps_tests.ps1` does not list them)

[Edit 2026-11-05 (combined review fix r1-69): CI runs them now. `scripts/test_python_vision.ps1` runs `test_focus_metric.py` (with `--mutants`), `test_tip_select.py` and `test_vision_core.py`, and `scripts/test_python_camera.ps1` runs `test_camera_v2.py`, with numpy and OpenCV 5.x installed from `scripts/requirements-tests.txt`; each fails, and says how to install them, when either cannot be imported. The run with OpenCV 4.x on the machine PC stays by hand.]

| test | covers |
|---|---|
| `python3 -I scripts/test_focus_metric.py --mutants` | the metric, the peak estimator, the scan rule, the settle rule, the verify rule, `focus_depth` and the exposure trend and jitter: 22 tests, with their 39 mutants (all caught, and **every test named for a mutant fails on it**: the runner used to pass when any one of them did) |
| `python3 -I scripts/test_camera_v2.py` | the planner and the session against `FakeRig` (peak within 0.05 mm for three blur widths and a peak in the top, middle and bottom third of the window; every fail reason with its restore; the protocol of the Z moves; 600 random curves and six hostile rigs; the guards; the route, also with a calibration record that does not match the camera; the contract against the fixture, both ways; the recorded answers kept for the page are current; the host's depth limit, a Z scale of 33.3 pulses/mm, a lamp that flickers, frames of one depth that disagree about what is wrong with them): 340 checks, 82 of them new |
| `python3 -I scripts/test_vision_core.py` | the pure parts, including the residual words in the docstring of every function that plans or decides a Z move (found in the source by `ast`, so a new one fails until it is registered or classified; eighteen are registered): 159 checks, four of them new |
| `python3 -I scripts/test_tip_select.py` | the tip selection of the study: 32 checks, unchanged |
| `node scripts/test_vcal_page.mjs` | the page: its side of the envelope, the reason texts, the live line and curve, and the replay of the service's real answers through the page against the server-guard model (above): 948 checks, 507 of them new (441 before this work) |

Run the Python ones with the repo's python and with a python that has OpenCV 4.x. The counts above are those of the run of 2026-10-23, under Python 3.13.16 with OpenCV 5.0.0 and with OpenCV 4.10.0 (both
passed; `test_camera_v2.py` takes about 3.7 minutes on each); each changed `.py` also parses as Python 3.8 (`ast.parse(..., feature_version=(3, 8))`; a syntax check, not a run on 3.8: the 3.8 interpreter here has
neither numpy nor OpenCV, so only the journal tests ran on it). Everything here is the author's simulated rig, driven in-process.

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
