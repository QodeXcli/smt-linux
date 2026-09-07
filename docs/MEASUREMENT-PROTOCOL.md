# Field measurement protocol

> **Provenance.** Written in a parallel analysis session and preserved here before its
> branch was deleted. The operator's Windows account name has been replaced with
> `<operator>`; nothing else was changed. Cross-check §1 against
> [`CAPTURE-GUIDE.md`](CAPTURE-GUIDE.md), which carries the same capture in more detail,
> and the go/no-go ordering against the commissioning gates.
>
> ⚠ The machine's E-stop is installed and works, but it needs a person: nothing here
> stops automatically. §0–§3 are read-only or power-off steps; keep a hand near the button
> for any step that commands motion.

One session at the machine. Everything here answers a question that software analysis
could not. Nothing in the codebase gets corrected until these come back.

**Bring:** laptop with Wireshark · USB stick ≥ 32 GB · Clonezilla live USB · multimeter ·
phone (photos) · this list, printed or on the phone · notebook and pen.

**Budget:** §0 about 45 min · §1 about 90 min · §2 about 60 min · §3–§6 about 60 min.

**Do them in order.** §0 prevents irreversible loss. §1–§3 need the legacy software
*running*. §4–§6 need the machine *opened and powered down*.

> **SAFETY.** During §1 and §2 the machine moves under software control. The E-stop is
> the only stop that does not depend on that software working — keep a hand on it, and
> stay out of the gantry envelope while jogging.

---

## §0 Preserve first — 45 min

- [ ] **Full disk image** of the Windows host (Clonezilla). This makes everything below
      repeatable in a VM and makes shutting the PC down safe afterwards.
- [ ] If no image: copy **all** of `C:\Users\<operator>\Desktop\` — including
      `云米102101\`, which holds `yunji正.txt`, the last production job.
      It is not in the `SMT` share and we do not have it.
- [ ] Fresh copy of the whole `SMT` share → name it `snap_00_baseline`.
      Every diff in §2 is measured against this.

---

## §1 Packet capture — 90 min. The highest-value hour of the day.

Controller **192.168.1.116**, PC **192.168.1.106**, UDP.

### Setup

```
capture filter:   host 192.168.1.116
```

- [ ] **Disconnect the Hikvision camera(s) first**, or make sure they are on a different
      NIC. GigE Vision stream traffic is tens of thousands of packets per second and will
      bury the control protocol completely. This is the one setup mistake that wastes the
      whole session.
- [ ] Confirm you see packets when you jog before recording anything for real.
- [ ] Note the UDP ports Wireshark shows: src `______` dst `______`

### Sequence — one file per step, one axis at a time, nothing else moving

**Write down the on-screen coordinate before and after every move.** Without those
numbers the capture is only half usable.

| # | file | action | displayed position before → after |
|---|---|---|---|
| 1 | `00_idle` | 30 s, touch nothing | — |
| 2 | `01_home` | home / 回零 all axes | |
| 3 | `02_x_p10` | jog **X +10.00 mm** | ______ → ______ |
| 4 | `03_x_p20` | jog **X +20.00 mm** | ______ → ______ |
| 5 | `04_x_p100` | jog **X +100.00 mm** | ______ → ______ |
| 6 | `05_x_m10` | jog **X −10.00 mm** | ______ → ______ |
| 7 | `06_y_p10` | jog **Y +10.00 mm** | ______ → ______ |
| 8 | `07_y_p20` | jog **Y +20.00 mm** | ______ → ______ |
| 9 | `08_y_p100` | jog **Y +100.00 mm** | ______ → ______ |
| 10 | `09_y_m10` | jog **Y −10.00 mm** | ______ → ______ |
| 11 | `10_z_p1` | jog **Z +1.00 mm** | ______ → ______ |
| 12 | `11_z_p5` | jog **Z +5.00 mm** | ______ → ______ |
| 13 | `12_z_m1` | jog **Z −1.00 mm** | ______ → ______ |
| 14 | `13_r_p90` | rotate **R +90°** | ______ → ______ |
| 15 | `14_r_p180` | rotate **R +180°** | ______ → ______ |
| 16 | `15_r_m90` | rotate **R −90°** | ______ → ______ |
| 17 | `16_vacuum` | vacuum ON, wait 3 s, OFF | |
| 18 | `17_blow` | blow ON, wait 3 s, OFF | |
| 19 | `18_feeder1` | advance feeder 1 once | |
| 20 | `19_nozzlechange` | one nozzle change, if the machine does that | |
| 21 | `20_pickplace` | one complete pick-and-place cycle | |

**Why 10 / 20 / 100:** three known distances in a 1 : 2 : 10 ratio is the only way to
tell an `f32` from fixed-point from a raw step count without guessing. The negative move
gives the sign convention.

`00_idle` matters as much as the jogs — it shows the poll/heartbeat rate and the status
packet format with no command mixed in.

---

## §2 Parameter-file diffs — 60 min

Method every time: change **one** thing by a **known** amount in the legacy UI, save,
copy the whole share, diff against the previous snapshot. Keep every snapshot.

| # | snapshot | change | expect | settles |
|---|---|---|---|---|
| 2.1 | `snap_01_feeder_z` | feeder 1 pick height by **exactly −2.00** | `fdsj.txt` | **Top blocking gap.** Which of columns 5/6/7 moves by 2.00 is the Z height |
| 2.2 | `snap_02_feeder_ang` | feeder 1 pick angle by **exactly +30°** | `fdsj.txt` | which column is the angle |
| 2.3 | `snap_03_feeder_spd` | feeder 1 speed or delay, note old and new | `fdsj.txt` | column 7 |
| 2.4 | `snap_04_nozcount` | 可使用吸嘴数 from **6 → 7** | `xzsj.txt` | confirms the trailing `6` is the usable-nozzle count |
| 2.5 | `snap_05_slot65` | try to assign a part to **feeder slot 65** | ? | do slots 65–80 exist in software? If the UI refuses, that *is* the answer — write it down |
| 2.6 | — | note the **highest slot number** the UI offers | — | ______ |
| 2.7 | `snap_06_pkgspeed` | one speed field of package `0603`, note old and new | `fzku.txt` | mapping of columns 4..11 |
| 2.8 | `snap_07_vacchk` | toggle every vacuum-related checkbox | `gdsj.txt` | what `156` and `False` mean |
| 2.9 | `snap_08_nozoffset` | nozzle **station 1** offset only, by a known amount | `xzsj.txt`, `xjsj.txt`, `贴片机运行参数.txt` | which position in the shared 23-number block moves |
| 2.10 | `snap_09_tray` | tray `1#` pick height by a known amount | `tpsj.txt` | confirms col 3 is the same field as feeder col 6 |

---

## §3 Counts, while the software still runs — 15 min

- [ ] **Count the nozzles on the head physically.** Total: ______
      Which stations are empty: ______________
      *The files say 12 rows, 7 carry a type, a counter says 6, and you say 8. All four
      differ. This count is the tiebreak.*
- [ ] Photograph the head straight on, and from the side.
- [ ] Screenshot the feeder screen showing the highest slot number.
- [ ] Screenshot the nozzle-station screen.

---

## §4 Board — power OFF — 20 min

High-resolution photos of both sides, plus a close-up of **every IC marking**. Three
questions get answered from the photos alone.

- [ ] **MAX232 / SP3232 / SP3485 / MAX485 near the connectors?** Marking: ______________
      Which connector does it serve? ______________
      *The firmware has a `USART1` handler that the PC never uses — something else is on
      that port.*
- [ ] **Ethernet PHY** near the MCU (LAN8720 / DP83848 or similar): ______________
- [ ] **Optocouplers on the limit inputs** — small 4- or 8-pin, e.g. PC817, EL357,
      TLP281. Present? ______ Marking: ______________
      *This decides whether the firmware's active-low logic means the field sensor is
      active-low too, or inverted.*
- [ ] Photograph the input connector block; label which terminal goes where.

---

## §5 Limit polarity — meter, power ON, motors disabled — 15 min

Pick one limit input. Measure against board GND, **on both sides of the optocoupler** if
you can reach them:

| state | field terminal | MCU pin side |
|---|---|---|
| limit NOT triggered | ______ V | ______ V |
| limit triggered | ______ V | ______ V |

Firmware expects the MCU pin **idle HIGH, asserted LOW** — that part is established from
the binary. If the field terminal behaves the opposite way, there is an inverting
optocoupler in between, and that changes the wiring for the rewrite.

Sensor type: NPN / PNP / mechanical NC / mechanical NO → ______________

---

## §6 Mechanism — photograph, then write it down — 25 min

- [ ] **Y axis — how many motors?** ______
      If two: one cable per motor back to the board? ______
      *Six pulse channels exist for a four-axis machine, so two are spare. Y1/Y2 is one
      plausible use. No encoder returns to the MCU, so if Y is dual-driven, racking is
      undetectable in software — a constraint for the rewrite, not a bug to fix later.*
- [ ] **R axis** — one central motor with a belt or gear ring driving all nozzles, or one
      small stepper per nozzle? ______________
      Photograph the head from the side and from above.
      *Eight independent R drives is already ruled out: only six pulse channels exist
      in total, shared with X, Y and Z.*
- [ ] **Z axis** — one Z drive with a head-select mechanism, or one per nozzle?
      ______________
- [ ] **Drives** — photograph each Haijie nameplate. Model: ______________
      Does the encoder cable go back to the drive only, or also toward the controller
      board? ______________
- [ ] **Pneumatic manifold — is there a pressure switch or transducer anywhere?**
      ______ If yes, where does its wire go? ______________
      *The firmware never reads an ADC. So if a transducer exists, it is either
      unconnected, or it is a digital switch on one of the twelve input pins. This is the
      difference between "the sensor was never wired" and "there is no sensor" — and it
      decides whether adding vacuum verification is a wiring job or a hardware job.*

---

## §7 Optional — logic analyser, if you have one — 20 min

Probe the six step pins while jogging one axis at a time. This maps pulse channel to axis
directly, which §1 can only infer.

| pin | timer | axis |
|---|---|---|
| PA0 | TIM2 | ______ |
| PA3 | TIM3 | ______ |
| PA4 | TIM5 | ______ |
| PC2 | TIM7 | ______ |
| PF9 | TIM9 | ______ |
| PF10 | TIM10 | ______ |

---

## If the day gets cut short

In this order:

1. §0 — the disk image and the Desktop copy. Nothing else is recoverable later.
2. §1 rows 1–6 — idle, home, and the four X jogs. That alone decodes the number format.
3. §2.1 — feeder 1 pick height. The single biggest blocking gap in the migration.
4. §4 — board photos. Five minutes, answers three questions.

Everything else can wait for a second visit **provided the PC is not wiped.**
