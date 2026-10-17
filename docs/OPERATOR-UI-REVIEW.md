# Operator UI review — `webui/index.html` (2026-10-17)

Asked for by the owner alongside the per-placement image archive: *"ui رو چک کن ببین همه
چیز مرتبط و تفکیک شده باشه"* — check the UI is coherent and properly separated.

This is a review of the page as it stands, with the defects found, which were fixed here,
and which are recorded and not fixed. It is not a redesign proposal.

## The one defect that was breaking the page

⚠⚠ **Seven MJPEG streams on one page, against a browser limit of about six connections
per host.**

An `<img>` whose `src` is a `multipart/x-mixed-replace` stream holds its HTTP connection
open for as long as the `src` is set. `display:none` on its tab does **not** close it —
the stream is in flight, not on screen. The page carried seven such images across four
tabs:

| tab | streams |
|---|---|
| نقشه برد و چیدمان | `top` |
| کالیبراسیون نازل‌ها | `top`, `bottom`, `calib` |
| دوربین‌ها | `top`, `bottom` |
| کنترل حرکتی | `top` |

All seven point at `http://localhost:8082`. Chrome and Firefox allow roughly six
concurrent connections per host, so with every stream attached:

1. the seventh stream never starts, and
2. **every `fetch()` to the camera service queues behind the six that are open** —
   `/status`, `/api/vision/bottom-mark`, the nozzle-centring poll, and now the evidence
   list. On screen that looks like the camera service having died, and it is not: it is
   this page holding its own connections.

It also had the camera service encoding and pushing seven streams for a human who can
only be looking at one.

**Fixed.** Every stream tag now carries `data-stream="top|bottom|calib"` and **no `src`**.
`syncCameraStreams()` attaches the `src` of the streams inside the active panel and
removes it from the rest; `setTab()` calls it on every switch and `boot()` calls it once
for the first tab. At most three streams are ever connected, which is the calibration
tab's own count.

⚠ Two `onerror` handlers used to do `this.src=''`. With a lazily attached `src` that is a
loop — an empty `src` re-resolves to the page URL and fails again — so they now call
`removeAttribute('src')`.

## Separation: what is right, and should stay

The four control groups are labelled by **owning controller**, which is the right axis for
this machine and worth stating because it is not obvious:

| group | controller | why it matters |
|---|---|---|
| gantry X / Y | `ZMC` `192.168.0.11` | a stop here is `RAPIDSTOP`, a different mechanism |
| feeders, conveyor, clamp, pump, rail width | vendor gantry board `192.168.1.116:1000` | `UDP`, unacknowledged |
| 12 lifts, 12 rotations, 24 valves, purge | vendor head board `192.168.2.116:2000` | **no known stop command at all** |
| program, reports, traceability | the PC | nothing to stop |

⚠ A software stop must reach three controllers over three links, and the red button says
"sent", not "received", because the vendor boards never acknowledge. Grouping the buttons
any other way — by function, say — would put commands with different stop semantics in one
box, which is how an operator comes to believe one button covers the machine.

## Defects recorded and not fixed

- ⚠ **`http://localhost:8082` is hard-coded at fifteen sites.** The new code uses a single
  `CAM` constant; the older panels do not. Changing the camera service's port or host today
  means fifteen edits. Not fixed in this pass because it touches every camera panel and the
  streams were the urgent half.
- ⚠ **`setTab()` reads the global `event`.** It works because it is only ever called from an
  inline `onclick`, and it breaks silently the moment anything calls `setTab('motion')`
  programmatically — the `event.target.classList.add('active')` line throws and the panel
  switches with no tab highlighted.
- ⚠ **Four tabs show a camera and two of them show the *same* top camera at different
  sizes.** That is duplication rather than disorder — an operator jogging wants the view
  without changing tabs — so it stays, now that it costs no connection while hidden.
- The placement tab's own note already says part pick-up is not implemented. It is the one
  place in the UI where a tab promises more than the machine does, and the note is the right
  answer until the cycle exists.

## Traceability tab (new)

`🗂️ سوابق و تصویر هر قطعه`. Placed last, because it is the after-the-fact view: everything
before it commands the machine, and this one only reads what was recorded.

It explains, beside the controls, that an image is stored under the hash of its own bytes
and that the record names it by that hash — which is what makes the picture evidence rather
than a picture filed nearby. It states two things it does **not** know, where a screen of
micron figures would otherwise imply them:

- ⚠ the bottom camera's micron-per-pixel scale is **unverified on this machine**, so the
  offsets shown are in an unverified unit, and the scale used is written into each record so
  a later measured run is distinguishable rather than silently mixed in;
- ⚠ the archive shows what the camera **saw**, and says nothing about where the part ended
  up, because this machine has no post-placement inspection.

A measured zero and "the detector found nothing" are drawn differently, which is the one
thing a review screen must not blur.

## ⚠ Safety

Nothing in this pass changes what any button sends. The standing residuals are unchanged:
single-channel safety wiring, no external device monitoring, no guard interlock, and an
E-stop that needs a person — the only stop that reaches all three controllers.
