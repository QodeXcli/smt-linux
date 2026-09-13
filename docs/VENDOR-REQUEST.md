# What to ask the vendor for

The owner has direct access to the manufacturer (Guangzhou Li Fei), confirmed
2026-09-12. That changes the shape of this project: most of what currently blocks a
production run is not a hard engineering problem, it is **a number somebody already
wrote down**, and the people who wrote it down are reachable.

This page is the request list, ordered by what each item unblocks. It is written to be
forwarded as-is. Where we have decoded the vendor's own Chinese label for a thing, it is
given alongside — asking in their words gets the right file back.

⚠ Nothing here replaces measurement as the *authority*. A vendor figure arrives as
`ParameterSource::Nameplate`, not `MeasuredCalibration`: it is a strong starting point and
a cross-check, and `docs/MEASUREMENT-PROTOCOL.md` still decides what the machine actually
does. But a nameplate figure turns a blind measurement into a confirmation, which is
faster and much safer — you know what you are looking for before you drive an axis at it.

---

## Priority 1 — the communication protocol

**This one item closes more than everything else combined.**

> The machine has two controllers on Ethernet: `192.168.1.116` (X/Y) and `192.168.2.116`
> (Z, R, vacuum valves, feeders). We have decoded the X/Y commands on port 1000 from
> live traffic. We need the **command format documentation for both controllers**,
> especially **port 2000** on the second board: the command codes and axis letters for
> Z, R, vacuum on/off, blow/purge, homing, and feeder advance.
> 通讯协议文档 / 上位机通讯协议

Why it matters: without it, half the machine — every axis and valve that actually picks
and places a part — cannot be commanded at all. With it, that half opens immediately.

If they will not release the document, the second-best ask is the same thing in a form
they may find easier to send: **any sample or test program** that drives Z/R/vacuum, or a
**packet log** from their own factory test rig.

Update 2026-09-12: a copy of the control application was recovered and its encrypted string
table extracted, so we now hold a **candidate** vocabulary — whole datagrams such as
`001k`…`0024k`, `10190k` / `10190q`, `101r` — and the vendor's own name for the second link
(`za`). See `docs/udp-protocol.md` §10.5. That narrows the ask rather than removing it: what
the literals cannot say is which letter is which axis and which datagram goes to which port.
So the request stands, and a single annotated example per command is enough to close it.

## Priority 1b — what is left of the protocol after 2026-09-13

Priority 1 above is largely **closed**: the vendor assembly survived, its encrypted string
table was decrypted, and the command grammar for both boards was read out of the IL
(`docs/udp-protocol.md` §10.4–§10.22). What remains is not syntax. Four questions of
meaning, and they are short enough to forward as they stand:

> 1. The head board's valve outputs `001`…`0024` (port 2000): **which number is which
>    physical valve?** Twenty-four outputs for twelve nozzles — which are vacuum, which are
>    blow, and in what order?
>    真空阀编号对应哪个吸嘴
> 2. For an **electric feeder** (`电动飞达`), the host sends `12<n>k` / `12<n>q` on port
>    1000, where `n` is the number of parts in the current pick batch. Is that a number of
>    **advance steps**, or a number of **parts to prepare**? And is the `01<feeder>` channel
>    still required alongside it, or is `12` enough on its own?
>    电动飞达 12 指令 是步数还是数量
> 3. The **feeder advance** for **both** kinds — pneumatic and electric. Specifically: how
>    many output channels does an electric feeder need, and in what order are they pulsed?
>    气动飞达 / 电动飞达 送料指令
> 4. Do either of the boards keep their parameters in **NVRAM** across a power cycle?
>    参数掉电保存

Why it matters: item 1 decides whether a nozzle can pick at all without probing valves one
by one on a live machine. Items 2 and 3 decide whether the electric feeders can be driven —
this software refuses to advance one today rather than guess its phase pattern. Item 4
decides whether the parameter upload is needed at every start or only after a change.

## Priority 2 — the axis parameters

> Per axis (X, Y, Z, R), the machine's own commissioning values:
> - travel limits, both directions (we have X −660 / Y −430 negative, and a form showing
>   X+ 25 mm / Y+ 125 mm — please confirm, and give Z and R)
> - maximum velocity, acceleration, and jerk (or S-curve time)
> - steps per millimetre / encoder counts per millimetre
> - homing direction and homing speed per axis
> 轴参数 / 行程 / 最高速度 / 加速度 / 回零

Why it matters: this closes **four of the ten** profile blockers (`AxisLimitIncomplete`
for X, Y, Z, R) and the `limits_authoritative` production gate. It is the single largest
group.

## Priority 3 — the two things that are ambiguous, not missing

> 1. **R axis direction.** Does a positive angle command turn the nozzle clockwise or
>    anticlockwise, viewed from above? And is R a closed-loop servo with an encoder, or an
>    open-loop stepper?
>    R轴 方向 / 伺服还是步进
> 2. **The speed columns in `fzku.txt`** (贴片速度 / 取放速度). What unit are these in —
>    steps/second, mm/min, or a timer value? The delay columns beside them (取料延时 /
>    放料延时) we read as milliseconds; please confirm.

Why it matters: two more blockers, and the R question also decides whether this machine
can detect a rotation error at all or must be honest that it cannot.

## Priority 3b — the head layout and the step scaling (added 2026-09-12, narrowed the same day)

~~How many Z axes does this machine have?~~ **Answered without the vendor.** Their own X/Y
jog handlers refuse to move unless twelve guards pass — `Z1不在原点！` through
`Z12不在原点！` — and their head dispatch addresses twelve lifts and twelve rotations
individually (`docs/udp-protocol.md` §10.6–10.7). Twelve, from three independent readings of
their binary. `docs/legacy-system-report.md`'s "4 axes" is a reverse-engineering
simplification. Nothing left to ask.

What remains is narrower, and one half of it is now the last thing in the way:

> 1. The twelve nozzle letters skip `K` and `L` (…`I`, `J`, `M`, `N`). Is that a layout
>    convention — two rows of six, say — or simply how the codes were allocated?
> 2. ~~Confirm the step scaling per axis.~~ **No longer blocked on you** — see below. Still
>    worth a one-line confirmation if it is easy: 每轴脉冲当量.

Item 1 is all that is genuinely left to ask.

**On item 2 (2026-09-12):** the three scale factors turned out to be in the machine's own
configuration, not the vendor's head. They are text boxes labelled `脉冲当量` ("pulse
equivalent") — `textBoxXmc` (pulses/mm, X and Y), `textBoxZmc` (pulses/mm, the lifts) and
`textBoxAmc` (pulses per revolution, divided by 360 for the rotations). `textBoxAmc`'s
designer default of 1600 is in the binary, and the vendor's own 90° rotation arithmetic
checks out against it exactly (`docs/udp-protocol.md` §10.12). The other two are loaded by
`Form1_Load` from a config file that was backed up before the Windows host was wiped — so
this machine's real numbers are most likely already in hand.

⚠ Recovered is not measured. Anything obtained this way still enters as
`ParameterSource::Nameplate` / `ValidationState::Unvalidated` and still faces
`docs/MEASUREMENT-PROTOCOL.md`. A scale that is right for the vendor's machine and wrong for
this one, trusted for a lift, is still the nozzle driven into the board.

## Priority 4 — the cameras

> The parameter file lists three pixel scales (1.5, 6.4, 14.4 mm/pixel) but the machine
> has two cameras. **Which scale belongs to which camera**, and at what magnification?
> Also: the 精校 ("fine calibration") checkbox in the package library — what does the
> machine do differently when it is on?
> 相机 像素当量 / 精校

## Priority 5 — wiring, for the things software cannot see

> Which controller input carries each of these, and at what active level?
> - the **E-stop** state (the button cuts motor power; which input reads its position?)
> - the **board sensors** on the three conveyor sections (前段进板 / 贴片段传板 / 后段送板)
> - the **board stop / clamp** output in the placement section
> - the SMEMA line signals (联机传板输入 / 联机送板输出)
> - the vacuum sensor and the signal tower outputs

Why it matters: `docs/SCHEMATIC-WORKSHEET.md` is a page of empty cells waiting for exactly
this. The placement-section board sensor alone turns the conveyor's board arrival from a
stopwatch guess into a measurement (`smt_supervisor::board_cycle`).

## Priority 6 — the software and firmware, for custody

> - The **complete installation package** of the control software (all files, not just the
>   executable — the DLLs are needed too).
> - The **firmware images** (`.hex`) for **both** controllers.

Why it matters: the shop's Windows host was replaced on 2026-09-12 and the vendor
application went with it. The firmware images also close `docs/firmware-backup.md`'s
Gate 3 — the head board's image could not be read out over SWD, which is why the standing
decision is to never reflash it. A vendor copy removes that constraint.

## Priority 7 — worth asking while you are asking

> - The mechanical drawing or the head layout: nozzle positions and spacing on the gantry.
> - The feeder pitch convention (`飞达规格`) — what unit is the pitch column in?
> - Spare-part numbers for the nozzles (501 / 503 / 505 / 507) and the vacuum sensor.

---

## What to do with what comes back

1. **Send it to the repository, not into a chat.** Vendor files go through
   `smt-migration`'s parsers, and anything with an account name, path or licence
   fingerprint in it is scrubbed on the way in (`smt_job::raw::scrub_field`).
2. **Nothing is adopted silently.** Every vendor number enters as
   `ParameterSource::Nameplate` with `ValidationState::Unvalidated`, exactly like the
   migrated file values, and `smt readiness` keeps listing it until somebody validates it
   on the machine. A vendor figure that turns out to be wrong is then a *detected*
   disagreement rather than a mystery.
3. **The protocol document is the exception that changes the plan.** If it arrives, the
   head board stops being a blocker and `smt_link::udp::MachineLink::jog` can stop
   refusing Z and R — after a capture confirms the document matches what the board
   actually does, because a document describes what the vendor intended and the wire says
   what it built.
