# The journal: one SQLite record of what the machine did

The owner (hamed) asked for one place that records what the machine did: stops and their
causes, refused commands, arm and disarm, homing and head-reset results, ZMC errors,
calibration and setting changes, production runs, measurements and maintenance counters. The
answer is one SQLite file on the machine PC, written by one stdlib Python process, fed by
append-only spool files that the server, the launcher and the page write.

The journal is built in the steps of its implementation plan. This document grows with them
and describes only what exists. **Today that is step 1, the fault catalogue.** Nothing records
events yet, and nothing that runs on the machine has changed.

## ⚠ A record, not a safety function

The journal stops nothing, prevents nothing and detects nothing in time. The machine's
protection is unchanged by it:

- a **single-channel E-stop that needs a person**;
- no external device monitoring (EDM);
- no guard interlock;
- no controller- or drive-enforced travel limit;
- racking (Y1 against Y2) undetected;
- **no software stop reaches the head board's Z lifts or rotations**.

The E-stop input is mapped to no controller, so pressing it **cannot** be recorded, and the
journal deliberately has **no E-stop event kind**. A ZMC alarm or link loss that follows an
E-stop is recorded as what it is and is never relabelled.

This statement goes in the header of every journal file, and is never softened as the code
grows. The page shows it in Persian as a fixed note on the events view, and the same text is
the first line of every CSV export unless `raw=1` is asked for:

> این فهرست سابقه است، نه سامانهٔ ایمنی: چیزی را متوقف نمی‌کند، جلوی چیزی را نمی‌گیرد و
> چیزی را به‌موقع تشخیص نمی‌دهد. تنها توقفی که به هر سه کنترلر می‌رسد کلید E-Stop است؛
> تک‌کاناله است و یک نفر باید آن را بزند. پایش دستگاه خارجی (EDM)، قفل درِ محافظ و حد حرکتی
> اجباری وجود ندارد، کج‌شدن گانتری تشخیص داده نمی‌شود و توقف نرم‌افزاری به Z و چرخش نازل‌ها
> نمی‌رسد. فشردن E-Stop اینجا ثبت نمی‌شود، چون ورودی آن به هیچ کنترلری وصل نشده است.

None of the standing ⚠ notes in this repository change because of the journal: no hardware
changed. `docs/SAFETY-RESIDUALS.md` is not edited by any journal step.

## Fault codes: `journal_faults.json`

The journal's store seeds its `fault_code` table from `journal_faults.json`, at the repository
root beside the Python modules that load it. The file holds:

- `fingerprint`: `policy_table_fingerprint(&default_policy_table())` as 16 hex digits, the
  same number the machine profile freezes;
- `codes`: one row per `FaultCode`, in number order, with `number`, `name`, `severity`,
  `response`, `latch`, `isolation` and `reset`, exactly as `default_policy_table()` states
  them;
- `note`: the not-a-safety-function statement and the rules below, since JSON has no comments.

It is **generated, never edited by hand**. `smt-contract/tests/journal_fault_catalogue.rs`
regenerates it from `FaultCode::ALL` and `default_policy_table()` with serde, and compares the
result with the checked-in file, which it reads with `include_str!` at compile time.
`smt-contract` still performs no I/O at run time (Axiom A0). When the contract changes on
purpose, the failing test prints the new file between `----- 8<` and `----- >8` markers; paste
that text over `journal_faults.json`. A changed fingerprint means a policy row changed, which
`fault.rs` treats as a change-request event, not a quiet edit. A CRLF checkout on Windows is
not counted as a change.

### Which events carry a fault code

A code is attached to an event only where the code means that event exactly:

| event | code | why |
|---|---|---|
| `stop.software` with `data.via` = `api/stop` or `homing_watch_stop` | 902 `OperatorStopRequest` | "the operator pressed the software stop in the UI": the STOP button, served by `/api/stop` or, during homing, by the homing watch |
| `safe_state` with cause `following_error` | 203 `AxisFollowingError` | the dormant encoder following-error safe state |
| every other event, every `zmc.*` event included | none | no contract code means it exactly |

- **102 `LinkTimeout` is never attached to a ZMC link loss.** The contract defines 102 as "no
  valid frame from the MCU", with an EmergencyStop / ImmediateStop policy. The server's ZMC
  bypass only clears `gantry_enabled` and leaves `armed=true`, so that mapping would invent a
  classification.
- **901 `HardwareEstop` is never attached.** Its input is mapped to no controller.
- The policy columns are **the contract's policy** for each code. They are never presented as
  what `webui-server.ps1` did. Where the page shows both, it shows them as separate things.

The test fails if 902 and 203 stop existing under these names, so a rename reaches the
journal's store before it reaches the machine.

## Decisions and defaults

These were decided before the code that uses them, so that later steps build to them. Each is
**a default the owner may change**. None is in effect until the step that implements it lands.

- **Data root.** *Default, the owner may change it.* `<code folder>\data\`, beside `evidence\`
  and `vision-cal\`, and gitignored as `/data/`. The `SMT_DATA_ROOT` environment variable
  overrides it, for example `C:\SMT-Data`. SQLite's WAL needs a plain local NTFS disk, so the
  code folder must not be under OneDrive or a redirected Desktop or Documents folder.
- **A journal that cannot write only warns.** *Default, the owner may change it.* When the
  journal or its spool cannot write, the page shows a Persian banner saying why and what clears
  it. No command is refused and no button is disabled. **This deviates from the contract**,
  whose `EvidenceWriteFailure` (503) policy is a ControlledStop, and the deviation stands
  pending hamed's word. The alternative on offer is to refuse to START the next board (never a
  STOP, a disarm or a jog), and only while events are actually being dropped.
- **Shifts.** *Default, the owner may change it.* A from 07:00, B from 15:00, C from 23:00,
  Tehran time. A shift belongs to the local day it started on, so shift C of 19 October runs
  into the morning of the 20th.
- **No second backup target.** *Default, the owner may change it.* Backups stay on the
  machine PC's own disk until hamed names a second one (a USB stick or a second disk) for
  `backup_mirror_dir`. Until then the journal's health reports warn that the backups live on
  one disk: they survive bugs and a corrupt database, but not a failed disk.

## How to test

Run from the repository root. CI runs the workspace-wide `cargo fmt --all --check`,
`cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace`, which
include these.

1. `cargo test -p smt-contract --test journal_fault_catalogue`: `journal_faults.json` matches
   `FaultCode::ALL` and `default_policy_table()` text for text; 902 `OperatorStopRequest` and
   203 `AxisFollowingError` exist under those names in the file; every code appears once with
   its own number and the fingerprint is the profile's; the file's note keeps every standing
   residual.
2. `cargo clippy -p smt-contract --all-targets -- -D warnings`
3. `cargo fmt --all --check`
