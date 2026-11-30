# The command vocabulary — one page

Every datagram this project knows how to build or recognise, on both boards. The long-form
evidence is in `docs/udp-protocol.md`; this page is the reference, and each row says how
strongly it is known.

⚠ **A command is the triple (port, code, letter).** Never the letter alone. `f` is a speed
percentage on `:1000` and nozzle 6's rotation on `:2000`. `Q` is a camera parameter on
`:1000` and the purge time on `:2000`. `51S` on `:1000` is the X stop position; `51p` on
`:2000` is a Z-reset group. And on `:2000` under code `00`, `001A` is nozzle 1's lift by one
step while `001q` is nozzle 1's vacuum — same port, same code, only the letter differs.

| confidence | meaning |
|---|---|
| **captured** | seen on the wire on this machine |
| **IL** | read out of the vendor's decompiled code |
| **inferred** | reasoned from position or family; not confirmed |

---

## `:1000` — 下主板 (lower main board), bus `xy`

Gantry X/Y, the feeders, the conveyor, the rail-width motor, the vacuum pump, the lower
camera.

| datagram | meaning | confidence |
|---|---|---|
| `00<±mm×100>x` / `…y` | relative X / Y jog | **captured** |
| `20<x>x<y>y` | coordinated XY move | **captured** |
| `101n` / `102n` | stop the X / Y jog | IL |
| `106r` | **soft stop — sent to BOTH boards.** ⚠ inferred from the limit handler | IL |
| `1042r` | ⚠ **unidentified** — sent only from the `KK` start path | IL |
| `101g` | XY home | IL |
| `10<1…100>f` | **speed percentage** — of line 4's top speed, not a speed | IL |
| `71<v>S` / `72<v>S` | X / Y `高速度` top speed | IL |
| `61<v>S` / `62<v>S` | X / Y `初速度` initial speed | IL |
| `81<v>S` / `82<v>S` | X / Y `加速度` acceleration | IL |
| `91<v>S` / `92<v>S` | X / Y `复位速度` homing speed | IL |
| `51<pulses>S` / `52<pulses>S` | X / Y `初始停止位` initial stop position | IL |
| `10<±mm×400>B` | **rail-width movement**, signed. ⚠ 400 pulses/mm, not 100 | IL |
| `102D` / `101D` | `手动进板` / `手动出板` — board in / out | IL |
| `10182k` then `10182q` | `打开夹板气缸` — clamp cylinder. ⚠ recorded literally | IL |
| `01<feeder>k` / `01<feeder>q` | feeder solenoid off / on — **pulsed** | IL |
| `12<count>k` / `12<count>q` | electric feeder's 2nd channel; `count` = pick-batch size | IL |
| `10188k` / `10188q` | vacuum **pump** on / off | IL |
| `10190q` / `10190k` | lower camera LED | IL |
| `44<v>Q` / `45<v>Q` | flight-camera parameters | IL |
| `<30…41><pos>F` | flight-camera trigger position, nozzle **in the code** | IL |
| `101r` | start / run. Also sent on the vision-homing path after `ok` | inferred |
| `10185q` / `10186k` / `10187q` | ⚠ **unknown**, sent at every cycle start | IL |

## `:2000` — 上主板 (upper main board), bus `za`

Twelve Z lifts, twelve rotations, twenty-four valves, the purge, the upper camera.

| datagram | meaning | confidence |
|---|---|---|
| `00<steps><A…N>` | nozzle *n*'s **lift**. Letters skip K and L | IL |
| `00<steps><a…n>` | nozzle *n*'s **rotation**. Direction is the sign | IL |
| `00<1…12>q` / `…k` | **vacuum**, nozzle 1…12 — bank A | IL |
| `00<13…24>k` / `…q` | **blow-off**, nozzle 1…12 — `k` opens | IL |
| `1022r` / `1032r` | purge enable / disable | IL |
| `10<t>Q` | blow time → the board. ⚠ unit not established; **and the same figure is used host-side** as the gap inside each blow pulse | IL |
| `1025q` / `1025k` | upper camera LED | IL |
| `102w` | `Z轴回零` — twelve Z axes to zero | IL |
| `101w` | home the head | inferred |
| `50<scale>p` | Z pulse equivalent | IL |
| `51<4 values>p` / `52…` / `53…` | ⚠ **Z reset groups — these MOVE the nozzles** | IL |
| `61<v>p` / `71<v>p` / `81<v>p` / `91<v>p` | Z initial / top / accel / homing speed | IL |
| `62<v>p` / `72<v>p` / `82<v>p` | rotation initial / top / accel. ⚠ no `92p` exists | IL |
| `101r` | start / run | inferred |

---

## Inbound, on UDP **6666** — both boards, one socket

⚠ The vendor binds `IPAddress.Any` and never checks the sender, so the two boards are
indistinguishable to it. `MachineLink::recv_from` reports which board a datagram came from.

| message | meaning | confidence |
|---|---|---|
| `t` | heartbeat — the vendor discards it | IL |
| `x,<Xpulses>,<Ypulses>,s` | position. ⚠ streamed at ~48 Hz **at rest too** | **captured** |
| `z,<pulses>,s` | Z position, pulses | **captured** |
| `z1` … `z12` | nozzle *n*'s Z reached zero — the only homing-progress signal | IL |
| `ok` / `p` | **reset complete** — ⚠ *two* messages reach the same block | IL |
| `OK` | the **link handshake** (`机头通信成功`). ⚠ differs from `ok` only by case | IL |
| `x+` `x-` `y+` `y-` | a **hardware limit** tripped, naming axis and end | IL |
| `jt` | `飞达弹起保护` — feeder bounce protection; handled like a limit | IL |
| `B` / `P` | motion end — zeroes the Z display | IL |
| `A` `Z` `f` | **no-ops**, probably vestigial | IL |
| `by` | asks the host to widen the rails — ⚠ inbound message, outbound motion | IL |
| `bc` | sends `1033r`, `10186q`, `10187q`, `10185k` | IL |
| `cf1` | `1号触发` — trigger 1 | IL |
| `k` | raises `正在测试元件模板，请先抛料` | IL |
| `d` / `D` | set in-flight / `"f2"` display fields | IL |
| `Cb` `Cc` | write the PCB-present and board-stage pair | IL |
| `Ca` `bk` `A` `Z` `f` | ⚠ **no effect** — `Ca`/`bk` set a field nothing reads, `A`/`Z`/`f` return immediately | IL |
| `KK` | ⚠ **a START COMMAND** — the board asking the host to begin a placement cycle. Shown, never obeyed | IL |

---

## The three vendor buttons, as sequences

| button | handler | frames | ends with |
|---|---|---|---|
| `复位` reset | `c95pJlefH` | 16 | `101w` → homing |
| `从当前行运行` | `e37IOrDLZA` | 1 | sets the row pointer, calls the next |
| `手动启动` start | `rGmQGKm0Z` | 7 | `101r` to **both** boards |
| `保存设置` parameters | `D67xwAHpP` | 23 | ⚠ three of them move the nozzles |

⚠ **Reset is not only datagrams.** It also clears the placement program's row pointer. A
reimplementation that sends the sixteen frames and keeps its cursor resumes placing into a
board it has just un-homed, and that difference leaves **no trace on a packet capture**.

⚠ **Sixteen may not be the whole reset.** With `使用图像为零点` ("use the image as the zero
point") ticked, a seventeenth frame — `101r` to the gantry — follows the board's `ok` and
runs a vision search for the taught origin. Whether this machine needs it is unresolved.

---

## ⚠ The blow, and the one thing about it that is not known

`1022r` / `10<t>Q` / `1032r` **enable** the blow and set its time. The air moves on the
per-nozzle `00<n+12>` family, once per placement, and only when the vendor's `吹气` checkbox
is ticked. Nothing in this project knew those were connected until 2026-09-13.

```text
00<n+12>k
sleep(blow time)        <- the SAME value that 10<t>Q sent to the board
00<n+12>q
```

⚠ One number, two roles — pulse length on the controller, wait on the host. Honour only one
and you drift out of step with the board by the difference.

⚠ **The polarity is strongly indicated and not settled** (§10.33). Three independent
behaviours say `k` is the **open** letter for the whole `00<n>` valve family — the puff shape,
the all-`q` state both homing buttons set before moving, and the `开真空` toggle's caption.
⚠ One thing appeared to fight it — `真空泵打开` pairing with `10188q` — and that was a
misreading: those strings go to `set_Text` on a toggle button and never reach the wire, and a
caption there names the *next* action (§10.36). Pump and valves agree.

**Two conventions, and the boundary is pneumatics against lighting:**

| | |
|---|---|
| pump `10188`, the 24 valves `00<n>` | `k` = active |
| camera LEDs `10190`, `1025` | `q` = on |

`encode_head_valve` takes `ValveSignal::K` / `ValveSignal::Q`, named after the letter, with
`ValveSignal::OPEN` / `CLOSED` as the semantic aliases. `blow_pulse_sequence` reproduces the
vendor's pair and does not depend on the reading at all.

⚠ **Never observed on the machine.** One minute closes it: arm the console, send `001k`, watch
nozzle 1. It should pull. If it does not, six behaviours and a caption convention are wrong
together — worth knowing immediately. Nothing there moves an axis.

## ⚠ The board's protocol is bigger than the vendor's software

Five of the thirty-five inbound tokens do **nothing**: `Ca` and `bk` set a field with no
readers, and `A`, `Z`, `f` return immediately. The boards send them — they would not have
`case` labels otherwise — and the vendor discards them.

So this whole page is a lower bound on what these controllers can say, not a specification.
Every "undecoded" or "not in the table" conclusion here inherits that.

## Two limit layers, and neither is inherited for free

| layer | where | how it reaches you |
|---|---|---|
| **soft** | line 8 of the config, a host-side comparison | never sent to a board — reimplement it or you have none |
| **hard** | the machine's own switches | the board sends `x+` / `x-` / `y+` / `y-`; handle them or you never hear |

⚠ A replacement controller inherits neither. It must make the soft check itself, and it must
handle those four tokens to learn about the hard one. And the hard limit reports *after* it
trips — the response is `106r`, a soft stop over the same link that may be why nobody was
listening. There is still a gap between the hard limit and the E-stop.

## Standing safety notes on everything above

⚠ **Neither board enforces a travel limit.** Every limit in the vendor's software is a
host-side comparison made before the datagram is built; no command in any band sends a limit
to a controller. The only check on a wrong number is the one in whatever software is driving.

⚠ **`106r` reaches both boards** — it is the only datagram known to. ⚠ But it is *inferred*
from the vendor's limit handler, never captured, and a datagram only asks a controller to
stop. The E-stop cuts the motor power path whether or not a controller is listening.

⚠ The E-stop is fitted and cuts the motor power path, but it is single channel, has no
external device monitoring and no guard interlock, and it **needs a person's hand**. Nothing
stops this machine automatically except software that may itself have failed.

⚠ **Nothing here is assumed inert.** On 2026-09-12 the parameter upload was described as not
moving the machine, and it drove the nozzles down more than 15 mm.
