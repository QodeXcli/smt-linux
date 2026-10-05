# The operator console

**Status: complete and running; no control in it moves the machine yet.** Date: 2026-10-05.

```
smt --config smt.toml console          # then open http://127.0.0.1:8740
```

A page in the browser on the machine PC: Persian, right-to-left, three tabs — **دوربین‌ها**
(cameras), **کنترل‌ها** (controls), **برنامه پیک‌اندپلیس** (the program) — a red stop button
that is never disabled, and a footer carrying the standing safety residuals on every page.

| crate / module | holds |
|---|---|
| `smt-ui/src/http.rs` | a small HTTP/1.1 server on `std::net` — no web framework, no system libraries |
| `smt-ui/src/state.rs` | what the page shows, as data |
| `smt-ui/src/camera_feed.rs` | the frame-source seam, and the stand-in while the MVS SDK is not bound |
| `smt-ui/src/server.rs` | the routes, and `ConsoleBackend` — the seam the app fills |
| `smt-ui/assets/` | the page, embedded with `include_str!` |
| `smt-app/src/console.rs` | what each control **is**, and what it is allowed to do |

## Why a browser page and not a desktop GUI

The same reason `smt-link` has no serial-port crate and `smt-vision` has no camera crate: a
GUI toolkit would put X11/Wayland development libraries in the way of `cargo test` on a
machine with no display, and this workspace stays buildable and testable anywhere. The
server is a few hundred lines of `std::net` and every byte of it is in one file.

The front end renders `ConsoleState` and nothing else. There is no second source of truth
in the JavaScript, and no label on the page that the Rust side cannot account for.

## The three rules it is built on

- ⚠ **It binds to loopback.** There is no authentication anywhere in `smt-ui`, so a
  routable bind would put the machine's controls on the factory network. See
  `docs/SAFETY-RESIDUALS.md` (2026-10-05, fifth).
- ⚠ **A disabled button is a courtesy, never a guard.** `MachineConsole::act` refuses a
  blocked action by name if it is posted directly. A test posts one and asserts the
  refusal.
- ⚠ **A pane that is not live says why, in words** — never a blank image, never a frozen
  last frame.

## What the operator can do today

| control | what it does |
|---|---|
| **ایست فوری** (stop) | one stop fanned out to all three controllers, never gated. ⚠ The banner says **فرستاده شد** ("sent"), never "arrived": the vendor boards speak UDP and acknowledge nothing. Every outcome ends by naming the E-stop. |
| **خواندن کنترلر** | `smt zmc-probe` from the page: `?*VERSION` and fifteen parameters on four axes, printed beside their replies. Sends nothing motive. |
| **اجرای خشک برنامه** | the plan's whole X/Y path against the simulated controller: commanded motion time, the throughput it implies, and every refusal. |
| **خواندن دوباره برنامه** | reload the job file and re-plan. |
| **بررسی شرط‌های تولید** | the production gates, each with its reason. |

## What is blocked, and the exact reason beside each

Three reasons cover every blocked control, and all three are already on the record:

1. **The gantry will not move** — the pulses/mm scale is unmeasured, the axis map is
   unconfirmed, and the two Y drives' gears are not proven identical. `LivePermit` refuses.
2. **Homing cannot be commanded** — no controller input is defined as the datum switch, and
   homing without one means running an axis to the end of its travel at full speed on a
   machine with no hardware limit at either end.
3. **Neither vendor board is reachable** — no UDP link to `192.168.1.116:1000` or
   `192.168.2.116:2000` is configured, so the feeders, conveyor, clamp, vacuum pump, rail
   width, nozzle valves, purge and Z lifts are all blocked.

Each blocked control still carries its own explanation of **what it is for**, because an
operator who cannot see what a control does cannot tell whether the reason it is blocked
matters to them.

## ⚠ The cameras are not live, and what would make them live

Both panes render the same sentence: the Hikvision MVS SDK is not bound, and live pictures
need `MvCameraControl.h` and its 64-bit library. `smt-vision/src/ffi.rs` is behind a feature
that `compile_error!`s for exactly this reason, and `CLAUDE.md` requires the **native** MVS
C SDK rather than the `.NET` wrapper.

This is the same shape as the motion blocker, which closed when `zmotion.h` arrived. When
the MVS headers arrive, an `MvsSource` implements `smt_ui::FrameSource`, the panes go live,
and nothing above them changes — the `/api/stream/{id}` route and the MJPEG writer are
already there.

⚠ `smt_vision::camera::Camera` returns a `FrameHandle` **without pixels** on purpose: the
matcher works on the SDK's own buffer. A live view needs the pixels, so the frame source is
a seam of its own rather than a reuse of that trait.

## "قدم‌های بعدی" — the ordered list on the program tab

The console ends with what has to happen next, in order, marking which steps only a person
at the machine can do:

1. load the placement program *(the console does this)*
2. run **خواندن کنترلر** and diff the transcript against `ZDevelop`'s own terminal
3. measure pulses/mm with a ruler
4. make the two Y drives' electronic gear identical, and record it
5. wire the travel-limit and datum switches to the controller's inputs
6. supply the Hikvision SDK so the camera panes go live

Steps 2–6 are the same list `LivePermit` refuses on, in the order a person would work
through them. Nothing in the console shortens it.
