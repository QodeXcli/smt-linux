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

---

## Second pass, same day: the design upgrade

Asked for after the review above: *"دیزاین UI رو ارتقا بده و سعی کن هماهنگی در همه نقاط
وجود داشته باشه"* — upgrade the design and make it consistent everywhere — plus contrast
for the top camera.

### What inconsistency actually was, measured

The page had a good token set (`--accent`, `--ok`, `--bad`, `--surface-2`, …) and a global
`button` rule. On top of them sat **288 inline `style` attributes**, and the buttons carried
**raw hex that bypassed the tokens**: `#238636`, `#1f6feb`, `#8957e5`, `#30363d`,
`#2ea043`, `#a371f7`, `#b62324`, `#d29922`. So "the green button" was a different green
depending on which tab you were on, and a token change would have reached none of them.

**Fixed by naming the patterns once** and rewriting the call sites onto them:

| was inline | now |
|---|---|
| `background:#238636;color:#fff` | `.btn-go` (built on `--ok`) |
| `background:#1f6feb…` / `var(--accent)` | `.btn-primary` |
| `background:#8957e5` / `#a371f7` | `.btn-alt` (built on `--purple`) |
| `background:#30363d` | `.btn-quiet` |
| `background:#b62324` / `var(--bad)` | `.btn-danger` |
| `background:#d29922` | `.btn-warn` |
| `flex:1` / `padding:3px;font-size:11px` / `min-height:38px` | `.btn-grow` / `.btn-xs` / `.btn-tall` |

104 button tags were rewritten and **every one of the 87 class-less buttons now carries
`.btn`**, so "a button" is one thing in this page rather than a `<button>` plus whatever
inline style happened to be nearby. Inline styles: 288 → 243, and the ones left are
genuinely per-instance geometry.

Kept deliberately, because the colour carries meaning rather than a variant: the board-side
filters (`#f0883e` top / `#3fb950` bottom) and the active-chip accent, which JavaScript also
sets.

### Two things that were missing outright

- ⚠⚠ **No `:focus-visible` anywhere.** An operator tabbing through this page — gloves on,
  no mouse — could not see where they were, and Enter would fire whichever button had focus.
  On a page whose buttons move a gantry that is not a cosmetic gap. Every interactive
  element now shows a 2 px ring.
- **Range inputs were entirely unstyled**, so the camera sliders rendered as native
  controls and looked like a different application from everything around them. Now styled
  for WebKit and Gecko both.

Also added: a `--sp-*` spacing scale, `.toolbar` / `.row` / `.stack` / `.field` for the
layout patterns that were hand-written on every card, a `.thumb-grid` / `.thumb` component
for the traceability gallery, consistent scrollbars, a narrow-screen rule (the tab bar was
the first thing to break), and `prefers-reduced-motion` — an operator who turned motion off
meant it.

### ⚠ Marking the buttons after which the machine travels on its own

`.btn[data-motion]` prefixes a warning sign **from the markup**, so a colour-blind operator
and a stylesheet that failed to load both still see it. Nine buttons carry it: park, home on
switches, move to absolute, move to the bottom camera, the per-nozzle centring step, Z home,
the four-point runout test, and the job start.

⚠ **Jog buttons deliberately do not.** The mark means *the machine picks its own destination
and goes*. A jog is the increment the operator asked for, with their hand on it; marking all
twelve arrows would make the mark mean nothing, which is how a warning stops being read.

### The top camera's contrast and brightness

`camera_service.py` has always applied exposure, gain, contrast and brightness to whichever
camera is named — `cam_settings[key]` plus `cv2.convertScaleAbs` in the grab loop, before
the top/bottom branch. **The controls were simply never drawn for the top camera**, and the
bottom camera's were hand-written in the calibration tab with ids like `vCon` that could
only ever belong to one camera.

Now `renderCameraControls()` builds the block from one template per camera, so the two are
identical by construction: a change to the control set reaches both cameras or neither. Both
camera cards get it, and the calibration tab mounts the bottom camera's. Where one camera's
readout appears in two tabs, `camShowValue()` updates every copy — a stale number beside a
live stream is worse than no number.

The block states, beside the sliders, that exposure and gain are applied by the camera while
contrast and brightness are applied by the service — so the latter two also change what the
mark detector sees and what gets written into the image archive. That is why they belong
next to the stream and not in a preferences page.

### ⚠ Safety

This pass changed no command, no endpoint and no datagram. The standing residuals are
unchanged: single-channel safety wiring, no external device monitoring, no guard interlock,
and an E-stop that needs a person — the only stop that reaches all three controllers.

## Third pass, same day: the power-on bar, and one press

The gantry's position at power-on used to be an operator's statement. The UI asked them to
confirm the gantry sat at the rear-right corner, and it asked for it inside one tab, where an
operator working in another tab never saw it. With the home switches confirmed on the
machine, that whole interaction retires.

**`#powerOnBar` sits above the tabs, not inside one.** It states what the machine currently
knows about its own position — nothing, a hand-pushed corner, a camera mark, or a real home —
and it stays up until a datum exists. A position the machine does not have is not a detail
belonging to a tab; it is the condition every other control on the page depends on.

**Reset is the one press.** `pressReset()` calls `/api/datum/reset`, which homes on the
switches or refuses. It has the ⚠ in its markup that every button after which the machine
picks its own destination and moves carries, by the convention set in the second pass.

**The sensor check is a wizard, not a checkbox**, because that is what it has to be: the
operator takes a baseline, triggers one sensor by hand, and the server decides. The UI never
offers a way to assert that a sensor exists — `datumCheck(axis, phase)` can only report what
the inputs did. Where the wrong input changed, the wizard says which input the sensor is
actually on, which is the answer the operator needs to fix the wiring.

**The corner control is still reachable and now reads as what it is.** It is not deleted —
a machine whose inputs have not been confirmed still needs some way to start — but
`#cornerNote` says plainly that it is a workaround over an unmeasured stroke, and once
switch homing is available the move gates refuse a datum that came from it.

### ⚠ Safety

The homing cycle is not started automatically at boot, and the UI does not offer to. See
`docs/SAFETY-RESIDUALS.md` (2026-10-17, third entry) and `docs/HARDWARE-FINDINGS.md` §22.
Standing residuals unchanged: single-channel safety wiring, no external device monitoring, no
guard interlock, and an E-stop that needs a person — the only stop that reaches all three
controllers. Homing does not square Y1 against Y2, and racking stays undetected.

## Fourth pass, 2026-10-18: why the page still looked manual

The owner sent a screenshot of the Motion tab after the one-press Reset had shipped: the
corner buttons were still the main controls, and a refusal read, in Persian, *"Disarm, push
the gantry by hand to the rear-right corner"* with the server's new English — *"Press Reset:
it homes the gantry on its own sensors"* — in brackets underneath. He was right that it looked
unchanged. Four defects, three of them in the previous pass:

1. ⚠⚠ **`switch_home_available` never reached the page.** The server wrote it into the saved
   `machine-state.json` and not into the live `$machineState` that `/api/status` returns, so
   the page read it as `false` forever. The banner's Reset button is disabled while that flag
   is false — so **even after both sensors had been confirmed, Reset could never have been
   pressed**. The automatic path could not have turned on. Now refreshed with the homing
   blockers in `Sync-Hardware-State`.
2. ⚠ **No `Cache-Control` on anything the server sends.** The desktop shell's webview served
   an older `index.html` against a newer server — which is why the screenshot has no power-on
   banner at all. Every response now carries `no-store`.
3. **The Persian refusal table overrode the server.** `translateRefusal` puts a fixed Persian
   line above the server's message. Three entries (`No datum set`, `Plain datum removed`,
   `Homing is not available`) still gave the manual-corner advice. Entries whose advice depends
   on the homing state are now functions that read it; `Homing is not available` no longer
   restates a blocker at all, because the server's own list follows it and a hard-coded one goes
   stale the moment the machine changes.
4. **Two buttons were called "Reset".** The green one under the jog cross went to the **park
   position**. It is now `🅿 رفتن به موقعیت پارک`, and the Motion tab carries the real Reset in
   the centre of the jog cross and in that row. The manual corner button moves to its own row,
   labelled as temporary, and is **hidden** once switch homing is available.

Also fixed on the same screen: a fixed green badge read *"gantry lock: permanent (FPGA
Lock)"*. There is no FPGA lock — Y2 follows Y1 by a software `CONNECT` on the `ZMC`, and nothing
compares them. It now shows the live `y2_locked` state and says it is software with racking
undetected. The soft-limit badge and note now say the limit is enforced by this software only.

⚠ **What still has to happen on the machine** before Reset is live, and this pass does not
change it: the sensors are wired (`IN0`/`IN1`), and the sensor check is run once per axis.
Until then the page correctly offers the manual corner — but now says that is why.

Standing residuals unchanged: single-channel safety wiring, no external device monitoring, no
guard interlock, an E-stop that needs a person, no controller-enforced travel limit on either
axis, and racking undetected.

## Fifth pass, 2026-10-18: the sensor check becomes one press, and Reset shows its progress

The owner, after wiring both sensors: Reset was still locked, because the sensor check had not
run, and the check was two buttons per axis. That is a lot to ask of someone who has just said
the wiring is right.

- **One button, `🔌 بررسی سنسورها`.** The page records the inputs, says which slot to put a
  finger in, polls until the controller sees that input change, waits for the hand to come out,
  then does the other sensor. The proof is unchanged — exactly one input changed and it was the
  named one — and the server records each sensor's polarity at the same moment, which the
  homing search needs (`docs/HARDWARE-FINDINGS.md` §17.8g). The text beside it says that this is
  not doubt about the wiring: it is what tells X from Y and ON from OFF.
- **The power-on bar shows the cycle running** (`homing_active`) and says that only STOP works
  until it finishes; the server now answers STOP during homing.
- The note under the power-on section no longer says the sensors are on the vendor board, and
  describes the cycle the owner asked for: nozzles up, both axes fast to the rear-right sensors,
  slow off them, then forward to the factory stop position.
- Refusals from the check and from the new homing guards have Persian lines; the regex for a
  search that never found its sensor now matches the server's actual wording.

Standing residuals unchanged: single-channel safety wiring, no external device monitoring, no
guard interlock, an E-stop that needs a person, no controller-enforced travel limit on either
axis, and racking undetected.

## Sixth pass, 2026-10-18: panels and board fiducials

The owner asked whether every position has to be checked on the machine before a run, and how
a panel of 2, 4 or 8 boards would work. The answer is that the positions come from the CSV and
need no check, but the board's own position on the rails does: it sits a few tenths of a
millimetre off and slightly turned every time. That is what fiducials measure.

- **Panel card** on the placement tab: columns × rows (presets for 1, 2, 4 and 8 boards across
  or along), a pitch per axis typed or taken from the camera on the next board's zero, and a grid
  where a click sets a bad board aside. The board view draws every board, numbered.
- **Fiducial card**: two marks in board-1 coordinates, taken from the CSV (`FID*`/`MARK*`
  references and fiducial footprints are found on import, taken off the placement list, and the
  two furthest apart become M1 and M2), typed, or taken from where the camera is. Read once for
  the whole panel (M1 on the first board, M2 on the last) or on every board.
- **The correction**: rotation and shift about the marks' midpoint, applied in
  `boardToMachine` for every board; `machineToBoard` inverts it, so a position confirmed with the
  camera is stored in true board coordinates. It is held in memory only, cleared when the origin,
  the flips, the panel or a mark changes, and read again at the start of every run.
- **What is refused, and why**: a mark found more than 3 mm from where it should be, and a pair
  whose measured distance differs from the file's by more than the tolerance (0.3 mm by default,
  on the card). Either means a wrong circle was found, a definition is wrong, or the machine's
  pulses/mm is; applying it would move every part on the board. Marks closer than 5 mm cannot
  fix a rotation and are named as a job problem.
- **The runner** visits every component on every placed board, board by board, after reading
  the marks. Pause and resume keep the place; a changed panel or list starts over.
- Canvas labels were right-aligned at their x because the canvas inherits the page's
  right-to-left direction, which put each name on top of its own part and outside its click
  area. The board view now draws left-to-right.

⚠ Reading a mark moves the gantry: the card says so, with the residuals. The page's soft-limit
check is the only travel limit, and nothing detects Y1/Y2 racking.

Standing residuals unchanged: single-channel safety wiring, no external device monitoring, no
guard interlock, an E-stop that needs a person, no controller-enforced travel limit on either
axis, and racking undetected.

## Seventh pass, 2026-10-18: a board counter, a progress bar, and the real time per board

hamed's ask: count the boards produced, show how much of the board is done and how much is
left, and time each board, so that the speed levels are compared on measured figures.

- **Runner tab, this board**: elapsed time, percent done, placements left with an estimate at
  this run's own pace, the average move, and a bar. The clock runs only while the runner runs:
  a pause stops it, so the figure is the machine's time per board, not the operator's.
- **What is timed**: each move from the command to the status that says the gantry stopped,
  polled every 30 ms (so each move carries some tens of ms of network and polling latency); the
  dwell on each part; the board-mark read; and one lap per board of a panel. Distance is
  between the positions the controller reported before and after each move.
- **Counter and history** (`/api/production/record`, `/stats`, `/reset-counters`): one record
  per finished run, appended to `production-log.jsonl` beside `job.json`, and counters in
  `production-counters.json`. Zeroing the counters keeps the history. A cancelled run is not a
  board and is not recorded.
- ⚠ **Every run is counted as a route test, never as a produced board.** The runner takes the
  camera to each part and picks and places nothing. The production counter exists and stays at
  zero until a pick-place cycle sends `kind: "production"`; the server counts any other kind as a
  route test, so a typo cannot inflate it.
- **Speed-level comparison** for one job (the loaded one, or else the last one run): time per
  board without dwell, average move, effective speed (distance ÷ move time, so acceleration and
  settling are in it), and placements per hour from move time alone. A run stepped by hand, or
  one whose speed was changed mid-run, is recorded but left out of the comparison.
- **Two runner races fixed on the way.** A pause does not stop a move already sent, and the dwell
  timer outlived it, so a quick pause and start left the old loop running beside the new one,
  with two move commands in flight. Every start, pause and stop now ends the loops of earlier
  starts, and a restart waits for the move still in flight. A double click on "next part" now
  moves once; a second press while the first is still moving is ignored, not queued.

Not timed, because it does not exist yet: the pick from the feeder, Z down and up, and the
bottom camera. The times are gantry travel and camera dwell only.

Standing residuals unchanged: single-channel safety wiring, no external device monitoring, no
guard interlock, an E-stop that needs a person, no controller-enforced travel limit on either
axis, and racking undetected.
