# The journal: one SQLite record of what the machine did

The owner (hamed) asked for one place that records what the machine did: stops and their
causes, refused commands, arm and disarm, homing and head-reset results, ZMC errors,
calibration and setting changes, production runs, measurements and maintenance counters. The
answer is one SQLite file on the machine PC, written by one stdlib Python process, fed by
append-only spool files that the server, the launcher and the page write.

The journal is built in the steps of its implementation plan. This document grows with them
and describes only what exists. **Today that is steps 1 to 11**: the fault catalogue; the core
that every later step builds on, the spool writer (`journal_client.py`) and the store
(`journal_store.py`), which turns spool files into the database exactly once; the store's
reading and keeping: the queries, the production report, CSV and Excel (.xlsx) export, verified backups and
corruption recovery; in the server, the fix the server's recording stands on:
`Enter-SafeState` prints its lines to the console instead of returning them (*The server's
SAFE STATE line*); the server's own record: from step 5, `webui-server.ps1` writes its
stops, safe states, refusals, arm, datum, homing and head-reset results, ZMC connects and link
losses, internal errors and its start to a spool file from a worker runspace, and from step 6
its settings and calibration changes, job saves, production-counter resets, ZMC commands
answered with an error, cross-origin refusals and its usage counts (*What the server records*);
and, from step 7, the journal service (`journal_service.py`), the one process that writes the
database, with its API on 127.0.0.1:8083, its config watcher, its vision-cal index, its health
report and its scheduled backups (*The journal service*); and, from step 8, the launcher
(`Launch-SMT-Studio.ps1`), which moves the previous session's logs aside, starts the journal
service first, gives it and the server the data root, and writes a spool of its own: its start,
how the session ended and what the window-close disarm POST returned (*What the launcher
records*); and, from step 9, the page's records hub in tab 9 «🗂️ سوابق» (`webui/index.html`): the
events view «📒 رویدادها», the backup and health view «💾 پشتیبان و سلامت سوابق», the header chips
«🛑 N توقف امروز» and «⚠ ثبت سوابق» with their Persian banners, and notes («✍ یادداشت») posted through
an outbox the page keeps in the browser (*The page: tab 9 and the header*). From step 10 the page
also has the production, maintenance, measurements and settings and calibration views, and the hooks
that write their records (*Step 10: the four views and the hooks*); from step 11 each view's export
is also an Excel workbook, the same rows, written without any library (*Excel (.xlsx) export*). From step 8 the spools
reach `smt.db` while SMT Studio runs, because the launcher starts the service; with SMT Studio
closed, *Restoring by hand* has the one-liner. The page writes no spool file of its own: from
step 9 it posts its notes to the service, which writes them into its own spool as `page` events.
Steps 4 to 6, step 8 and step 9 are the ones that change what runs on the machine PC. Step 4 changed
where two lines are printed and, in a path that is dormant while no encoder is wired, what
`Test-EncoderLimits` returns. Step 5 adds recording only: the stop's actions, their order,
every refusal and every answer are unchanged, and the one thing the server sends that it did
not send before is a read-only `?WDOG` query at start, recorded and never acted on. Step 6
adds recording only, in the same way: it sends nothing new, and every answer and return value
is unchanged; beyond recording, the one thing it does that the server did not do before is
read `production-counters.json` once more when the counters are reset, to record what they
were. Step 7 changes nothing that runs on the machine. Step 8 changes the launcher: it sends
the machine nothing new (the window-close disarm is the same POST with the same 5 s timeout),
but it now records what that POST returned and waits 500 ms after it before the kill instead of
killing at once, it starts a third process (the journal service), and a start that fails now
stops exactly what that launch started, before its message box (*What the launcher records*).
(Merged with production-cycle plan step 10 on 2026-10-21: the close also posts a STOP to the server's second stop door first; see
the merge note in *What the launcher records*.)
Step 9 changes the page (tab 9, the header, a style block, one line of `setTab` and a section at
the end of its script), one text in `journal_store.py` (the disk texts name the button that exists),
and the page's requests to the journal service on `localhost:8083`. Those requests go through the
page's `serverFetch` into a registry of their own, so STOP and Disarm never abort them, and none of
them takes one of the six connections STOP needs to the server's port. No button, check or command
elsewhere on the page changes, nothing it shows disables anything, and nothing it shows is a safety
function.
A backup or a rebuild can be run by hand from the command line (*The command line*). The page's
other writes (runs, measurements, maintenance resets) arrive in step 10.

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
the first line of every CSV export unless `raw=1` is asked for, and row 1 of every Excel workbook:

> این فهرست سابقه است، نه سامانهٔ ایمنی: چیزی را متوقف نمی‌کند، جلوی چیزی را نمی‌گیرد و
> چیزی را به‌موقع تشخیص نمی‌دهد. تنها توقفی که به هر سه کنترلر می‌رسد کلید E-Stop است؛
> تک‌کاناله است و یک نفر باید آن را بزند. پایش دستگاه خارجی (EDM)، قفل درِ محافظ و حد حرکتی
> اجباری وجود ندارد، کج‌شدن گانتری تشخیص داده نمی‌شود و توقف نرم‌افزاری به Z و چرخش نازل‌ها
> نمی‌رسد. فشردن E-Stop اینجا ثبت نمی‌شود، چون ورودی آن به هیچ کنترلری وصل نشده است.

None of the standing ⚠ notes in this repository change because of the journal: no hardware
changed. `docs/SAFETY-RESIDUALS.md` is not edited by any journal step but step 8, whose entry
(2026-10-20, journal step 8) records two changes to the launcher's kills: the window-close
disarm's result is recorded and the kill now follows it by 500 ms, and a start that fails now
kills only what it started, before its message box. No residual changed and none closed.

## What is recorded

One row per event in `event`, with a **kind**, a **category** (the events view's chips), a
**severity** (`info` < `notice` < `warning` < `stop`) and a Persian title. `stop` marks the
server's STOP request and its safe state: software asking for the gantry to stop or be
disabled, never proof that it did. A refused command is never a stop. A lost ZMC link is not a stop as a `zmc.*`
row: with the default `gantry.zmc_lost_stops` the server first enters the safe state, and that `safe_state`
row is the stop; with the flag false it only clears its own flags, and nothing is sent. The
kinds are `journal_store.EVENT_KINDS`, seeded into `event_kind` at every start, and `python3
journal_store.py --dump-kinds` prints them as JSON.

A title says what the server asked for or saw, **never a physical outcome**: nothing reports
back that a drive switched off or an axis stopped. `Disable-Drives` sends nothing at all while
the ZMC is not connected, and keeps no answer when it is, so a `safe_state` row cannot know
that the drives went off, and its title does not say so. The test fails on a kind or cause
title that claims a drive off, an axis stopped or a frame sent.

"Written by" is the producer the plan assigns. **What is written today** is the store's
derived events, `production.record`, `backup.done`, `backup.failed` and `db.recovered` (steps 2
and 3); the server's kinds, marked *(step 5)* or *(step 6)* below (*What the server records*);
and, from step 7, the journal service's own `journal.start`, `spool.close`, `config.file_changed`
and `config.values_lost`; and, from step 8, the launcher's `launcher.start`,
`launcher.session_end` and `spool.close` (*What the launcher records*). The service also relays
what the page posts (`measurement`, `run.*`, `note`, `maintenance.action`, `setting.changed`). From
step 9 the page posts `note` («✍ یادداشت»); it starts posting the others in later steps.

| kind | category | severity | Persian title | written by |
|---|---|---|---|---|
| `stop.software` | stop | stop | درخواست توقف نرم‌افزاری (STOP) | server: `/api/stop`, the homing watch (`data.via`) *(step 5)*, and the second stop door on Port+1 (`data.via` = `sentinel`) *(step 10)* |
| `safe_state` | stop | stop | حالت امن: سرور خاموش کردن درایوهای گانتری را خواست (فرستاده شدن یا انجام شدنش تأیید نمی‌شود) | server: `Enter-SafeState` *(step 5)* |
| `stop.legs` | stop | info | نتیجهٔ توقف برای هر کنترلر: پذیرفته یعنی کنترلر فرمان را پاسخ داد، نه اینکه حرکتی را متوقف کرده باشد | server: `Invoke-Stop`, once per software stop, after its `safe_state` *(step S4)*; severity `info`, so `v_stop` does not count it as a stop; under a PLC backend the tick writes a second such row when the head verdict of the stop is final *(step S6)* |
| `refusal` | refusal | notice | فرمان رد شد | server: `Send-Refusal`, and the busy answer during homing (`data.during`) *(step 5)* |
| `request.forbidden` | refusal | warning | درخواستی از صفحهٔ دیگر رد شد | server: the cross-origin check, at most one every 10 s *(step 6)* |
| `arm` | arm | info | ARM زده شد | server: `Invoke-Arm` *(step 5)* |
| `datum.set` | homing | info | مرجع گانتری ثبت شد | server: `Set-Datum` *(step 5)* |
| `homing.done` | homing | info | Home گانتری کامل شد | server: the Reset homing cycle *(step 5)* |
| `head.reset` | homing | info | ریست هد | server: the Reset homing cycle and `/api/head/z-home` (`data.via`) *(step 5)* |
| `head.reset_declared` | homing | notice | نازل‌های اعلام‌شده یا بالا برده‌شده در ریست هد | server: `Write-JournalHeadResetDeclared`, from `Invoke-HeadInit`'s PLC branch, once per Reset or `/api/head/z-home` that raised, asked for or declared a nozzle (`data.via`; `declared`, `asked`, `raised`, `assisted`, `by_count`, `r8_parked`, `boot`, `by`, `undeclared`, `timed_out`, `valves_cleared`, `stopped`, `ok`; `valve_policy` from step S14b) *(step S11d)* |
| `head.z_suspect` | homing | notice | نازل‌های مشکوک پس از رویداد توقف | server: `Write-JournalHeadZSuspect`, from the rows `headplc.ps1` queues, once per event that marks a nozzle suspect and once per Reset declaration that clears one (`data.event` is `mark` or `clear`; `data.cause` is `boot_count`, `link_lost`, `abort`, `lost_command` or `estop_proxy:<event>` [added in the code commit of step S11e, which found the list incomplete: also `clear_not_confirmed`, a mark put back because the sidecar still reported the nozzle after the Reset's clearing, and `update_failed`, every fitted Z marked because the suspect check itself threw; on a `clear` row `data.cause` is the causes that were cleared, joined by commas]; `axes`, `nozzles`, `via` is `event` on a mark and `reset_declaration` on a clear). The `estop_proxy` causes are a guess about an event the server happened to see, not a reading of the E-stop *(step S11e)* |
| `head.z_zero_asserted` | homing | notice | اپراتور اعلام کرد همهٔ نازل‌ها بالا هستند | server: `/api/head/z-zero-here` *(step 5)* |
| `head.z_timing` | homing | info | اندازه‌گیری زمان Z روی برد هد (مدل زمان تغییری نکرد) | server: `/api/head/z-timing`, after both strokes *(step 13)* |
| `zmc.connected` | zmc | info | به کنترلر ZMC وصل شد | server: `Try-ConnectZmc` *(step 5)* |
| `zmc.connect_failed` | zmc | warning | اتصال به کنترلر ZMC برقرار نشد | server: `Try-ConnectZmc`, the first failure only *(step 5)* |
| `zmc.connection_lost` | zmc | warning | ارتباط با کنترلر ZMC قطع شد؛ سرور به گانتری دسترسی ندارد (توقف نیست) | server: ZMC bypass in `Sync-Hardware-State` *(step 5)* |
| `zmc.not_answering` | zmc | warning | کنترلر ZMC جواب نداد؛ سرور به گانتری دسترسی ندارد (توقف نیست) | server: ZMC bypass *(step 5)* |
| `zmc.program_restarted` | zmc | warning | برنامهٔ کنترلر ZMC از نو شروع شد؛ سرور مرجع را پاک کرد (توقف نیست) | server: ZMC bypass *(step 5)* |
| `zmc.execute_error` | zmc | warning | کنترلر ZMC فرمانی را با خطا جواب داد | server: `Zmc-Exec`, a non-zero code or a call that throws, at most one per command head every 10 s *(step 6)* |
| `gantry.move_error` | zmc | warning | ZMC گانتری را بیکار گزارش کرد، ولی شمارنده‌های X و Y روی هدف نیستند | server: `Test-GantryArrived`, once per move, when both axes report idle past the predicted time with a counter off its target *(step 12)* |
| `board.report` | zmc | info | گزارشی از برد هد یا گانتری رسید | server: `Add-BoardReportRecord` and `Update-BoardReports`, at most one per sender and kind every 10 s; also the listener gaining or losing UDP 6666 and a foreign sender *(production-cycle step 8)* |
| `board.motion_token` | zmc | warning | بردی درخواست حرکت کرد (KK یا by)؛ سرور هرگز به آن عمل نمی‌کند | server: `Add-BoardReportRecord`, a `KK` or `by` from either board, at most one per board and token every 10 s; `data.acted_on` is always false *(production-cycle step 8)* |
| `board.restarted` | zmc | warning | برد هد یا گانتری دوباره خودش را معرفی کرد؛ فرمان‌های آن تا ریست یا راه‌اندازی دوباره رد می‌شوند | server: `Register-BoardLinkUp`, a `link_up` from a board outside its init window (and 5 s after the window ends), once that board has been initialised this session; at most one per board every 10 s *(production-cycle step 9)* |
| `board.stream_silent` | zmc | warning | گزارش موقعیت گانتری بیش از ۱ ثانیه نرسیده است (جریان x,X,Y,s)؛ موقعیت روی صفحه به‌روز نمی‌شود | server: `Update-BoardLiveness`, the gantry's position stream silent for more than 1 s after it was first heard; once per silence *(step 9)* |
| `board.stream_resumed` | zmc | info | گزارش موقعیت گانتری دوباره رسید | server: `Update-BoardLiveness`, the stream heard again after a `board.stream_silent` *(step 9)* |
| `config.changed` | config | info | تنظیمی از صفحه عوض شد | server: seven settings routes, `data.what` saying which *(step 6)* |
| `feeder.taught` | config | info | موقعیت فیدر از گانتری ثبت شد | server: `Invoke-FeederTeach`, after `feeders.json` is written and before the answer; the same teach is also a `config.changed` *(step 15)* |
| `config.file_changed` | config | info | فایل تنظیمات عوض شد | journal service: config watcher |
| `config.values_lost` | config | warning | مقادیری از تنظیمات پاک شد | journal service: config watcher |
| `config.file_unreadable` | config | warning | فایل تنظیمات خوانده نشد؛ مقادیر پیش‌فرض برگشت | server: at start, when `machine-state.json` was not read *(step 5)* |
| `calibration.saved` | config | info | کالیبراسیون نازل ذخیره شد | server: `Write-CalibFile` *(step 6)* |
| `job.saved` | config | info | برنامهٔ برد ذخیره شد | server: `/api/job/save` *(step 6)* |
| `setting.changed` | config | info | تنظیم سوابق عوض شد | page, through the journal service (`/api/settings`) |
| `run.start` | run | info | اجرا شروع شد | page, through the journal service (`/api/page-event`); and the server's cycle executor, `Start-Run` in `cycle.ps1`, with the plan's sha256, the mode, the settings and the sha256 of `feeders.json`, `cycle.json` and `nozzle-calibration.json` *(production-cycle step 18)* |
| `run.paused` | run | info | اجرا مکث کرد | page, through the journal service; and the executor, at a placement boundary: `data.reason` is `operator`, `each` or, from step 19, `console_lost` (the console was not heard for 10 s while the run was running: a pause, nothing is stopped) *(steps 18 and 19)* |
| `run.resumed` | run | info | اجرا ادامه یافت (از مکث، یا بعد از توقف یا راه افتادن دوبارهٔ سرور) | server: the executor's `Resume-Run`, after the preflight and the watch (a limit token reported at any time since the run started, paused or not, a datum of another frame, a board that restarted or an R turn made by anything but the run refuses the resume instead: nothing is forgiven) *(step 18)*. From step 21 it also says a RECOVERY of a run a STOP or a restart ended: `data.recovered` is true, `data.from` is `stopped` or `interrupted`, `data.carry` lists the nozzles whose part is carried to the reject station first, `data.turned` the nozzles whose R is turned back first, `done` of `total` and the ledger's `counts` *(step 21)* |
| `cycle.place` | run | info | نوبت چیدن یک قطعه در چرخهٔ خودکار پایان یافت (فقط فرمان‌هایش داده شد؛ نتیجه تأیید نمی‌شود: در حالت هوایی قطعه‌ای برداشته نمی‌شود و در حالت تولید «گذاشته‌شده» فقط یعنی فرمان بستن وکیوم روی عمق گذاشتن رفت) | server: the executor, once per placement, at its `record` op (air, `pick_to_reject`) or, in a production run, at its `vacuum_off` op (there is no `record` op: the placement is counted in the step that lets the part go); subject `nozzle:N`; `data` has the run, the placement's `idx` and `ref`, the feeder, the mode, `done` of `total`, `ms` and `picked` (false in air mode; true in `pick_to_reject`, where it says the pick and the drop at the reject station were COMMANDED, and `outcome` is then `test_reject`: nothing senses a part). In production mode (step 21) `data` also has `board_k`, `attempt` (how many parts were picked for this placement), `nozzle`, `feeder`, `pick_g` and `place_g` (the gantry points), `z_mm` (the place depth), `r_steps`, `part_check` (`off`) and `outcome` `placed_unchecked`: the vacuum was told to close at the place depth and nothing senses a part. **A placement a stop recovery counts placed without the vacuum-off op having run** also writes one `cycle.place`, with `outcome` `placed_unverified` and `how` (`reset`, `closed`, `hand` or `unknown`): a head reset or a closed vacuum let its part go while the nozzle was at the place point, or its vacuum-off frame was in flight when the server died, so the part may be on the board and the placement is never repeated. So the number of `cycle.place` events of a run equals its `done` *(steps 18 and 21)* |
| `cycle.reject` | run | info | قطعه‌ای که بعد از توقف روی نازل مانده بود به محل دورریز برده و رها شد (فقط فرمان‌هایش داده شد؛ نتیجه تأیید نمی‌شود) | server: a stop recovery's prelude (`Complete-RunCarry` in `cycle.ps1`) and a recovery that settles a part another way (`Resolve-RunHeldReleased`: let go by a head reset or by closing the vacuum, or taken off by hand and reported through `نازل‌ها خالی‌اند`); subject `nozzle:N`; `data` has `run_uid`, the placement's `idx` and `ref`, the `nozzle`, the `feeder`, `outcome` (`rejected`: carried to the reject station; `lost`: let go where the head stood; `removed`: taken off by hand) and `how` (`carry`, `reset`, `closed` or `hand`). The placement a part was picked for goes back to pending. A part counted placed but unverified is a `cycle.place` (above), not a `cycle.reject`. Nothing senses a part: every outcome is a belief *(step 21)* |
| `run.end` | run | info | پایان اجرا | page, through the journal service; and the executor, for `completed`, `cancelled`, `stopped` and `interrupted` *(step 18)*; its `data` also names `held` (the nozzles a pick-mode run still believes hold a part: a STOP leaves the vacuum as it was) and `lamp_off` (`sent`, `refused` or `skipped_stop` for a completed pick-mode run, which switches the lower lamp off, or does not when a STOP has been accepted and not yet carried out; empty otherwise) *(step 20)* |
| `production.record` | run | info | اجرا تمام و ثبت شد | the server's `production-log.jsonl`, read by the store (this step) |
| `production.counters_reset` | run | notice | شمارنده‌های تولید صفر شد | server: `/api/production/reset-counters`, with the counters it replaced *(step 6)* |
| `measurement` | measurement | info | اندازه‌گیری | page, through the journal service (`/api/measurements`) |
| `maintenance.action` | maintenance | info | کار نگهداری یا صفر کردن شمارنده | page, through the journal service |
| `counters` | maintenance | info | شمارش فرمان‌های فرستاده‌شده | server's journal worker, every 10 s when non-empty and with a stop or a safe state *(step 5; counts COMMANDS from step 6)* |
| `note` | note | info | یادداشت | page, through the journal service |
| `server.start` | system | info | سرور شروع به کار کرد | server, once the listener is up *(step 5)* |
| `server.stop` | system | info | سرور بسته شد | server, when its request loop ends *(step 5)* |
| `server.exception` | system | warning | خطای داخلی سرور (HTTP 500) | server: the loop's 500 answer *(step 5)* |
| `launcher.start` | system | info | SMT Studio باز شد | launcher, once the three processes are started *(step 8)* |
| `launcher.session_end` | system | info | SMT Studio بسته شد | launcher: the window closed, with the disarm POST's result (`data.disarm_post`), or a start that failed (`data.ended`) *(step 8)* |
| `journal.start` | system | info | سرویس سوابق شروع به کار کرد | journal service, the first line of its spool (step 7) |
| `spool.close` | system | info | فایل صف رویدادها عادی بسته شد | every writer, on a clean close (`journal_client.SpoolWriter.close`; the server's journal worker from step 5; the launcher at every end from step 8) |
| `alive` | system | info | نشانهٔ زنده بودن (ذخیره نمی‌شود) | server's journal worker, every 60 s *(step 5)* |
| `log.gap` | system | warning | شکاف ثبت: صف حافظه پر شد و رویدادهایی ثبت نشد | server's journal worker, after its queue dropped events *(step 5)* |
| `state.write_failed` | system | warning | فایل وضعیت ماشین نوشته نشد؛ فایل قبلی نگه داشته شد و همگام‌سازی بعدی دوباره تلاش می‌کند | server: `Save-MachineState`, when `Write-JsonAtomic` throws; at most one every 60 s, with `data.suppressed` *(step 9)* |
| `server.main_gap` | system | info | فاصلهٔ زمانی رشتهٔ اصلی سرور در دقیقهٔ گذشته (فقط اندازه‌گیری؛ رفتاری عوض نمی‌شود) | server: `Write-MainGapRow`, at the end of the tick, once a minute, from the gaps `Note-MainAlive` records at the lease points (the tick, `Test-StopRequested`, `Wait-AxesIdle`) *(head-backend step S1)* |
| `head.plc_link` | homing | warning | وضعیت ارتباط با PLC هد عوض شد | the head PLC sidecar's link state, step S8b; ~~no row is written in S8b~~ [Superseded in place by the combined review fixes, group server, 2026-11-05 (item g1-33): `Write-JournalHeadPlcLinkRows`, called by the tick whether or not the machine is armed, writes one row when the link state (LINK up or down) changes and one for each RESTART line the link read; see the paragraph below the table] |
| `head.plc_fault` | homing | warning | PLC هد در حالت ARM خطا یا تریپ نگهبان گزارش داد | the head PLC sidecar and the server, step S8b; ~~no row is written in S8b~~ [Superseded in place by the combined review fixes, group server, 2026-11-05 (item g1-33): `Write-JournalHeadPlcLinkRows` writes one row when the ST names a fault or a watchdog trip and one when BOOT_COUNT is not the last one seen, whether or not the machine is armed (the title says "in ARM state"; a row written disarmed has `data.armed` false); see the paragraph below the table] |
| `head.plc_ticket` | homing | notice | یک فرمان PLC هد به پایان رسید | the server, under plc-sim and plc-bench only, from rows that `headplc.ps1` queues on the link and the server writes: `Apply-HeadPlcTicketRows`, from the tick and again in `Invoke-Stop` just before the stop's own `safe_state` row (so a completion seen before a stop is written before that stop's row), writes one row for each ticket that reaches DONE, REFUSED, EXPIRED or LOST, and one further labelled row for a REFUSED or EXPIRED that follows a DONE; `Apply-HeadPlcRestartLoss`, from the tick, writes the LOST rows of a sidecar restart; a ticket that is closed because the sidecar is gone ends LOST with `why` = `sidecar_gone`. A DONE row says in `data.outcome` which of four sources it came from, and `data.state` is `DONE` for all four: see the paragraph "Four meanings of `state` = `DONE`" below the table. Every row carries `queued_at` and `queued_mono_ms`, the time it was queued, because the journal stamps it at its write (`docs/HEAD-BACKEND.md` section 8.4) [History, kept: step S9b wrote LOST rows only, at a sidecar restart, and said that DONE, REFUSED and EXPIRED rows were not written yet; step S9c wrote those rows; step S9d added the LOST row of a `RES ... st=LOST` line and the labelled row after a DONE; the combined review fixes (group docs, 2026-11-05, items g1-39 and g1-34) rewrote this cell to the present behaviour. The paragraphs for steps S9c and S9d below the table say what each step did.] |
| `journal.gap` | system | warning | شکاف ثبت: شمارهٔ رویدادها پیوسته نیست | the store (derived) |
| `journal.bad_line` | system | warning | خط خوانده‌نشده در فایل صف | the store (derived) |
| `clock.jump` | system | warning | ساعت ویندوز جابه‌جا شد | the store (derived) |
| `session.ended_armed` | system | warning | جلسهٔ سرور در حالت ARM تمام شد | the store (derived) |
| `backup.done` | system | info | پشتیبان سالم گرفته شد | `journal_store.backup_now`, through the journal's spool (step 3) |
| `backup.failed` | system | warning | پشتیبان گرفته نشد | `journal_store.backup_now`, one per failed stage (step 3) |
| `db.recovered` | system | warning | بانک سوابق بازسازی شد | `journal_store.recover`, after a restore or a rebuild (step 3) |

[Added, combined review fixes, group page, 2026-11-05 (item g1-38): the page's records view (`journalIsStop` in `webui/index.html`) treats every row of category `stop` or severity `stop` as a stop (red row, «۶۰ ثانیهٔ قبل» button), **except the kind `stop.legs`**: it has category `stop` and severity `info`, it describes the stop that the `safe_state` row already records, and the store counts one stop. The `stop.legs` row is drawn as an ordinary row.]

Adjustments the store makes to a kind's row:

- `safe_state` with cause `operator_disarm` is severity `info` in category `arm`: a disarm is
  shown with ARM and is not a stop.
- `head.reset` is a `warning` when `data.missing` is non-empty or `data.ok` is false.
- `safe_state` with `data.follows_stop` = true is a `warning` and keeps its cause: it is the
  safe state the homing route enters for a STOP the same request already took, which the
  server marks (*What the server records*). It is not in `v_stop` and adds nothing to
  `machine|stops`, so one press is one stop (classifier version 2).
- `zmc.connection_lost`, `zmc.not_answering` and `zmc.program_restarted` stay `warning` and
  are **never a stop**, whether or not `data.gantry_was_enabled` is true. These are the
  server's ZMC bypass paths in `Sync-Hardware-State`: the server clears its own
  `gantry_enabled` and `datum_set` where it does not enter the safe state; the safe state clears them as
  part of the stop. With the default `gantry.zmc_lost_stops`, and the machine armed or the gantry enabled,
  each first enters the safe state, and that `safe_state` row is the stop (see
  *What the server records*). A ZMC that is still marked connected (not answering, or restarted) is
  sent `RAPIDSTOP(2)` and `WDOG=0`; a lost connection gets no ZMC command. The restart check runs while the datum is set, or while the machine
  is armed and the flag is true (2026-10-20), so an armed machine with no datum is stopped by a restart.
  With the flag false,
  `armed` is left as it was and nothing is sent. They are a loss of control, recorded as what it is; their titles say so, and
  they are not in `v_stop` or the day's stop count.
- `launcher.session_end` is a `warning` when `data.disarm_post` is present and not `ok`. A
  start that failed (`data.ended` `port_busy`, `server_exited` or `server_timeout`) posts no
  disarm and stays `info`: the launcher opened no window in that session, and it showed the
  operator the reason in a message box (*What the launcher records*). Its `msg` says
  `start failed: <how>` (a window that closed has none), so a search finds a failed start apart
  from a normal close. Making it a warning is a classifier change (a `CLASSIFIER_VERSION` bump),
  not made in step 8: an open item for the owner (*Where the plan was silent (step 8)*).
- A kind nobody registered is **kept**, never dropped: it is added to `event_kind` with
  `registered = 0`, severity `notice`, in its prefix's category when that is one (else
  `system`).
- `alive` only updates its process's last-seen time and is not stored as an event.

### Causes

`refusal` and `safe_state` rows get a cause from ordered regular expressions over the server's
own English text (`REFUSAL_RULES`, `SAFE_STATE_RULES`, first match wins). When a rule changes,
`CLASSIFIER_VERSION` goes up and every stored row is re-classified at the next start.
`scripts/test_journal_store.py` extracts every literal message `webui-server.ps1` can refuse or
stop with and fails if one lands in a fallback. A text nobody anticipated keeps `other` or
`refusal_other` rather than a guess.

| cause | of | severity | Persian title |
|---|---|---|---|
| `software_stop` | `safe_state` | stop | توقف نرم‌افزاری (دکمهٔ STOP) |
| `operator_disarm` | `safe_state` | info | DISARM به دست اپراتور |
| `axis_alarm` | `safe_state` | stop | آلارم درایو محور |
| `y2_unlinked` | `safe_state` | stop | Y2 دیگر به Y1 بسته نیست |
| `move_timeout` | `safe_state` | stop | حرکت در زمان مقرر نرسید |
| `homing_failed` | `safe_state` | stop | Home گانتری ناتمام ماند |
| `head_reset_stopped` | `safe_state` | stop | سرور ریست هد را با STOP اپراتور نیمه‌کاره گذاشت |
| `following_error` | `safe_state` | stop | خطای تعقیب محور (فقط با انکودر وصل‌شده) |
| `racking` | `safe_state` | stop | اختلاف Y1 و Y2 (فقط با انکودرهای وصل‌شده) |
| `zmc_lost` | `safe_state` | stop | ارتباط با کنترلر ZMC از دست رفت |
| `zmc_not_answering` | `safe_state` | stop | کنترلر ZMC جواب نداد |
| `zmc_restarted` | `safe_state` | stop | برنامهٔ کنترلر ZMC از نو اجرا شد (کنترلر ریست شد؟) |
| `cycle_fault` | `safe_state` | stop | خطا در چرخهٔ خودکار |
| `board_restarted` | `safe_state` | stop | برد هد یا گانتری از نو راه‌اندازی شد |
| `console_lost` | `safe_state` | stop | صفحهٔ کنترل اپراتور مدتی به سرور سر نزد |
| `sentinel_stop` | `safe_state` | stop | STOP از درِ دوم توقف |
| `server_error` | `safe_state` | stop | خطای داخلی سرور در میانهٔ کار |
| `head_backend_evidence` | `safe_state` | stop | ماشین دیده شد، در حالتی که نباید دیده شود؛ پشتیبان هد رد شد |
| `head_backend_t13_expired` | `safe_state` | stop | پنجرهٔ آزمون T13 تمام شد؛ پشتیبان هد رد شد |
| `head_plc_link_lost` | `safe_state` | stop | ارتباط با PLC هد در حالت ARM از دست رفت |
| `head_plc_watchdog` | `safe_state` | stop | نگهبان PLC هد تریپ کرد یا PLC قفل توقف گرفت، در حالت ARM |
| `head_plc_fault` | `safe_state` | stop | PLC هد در حالت ARM خطا یا تغییر BOOT_COUNT گزارش داد |
| `other` | `safe_state` | stop | حالت امن با علت دسته‌بندی‌نشده |
| `arm_gate` | `refusal` | notice | دستگاه ARM نیست |
| `arm_not_taken` | `refusal` | warning | ARM یا ریست نگرفت |
| `zmc_down` | `refusal` | warning | کنترلر ZMC وصل نیست |
| `zmc_refused` | `refusal` | warning | کنترلر ZMC فرمان حرکت را رد کرد |
| `stop_pending` | `refusal` | notice | یک STOP هنوز اجرا می‌شود؛ فرمان روشن‌کردن یا حرکت فرستاده نشد |
| `stop_halted` | `refusal` | notice | STOP ماشین را متوقف کرده؛ تا ARM دوباره، فرمان روشن‌کردن یا حرکت فرستاده نمی‌شود |
| `head_link` | `refusal` | warning | فرمان به برد هد نرسید |
| `lamp_link` | `refusal` | warning | فرمان چراغ دوربین نرسید |
| `lamp_no_driver` | `refusal` | notice | چراغ بالا راه‌انداز ندارد (PLC هد) |
| `gantry_not_delivered` | `refusal` | warning | فرمان به برد گانتری نرسید |
| `gantry_state` | `refusal` | notice | وضعیت گانتری اجازه نمی‌دهد |
| `soft_limit` | `refusal` | notice | بیرون از محدودهٔ مجاز حرکت |
| `nozzle_not_declared` | `refusal` | notice | نازلی هنوز بالا اعلام نشده است |
| `nozzle_down` | `refusal` | notice | نازلی پایین است |
| `z_timing` | `refusal` | notice | اندازه‌گیری زمان Z رد شد یا نیمه‌کاره ماند |
| `z_down_wait` | `refusal` | notice | پایین رفتن Z منتظر حرکت فیدر است |
| `head_state` | `refusal` | notice | ارتفاع یا وضعیت نازل معلوم یا مجاز نیست |
| `homing_unavailable` | `refusal` | notice | Home هنوز ممکن نیست |
| `homing_aborted` | `refusal` | warning | سرور Home را نیمه‌کاره رها کرد |
| `sensor_check` | `refusal` | notice | بررسی سنسور Home: نتیجه یا ترتیب مراحل |
| `vision_precondition` | `refusal` | notice | پیش‌نیاز دوربین یا مارک فراهم نیست |
| `blow_policy` | `refusal` | notice | باز و بسته کردن شیر باد ارائه نمی‌شود |
| `request_invalid` | `refusal` | notice | درخواست نامعتبر |
| `calib_file` | `refusal` | warning | فایل کالیبراسیون نازل خوانا یا نوشتنی نیست |
| `calib_content` | `refusal` | notice | محتوای کالیبراسیون پذیرفته نشد |
| `removed_endpoint` | `refusal` | notice | این فرمان حذف شده است |
| `busy` | `refusal` | notice | دستگاه مشغول Home است |
| `feeders_halted` | `refusal` | warning | فیدرها پس از توقف، تا ARM دوباره قفل‌اند |
| `board_reports_unbound` | `refusal` | warning | پورت 6666 در دست برنامهٔ دیگری است؛ گزارش بردها شنیده نمی‌شود |
| `head_rebooted` | `refusal` | warning | برد هد دوباره راه افتاده؛ تا ریست هد، حرکت آن رد می‌شود |
| `gantry_board_restarted` | `refusal` | warning | برد گانتری دوباره راه افتاده؛ تا راه‌اندازی برد، فیدر، پمپ، نوار، کلمپ و ریل رد می‌شوند |
| `cross_origin` | `request.forbidden` | warning | درخواست از صفحهٔ دیگری آمده بود |
| `cycle_data` | `refusal` | notice | داده‌های چرخهٔ تولید (فیدر، ته‌نشانی، تخته، نوک، بسته) نامعتبر یا خوانده‌نشدنی است |
| `run_plan` | `refusal` | notice | بررسی برنامهٔ اجرا انجام نشد (برنامه خوانده نشد، سرور بررسی را نداشت، بررسی با خطا تمام شد، یا STOP آن را قطع کرد) |
| `run_busy` | `refusal` | notice | درخواست رد شد: یک اجرا ماشین را در دست دارد (اول مکث یا STOP) |
| `run_refused` | `refusal` | notice | اجرا شروع یا ادامه نیافت، یا مکث و پایان آن پذیرفته نشد (برنامه، آمادگی دستگاه یا وضعیت اجرا) |
| `head_backend_refused` | `refusal` | warning | پشتیبان هد فرمان را رد کرد: چیزی به هد فرستاده نشد |
| `nozzle_not_on_plc` | `refusal` | warning | نازل روی PLC هد نیست (PLC هد نازل ۱ تا ۸ را دارد): چیزی فرستاده نشد |
| `nozzle_r8_parked` | `refusal` | warning | نازل ۵ یا ۷ تا روشن شدن آزمون T15-14 (قاعدهٔ R8) روی PLC هد پارک است و حرکت نمی‌کند: چیزی فرستاده نشد |
| `gantry_token` | `refusal` | warning | توکن گانتری داده نشد: حرکت گانتری تا وقتی همهٔ Z بالا و بی‌حرکت نیستند انجام نمی‌شود: چیزی فرستاده نشد |
| `gantry_board_zmc_owns_axes` | `refusal` | warning | مقداردهی برد گانتری رد شد: ZMC وصل است و X و Y را در دست دارد؛ چیزی فرستاده نشد |
| `head_plc_refused` | `refusal` | warning | PLC هد فرمان هد را رد کرد: چیزی فرستاده نشد |
| `refusal_other` | `refusal` | notice | علت دسته‌بندی‌نشده |

`head_plc_refused` is added by the combined review fixes of the group "server" (`CLASSIFIER_VERSION` 25, `docs/SAFETY-RESIDUALS.md`, 2026-11-05, report item r1-56): the head PLC backend's own refusals ("The head PLC is not ready for head motion", the Z-down gate's "Z down refused (nozzle N)", "Head PLC refused the Z move" and the R move, "Head PLC scale not set", the motion-window texts and the unknown-height text), which read `refusal_other` at notice before, where the vendor equivalents are warnings. **Its Persian title is new and is pending the owner's native review.** The same bump moves the Reset route's "the head PLC was not armed" and "already reports ARMED" refusals from `board_reports_unbound` to `arm_not_taken` (report item g1-41), and the single-valve text of the vacuum route ("Head PLC command not sent for the vacuum valve of nozzle N") joins `head_link`. None of this is a safety function.

Combined review fixes, group "server" (`docs/SAFETY-RESIDUALS.md`, 2026-11-05), journal rows, in addition to `head_plc_refused` above:

- **`head.plc_link` and `head.plc_fault` have a writer (item g1-33).** `Write-JournalHeadPlcLinkRows` runs in the tick (`Update-HeadPlcLink`), armed or not, and under `plc-sim` and `plc-bench` only. `head.plc_link` gets one row when the link state (the sidecar's `LINK` line) differs from the state the last row stood for (`data.event` is `link_up` or `link_down`, with `state`, `was`, `why`, `contract_mismatch`, `armed`, `head_backend`), and one for each `RESTART` line the link read (`data.event` is `restart`, with its `fields`). The server starts with the link down, so a link that is down at the start writes no row. `head.plc_fault` gets one row when the ST names a fault (`FAULT` not zero) or a watchdog trip (state `WDOG_TRIPPED` or cause `WATCHDOG`) that the last row did not (`data.event` is `fault`), and one when `BOOT_COUNT` is not the one the last ST showed (`data.event` is `boot_count_changed`, with `boot_was` and `boot`). The state `STOP_LATCHED` alone is not a fault: a stop this server took latches the PLC by design. A row of a kind is written at most once a second; a change inside that second is held and written at the first pass after it, as the net change, so a flapping link does not fill the journal. `data.armed` says whether the machine was armed; the Persian title of `head.plc_fault` says "in ARM state" and a row written disarmed has `armed` false, so the wording is the owner's to review and is not changed here. Both kinds are registered `warning`; neither is a stop and neither is a safety function. A test (`scripts/test_server_review.ps1`, section 8) fails if a registered `head.plc_*` kind has no writer.
- **`head.reset` under a PLC backend (item g1-37).** The row now carries `data.head_backend` (the backend the server latched at start) and `data.homed_basis`: `sensor` under `vendor-udp`, where a nozzle in `data.homed` reported home on its own sensor, and `count_zero` under `plc-sim` and `plc-bench`, where a nozzle in `data.homed` has a valid count of zero on the head PLC (the host's belief, from an operator's declaration plus `SET_COUNT 0` or from the PLC's count), and no sensor has seen it (residual 10 of `docs/SAFETY-RESIDUALS.md`: the effect of `106r` on a Z lift is unproven). The key `homed` keeps its name so that existing readers still read it. The homing result the Reset route answers with says the same in words (item r1-20), and `homing.done` carries `nozzle_basis` (`sensor` or `declared_or_counted`).
- **Two `via` vocabularies, now joined by `route` (item g1-37).** `head.reset` has `data.via` = `homing` (the Reset homing cycle) or `api/head/z-home`; `head.reset_declared` has `data.via` = `reset` (the Reset homing cycle) or `z-home` (`/api/head/z-home`), the source the head PLC init was called with. They are not unified, because `via` of the second row is built in `headplc.ps1` and a reader may already filter on it. `head.reset_declared` carries a `data.route` in `head.reset`'s words (`homing`, `api/head/z-home`; empty for a source it does not know) so that one query joins the two rows.

The four causes above `refusal_other` are head-backend step S12's (`CLASSIFIER_VERSION` 22, `docs/SAFETY-RESIDUALS.md`, step S12). Their Persian texts are pending the owner's native review. `nozzle_not_on_plc` and `nozzle_r8_parked` match the head PLC's refusals for a nozzle that is not on the PLC or is parked (decision 17, option A); [Edit, combined review fixes, group page, 2026-11-05 (item r1-58): the Persian title of `nozzle_r8_parked` no longer says "awaiting decision 17", which is decided; it says parked until test T15-14 (rule R8), in the words of the page's `REFUSAL_CODE_FA`, pending the owner's native review. A cause title is upserted at every start, so `CLASSIFIER_VERSION` is not bumped for it.] `gantry_token` matches the gantry token refusal of section 5.1; `gantry_board_zmc_owns_axes` matches the gantry board's init refusal while the ZMC owns X and Y (section 5.1, step S10b). None of them is a safety function, and each reports a refusal that sent nothing. Step S12 also gives the S11 arm text and the STOP-during-raise text their rules, which had none (the rows of `arm_not_taken` and `stop_pending` are unchanged in meaning).

The cycle data (production-cycle plan step 15, `CLASSIFIER_VERSION` 12). Every refusal of a cycle route begins
`Cycle data refused: ` and ends `. Nothing was written.`, and `REFUSAL_RULES` takes that prefix first, so no other rule can
take it: the cause is `cycle_data`. The route's own code is in `docs/CYCLE-DATA.md`. A refusal that a motion gate makes (the
arm, the datum, the ZMC, the soft limits, a move's own refusal) keeps the text and the cause of that gate, because the route
passes it through unchanged.

The run-plan check (production-cycle plan step 17, `CLASSIFIER_VERSION` 15). `POST /api/run/check` refuses in four ways and each text
begins `Run plan `: `Run plan refused: <why>. Nothing was checked.` (`run_plan_body`: no body, too large, not JSON, or not an object),
`Run plan check unavailable: cycle.ps1 is not loaded ...` (`run_plan_unavailable`), `Run plan check failed: <the exception>. Nothing was
started.` (`run_plan_failed`) and `Run plan check stopped: a STOP was carried out while the plan was being checked ...`
(`run_plan_stopped`). `REFUSAL_RULES` takes `^Run plan (refused|check (unavailable|failed|stopped)):` second, right after `cycle_data` and
ahead of every rule that matches a word anywhere in a text, so the exception's own words in a failed check (which can be any words at all)
cannot give it another cause: the cause is `run_plan`. Until the rule existed these four texts fell to `refusal_other`, which the store's own
check (`scripts/test_journal_store.py`, which reads every `Send-Refusal` literal of the server) forbids. A plan that FAILS the check is not
a refusal: it is an answer (HTTP 200, `ok: false`) and writes no refusal row. The route's own code is in `docs/CYCLE.md`.

The cycle executor's events (production-cycle plan step 18, `CLASSIFIER_VERSION` 16; step 21 adds one kind and makes it 18, below). `cycle.ps1` writes five kinds of its own, all in
the category `run` and all `info`: `run.start` (when `Start-Run` has written `run-plan.json` and `run-state.json`), `run.paused` (at a
placement boundary), `run.resumed` (`Resume-Run`), `cycle.place` (once per placement, at its `record` op; in a production run at its `vacuum_off` op)
and `run.end` (step 21 adds a sixth, `cycle.reject`, below). They are the
same kinds the page's runner posts, written by the server instead; the `run_uid` is the plan's. No event is written per tick and none
per op.
- `run.end` says `completed`, `cancelled`, `stopped` or `interrupted`. The store's `run` table holds only the first two
  (`end_state` CHECK), so a `stopped` or an `interrupted` end is an event and projects no row: a stopped run stays open in the run
  table until it is abandoned, and the abandon is a `run.end` with `cancelled`. `RUN_END_EVENT_STATES` lists the four; a fifth
  state, or a `run.end` with no `run_uid`, is a bad line. `run.resumed`, `cycle.place` and `cycle.reject` need `data.run_uid` as well.
- `cycle.place` means the placement's commands were SENT. The vendor boards acknowledge nothing, so it says nothing of what the
  machine did, and in air mode no part is picked and no feeder is stroked: `data.picked` is false. In `pick_to_reject` (step 20) the
  feeder was stroked, the vacuum opened and the part carried to the reject station and let go: `data.picked` is true and
  `data.outcome` is `test_reject`, and that still says only that those commands were sent - no sensor reads a part. Its title says so.
  A count of `cycle.place` events is a count of placements the executor issued, not of parts on a board or in the bin.
- Step 20 adds no kind and no cause (`CLASSIFIER_VERSION` stays 17). `run.end` carries two more data fields: `held`, the nozzle numbers a
  pick-mode run still believes hold a part (a STOP closes no vacuum, so a stopped pick run can end with a non-empty list; the text of the
  event names them too), and `lamp_off`, `sent`, `refused` or `skipped_stop` for a pick-mode run that completed (it switches the lower camera lamp off,
  `10190k` to the gantry board, unless a STOP has been accepted and not yet carried out: then nothing is sent, `skipped_stop`) and empty for every other run.
- Step 21 (production and the stop recovery, `CLASSIFIER_VERSION` 18) adds ONE kind and no cause. The version moved from 17 to 18 because the registry grew (one kind, and new titles for
  `run.resumed` and `cycle.place`), as it did at step 18: a database stored under 17 is re-classified at its next start, and no stored row changes cause. `cycle.reject` is a part a recovery
  carried to the reject station (or settled another way: a head reset let it go, its vacuum was closed by hand, the operator took it off and pressed
  `نازل‌ها خالی‌اند`); its `data.outcome` says `rejected`, `lost` or `removed` and `data.how` says which way. `cycle.place` in a
  production run is written at the `vacuum_off` op (`outcome` `placed_unchecked`; the part check is off until plan step 22), `run.resumed` also
  says a recovery (`data.recovered`, `data.from`, `data.carry`, `data.turned`), and a `run.start` carries `data.kind`: `production` for a
  production run, else `route_test` (an air or `pick_to_reject` run never adds to the production counter). The server writes a production run's
  production record itself, at its end, through the same writer as `/api/production/record` (kind `production`, with `part_check`, `unchecked`,
  `rejected`, `lost`, `removed` and `uncertain`; `clean` is false for a run that was resumed); an air or `pick_to_reject` run writes a `route_test`
  record. The page posts nothing for a run the server ran. A placement counted placed UNVERIFIED (a head reset let its part go at the place point, or
  its vacuum-off was in flight when the server died) also writes a `cycle.place`, with `outcome` `placed_unverified`, so the count of a run's
  `cycle.place` events equals its `done`; the part counts `rejected`, `lost` and `removed` are `cycle.reject` events and are not placements.
- No cause is new. A stop the executor takes is `Invoke-Stop` with the cause `cycle_fault` and a reason that begins
  `Cycle fault <code>: `, the code being the run's `why` (`zmc_move_refused`, `gantry_off_target`, `head_rebooted`, `step_exception`
  and the rest of `docs/CYCLE.md`); the existing `cycle_fault` row and its rule `^Cycle fault` classify it. A STOP that is not the
  executor's (the button, the second door, a lost ZMC) keeps its own cause, and the run's `why.code` is then that cause. The version
  moved from 15 to 16 because the registry grew (two kinds, one validator rule), so a database stored under 15 is re-classified at
  its next start; no stored row changes cause.

The busy allowlist and the run routes (production-cycle plan step 19, `CLASSIFIER_VERSION` 17). Two refusal causes are new, and both are
notices: nothing was started, moved or sent.

- `run_busy`: while a run is RUNNING or PAUSING, the server answers every `/api` request that is not on the allowlist with
  `Busy: a run is in progress - pause or stop it first` (code `run_busy`) before the route runs. That text begins `Busy:` like the
  homing watch's `Busy: the gantry is homing. Only STOP is served until it finishes.`, which keeps the cause `busy`, so the `run_busy` rule
  (`^Busy: a run is in progress`) stands BEFORE the `busy` rule in `REFUSAL_RULES`. While the run is paused the allowlist lets everything
  through again and no such row is written.
- `run_refused`: `POST /api/run/start`, `/pause`, `/resume` and `/abandon` refuse with `Run refused: <why>` (the executor's own text, which can
  hold any words at all: the rule `^Run refused:` is anchored, and stands before every rule that matches a word anywhere in a text). The
  route's own code (`run_check_failed`, `run_mode_unavailable`, `run_active`, `run_not_active`, `run_not_resumable`, `not_armed`, ...) is
  in `docs/CYCLE.md`. A start refused for its BODY (`Run plan refused: ...`) keeps `run_plan`.
- No safe-state cause is new. A console that is not heard for 10 s PAUSES the run (`run.paused`, `data.reason` `console_lost`, and the run's
  `why.code` `console_lost` until it is resumed); it is not a stop and writes no `safe_state` row. The existing safe-state cause
  `console_lost` stays reserved, as before, for a stop. A STOP during a run is the stop core's, with the cause of whoever asked
  (`software_stop`, `sentinel_stop` for the second door, `operator_disarm` for a disarm, which is also what the launcher's window-close
  does), and the run's `why.code` is that cause.
- The version moved from 16 to 17 because two rules and two causes were added, so a database stored under 16 is re-classified at its next
  start: a stored `Busy: a run is in progress ...` row, which version 16 read as `busy`, becomes `run_busy`.
- Not journalled: the executor's refusals to start (`Start-Run` answers them to its caller and writes nothing), the ops, the
  waits, the faults' texts beyond the stop's own `safe_state` row, and anything per tick.
- Two kinds that already existed are written by the executor's files: `config.file_unreadable` when `run-state.json` is there at the
  server's start and cannot be read (`data.file`, `data.load`, and from step 18 `data.copy`, the name of the copy of its bytes kept
  beside it, `run-state.json.unreadable-<first 12 hex digits of the sha256>`; the run of unknown identity that is loaded in its place
  writes no `run.end`, because the store refuses one without a `run_uid`), and `state.write_failed` when a checkpoint cannot be
  written (at most one a minute; it never stops a run).
⚠ A record, not a safety function. The executor's events stop nothing and detect nothing in time. The standing residuals are unchanged: the
E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive
enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and the effect of 106r on a Z lift
is unproven.

The feeder refusals (production-cycle plan step 3, `CLASSIFIER_VERSION` 3). A feeder outside
1..80 or an interval outside 10..500 ms is `request_invalid`. `feeders_halted` is a stroke asked
for after a stop and before the next arm: every stop halts the feeders and only arming releases
them. It is a warning because the arm check comes first, so it is seen only while the machine is
still armed after a stop, which means that stop did not finish disarming.

The gantry board's own commands (production-cycle plan step 4, `CLASSIFIER_VERSION` 4).
`gantry_not_delivered` is a feeder stroke, the pump, the conveyor, the clamp, the rail width or
the board's parameter push refused because this PC has no live port on the board's network, or
because a frame could not be sent; the answer carries the same name as its `code`. Its text says
what did leave, if anything. A stroke whose first frame could not be sent is no longer queued, so
it counts one `send_errors` and no `strokes_cmd`. The boards acknowledge nothing: a command not
refused is one that left this PC, never one the board is known to have received.

The stop core (production-cycle plan step 5, `CLASSIFIER_VERSION` 5). Every stop the server
takes now goes through one function, `Invoke-Stop`: the STOP button and the homing watch's STOP
and disarm (`Invoke-SoftwareStop`) and every `Enter-SafeState` caller, which now names its cause.
`safe_state` carries it as `data.cause`, and the store **prefers `data.cause`** to its own
reading of the reason whenever it is a `safe_state` cause other than `other`; an absent, unknown
or `other` cause (`Enter-SafeState`'s default) leaves the reason to `SAFE_STATE_RULES`, so rows
stored before this step keep the cause they had. 203 follows the cause, so it is attached to a
`following_error` named in `data.cause` exactly as to one read from the reason. `zmc_lost`,
`zmc_not_answering` and `zmc_restarted` are the three ZMC losses, below. `cycle_fault`,
`board_restarted`, `console_lost` and `server_error` are named for the later steps' callers (a vendor
board seen restarting, the operator's page gone quiet, an exception mid-run); the server passes none of
them yet. `sentinel_stop` is passed since step 10, by the second stop door's carry-out of a STOP taken on
Port+1 (`data.via` = `sentinel` on `stop.software`). None of the eight
carries a fault code, and 102 is still never attached.

`safe_state` also carries `data.frames`: what the stop sent, in the order sent, each as
`{f, ms, ok}`, the frame and its board or the ZMC command, when its call returned in ms from the
start of the stop, and whether a board frame left this PC (`null` for a ZMC command). The Y2
relink's four commands are the exception to "when its call returned": they are listed together
once the relink has finished, so they share its ms. A board frame whose first send failed is
sent once more, through a new socket, and listed once (`ok` true when either try left). The
board frames come first: `01<n>k` for each queued feeder, `106r` to the head board, the closing
frame of any blow pair the server left open, then `101n`, `102n` and `106r` to the gantry board;
then, only while the ZMC is connected, `RAPIDSTOP(2)`, `WDOG=0` and the Y2 relink.
`relink_skipped` is true when `WDOG=0` took 500 ms or more, a ZMC that does not answer, and the
relink was left to the next pass of `Sync-Hardware-State`. `stop.software`'s `frames_sent` is the
same list's frames that left this PC, and `frames_not_sent`, when there is one, the board frames
this PC could not send. The homing watch no longer sends a `RAPIDSTOP(2)` of its own ahead of
the stop. ⚠ None of these frames is acknowledged, and `106r`, which now goes out on every safe
state, has an unproven effect: what a stop is known to reach is still the ZMC (while it answers)
and the feeder queue, and no software stop is known to reach the head board's Z lifts.

A homing search's own failure is the one stop whose frames start before its `safe_state` call. A
sensor the search can no longer read, a fast approach that runs out with the other axis still
moving, or a search, creep or settle that runs out of time sends the board frames and
`RAPIDSTOP(2)` at once, in the same order (`Stop-HomingSearch`), where it used to send
`RAPIDSTOP(2)` alone and the board frames waited for the homing route's `Enter-SafeState`: one
ZMC call later after a timeout, about 16 s later when the ZMC had stopped answering. The
`homing_failed` `safe_state` that follows in the same request continues that record, so its
`data.frames` list those frames first, with `ms` counted from the failure, and then the whole
stop again (the board frames a second time, then the ZMC's sequence).

Two defaults of this step, each **a default the owner may change**, not his decision:

- **The order: the vendor boards first, then the ZMC.** `$stopOrder = 'boards_first'` in
  `webui-server.ps1`, one constant; `'zmc_first'` sends `RAPIDSTOP(2)` before the board frames.
  Boards first costs `RAPIDSTOP(2)` the board frames' time, about 2 ms simulated, plus any wait
  for the feeder worker's queue lock (not yet measured in Windows PowerShell 5.1 x86); ZMC first
  can hold the board frames for one ZMC timeout (1000 ms).
- **A lost ZMC stops the machine.** `gantry.zmc_lost_stops` in `machine-state.json`, default
  true. The three ZMC bypasses in `Sync-Hardware-State` (the connection lost, the ZMC not
  answering and its program running again) enter the safe state while the machine is armed or the
  gantry enabled. The program-restart check runs while the datum is set, or while the machine is armed
  with the flag true (2026-10-20): with the Y2 ratio verified, arm stops the controller's program first
  (`STOPTASK 0`), so a program running while armed started after the arm. Since 2026-10-20 that includes a machine armed with the gantry off: arming
  without a ZMC is allowed, and the next sync disarms it (the owner's decision of 2026-10-19,
  13:51, time zone not recorded). The cause is `zmc_lost`,
  `zmc_not_answering` or `zmc_restarted`, and the `safe_state` comes before their `zmc.*` row:
  the feeders go to rest and halt, both vendor boards get their stop frames, the machine is
  disarmed, and a ZMC that is still marked connected (`zmc_not_answering`, `zmc_restarted`) is
  sent `RAPIDSTOP(2)` and `WDOG=0` after them. The `zmc.*` row follows with `data.safe_state`
  true and stays a warning, so the stop is counted once, in its `safe_state`. A JSON `false`
  keeps the behaviour before this step, `safe_state` false: only the server's own flags are
  cleared, `armed` is left as it was, and nothing is sent. ⚠ A lost ZMC is never reached by its
  stop, and one that has stopped answering may never receive it: a move it was running goes on
  until it ends or until the E-stop, which needs a person.

Since production-cycle plan step 5 these entries elsewhere in this file read with an addition,
kept here so that their own text stays as it was:

- *What the server records*, the hooks table, `safe_state`: written at the end of `Invoke-Stop`,
  which `Enter-SafeState` calls, and its `data` also carries `cause`, `frames` and
  `relink_skipped` (above).
- The same table, `stop.software`: `data.frames_not_sent` when a board frame could not be sent.
- The same table, `zmc.connection_lost`, `zmc.not_answering`, `zmc.program_restarted`:
  `data.safe_state`, true when the server entered the safe state first, and the message then
  says so.
- *What is recorded*, the `zmc.*` bullet of the store's adjustments, and *What the server
  records*, "The three ZMC bypasses are recorded, not fixed": "sends nothing" and "`armed` left
  as it was" are the behaviour with `gantry.zmc_lost_stops` false. By default each bypass first
  enters the safe state, under the conditions above, and that `safe_state` row is the stop.
- *What the server records*, the `frames_sent` bullet: the order is the stop core's, the board
  frames first and then the ZMC's, and the homing watch's own `RAPIDSTOP(2)` is gone.

The vendor boards' reports (production-cycle plan step 8, `CLASSIFIER_VERSION` 6; 7 after review 2; 8 after review 3). The server
listens on UDP 6666 from start-up, in a runspace of its own, and takes in what the boards report
at every pass of its main loop. Two kinds and one cause come with it.

- `board.report` is one report a vendor board sent, attributed by the datagram's source address
  (`$HeadIp`, `$GantryIp`), with its decoded kind in `data.kind`: `link_up` (`ok` from the gantry,
  `OK` from the head), `reset_done` (`P` or `p` from the head), `z_home` (`z1` … `z12`), `z_pos`
  (`z,<pulses>,s`), `limit`, `motion_end` (`B`), `feeder_marker`, `outputs_request` (`bc`) and
  `word` for anything else. At most one per sender and kind every 10 s; the ones between are
  counted in the next one's `data.suppressed`. The gantry's position stream and both boards'
  heartbeats (`t`) are never recorded: they are counted in `/api/status`. The same kind also
  records the listener itself, `data.board` = `listener`: `listener_unbound` when UDP 6666 cannot
  be bound (the reason in `data.bind_error`) and `listener_bound` when it is bound again, at most
  one a second; and `data.board` = `foreign`, kind `foreign`, when a sender that is neither board
  sent to the port (`data.n`, `data.ip`, `data.text`), at most one every 10 s. A listener change that
  meets that one-second gate is not dropped: it is kept and written at a later pass once the gate
  opens, with the state the listener is in then, and the postponement is not counted in
  `data.suppressed`; `data.bind_tries` (the listener's bind attempts so far) shows a port that flaps
  faster than one row a second.
- `board.motion_token` is a `KK` (a board asking for a placement cycle) or a `by` (asking for the
  rails to widen), from either board: a `warning`, at most one per board and token every 10 s,
  with `data.acted_on` = false. **The server never acts on either**, nor on `bc` (recorded as a
  `board.report`, kind `outputs_request`). The record is there so that a board asking for motion
  is seen, not so that anything follows from it.
- `board_reports_unbound` is the refusal of a head reset, `/api/head/z-home` and Reset while
  UDP 6666 is not heard on this PC: not bound (the vendor's own software, or another program, holds
  it), or bound by a listener that has stopped reading it. The head reset refuses before its first
  frame and Reset before the arm and before the datum is cleared, so nothing moves. The answer's
  `code` is `board_reports_unbound` for Reset, `head_reset_unbound` for `/api/head/z-home` (the page
  names that button), and `board_reports_unbound_armed` when Reset armed the machine in the same
  request and only then found the port lost (`Reset armed the machine, then stopped before anything
  moved …`: the drives are on, and the text says so); all three are this one cause. Its rule comes
  before `nozzle_down`'s, whose `Reset stopped before …` texts are about a nozzle left down, and its
  `Reset armed the machine, then stopped` is not `arm_not_taken`'s `Reset armed the machine but …`.
- A head reset whose `101w` did not leave this PC is not ok, and its result says so, with the code
  `head_reset_not_sent` (`Head reset NOT done. The reset command 101w did not leave this PC …`). That text is
  recorded under `head_link`, the cause a command the head board did not receive already has
  (`CLASSIFIER_VERSION` 8, production-cycle plan step 8, reviews 2 and 3). A Z move whose frame did not leave
  is still answered as sent, and its height is still recorded; that is open for hamed (`docs/SAFETY-RESIDUALS.md`, step 8,
  review 3). A `101w` that did leave is logged in the Z log (`docs/udp-protocol.md` §10.40),
  not here.

⚠ A report is what a board **said**, never proof that anything moved: the vendor boards acknowledge
nothing, a datagram can be lost on the wire unseen, and the attribution is by source address
only. The record is a RECORD, not a safety function, and changes none of the machine's protection:
a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the
vendor boards acknowledge nothing; and the effect of `106r` on a Z lift is unproven, so no
software stop is known to reach the head board's Z lifts or rotations.

Since step 8 these entries elsewhere in this file read with an addition, kept here so that their
own text stays as it was:

- *What the server records*, the hooks table, `head.reset`: `data` also carries `reset_done` (true
  when the head reported `P` or `p` before the reset's timeout), `reset_token` (which of the two
  ended it, `""` when neither came), `heard` (every report from the head's address the reset read,
  in the order read, 64 kept), `heard_extra` (how many more), `since_seq` (the listener's datagram
  number the reset started after) and `code` (`board_reports_unbound` when the head reset refused
  because UDP 6666 was not heard, `head_reset_not_sent` when its `101w` did not leave this PC, else empty).
  `ok` is false also when the reset's `101w` was not handed to the network; the row's message then begins
  `Head reset NOT done.` (plan step 8, review). Recorded, never acted on: they are
  there so that the first head reset on the machine says which token answers `101w`
  (`docs/udp-protocol.md` §10.39).
- *What the server records*, **Health**: `/api/status` also carries `boards`, the listener's state
  (`bound`, `problem`, `bind_error`, `dropped`, each board's count, age, rate, last word and
  `restarted_at`, the foreign senders, and the motion tokens with `acted_on` = false).
- *What the server records*, **The rate limit**: `board.report` and `board.motion_token` go
  through `Test-JournalRate` too, under the keys `board.report:<board>:<kind>`,
  `board.motion_token:<board>:<token>`, `board.report:foreign` (10 s) and `board.report:listener`
  (1 s), and what they still hold is in `server.stop`'s `suppressed` with the others.

Merge note, 2026-10-21 (the journal track merged into the production-cycle track): one cause for the held report
port. The journal track had given the head reset's refusal for a held UDP 6666 a cause of its own, `head_reports_unheard`
(`CLASSIFIER_VERSION` 6, a rule for that one text), and the production-cycle track had already classified the same condition as
`board_reports_unbound` (above), with a broader rule that also covers Reset, `/api/head/z-home` and the armed variant. One
name is kept, `board_reports_unbound`. `head_reports_unheard` had not shipped on either side, so no stored row carries it; its
row is gone from the cause table, its rule from `REFUSAL_RULES` and its title from `CAUSES`, and its checks in
`scripts/test_journal_store.py` moved to the surviving name with the same inputs and the same expected classification (a refusal
and a warning). `CLASSIFIER_VERSION` is **13**, above both sides' values (6 and 12), so a database stored under either is
re-classified at its next start. What the removed paragraph said still holds for `board_reports_unbound` and is kept here: the
refusal is given before any frame is sent, because the UDP 6666 listener that takes the boards' reports cannot hear them (another
program holds the port); it is a warning, since the operator has to close that program before a reset can run; and it has a
cause of its own rather than `head_link`, because no frame to the head board was refused and `head_link` is the group that holds
those. Before the rule existed this text fell to `refusal_other`, and the store's own check (`scripts/test_journal_store.py`) failed
on it. The name was settled by the merge; the cause's Persian title and its severity are a choice and not a decision the owner has
taken, and a change to either is one row of `CAUSES` and bumps the version again. The `CLASSIFIER_VERSION` figures in the headings
and paragraphs above and below are each step's own, as they were written; 13 is the merged value.

Merge note, 2026-10-21 (the 0201 track merged into the merged app): the held report port had a third name. The 0201 track's
commit "The journal classifies the head reset's refusal when the boards' reports cannot be heard" had added the cause
`head_reports` (a refusal, a warning, with a rule on the text "The head reset cannot hear the boards' reports" and a row in the
cause table above), because at the head of draft PR #19 that text fell to `refusal_other` and the store's own check failed on
it; it did not bump `CLASSIFIER_VERSION` (5 on that track). It is the same condition as `head_reports_unheard` and
`board_reports_unbound`, so the rule above holds: one name is kept, `board_reports_unbound`. `head_reports` is removed from the
cause table (its row is gone), from `CAUSES` and from `REFUSAL_RULES`; `board_reports_unbound`'s rule already matches that text
(`cannot hear the boards' reports`), and `scripts/test_journal_store.py` already holds that exact input expecting that
classification, so no check was dropped; the docs checks of that file, which went from `CAUSES` to this table only, also run from the table to `CAUSES` now, so a row left behind for a removed cause (`head_reports` or `head_reports_unheard`) fails. `head_reports` had not shipped, so no stored row carries it. `CLASSIFIER_VERSION` is
now **14**, above both sides' values (13 and 5), so a database stored under either is re-classified at its next start: the
"**13**" in the note above was the merged value of that merge and is not any more. The 0201 track added no other cause and
no event kind to the journal (its server change is comments only), so nothing else of its journal side is dropped.

Merge note, 2026-10-21 (the stop count). The journal track's header chip «🛑 N توقف امروز» and the maintenance view's `machine|stops`
sum `v_stop`, as they were written when one press was one stop. The production-cycle track's second stop door (its plan step 10)
records a STOP it carries out as a `safe_state` with cause `sentinel_stop`, and the `/api/stop` the page sends beside it as
another with cause `software_stop`, and the journal merges neither (*Where the production-cycle plan was silent (step 10)*). So
with both tracks in one tree, a STOP the page sends while the door is listening counts as two stops, in the chip and in
`machine|stops`. That was checked on two such rows in the store (`v_stop` 2, `machine|stops` 2), not with a real press. The
statements in this file that one press is one stop hold for the homing watch's rows (`follows_stop`), not for this pair. Merging
the pair needs a rule for which request a door STOP belongs to, and is open for the owner, as the production-cycle track left it;
nothing in the merge changes the count.

A third source of the count exists only with both tracks, and is no press at all: **the launcher's close of the window**. Its
close step now posts a STOP to the second door on every close (before the disarm, whether or not the machine is armed and
whether or not anything ran, as long as the server is up), and the server writes that STOP as a `safe_state` with cause
`sentinel_stop`, severity stop. The disarm that follows it is `operator_disarm`, an info row that `v_stop` and `machine|stops`
leave out, which is why the journal track's own close (the disarm alone) added no stop and an ordinary close of the window now
adds one, to the chip «🛑 N توقف امروز» and to `machine|stops`. Whether a close with nothing armed should be left out of the count
is the owner's to decide; the merge does not change the count, and the store does not tell a close from a press by anything but the
launcher's disarm row that follows it. `scripts/test_journal_store.py` pins all three cases as the state of the record today (the
window close 1, a press with the door listening 2, a disarm alone 0), so that settling this changes those checks and the rule
together.

Merge note, 2026-10-21 (the settings view's files). The settings view of the records hub (journal step 10) offers `machine-state.json`
and `job.json` and no others (`JOURNAL_CONFIG_FILES` in the page; a test pins the two-file list), while the service watches six
files, among them the production-cycle track's `feeders.json` and `cycle.json` (its step 15). Their changes are therefore journalled
(`config.changed`, and `feeder.taught` for a teach) and archived, and cannot be picked in the settings view's history. That is what the
merge produced, not a decision: adding the two files to the selector is a change to the page and to that test, left for the owner.

## Where the data lives

The data root is `<code folder>\data\` unless `SMT_DATA_ROOT` names another folder (see
*Decisions and defaults*). `journal_client.data_root()` resolves it. From step 8 the launcher
resolves it the same way (`Get-DataRoot`), makes it a full path once (a relative
`SMT_DATA_ROOT` is taken from the code folder, which is the folder the server and the service are
started in; a drive-relative `D:` or `D:data` is resolved there and then, rather than three ways
by three processes) and hands the result to both, the server as `-DataRoot` and the journal
service as `--data-root`, so the three write and read one folder whatever the service's or the
server's own default would have been. A `SMT_DATA_ROOT` that is not a usable path falls back to
`<code folder>\data`, and `launcher.start` says why in `data_root_problem`.

| path | what | deleted? |
|---|---|---|
| `spool\<src>-<yyyymmddThhmmssZ>-<boot>.jsonl` | one append-only file per producer process start | never, in v1 |
| `smt.db`, `smt.db-wal`, `smt.db-shm` | the database, in WAL mode | never by the journal |
| `backup\smt-YYYYMMDD-HHMMSS.db` and `.sha256` | a verified database backup; the name is UTC | by retention: the newest of each of the 14 most recent days and of the 12 most recent months are kept |
| `backup\config-YYYYMMDD.zip` and `.sha256` | the configuration files, with a `MANIFEST` of their sha256s | by retention: the 30 most recent days, and the newest of every month |
| `backup\smt-premigration-v<from>-to-v<to>-<utc>.db` and `.sha256` | the verified copy taken before a migration | kept |
| `backup\*.part` | a copy being written; one left by a crash | after an hour, by the next backup |
| `smt.db.corrupt-<utc>`, with `-wal`, `-shm` | a damaged database and its side files, moved aside by recovery | never by the journal |
| `smt.db.before-rebuild-<utc>`, with `-wal`, `-shm` | the database a `--rebuild` replaced | never by the journal |
| `journal.lock` | held by the one process that writes `smt.db` | never; the lock, not the file, is what counts |
| `<code folder>\production-log.jsonl` | the server's own run log, read in place (source `code:production-log.jsonl`) | never by the journal |
| `<code folder>\logs\old\<base>-<yyyyMMdd-HHmmss>.log` (`-1`, `-2` ... when taken) | a previous session's `server`, `camera` or `journal` log (or its `.err`), moved aside by the launcher before the next start; the time is the log's last write, UTC (step 8) | by the launcher: the 30 newest of each base are kept |

The journal service takes a backup when the newest verified one is older than 20 hours, and
`/api/backup/now` takes one at once. With SMT Studio closed, `python journal_store.py
--backup-now` takes one by hand.

## The spool format (v1)

One JSON object per line, UTF-8 without a BOM, LF. A line is durable once it is flushed and
fsynced, and that, not a row in the database, is what "recorded" means.

```
{"v":1,"src":"ps","boot":"<32 hex>","seq":12,"t":"2026-10-19T00:07:31.123Z","t_ms":1760832451123,
 "mono_ms":81234,"off":210,"kind":"refusal","msg":"Machine is DISARMED - arm first","subj":"",
 "route":"/api/jog","req":482,"st":{"armed":false,"en":false,"datum":false,"x":391.38,"y":451.11},"data":{}}
```

- `src` is `ps`, `launcher`, `journal`, `page` or `cam`; `derived` and `prodlog` are the
  store's own and are refused in a spool.
- `boot` is minted once per process. With `seq` it is the line's identity: `UNIQUE (src, boot,
  seq)` makes a line read twice one row.
- `seq` runs from 1, contiguous per (src, boot), and is assigned by the writer at write time. A
  line that failed to write still used its number, so the loss shows as a gap.
- Page events are relayed by the journal service with `boot` = the page's own uuid for that
  event and `seq` = 0, so a retried POST is the same row. The relayed line carries a `via`
  field naming the relaying process.
- `t_ms` (UTC epoch milliseconds) is the clock of record; `mono_ms` is the writer's monotonic
  clock; `off` is its UTC offset in minutes. A `t_ms` outside 1980..2100, and a `started_ms`,
  `finished_ms` or measurement `t_ms` inside `data` outside it, is a unit error (seconds,
  microseconds, .NET ticks), and its line is a bad line: it is never stored, so it can never
  stop the lines after it. 2100 is also well inside what Windows can format (the year 3000).
- `st` is the server's last-known machine state from memory, never a fresh ZMC query.
- `data` is an object. Validated shapes: `counters` `{delta: {"item|metric": number}}` (a
  count is a whole number >= 0, a metric ending `_s` a duration >= 0 in seconds),
  `measurement` `{uid, kind, outcome}`, `maintenance.action` `{item, metric, action}`,
  `setting.changed` `{key, value}`, `config.file_changed` `{file, sha256, body, changes}`,
  `run.start` / `run.end` `{run_uid}` (and `end_state` on `run.end`). `nozzle:N` must be
  1..12 and `feeder:N` 1..80, wherever a subject or a counter item names one.
- A line is at most 1 MB. A new file is opened per process start, so a crashed writer's torn
  last line is never appended to; a writer that reopens after an error writes `\n` first when
  the file does not end in one.
- The store accepts what PowerShell 5.1 and 7 write: a BOM, `\u003c`-style escapes,
  `\/Date(...)\/` strings inside `data` (kept as text), CRLF, integral numbers written as
  floats.

`python3 journal_store.py --check-spool FILE` validates one file without a database and exits
1 if a line is bad, a kind is unknown or a writer's seq is not contiguous.

## How the store reads the spools

`journal_store.ingest_once(conn, data_root, code_root)` is one pass (the journal service calls
it every 250 ms). For every spool file in name order, then `production-log.jsonl`:

1. Read at most 4 MB after the file's cursor, up to the last LF. A torn tail waits for its
   newline. A single line longer than that is read on to its end; one over 1 MB goes to
   `bad_line` with its first 1 MB.
2. `BEGIN IMMEDIATE`.
3. Each line: parse and validate; `INSERT ... ON CONFLICT (src, boot, seq) DO NOTHING`; only
   when a row was inserted, run its projections (runs, measurements, usage, configuration
   history, settings). A line that fails goes to `bad_line` with its raw bytes and the reason,
   and a `journal.bad_line` event says so. A line read again is silent, but a writer's line
   whose identity is already stored with another time, kind, text or data is a bad line ("the
   stored row stands"), so a writer that reused its numbers is seen; a relayed page line
   (`seq` 0) is compared without its time, which a retried POST may restamp. Nothing is
   skipped silently.
4. Advance the cursor, in the same transaction, and `COMMIT`.

Rows and cursor commit together, so a kill at any instant leaves both or neither; a lost cursor
only re-reads, and the database can be rebuilt from the spools, which are never deleted.

- **Finishing a file.** A spool file is finished when it ends with `spool.close` and has no
  torn tail, or when its writer is taken to be gone. That is decided from what the ingester
  saw, never from the UTC stamp in a file name, which a PC that booted with a wrong clock
  gets wrong: another file of the same producer has been **seen growing** since this one last
  changed, and this one has not changed for 10 s of the ingester's own monotonic clock. Until
  the ingester has seen any file of that producer grow (just after it started, or a rebuild),
  the file times stand in: another file of the producer was written later, and this one has
  not been written for 120 s, longer than the server's 60 s `alive`, so a live server's file is
  never finished that way. Then its torn tail goes to `bad_line`, and a `ps` session whose last
  record was armed gets a `session.ended_armed` event: a hint from the record, not a
  measurement of drive state. A finished file that grows after all is read on, and what its
  finish added is withdrawn in the same transaction: its `session.ended_armed` hints, and its
  torn tail, which is read again from where it starts. The rows end as one read of the whole
  file would leave them.
- **production-log.jsonl.** Each line's identity is its own sha256. When the file shrinks or
  its first bytes change, the cursor goes back to 0 and the identities make the re-read
  harmless. A run is keyed by the page's `run_uid` when the line has one, else by
  `line:<sha256>`. A production line makes a run `completed` with its figures; a later
  `run.end` never changes that.
- **Derived events** (`src = 'derived'`) have identities computed from what they describe, so a
  rebuild finds the same ones: `journal.gap` (a seq that skips), `journal.bad_line`,
  `clock.jump` (wall-clock and monotonic deltas differ by more than 2 s within one process) and
  `session.ended_armed`. A `journal.bad_line` is dated by the line stored before it in file
  order, however the passes fell; with none, by the stamp in its spool file's name, else by the
  time it was read.
- **Usage counters** are commands the server sent (feeder strokes, vacuum opens, Z downs), never
  confirmed actions: the boards acknowledge nothing and no vacuum sensor is read. They are kept
  per hour in `usage_hour`, which is order-independent. `v_usage` gives each item's lifetime
  total and its count since the last `reset` maintenance action, counted from the start of the
  reset's hour (the plan's SQL, kept as written; hours are cut on UTC, so in Tehran at minute
  30): up to an hour of use before the reset is included, so a count does not read 0 right
  after it is reset.
- **Gantry enabled time** runs, within one process, from the first record with `st.en = true`
  to the first with `st.en = false`, or to the last record of a process that ended uncleanly.
  It is summed step by step as the records are read: each step between two records counts the
  smaller of its wall-clock and monotonic deltas that is not negative, nothing when neither
  is, and nothing for a step over a day. A record behind the last one on the monotonic clock
  (a line written out of order) adds nothing, is not a clock jump, and leaves the point the next
  step is measured from where it was. So a clock set forward or back adds no time that was not
  measured, no stretch is counted twice, and the time after a process's last record is never
  counted. It is split
  across hours into `gantry|enabled_s` and is a **lower bound**. It deliberately does not use
  `armed`, which the three ZMC bypass paths leave true when `gantry.zmc_lost_stops` is false.
- **Days.** `local_day` is the Gregorian date at the fixed offset in `meta.tz_offset_min`
  (+210, Tehran; Iran has kept no daylight saving time since 2022). Jalali dates are computed
  for display by `journal_store.g2j()`, which is tested against node's `Intl`
  (`fa-IR-u-ca-persian`), and are never stored.
- **Search.** `event.search` holds the kind, its Persian title, the cause and its title, the
  subject, the message and the first 4000 characters of `data`, normalised by
  `normalize_search()`: Arabic yeh and kaf as Persian, no ZWNJ, Persian and Arabic digits as
  ASCII, lower case. A query is normalised the same way, so `نازل 3` finds `نازل ۳`.

### Opening the database

`journal_store.open_db(path)` requires SQLite 3.38 or newer, checks the file's
`application_id` (`0x534D544A`, "SMTJ") through a read-only connection, and only then opens
for writing a file that is the journal's at a version it knows (a read-write connection would
checkpoint a pending WAL into the file when it closes). It sets WAL, `synchronous=FULL` and foreign keys,
applies the migrations above `user_version` (each in one transaction, recorded in
`schema_migration` with the sha256 of its text), and upserts the catalogue. Before migrating a
database that already holds data it takes a verified backup. It never changes a file it does
not understand:

| situation | result | warning |
|---|---|---|
| SQLite older than 3.38 | refused, no file made | `sqlite_too_old` |
| made by a newer version (`user_version` > 1) | opened read-only; `ingest_once` writes nothing; `smt.db` and `smt.db-wal` left byte for byte | `db_newer` |
| another application's id, or id 0 with tables in it | refused; `smt.db` and `smt.db-wal` left byte for byte | `db_foreign` |
| not a database at all | raises `sqlite3.DatabaseError`: corruption, for `recover()`, never a silent new file | |
| an applied migration whose text has changed since (`schema_migration.sha256`) | opened and written as usual; the migration is not run again | `migration_edited` |

SQLite may still rebuild the `smt.db-shm` index of a file it only read; that file holds no data.
Meanwhile the spools keep every event. The warnings' Persian texts are `journal_store.WARNINGS`;
each says why and what clears it, and none disables a button.

## Reading it back

The query functions only read, so they run on a read-only connection
(`journal_store.read_only_connection(path)`: `mode=ro` and `query_only`). They are what the
journal service's API serves (*The API*). A filter that makes no sense raises `ValueError`,
which the API answers with HTTP 400 `bad_request`. Times are UTC epoch milliseconds, and every row also
carries its Jalali date, its Tehran time and its UTC time.

| function | returns | the plan's endpoint |
|---|---|---|
| `events_page(conn, from_ms, to_ms, cat, kind, severity, subject, q, before_t, before_id, limit)` | events newest first, with `title_fa`, `cause_fa` and `fault_name` joined, and `next` for the page before | `/api/events` |
| `events_summary(conn, day)` | one Tehran day: stops by cause, STOP requests counted apart, the 10 most frequent refusals, counts by category, runs left open, sessions that ended uncleanly, the gaps in the record | `/api/events/summary` |
| `runs(conn, from_ms, to_ms, kind, limit)` | runs newest first, each with `status` `completed`, `cancelled` or `open` | `/api/runs` |
| `production_report(conn, from, to, group, kind)` | see *The production report* | `/api/production/report` |
| `usage(conn)` | each counter's lifetime total and the part since its last reset, counted from the start of the reset's hour (`since_reset_from_ms`, and a Persian note saying so), with Persian labels; the gantry's enabled time in hours | `/api/usage` |
| `measurements(conn, kind, limit, from_ms, to_ms)` | repeat tests, wobble tests and homings, newest first, failed and aborted ones included | `/api/measurements` |
| `config_history(conn, file, path)` | a file's changes newest first, old and new values decoded, and the distinct contents seen | `/api/config/history` |
| `config_version(conn, file, sha256)` | one recorded content of a file, pretty-printed, for restoring by hand | `/api/config/version` |
| `vcal_history(conn, kind)` | every change of `vision-cal\active.json`, with the record it pointed to when the vision-cal index knows it | `/api/vcal/history` |

- **Paging** is keyset on `(t_ms, id)`: pass `next.before_t` and `next.before_id` for the page
  before. Events in the same millisecond are neither skipped nor repeated. `limit` is at most
  500, `from_ms` is inclusive and `to_ms` exclusive.
- `cat`, `kind` and `severity` each take one value or several (a list, or comma-separated
  text). `q` is one phrase, normalised the way `event.search` is.
- The summary's stops are the rows of `v_stop`: every `stop`-severity event except the
  `stop.software` request, whose `safe_state` is the stop itself. The requests are counted
  apart, so one press of STOP is not two stops.

## The production report

`production_report(conn, from, to, group="day" | "shift", kind="production" | "route_test")`
counts runs of one kind, never both mixed, from the day `from` to the day `to` inclusive.

- **Shifts** come from the setting `shifts` (`[{"name": "A", "start": "07:00"}, ...]`, one to
  six shifts, Tehran time), else the default A 07:00, B 15:00, C 23:00. The report says which
  (`shifts_source`), so a fallback is never presented as the owner's choice.
- **A shift belongs to the local day it started.** Shift C of 19 October runs into the morning
  of the 20th, and a run started at 02:00 on the 20th counts in shift C of the 19th. The
  production day therefore starts with the first shift (07:00 by default) in both groupings,
  so a day's total is always the sum of its shifts. A run counts in the shift and the day it
  started in; one never seen starting counts where it ended.
- **Only completed runs are counted** in runs, boards, placements, work time and the average
  per board. Cancelled runs and open runs (no end recorded: still running, or never closed
  because the page or the PC stopped first) are counted apart in every row and listed apart,
  with the shift each belongs to.
- A row is given for each day or shift that has a run; a total row follows.
- Until a pick-and-place cycle exists, every run is a route test, and its "placements" are
  positions the gantry visited, not parts placed. The report carries the plan's Persian note
  saying that every run is a route test until then.

## CSV export

`export_csv(conn, view, filters, raw=False)` returns one view as bytes, oldest row first. The
views are `events`, `runs`, `production`, `usage`, `measurements` and `params` (the
configuration changes), and their filters are the matching query's.

- UTF-8 with a BOM (Excel shows Persian only with one) and CRLF line ends.
- The first line is the Persian not-a-safety-function note quoted above. The `production`,
  `runs` and `usage` exports add their own notes on the lines after it (what a run, a
  placement, a production day and a counter are). `raw=True` leaves every note out, for a
  program to read; the BOM stays.
- Every row has «تاریخ شمسی», «ساعت (تهران)» and «UTC» columns. Production rows give the
  start of their day or shift, and usage rows the time of their last reset.
- Numbers are written raw (`-1.5`, never `'-1.5`). A text cell that starts with `=`, `+`, `-`,
  `@`, TAB or CR gets a leading apostrophe, so Excel never runs it as a formula. Persian text is
  written as stored: no letter or digit is rewritten.
- The `params` export decodes each old and new value, which `param_change` keeps as JSON: a
  number is written as a number (a nozzle offset of `-0.05` stays a number Excel can sort and
  sum), a text as its text, `true`, `false` and `null` as JSON writes them, an object or a list
  as compact JSON, and a path that was not there as an empty cell.
- The `usage` export's column is «از ابتدای ساعتِ آخرین صفر کردن», and its notes say why: the
  count since a reset starts at the beginning of the reset's hour (the plan's `v_usage`; hours
  are cut on UTC, so in Tehran at minute 30), and up to an hour of use before the reset is in
  it.
- A cell longer than Excel keeps (32,767 characters, counted in UTF-16 code units) is cut at 32,000
  units and ends in `…`. A character outside the Basic Multilingual Plane, an emoji for one, counts
  as two units and is never split.
- An export of more than 100,000 rows is refused (`TooManyRows`, a `ValueError`) and a shorter
  range asked for. A file is never cut short.

## Excel (.xlsx) export

`export_xlsx(conn, view, filters)` returns the same view as an Excel workbook, as bytes. Its rows,
filters and row limit are `export_csv`'s, and the service serves it from the same route with
`format=xlsx` (*The API*). It is written with the standard library alone: `write_xlsx` builds a
zip of seven XML parts, so the machine PC needs neither openpyxl nor Office.

- One sheet, named for its view (رویدادها, اجراها, تولید, نگهداری, اندازه‌گیری‌ها or تنظیمات), and
  right to left, as the Persian in it is.
- Row 1 is the not-a-safety-function note, as the CSV's first line is. Each of the view's own notes
  follows it on a row of its own (the production, runs and usage notes), so the workbook says what
  the CSV says. The column headers come next, in bold. The notes and the headers stay in view when
  the sheet is scrolled, since the sheet is frozen below them. For the events view the headers are
  row 2; for the production view, which has three notes, they are row 4.
- Numbers are number cells, written as the CSV writes them (`-1.5`, `451.25`, `7`, `1e-05`). A bool
  is `1` or `0`, as in the CSV. An integer of more than 15 digits, which Excel cannot hold exactly,
  is text and is never rounded; it is not quoted, whatever its sign, because it is a number and not
  a formula, and the CSV writes it raw too. An empty value, and a float that is not finite, is no cell.
- A text cell has the CSV's text, cut at the same 32,000 UTF-16 code units. A text that starts with `=`,
  `+`, `-`, `@`, TAB or CR (an integer beyond 15 digits excepted, as above) is stored as text and
  flagged `quotePrefix`, which is what Excel writes
  when someone types an apostrophe: it shows without the apostrophe, and it is never a formula. No
  part of the workbook has a formula element.
- The service reads the rows under its read gate, and writes the workbook after the read has let go
  of the database (`read_export`, then `xlsx_of`), so a large workbook holds neither the gate nor
  the connection while it is built.
- XML cannot carry some control characters. Each is replaced by U+FFFD; a CR is kept as a character
  reference, so that it survives.
- Each column is as wide as its widest text, up to 60 characters. A sheet name keeps to Excel's
  rules: at most 31 characters, none of `: \ / ? * [ ]`.
- The same rows give the same bytes: every part carries one fixed time.

⚠ Excel itself is not run here (*Not yet run on the machine PC*). The workbook is read back by the
tests, by openpyxl where it is installed, and by LibreOffice (headless), as *Where the plan was
silent (step 11)* records.

## Backups and retention

`backup_now(conn_factory, data_root, code_root, mirror_dir)` takes one backup. It never raises
for a failed stage; it records it and goes on to the stages that can still help:

0. With less than 500 MB free on the data drive, nothing is written: the stage
   `disk_space` fails and the `disk_critical` banner says backups wait for space.
1. `Connection.backup` from a read-only connection to `backup\smt-YYYYMMDD-HHMMSS.db.part`
   (UTC in the name).
2. On the copy, `PRAGMA quick_check` must be `ok`, `application_id` must be `SMTJ` and
   `user_version` must be the source's.
3. The copy is fsynced.
4. Its sha256 goes into `.sha256.part` beside it, in `sha256sum` format.
5. `os.replace` gives the copy its name, and only then the sidecar its own (`.sha256`); the
   folder is fsynced where the OS allows. A rename that fails (on Windows, a file another
   process holds open) therefore never leaves a file beside a sidecar that describes another:
   the old file keeps its old sidecar. The configuration archive and the mirror copies are
   put in place the same way.
6. `config-YYYYMMDD.zip` of `machine-state.json`, `nozzle-calibration.json` and `.bak`,
   `feeders.json` and `.bak`, `cycle.json` and `.bak` (the production-cycle data, step 15),
   `job.json` and `.bak`, `production-log.jsonl`, `production-counters.json`,
   `vision-cal\active.json` and every file in `vision-cal\records\`, with a `MANIFEST` of each
   one's sha256 (`sha256sum -c MANIFEST` checks it). It is read back before it is kept, and is
   made even when steps 1 to 5 failed, since those files are worth keeping on their own. A
   JSON file caught mid-write is read again, and so is a file whose read was refused (on
   Windows a sharing or lock violation while the server rewrites it, or an antivirus scan);
   one still unparseable is kept as read and named in the MANIFEST, as is a file that is absent
   or still unreadable, and the other files are archived all the same. A file still unreadable
   is also a `config` failure, so `backup.failed` names it. Evidence images (up to 2 GiB) are
   excluded: they are not configuration.
7. Both files are copied to the second folder, `backup_mirror_dir`, when one is named, read
   back and checked against their sha256. A named folder that is not there is a failure
   (`mirror_missing`) and is **never created**, because a missing USB stick is not a place to
   make one. No folder named is the `mirror_unset` warning: the backups then live on one disk.
8. `backup.done` when the database copy was verified, and one `backup.failed {stage, error}`
   for each stage that failed, through the journal's own spool. So a verified backup whose
   mirror failed writes both.

**Retention** runs after every backup, in `backup\` and, once the copies are there, in the
mirror. A file it cannot remove (on Windows, one another process holds open) is passed over,
the rest are still pruned, and the failure is reported as stage `retention`, never as a
missing mirror. It keeps the newest
database backup of each of the 14 most recent days that have one and of each of the 12 most
recent months, and the configuration archives of the 30 most recent days plus the newest of
every month. It counts days that **have** a backup, so a machine left off for a month still
keeps its last 14. The backup just taken, pre-migration backups and any other file are never
removed; a `.part` left by a crash, of a backup or of its sidecar, goes after an hour. Spool
files are never deleted in v1.

The journal service takes a backup on its own schedule (*The journal service*) and on
`/api/backup/now`. With SMT Studio closed, `python journal_store.py --backup-now` takes one by
hand.

## Corruption and recovery

`recover(data_root)` replaces a damaged `smt.db`, for a failed `quick_check`, `SQLITE_CORRUPT`
or `NOTADB`. The caller has stopped ingesting and closed every connection; the spools keep
growing meanwhile.

1. `smt.db` and its `-wal`, `-shm` and `-journal` are renamed to `smt.db.corrupt-<utc>` with
   the same endings, and kept. The side files go first, so a stale WAL can never be applied to
   the restored file.
2. The newest backup (daily or pre-migration) whose sha256 still matches its sidecar and that
   passes `quick_check` is copied in. One that no longer matches, fails its check, is not the
   journal's or was made by a newer version is passed over, and the report says why.
3. The spools and `production-log.jsonl` are replayed from the restored backup's own cursors,
   which is exact: the rows come back identical, table by table.
4. `db.recovered` goes into the journal's spool, naming the backup, the kept files and the
   number of events replayed. It reaches the database at the next ingest pass. The Persian
   banner `db_recovered` names the backup's date and the kept file.

With no usable backup, a new database is built from every spool file and `production-log.jsonl`,
and the banner is `db_rebuilt`. The rows are the same as before, though they may be numbered in
another order. The vision-cal index (`vcal_record`) belongs to the journal service, which reads
every record in `vision-cal\records\` again after a recovery.

Recovery is exact only while the spool files are kept, and v1 never deletes them.

## The journal service: `journal_service.py`

The one process that writes `smt.db` while SMT Studio runs, and the API the page reads from and
posts to. Standard library only. It never imports `vision_core` (cv2, numpy), never talks to the
machine, the ZMC or the vendor boards, and cannot block or slow the PowerShell server, which is
a separate process that only appends its own spool files. It is a record like the rest of the
journal: it stops nothing, prevents nothing and detects nothing in time, and every residual in
*A record, not a safety function* stands.

From step 8 the launcher starts it, before the camera service and the server: hidden, under
`pythonw.exe`, with `--data-root` and `--code-root`, its stdout to `logs\journal.log` and its
stderr to `logs\journal.err.log`. Nothing waits for it to be ready and nothing depends on it: a
service that does not run (no `C:\Python314\pythonw.exe`, or `journal.lock` held so that it exits
3) costs the database's freshness, never the launch, and the spools wait for it; one whose port
is taken goes on ingesting and tries the port again (below). A service that exits at its start
says why in one `{"ok": false, "error": ...}` line on stdout, so in `logs\journal.log`: exit 3
for `journal.lock` held, exit 1 for a data folder it cannot use. A running service writes its
log lines (a database that did not open among them) to stderr, so to `logs\journal.err.log`. It reads the
server's and the launcher's spools; with its own events, what the page posts (from step 9, notes,
which it writes into its own spool), the configuration files and the vision-cal records, that is
what it records. With SMT
Studio closed, run it by hand from the code folder:

```
python journal_service.py                      the service on 127.0.0.1:8083, until it is stopped
python journal_service.py --once               read everything there is into smt.db, then exit
C:\Python314\python.exe journal_service.py     the same on the machine PC
```

| option | default | what |
|---|---|---|
| `--data-root DIR` | `SMT_DATA_ROOT`, else `<code folder>\data\` | the data folder |
| `--code-root DIR` | the folder `journal_service.py` is in | where the watched files, `vision-cal\` and `production-log.jsonl` are |
| `--port N` | 8083 | `0` picks a free port (the tests) |
| `--once` | | open the database (recovering a damaged one), look at the watched files and the vision-cal records once, ingest until nothing is left, close its spool and exit |
| `--lock-wait S` | 5 | how long to keep trying for `journal.lock` before exiting 3 |

`SMT_JOURNAL_DISK_LOW_MB` (2048) and `SMT_JOURNAL_DISK_CRITICAL_MB` (500) set the free-space
thresholds of `disk_low` and `disk_critical`.

- **Start.** It takes `journal.lock` first. While another journal service or a
  `journal_store.py` command holds it, it prints why and exits **3** having written nothing. It
  tries every 0.1 s for `--lock-wait` seconds before that, because Windows frees a killed
  holder's lock late. Then it opens a spool writer of its own (src `journal`), whose first line is
  `journal.start` {the sha256 of `journal_service.py`, `journal_store.py` and
  `journal_client.py`, python, sqlite_version, data_root, code_root, pid, port}. Once the port is
  bound it prints `{"listening": "127.0.0.1:<port>", ...}` on stdout; its log goes to stderr.
- **Exit codes.** 0: a clean end (SIGTERM, Ctrl+C, Ctrl+Break), or `--once` with everything read.
  1: `--once` with a database that did not open or an ingest error, or a data folder that cannot
  be used. 3: `journal.lock` is held.
- **A clean end** first waits, at most 60 s, for a backup or a recovery that is running (the
  button's backup runs in a request thread that nothing else waits for), so that it ends with
  `backup.done` or `backup.failed` in the spool and no half-written copy; then it stops the
  threads, closes the journal's spool with `spool.close`, reads that close into the database and
  closes the database. A kill skips all of that and loses nothing: the session then shows as one
  that ended without `spool.close`, and a backup it cut leaves a `.part` (and SQLite's
  `.part-journal`) that retention removes an hour later.

Three threads do the work. A failure in any of them is a Persian warning in `/api/health`, never
a refused command:

| thread | every | what |
|---|---|---|
| ingest | 250 ms | owns the one write connection: `journal_store.ingest_once` until nothing is left (at most 1 s per tick); the config watcher every 2 s; the vision-cal index every 10 s. A database that will not open (locked) is tried again every 5 s |
| maintenance | 60 s | free disk space; a backup when the newest verified one is older than 20 h (one that failed is tried again after an hour; one whose name is dated after the clock does not count); a weekly `PRAGMA integrity_check`, only after 5 minutes with nothing ingested; a daily `PRAGMA optimize` |
| http | | the API below, on 127.0.0.1 only. A port that cannot be bound is tried again every second, and logged once a minute, while ingesting goes on |

### The config watcher

Every 2 s it looks at six files in the code folder: `machine-state.json`,
`nozzle-calibration.json`, `feeders.json`, `cycle.json` (step 15: both production-cycle files
are watched as whole files, like `nozzle-calibration.json`), `job.json` and `vision-cal\active.json`. A file whose
`(mtime_ns, size)` has not changed is not read again.

- `machine-state.json` is read as UTF-8 with or without a BOM, and only its configuration
  sections are recorded: `calibration`, `gantry`, `homing`, `head` and `motion`. Never
  `current_position`, `status` or `switch_home_available`, which change every second.
- A file that does not parse is **torn**: the server truncates and rewrites
  `machine-state.json` in place every second while the ZMC answers. Nothing is recorded, the
  file is read again at the next tick, and health counts it (`config.files.<file>.torn_reads`).
- Its canonical sha256 (sorted keys, compact, an integral number written as an integer, so
  `750.0` and `750` are one value) is compared with the file's latest `config_snapshot`. When
  it differs, `config.file_changed` {file, sha256, prev_sha256, body, changes:[{path, old,
  new}]} goes into the journal's spool. A path is dot-joined (`nozzles.3.offset_x_mm`). A value
  that appeared has no `old` and one that went has no `new`. Lists of the same length are
  compared item by item; a list that changed length is one change.
- **First sight.** A file seen for the first time with nothing recorded before is a
  **baseline** (`first_seen: "baseline"`, no changes), because nobody changed anything. A file
  that appears while the service watches (`first_seen: "appeared"`) has every value new.
- **`config.values_lost`** follows when, in `machine-state.json`, `gantry.y2_direction_verified`
  goes from true to anything else, `homing.method` goes from a method to `none` (or null), or a
  `cam_*` or `bcam_*` value goes from a number to null or absent. These are the values the
  server's defaults erase when it reads a torn file.
- `vision-cal\active.json` maps `{kind: record id}`, so each of its changes is also a
  `vcal_activation` row: the history that `active.json` itself cannot give.
- A change of more than 2000 paths is recorded with its body and `changes_omitted`, not the
  list. A body too large for one spool line (1 MB) is not recorded, and health says so.
- **What it does not see.** A value that changed and changed back between two looks. A file
  that was deleted: no kind records that, and health shows it as `absent`.

### The vision-cal index

Every 10 s each `vision-cal\records\<id>.json` (never a `.samples.json`) not yet indexed goes
into `vcal_record`, with its kind, `created_utc`, verdict level, datum id, samples sha256 and the
sha256 of the file as read. The id is the file name and is **not verified** against the content:
that would need `vision_core`, which imports cv2 and numpy. A name that is not an id
(`<kind>-<16 hex>`) is reported in health and skipped. Records are immutable: a file of an
indexed id that later reads differently is reported as a conflict, and the indexed row stands.

### Corruption, and a database it may not write

A database found damaged goes to `journal_store.recover()` (*Corruption and recovery*). Damage is
found by `quick_check` at start, by `SQLITE_CORRUPT` or `SQLITE_NOTADB` while ingesting,
watching, indexing, maintaining or reading, by a failed weekly `integrity_check`, or by a backup
whose copy fails its `quick_check` (the copy is the live file page for page, so the live file is
then checked too). From that moment nothing more is written into the damaged file: the write
connection is closed. A backup that is running is let finish. Open reads are waited for, because
Windows cannot rename a file another handle holds: new reads are turned away (503
`db_unavailable`) and, while a long export still reads after 30 s, the recovery is asked for again
at every tick, so it happens as soon as the last read ends. Then the damaged file is kept, and
the newest verified backup is restored and replayed, or the database is rebuilt. Health shows
`db_recovered` or `db_rebuilt` for 24 hours, and the vision-cal index reads every record again.

A recovery that fails (on Windows, a rename refused while an antivirus, the search indexer or
another program holds `smt.db`) is not a recovery: health shows `recovery_failed` with the cause,
and it is tried again after 5 s, 30 s, then every 2 minutes. When the file then passes
`quick_check` (the failed attempt had already moved a damaged WAL aside), writing simply goes on.
A database damaged again within 10 minutes of a recovery that **succeeded** is not recovered
again. Writing stops and health shows `recovery_failed` until the service is restarted, rather
than renaming files in a loop.

A database this software may not write (`db_newer`, `db_foreign`, `sqlite_too_old`) is never
changed. One made by a newer version is still read, through read-only connections, and the
config watcher still records a change against the version that database holds.

## The API: 127.0.0.1:8083

The API is bound to 127.0.0.1 only, never to the network. Every answer is JSON
(`application/json; charset=utf-8`) except the two downloads, and carries
`Cache-Control: no-store`; that includes the HTTP layer's own refusals (a request line that does
not parse is 400 `bad_request`, an unknown method 501 `method_not_allowed`), and `HEAD` is 405
with the headers only. There is one request per connection (HTTP/1.0).

- **Origins.** `Access-Control-Allow-Origin` is echoed only for `http://localhost:8080`,
  `http://localhost:8085`, `http://127.0.0.1:8080` and `http://127.0.0.1:8085` (camera_service's
  `V2_ALLOWED_ORIGINS`). It is never `*` and always comes with `Vary: Origin`. An OPTIONS
  preflight from one of them is answered 204 (GET, POST, OPTIONS; `Content-Type`), and from
  any other origin 403.
- **POSTs** from any other Origin are refused 403 `origin_refused`. A request with no Origin
  and no `Sec-Fetch-Site` (a local program; a browser sends Origin with a POST) is accepted, as
  camera_service does. One with no Origin whose `Sec-Fetch-Site` is anything but `same-origin` or
  `none` is a browser's request from another site, and is refused 403 `origin_refused` too.
- **Host.** A `Host` header other than `127.0.0.1:<port>`, `localhost:<port>` or
  `[::1]:<port>` is refused 403 `host_refused`, because that is a page reaching the port through
  DNS rebinding.
- **Bodies** are JSON objects of at most 64 KiB, with a `Content-Length`.
- **Query parameters** are read once each; one given twice counts with its last value, except
  the events filters `cat`, `kind` and `severity` (of `/api/events` and of the events export),
  which keep every value. `q` is at most 200 characters, and a number SQLite cannot hold is 400
  `bad_request`, never 503.
- **POSTs never write the database.**
  - Each is first checked as the store will check it, so that what the store would quarantine
    is refused instead: `journal_store.parse_line` and data nested no deeper than 100 levels with
    no whole number beyond SQLite's INTEGER (400 `bad_request`), and a `uid` the database already
    holds with another kind, text, subject or data (409 `uid_conflict`; it reads the database
    for that, never writes it).
  - That last check cannot be made while the database cannot be read, nor for two different
    POSTs of one `uid` that both arrive before the first is ingested: the store then keeps the
    first and quarantines the other with its bytes (`bad_lines`).
  - It is then appended to the journal's spool with fsync, and only then answered
    `{ok: true, uid}`.
  - It is in the database at the next ingest pass, within 250 ms.
  - Page events are relayed as `(page, uid, 0)`, so the same `uid` posted twice with the same
    body is one row.
- **A refusal** is `{ok: false, reason, fa, ...}`, with the details in English in `error`.
  Nothing refused is written anywhere.

| GET | parameters | answers |
|---|---|---|
| `/api/health` | | see *Health and its warnings* |
| `/api/kinds` | | `{kinds, causes, fault_codes, categories, severities, warnings, refusals, note_fa, source}`: the database's catalogue (`source: "db"`, unregistered kinds included), or this software's when the database cannot be read (`"software"`) |
| `/api/events` | `from_ms`, `to_ms`, `cat`, `kind`, `severity`, `subject`, `q`, `before_t`, `before_id`, `limit` (at most 500) | `events_page`: `{events, next, limit}`, newest first, keyset on `(t_ms, id)` |
| `/api/events/summary` | `day` (a Tehran day, default today) | `events_summary` |
| `/api/runs` | `from_ms`, `to_ms`, `kind`, `limit` | `{runs}` |
| `/api/production/report` | `from` and `to` (days, default today), `group` (`day` or `shift`), `kind` (`production` or `route_test`) | `production_report` |
| `/api/usage` | | `usage` |
| `/api/measurements` | `kind`, `limit`, `from_ms`, `to_ms` | `{measurements}` |
| `/api/config/history` | `file`, `path`, `prefix`, `limit` | `config_history` |
| `/api/config/version` | `file`, `sha256` | the recorded content as a download, `<file stem>-<first 12 of sha256>.json`, for restoring by hand; 404 for a version never recorded |
| `/api/vcal/history` | `kind`, `limit` | `{activations}` |
| `/api/export.csv` | `view` (`events`, `runs`, `production`, `usage`, `measurements` or `params`), `format` (`csv` when absent, or `xlsx`; any other value, an empty one included, is a 400), `raw=1` (CSV only: with `format=xlsx` it is a 400), and the view's filters | the CSV of *CSV export*, as `text/csv; charset=utf-8` and `attachment; filename="smt-<view>-<utc>Z.csv"`; with `format=xlsx`, the workbook of *Excel (.xlsx) export*, as `application/vnd.openxmlformats-officedocument.spreadsheetml.sheet` and `attachment; filename="smt-<view>-<utc>Z.xlsx"` |

| POST | body | spooled as |
|---|---|---|
| `/api/measurements` | `{uid, kind, outcome, t_ms?, ...}`: kind `repeat_test`, `wobble` or `homing`; outcome `done`, `aborted` or `failed` | `measurement`, with the body as its data |
| `/api/page-event` | `{uid, kind, data, t_ms?}`, kind `run.start`, `run.end` or `run.paused` | that kind. `run.start` and `run.end` need `data.run_uid`, and `run.end` an `end_state` (`completed` or `cancelled` from the page; the store also accepts `stopped` and `interrupted`, which only the server's executor writes, see *The cycle executor's events*). No other kind is accepted: the page cannot post an arm or a stop |
| `/api/note` | `{uid, text, subject?, t_ms?}`: text of 1 to 4000 characters, a subject like `nozzle:3` or `feeder:17` | `note` |
| `/api/usage/reset` | `{uid, item, metric, action, note?}`, action `reset` by default | `maintenance.action`: a reset marker, never a zeroing |
| `/api/settings` | `{key, value, uid?}`, key `shifts` or `backup_mirror_dir` | `setting.changed`. Shifts must parse (one to six `{name, start}`). `backup_mirror_dir` is an absolute folder, or null for none |
| `/api/backup/now` | `{}` | `backup.done` or `backup.failed`, written by `backup_now` itself: it runs at once and answers its report `{ok, file, sha256, bytes, config_zip, mirror, failures, warnings}`. 409 `backup_busy` while a backup or a recovery runs; 503 `backup_failed` when no verified copy was made. A verified copy whose mirror failed is 200, with the failure listed |

A `uid` is the page's own id for one event: 1 to 128 characters, with no control characters.

These are the refusals, with the Persian text the page shows:

| reason | HTTP | when | Persian text |
|---|---|---|---|
| `origin_refused` | 403 | a POST or a preflight from an origin not in the list, or a POST with no Origin that `Sec-Fetch-Site` marks as from another site | این درخواست از صفحه‌ای جز SMT Studio آمده بود و در سوابق نوشته نشد. رفع: سوابق را از صفحهٔ SMT Studio روی همین رایانه باز کنید. |
| `host_refused` | 403 | a `Host` other than this loopback port (DNS rebinding) | این درخواست با نشانی‌ای جز localhost یا 127.0.0.1 آمده بود و پاسخ داده نشد. رفع: سوابق را از صفحهٔ SMT Studio روی همین رایانه باز کنید. |
| `body_too_large` | 413 | a body over 64 KiB | درخواست بزرگ‌تر از ۶۴ کیلوبایت بود و در سوابق نوشته نشد. رفع: یادداشت یا داده را کوتاه‌تر کنید. |
| `length_required` | 411 | a body without `Content-Length` (chunked) | اندازهٔ درخواست معلوم نبود و در سوابق نوشته نشد. رفع: صفحه را دوباره بارگذاری کنید. |
| `bad_json` | 400 | a body that is not a JSON object | متن درخواست JSON معتبر نبود و در سوابق نوشته نشد. رفع: صفحه را دوباره بارگذاری کنید؛ اگر ماند، این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `bad_request` | 400 | a field missing or invalid, a POST the store would quarantine, a filter that makes no sense, a request line that does not parse; `error` says which | درخواست ناقص یا نامعتبر بود و در سوابق نوشته نشد؛ جزئیات به انگلیسی در error آمده است. رفع: این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `uid_conflict` | 409 | a POST whose `uid` the database already holds with another kind, text, subject or data; the recorded one stands | این شناسه (uid) پیش‌تر با محتوای دیگری در سوابق ثبت شده است؛ این درخواست نوشته نشد و سابقهٔ ثبت‌شده همان می‌ماند. رفع: صفحه را دوباره بارگذاری کنید؛ اگر ماند، این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `not_found` | 404 | no such path, or a configuration version never recorded | چنین نشانی یا سابقه‌ای در سرویس سوابق نیست. رفع: صفحه را دوباره بارگذاری کنید. |
| `method_not_allowed` | 405 | the wrong method for the path (`HEAD` included); `Allow` says which. 501 for a method HTTP does not know | این نشانی این نوع درخواست را نمی‌پذیرد. رفع: صفحه را دوباره بارگذاری کنید. |
| `spool_error` | 503 | the journal's spool refused the write: the page keeps the event and posts it again | سرویس سوابق نتوانست این رویداد را روی دیسک (data\spool) بنویسد و آن را نپذیرفت. دستگاه کار می‌کند و صفحه رویداد را نگه می‌دارد و دوباره می‌فرستد. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس روی پوشهٔ data را بردارید. |
| `db_unavailable` | 503 | the database cannot be read now: opening, recovering, refused or failed | بانک سوابق الان خوانده نمی‌شود (در حال باز شدن یا بازسازی است، یا این نسخه آن را نمی‌شناسد)؛ رویدادها روی دیسک (data\spool) نگه داشته می‌شوند. رفع: چند ثانیه بعد دوباره امتحان کنید؛ اگر ماند، هشدارهای «💾 پشتیبان و سلامت سوابق» را ببینید. |
| `too_many_rows` | 400 | an export of more than 100,000 rows | خروجی بیش از ۱۰۰٬۰۰۰ ردیف می‌شد و ساخته نشد، چون فایل هیچ‌وقت نیمه‌کاره بریده نمی‌شود. رفع: بازهٔ کوتاه‌تری انتخاب کنید. |
| `backup_busy` | 409 | `/api/backup/now` while a backup or a recovery runs | پشتیبان‌گیری یا بازسازی دیگری در جریان است. رفع: چند ثانیه بعد دوباره «💾 پشتیبان‌گیری الان» را بزنید. |
| `backup_failed` | 503 | `/api/backup/now` made no verified copy; `failures` lists the stages | پشتیبان سالم گرفته نشد؛ مرحله‌ها و علت‌ها در failures آمده است. رفع: فضای درایو را بررسی کنید و دوباره «💾 پشتیبان‌گیری الان» را بزنید. |
| `internal_error` | 500 | a bug in the service; the traceback is on its stderr | خطای داخلی در سرویس سوابق؛ دستگاه کار می‌کند و رویدادها روی دیسک نگه داشته می‌شوند. رفع: این پیغام را به سازندهٔ نرم‌افزار بفرستید. |

## Health and its warnings

`GET /api/health` answers with these fields:

- `ok`;
- `db`: `{state, path, bytes, wal_bytes, schema_version, sqlite_version, error}`, where `state`
  is `opening`, `ok`, `read_only`, `refused`, `recovering` or `failed`;
- `ingest`: `{last_ms, backlog_bytes, pending_files, bad_lines, gaps, ...}`;
- `backup`: `{last_ok_ms, file, error, mirror: {dir, named, there, last_ok, error}, running, ...}`.
  `last_ok_ms` and `file` are the newest verified backup not dated after the clock. `there` is
  whether the mirror folder was there when last looked for: it is looked for in a thread of its
  own every 30 s, never while health answers, because on Windows looking at an unreachable
  network share waits for the SMB timeout; `null` until the first look;
- `disk_free_mb`, `data_root` and `code_root`;
- `warnings`: `[{code, fa}]`;
- `thresholds_mb`, `tz`, `service`, `spool`, `config`, `vcal`, `integrity` and `recovery`;
- `note_fa`.

Every warning says in Persian why it is shown and what clears it. **None disables a button or
refuses a command** (*Decisions and defaults*). Text in braces is filled in when the warning is
shown.

These are the plan's codes:

| code | shown when | Persian text |
|---|---|---|
| `db_newer` | `smt.db` was made by a newer version: it is read, never written, and the spools keep everything | بانک سوابق با نسخهٔ جدیدتری ساخته شده و این نسخه آن را تغییر نمی‌دهد؛ رویدادها روی دیسک نگه داشته می‌شوند. رفع: نسخهٔ جدیدتر را نصب کنید. |
| `db_recovered` | a damaged database was replaced by a verified backup and the spools replayed; shown for 24 hours | بانک سوابق آسیب دیده بود و از پشتیبان {تاریخ} بازسازی شد؛ رویدادهای بعد از آن دوباره از data\spool خوانده شدند. فایل آسیب‌دیده نگه داشته شد: {نام}. |
| `sqlite_too_old` | Python's SQLite is older than 3.38: no database, the spools keep everything | نسخهٔ SQLite پایتون ({v}) قدیمی است (حداقل 3.38)؛ بانک ساخته نشد و رویدادها روی دیسک می‌مانند. رفع: پایتون را به‌روز کنید. |
| `disk_low` | less than 2 GB free on the data drive (`SMT_JOURNAL_DISK_LOW_MB`; a threshold set there is written in the text in place of «۲ گیگابایت») | فضای آزاد درایو {d} کمتر از ۲ گیگابایت است. رفع: «🧹 آزادسازی فضا» در «📸 عکس قطعه‌ها» یا خالی کردن درایو. |
| `disk_critical` | less than 500 MB free (`SMT_JOURNAL_DISK_CRITICAL_MB`; a threshold set there is written in the text in place of «۲ گیگابایت»): no backup is taken | فضای آزاد درایو {d} کمتر از ۲ گیگابایت است. رفع: «🧹 آزادسازی فضا» در «📸 عکس قطعه‌ها» یا خالی کردن درایو. پشتیبان‌گیری تا آزاد شدن فضا انجام نمی‌شود. |
| `backup_stale` | no verified backup for more than 48 hours | بیش از ۲ روز است پشتیبان سالمی گرفته نشده ({آخرین}، علت: {خطا}). رفع: «💾 پشتیبان‌گیری الان» را بزنید. |
| `mirror_missing` | `reason: not_there`, the named second folder is not there; `reason: copy_failed`, the last copy to it failed | پوشهٔ پشتیبان دوم ({مسیر}) در دسترس نیست؛ پشتیبان فقط روی همین دیسک است. رفع: فلش یا درایو دوم را وصل کنید یا مسیر را عوض کنید. |
| `data_root_risky` | the data folder is UNC, under OneDrive, on a network drive or on a removable drive; `reason` says which | پوشهٔ سوابق روی OneDrive یا شبکه است و بانک ممکن است خراب شود. رفع: SMT_DATA_ROOT را روی یک پوشهٔ محلی مثل C:\SMT-Data بگذارید. |
| `tz_mismatch` | this PC's UTC offset is not the database's (`meta.tz_offset_min`, +210, Tehran) | منطقهٔ زمانی ویندوز تهران (+۳:۳۰) نیست؛ ساعت ویندوز را بررسی کنید. |
| `bad_lines` | spool lines were quarantined in the last 24 hours | {n} خط از فایل‌های صف رویدادها خوانده نشد؛ بایت‌هایش در بانک نگه داشته شده و در فهرست «خط خوانده‌نشده در فایل صف» آمده است. بیشترِ وقت‌ها از قطع برق یا بسته شدن ناگهانی برنامه است. رفع: کاری لازم نیست؛ اگر بی قطع برق تکرار شد، پوشهٔ data\spool را برای بررسی بفرستید. |
| `previous_session_armed` | a server session ended armed (`session.ended_armed`), and no session started after it has logged an arm, a safe state or a STOP yet; a restart alone does not clear it. A hint from the record, not a measurement of drive state | جلسهٔ قبلی نرم‌افزار در حالت ARM تمام شد و DISARM شدنش ثبت نشده است؛ ممکن است درایوهای گانتری هنوز فعال باشند. پیش از نزدیک شدن به دستگاه یک بار DISARM را بزنید. این پیغام بعد از اولین ARM یا DISARM پاک می‌شود. (این یادآوری از روی سوابق است، نه اندازه‌گیری وضعیت درایو.) |

Health also shows these, in the same form:

| code | shown when | Persian text |
|---|---|---|
| `mirror_missing` | `reason: unset`: no second folder named, the default until hamed names one; the text is `mirror_unset`'s | پشتیبان‌ها فقط روی همین دیسک‌اند، چون پوشهٔ پشتیبان دوم تعیین نشده است؛ از خرابی بانک محافظت می‌کنند، نه از خرابی خود دیسک. رفع: فلش یا دیسک دوم را وصل کنید و مسیرش را به عنوان پشتیبان دوم تعیین کنید. |
| `db_rebuilt` | a damaged database had no usable backup and was rebuilt from the spools; shown for 24 hours | بانک سوابق آسیب دیده بود و پشتیبان سالمی از آن نبود؛ از نو از همهٔ فایل‌های data\spool و production-log.jsonl ساخته شد. فایل آسیب‌دیده نگه داشته شد: {نام}. رفع: کاری لازم نیست. |
| `db_foreign` | `smt.db` is another application's file: left alone | فایل data\smt.db بانک سوابق این دستگاه نیست و دست نخورد؛ رویدادها روی دیسک (data\spool) نگه داشته می‌شوند. رفع: آن فایل را از پوشهٔ data بیرون ببرید و SMT Studio را دوباره باز کنید تا بانک تازه ساخته شود. |
| `migration_edited` | an applied migration's text changed since; the database still opens | متن مرحلهٔ {n} ساختار بانک سوابق در این نسخهٔ نرم‌افزار با متنی که روی این بانک اجرا شده فرق دارد. ثبت ادامه دارد و چیزی پاک نشده است. رفع: همان نسخه‌ای از نرم‌افزار را نصب کنید که بانک را ساخته، یا این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `ingest_failed` | an ingest pass failed (a full disk, a lock); tried again every 250 ms | سرویس سوابق نمی‌تواند رویدادها را وارد بانک کند ({علت})؛ رویدادها روی دیسک (data\spool) نگه داشته می‌شوند و بعد از رفع مشکل وارد بانک می‌شوند. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس روی پوشهٔ data را بردارید؛ اگر ماند، SMT Studio را ببندید و دوباره باز کنید. |
| `journal_spool_error` | the journal's own spool refused a write | سرویس سوابق نمی‌تواند در فایل صف خودش در data\spool بنویسد ({علت}). یادداشت‌ها، اندازه‌گیری‌ها و رویدادهای صفحه تا رفع مشکل در صف خود صفحه می‌مانند و دوباره فرستاده می‌شوند. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس روی پوشهٔ data را بردارید. |
| `db_open_failed` | `smt.db` did not open (locked, unreadable); tried again every 5 s | بانک سوابق (data\smt.db) باز نشد ({علت})؛ رویدادها روی دیسک (data\spool) نگه داشته می‌شوند و سرویس هر چند ثانیه دوباره تلاش می‌کند. رفع: اگر برنامهٔ دیگری آن فایل را باز کرده، ببندید؛ اگر ماند، SMT Studio را ببندید و دوباره باز کنید. |
| `recovery_failed` | a damaged database could not be recovered (tried again after 5 s, 30 s, then every 2 minutes), or was damaged again within 10 minutes of a recovery that succeeded (writing then stops until a restart) | بانک سوابق آسیب دیده بود و بازسازی آن انجام نشد ({علت}). رویدادها روی دیسک (data\spool) نگه داشته می‌شوند و چیزی پاک نشده است. رفع: SMT Studio را ببندید و دوباره باز کنید؛ اگر ماند، پوشهٔ data را برای بررسی بفرستید. |

## The page: tab 9 and the header

From step 9, tab 9 «🗂️ سوابق» of `webui/index.html` is the journal's page, with two chips in the
header. ⚠ **It is a record, not a safety function.** Nothing on it stops, prevents or detects
anything in time: a stop row says that software asked for a stop, never that anything stopped,
and «🛑 N توقف امروز» counts rows. The standing residuals are unchanged: a single-channel E-stop
that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge
nothing; no software stop reaches the head board's Z lifts or rotations, and the effect of `106r`
on a Z lift is unproven. Pressing the E-stop is not recorded: its input is wired to no controller.

### The records hub

The tab's segmented bar has the plan's seven views: «📒 رویدادها» (the default), «🏭 تولید»،
«🔧 نگهداری»، «📏 اندازه‌گیری‌ها»، «🎯 تنظیمات و کالیبراسیون»، «📸 عکس قطعه‌ها» and
«💾 پشتیبان و سلامت سوابق». Step 9 builds the events view and the backup and health view, and moves
the camera service's evidence grid, unchanged, under «📸 عکس قطعه‌ها», with the `calibration` kind
and outcome («کالیبراسیون») it lacked. Step 10 builds the other four, described in *Step 10: the
four views and the hooks* below. Opening the tab loads the view last open.

### «📒 رویدادها»

- The fixed note (`NOTE_FA`) is shown verbatim at the top.
- **Ranges.** «این شیفت»: the shift now, from the production report's shifts
  (`/api/production/report`, the defaults until it answers), a shift belonging to the day it
  started on, so 02:00 is in the night shift begun at 23:00 the day before; «امروز»: from Tehran
  midnight (the database's offset, `tz.expected_offset_min` of `/api/health`, +210 until it
  answers); «دیروز»; «۷ روز»: today and the six days before; «بازه…»: two Gregorian days, from the
  first's Tehran midnight to the end of the last, refused with a sentence when the first is after
  the last. `from_ms` is inclusive and `to_ms` exclusive, as `/api/events` reads them, and the line
  under the ranges spells the range out in Jalali dates.
- **Chips**, one per category, labelled from `/api/kinds` (the page's own copy of
  `journal_store.CATEGORIES` until it answers). Pressed chips are sent as repeated `cat`; none
  pressed is every category.
- **Search** «جستجو (فارسی یا انگلیسی)»: `q`, at most 200 characters, 400 ms after the last key or
  at Enter.
- **Rows**, newest first: the Jalali date and the Tehran time to the second, the kind's Persian
  title from `/api/kinds`, the cause's title and the subject. Stops are red and refusals amber;
  a warning is marked. A refusal shows `translateRefusal(msg)`'s Persian with the server's own
  text small underneath (⚠ an entry of `REFUSAL_FA` that reads the live machine state, a jog limit
  or whether switch homing is available, describes the machine now, not when the row was
  written; the server's text underneath is what was said then). «جزئیات» shows what was stored
  for the row, its data included. Every value is escaped.
- **«۶۰ ثانیهٔ قبل»**, on a stop: every event of the 60 s up to and including it, whatever the
  chips and the search, oldest first, at most 500 (`from_ms` = t − 60000, `to_ms` = t + 1).
- **«بیشتر…»**: 100 rows a request, then the page before the last row, keyset on the `next`
  that `/api/events` answers (`before_t`, `before_id`), so no row is skipped or shown twice.
- **Refresh** every 5 s while tab 9, this view and the page are all in sight: the newest page
  again, merged in by id; more new rows than a page starts the list again from them. An event
  that arrives late with a time older than the newest page shows after «↻ بازخوانی».
- **«⬇ خروجی Excel (CSV)»** is a link to `/api/export.csv?view=events` with the same range,
  chips and search (*CSV export*), opened in a new tab. **«⬇ Excel (.xlsx)»** next to it is the same
  query with `format=xlsx` (*Excel (.xlsx) export*).
- **«✍ یادداشت»**: a text of 1 to 4000 characters and an optional subject (`nozzle:1`..`12`,
  `feeder:1`..`80`, or a plain name), checked in the page as the service checks them, posted to
  `/api/note` through the outbox with the moment «ثبت یادداشت» was pressed as its `t_ms`. A note
  is never edited or removed.
- The chip «🛑 N توقف امروز» counts `/api/events/summary`'s `stops` (the rows of `v_stop`, which
  leave out the `stop.software` requests themselves). The list it opens (the stop chip, today) has
  both: each `stop.software` request and each `safe_state` row, in one list in time order, not
  paired with one another. A `safe_state` row is the server's record that it asked for the drives
  to be switched off, never that they were.

### The header: «🛑 N توقف امروز» and «⚠ ثبت سوابق»

- **«🛑 N توقف امروز»** shows today's `stops` from `/api/events/summary`, 0 included, whenever the
  summary was read, and hides while it cannot be. Pressing it opens tab 9's events view with the
  stop chip and «امروز».
- **«⚠ ثبت سوابق»** shows only while something is wrong with the record, and with the number of
  warnings: the server's journal block (`spool_error` for `state` `error`, `journal_not_set_up` for `off`, `dropped`
  while `dropped` is above zero, dated from that session's `log.gap` lines and «نامعلوم» until
  they account for every drop); `/api/health` not answering (`journal_down`), answering something
  that is not its report (`health_refused`, with the status and reason), or listing warnings; or
  this page's own outbox (`outbox_dropped`, `outbox_refused`, `storage_unavailable`). The server's
  block comes from the status the page already polls every second, so the journal adds no
  request to the server's port; `/api/health` and the summary are read every 10 s while the page
  is visible, at once when it becomes visible, and never with two requests in flight.
- **The banners** under the header: a warning not seen before opens them; «بستن» closes them
  until another appears; one that clears and comes back opens them again (the closed ones are
  kept in `localStorage` `smtJournalBannersClosed`). `previous_session_armed`, `spool_error`,
  `dropped`, `outbox_dropped`, `journal_not_set_up` and `storage_unavailable` have a red edge. **None disables a button,
  refuses a command or stops anything.**
- The page holds every Persian text itself, keyed by code, word for word the service's (*Health
  and its warnings*), and reads the values the service filled into its copy back out against
  its template; a text that does not match it (a disk threshold set through the environment) is
  shown as the service sent it, and a code the page has no text for is shown as
  `warning_unknown`, with the code. The codes only the page raises:

| code | shown when | Persian text |
|---|---|---|
| `journal_down` | `/api/health` does not answer (8 s) | سرویس سوابق جواب نمی‌دهد. دستگاه کار می‌کند و سرور رویدادها را روی دیسک (data\spool) نگه می‌دارد؛ با اجرای دوبارهٔ سرویس وارد بانک می‌شوند. رفع: SMT Studio را ببندید و دوباره باز کنید؛ اگر نشد، وجود C:\Python314 را بررسی کنید. |
| `health_refused` | `/api/health` answers with something that is not its report | سرویس سوابق جواب داد ولی وضعیت خودش را نفرستاد ({علت})، پس هشدارهایش اینجا دیده نمی‌شوند. دستگاه کار می‌کند و رویدادها روی دیسک (data\spool) نگه داشته می‌شوند. رفع: SMT Studio را ببندید و دوباره باز کنید؛ اگر ماند، این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `spool_error` | the server's `journal.state` is `error` | ثبت رویدادها روی دیسک متوقف شده: {علت}. دستگاه کار می‌کند و تا ۲۰٬۰۰۰ رویداد در حافظه نگه داشته می‌شود؛ اگر ادامه پیدا کند رویدادها از دست می‌روند. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس روی پوشهٔ data را بردارید. |
| `journal_not_set_up` | the server's `journal.state` is `off`: the journal never started in this run, so nothing is recorded, stops included | ثبت سوابق در این اجرای SMT Studio راه نیفتاده است، پس رویدادها، از جمله توقف‌ها، ثبت نمی‌شوند. دستگاه کار می‌کند. رفع: SMT Studio را ببندید و دوباره باز کنید؛ اگر ماند، این پیغام را به سازندهٔ نرم‌افزار بفرستید. |
| `dropped` | the server's `journal.dropped` is above zero | {n} رویداد ثبت نشد چون صف حافظه پر شد ({از} تا {تا})؛ در فهرست «شکاف ثبت» نشان داده می‌شود. |
| `outbox_dropped` | the page's outbox passed 500 items and dropped its oldest | {n} رویداد این صفحه (مثل یادداشت) ثبت نشد، چون صف این صفحه از ۵۰۰ مورد پر شد و قدیمی‌ترین‌ها کنار گذاشته شدند. دستگاه کار می‌کند. رفع: سرویس سوابق را دوباره راه بیندازید (SMT Studio را ببندید و دوباره باز کنید) تا صف خالی شود؛ بعد در «💾 پشتیبان و سلامت سوابق» دکمهٔ «صفر کردن شمارش» را بزنید. |
| `outbox_refused` | the service refused an item for good (a 4xx but 408 and 429) | {n} رویداد این صفحه را سرویس سوابق نپذیرفت و کنار گذاشته شد (آخرین علت: {علت}). دستگاه کار می‌کند. رفع: این پیغام را به سازندهٔ نرم‌افزار بفرستید؛ بعد در «💾 پشتیبان و سلامت سوابق» دکمهٔ «صفر کردن شمارش» را بزنید. |
| `storage_unavailable` | the browser's `localStorage` cannot be read or written | حافظهٔ مرورگر (localStorage) در دسترس نیست، پس رویدادهای این صفحه که هنوز به سرویس سوابق نرسیده‌اند فقط تا بسته شدن همین صفحه نگه داشته می‌شوند. رفع: صفحه را در پنجرهٔ معمولی مرورگر باز کنید، نه در پنجرهٔ ناشناس، و ذخیرهٔ داده را در تنظیمات مرورگر مجاز کنید. |
| `warning_unknown` | `/api/health` sends a code the page has no text for | سرویس سوابق هشداری با کد {کد} فرستاد که این صفحه متنش را ندارد. رفع: صفحه را دوباره بارگذاری کنید؛ اگر ماند، این پیغام را به سازندهٔ نرم‌افزار بفرستید. |

### The page's outbox

What the page writes goes through `journalPost`: an outbox in `localStorage` `smtJournalOutbox`,
`{v: 1, items: [{uid, path, body, queued_ms, tries, last_ms, last_error}], dropped: {cap,
refused, last_refused}}`, read again before every change so a second tab's items are kept.

- Each item gets a `uid` once (`crypto.randomUUID`, or random text where it is missing) and
  keeps it and its `t_ms` (when it happened, not when it was accepted) through every retry; a
  uid already waiting is not queued twice. The service relays a page event as (`page`, uid, 0),
  so an item posted twice, by a retry or by a second tab, is one row, and the same uid with
  another body is refused `409 uid_conflict`.
- It is posted at once, at every load, every 30 s, and after each `/api/health` read that
  succeeds, oldest first, one pass at a time, each request given up after 8 s. A 200 removes the
  item. A 4xx other than 408 and 429 is the request's own fault and never better on a retry: the
  item is set aside and counted (`dropped.refused`, with the last one's reason), and
  `outbox_refused` shows. A network failure ends the pass; a 5xx keeps the item and moves on to
  the next, and three 5xx in a row end the pass.
- At most 500 items: past that the oldest are dropped and counted (`dropped.cap`), and
  `outbox_dropped` shows. «صفر کردن شمارش» in the health view clears both counts.
- Without `localStorage` the outbox lives in the page's memory until it closes, and
  `storage_unavailable` shows. An outbox that is not JSON is kept aside under
  `smtJournalOutbox.unreadable`, never thrown away.
- The launcher's app window keeps its profile in `%LOCALAPPDATA%\SMT-Studio\browser-profile`, so
  what waits when SMT Studio closes is posted at the next start.

### «💾 پشتیبان و سلامت سوابق»

«آخرین پشتیبان سالم»، «پشتیبان دوم»، «فضای آزاد»، «اندازهٔ بانک»، «در صف ورود به بانک» and
«خطوط خوانده‌نشده» from `/api/health`, the database's state, the server's journal block and the
outbox; the warnings in force; the outbox and its counts; the backup folder (`<data root>\backup`)
with what is kept; and «بازگرداندن سوابق با دست», the four steps of *Restoring by hand* in Persian.
«💾 پشتیبان‌گیری الان» posts `/api/backup/now` straight to the service, not through the outbox (it
is an action whose answer the operator waits for, not a record), one at a time, given up after
180 s, and shows the report in Persian: the file, the second copy, and the stages that failed. A
backup copies files only; it sends the machine nothing and moves nothing.

### The page's requests, and STOP

Every request of the journal's section goes to `JOURNAL = 'http://localhost:8083'` through one function, `journalFetch`, which calls the page's `serverFetch` with the journal's own registry, `journalInflight`, and an 8 s timeout. `serverFetch` is the page's one funnel for requests. `abortServerFetches` (STOP and Disarm) aborts only the server's registry, `inflightFetches`, so STOP never aborts a journal request (the owner's decision, 2026-10-21: STOP does not abort the journal's requests); and the journal's requests never take one of the six connections STOP needs to the server, since a browser opens at most six per host and port. `scripts/test_page_stop.mjs` section 9 is unchanged. The journal section makes no `fetch()` of its own. Section 9b of that test pins `CAM` and `JOURNAL` to their ports, checks that `${JOURNAL}` appears once, in `journalFetch`, and that every request the page made went to localhost 8080, 8082 or 8083. `scripts/test_page_journal.mjs` checks that the journal section calls `serverFetch` once, into `journalInflight`, and that nothing in it touches `inflightFetches`.

### Dates

`faDateTime(t_ms)` is the page's `Intl.DateTimeFormat('fa-IR-u-ca-persian', {timeZone:
'Asia/Tehran'})` with ASCII digits and a 24-hour clock that never shows 24:00: 2026-10-19T00:07:31Z
is `1405/07/27 03:37`. A browser without the Persian calendar gets `journal_store.g2j`'s arithmetic
at the fixed +3:30. Both are tested against `scripts/fixtures/jalali.json`.

### Step 10: the four views and the hooks

Step 10 builds the four views the bar held as placeholders, and the page's hooks that write the
records they read. ⚠ **A record, not a safety function**, as in step 9: nothing here stops, limits,
moves or enables anything. The hooks run after the motion, stop or pause they report has already
acted, and every journal call is asynchronous (the outbox) and wrapped so that it cannot throw into
the code it records. The standing residuals are unchanged: a single-channel E-stop that needs a
person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect
of `106r` on a Z lift is unproven.

Each view reads the service through `journalLoadSlot`. A refusal shows its Persian reason with
`journalGetProblem`; a service that is down shows `journal_down`. Nothing waits for the service to
start a run or to save a record.

- **«🏭 تولید».** The runs of one kind, «تولید واقعی» or «تست مسیر» (the route-test default), by
  production day or by shift, from `/api/production/report`. The range opens on the last seven
  days (`JOURNAL_PROD_DAYS`) and can be typed in. Cancelled and open runs are listed apart, each with
  its shift, state, job name and start time. The total row is the report's totals. A note says that
  every run is a route test until a pick-and-place cycle exists. «⬇ خروجی Excel (CSV)» links the
  same view's export, and «⬇ Excel (.xlsx)» the same table as a workbook.
- **The shift editor** holds up to six shifts (`JOURNAL_SHIFT_SLOTS`): a name of 1 to 20 characters,
  a start as HH:MM, no repeated name and no repeated start. «شیفت‌های پیش‌فرض» fills A 07:00,
  B 15:00 and C 23:00 in the form and saves nothing. «ذخیرهٔ شیفت‌ها» posts `{uid, key: 'shifts',
  value}` to `/api/settings` and shows the service's answer in place, so a refusal is shown with
  its reason and nothing is queued. The report says whether its grouping uses a saved setting or
  the defaults.
- **«🔧 نگهداری».** The counters from `/api/usage`: since the last reset, the lifetime total, the
  last reset, and «صفر کن». The view says that they count commands sent, not actions confirmed.
  «صفر کن» asks «چه کاری انجام شد؟», refuses an empty answer and one over 2000 characters, and
  posts a marker `{item, metric, action: 'reset', note}` through the outbox. A reset deletes
  nothing: the lifetime total stays, and the count since the reset starts again from the marker.
- **«📏 اندازه‌گیری‌ها».** Repeat tests, wobble tests and homings from `/api/measurements`, newest
  first, 200 rows, filtered by kind. Failed rows are red and aborted rows amber; each row leads
  with its own figures and keeps its data under «همهٔ داده». A trend per figure (the repeat test's
  maximum and mean, the wobble, the homing's seconds) uses done rows only, and the view says that
  failed and aborted rows are in the table and not in the charts.
- **«🎯 تنظیمات و کالیبراسیون».** The nozzle-offset history (`nozzle-calibration.json`), the history
  of `machine-state.json` and `job.json` (a file not on that list is not asked for), each version
  with «⬇ دانلود این نسخه», which saves the stored text as a JSON file, and the vision-calibration
  activations from `/api/vcal/history`. The camera calibration table (C8) belongs to
  `camera_service` and is not repeated here.

**The hooks.**

- `motionRepeatTest` writes one `repeat_test` measurement, in its `finally`, for each test the
  operator confirmed. A done test carries every round trip's error (rounded to 0.1 µm) and time,
  the far corner, the home point, the profile, the maximum, mean and noise, the camera scale and
  the distance. An aborted one has `outcome: 'aborted'` and `data.reason`: `move_refused`,
  `marker_not_seen`, `not_stopped`, `trip_not_stopped`, `return_not_stopped`,
  `marker_lost_after_trip`, `stop_before_start`, `stop_during_test`, `rotation_refused` or `exception`. `stop_during_test`
  is written whenever a STOP or Disarm came before the end, whatever the test was about to report (a
  marker it could not see, a move the controller refused, a gantry that did not stop). The Persian text the page showed is
  its `verdict`. The page's own `smtRepeatHist` is still written, as before.
- `run4PointRunoutTest` writes one `wobble` measurement: done, with the four points by angle and
  `wobble_um` (the verdict says the camera scale is not verified), or failed, with the points seen
  and no `wobble_um`. A done record's verdict also gives the zero-theta phase from the same four points
  (production-cycle plan step 4: its figure, with the camera frame stated as not verified and the phase as
  not applied to a rotation; or «فاز: نامعلوم» with the reason when the points give no direction). The phase is
  not a field of the record: it reaches the calibration file only when the operator saves the table. The test is
  aborted when a STOP or Disarm ended the sequence (reason
  `stop_during_test`: no further rotation and no return to zero follows it), when the server refuses a turn to
  one of the four angles (reason `rotation_refused`: the nozzle stays at its last accepted angle, no camera read follows
  the refusal, and nothing is stored), or when a rotation threw (reason `exception`). A return to zero that the server refuses makes the
  test `failed` with reason `rotation_refused`, and nothing is stored. A camera reading counts as a point only when the camera is online and
  its offset is no older than 1.5 s; the failed verdict says how many readings were not fresh. Its subject is `nozzle:N`.
- The runner writes `run.start` once its fiducial read has passed, and not when a STOP, Disarm, pause or cancel came during it, and `run.end` with
  `end_state: 'cancelled'` and `why` one of `stop`, `replaced` or `no_moves`, and `run.paused` only
  from a run that was going. The production record carries the same `run_uid`. The PowerShell
  re-serialises that body and keeps the field in `production-log.jsonl`, and the service joins the two by it.
- `journalMigrateRepeatHist` moves each `smtRepeatHist` entry into the journal once, with uid
  `repeathist:<when>:<label>` (a hash of the entry when there is no `when`, or when that uid would be
  over 128 characters), `imported_from: 'smtRepeatHist'`, and `t_ms` from `when`. Without a `when`,
  the service takes the time the row arrives. The flag `smtRepeatHistJournaled` stops a second move.
  These rows are the old browser history, not a verified calibration.

## The command line

Each of these takes `journal.lock` in the data folder first. It is the lock the journal service
holds for its whole life, so **close SMT Studio first** (or stop the service). While the lock is held by anything
else, the command prints why, changes nothing and exits **3**. The OS releases the lock when
its holder dies, so a killed process never leaves it stuck for long. **On Windows the release
can lag a kill** (the OS frees a dead process's locks when it gets to it), so a command run
right after one may exit 3 once: run it again. The journal service waits 5 s for the lock
(`--lock-wait`, `DataLock.acquire(wait_s)`) before it gives up.

- `python journal_store.py --backup-now [--mirror DIR]`: one verified backup, with the
  configuration archive, mirrored to `DIR` or to the setting `backup_mirror_dir`. It prints
  the report as JSON and exits 0 only when every stage succeeded.
- `python journal_store.py --rebuild`: a new `smt.db` from every spool file and
  `production-log.jsonl`. The old file is kept as `smt.db.before-rebuild-<utc>`. It prints the
  report as JSON.
- `--data-root DIR` and `--code-root DIR` override the data folder (default `SMT_DATA_ROOT`,
  else `<code folder>\data\`) and the code folder (default: the folder `journal_store.py` is
  in).

## What can still be lost

An event is durable once its spool line is flushed. From then on it survives a kill or crash
of any process (the journal's included), a corrupt database and a lost WAL. These windows
remain:

- **Before the line is written.** Events still in a producer's memory: for the server, about one
  20 ms cycle plus serialisation, at a power cut or a kill; for the page, between a click and
  its outbox write. When a queue overflows, the drops are counted and written as `log.gap`.
- **The server's last events when the launcher closes it.** From step 8 the launcher posts its
  disarm when the window closes (5 s timeout), records what came back in
  `launcher.session_end`, waits 500 ms so the server's journal worker can write the disarm's
  `safe_state`, and then ends the server with `Stop-Process -Force`. What the worker has not
  written within those 500 ms is still lost (a disk that stalls, a worker retrying a refused
  write). Before step 8 the kill came at once, and up to about one cycle was lost at every close,
  which could include the disarm's own `safe_state`. A disarm POST that timed out
  or failed is followed by the same kill, as before step 8, and the record now says so
  (`disarm_post` other than `ok` is a warning). The request loop never ends, so the server's
  `spool.close` is not written and every close by the launcher still reads as a server session
  that did not end cleanly; so does the journal service's, which `Stop-Ours` kills too (it loses
  nothing it had written, and reads the launcher's own last lines at its next start). The counts
  are not held back 10 s in that case: the batch that writes the disarm's `safe_state` writes the
  `counters` line with it. A close that lets the request loop end is not built.
- **A STOP is carried out before it is recorded.** A `stop.software` row says that software
  asked for a stop and which frames it sent, never that anything stopped.
- **The server's queue while its disk refuses.** The worker retries the failed batch every
  second; the queue then fills to 20,000 events (21,000 for stops and safe states) and drops the
  rest, which the `log.gap` written after recovery counts. At the end of the request loop the
  worker gets at most 1 s to finish.
- **A disk that ignores FlushFileBuffers** (Windows write-cache policy, consumer SSDs) can lose
  a flushed line at a power cut. A UPS is the real mitigation.
- **A lost tail is not a gap.** A seq gap shows a line lost in the middle of a session; lines
  lost at the end show only as a session that ended without `spool.close`.

## Restoring by hand

The database is a cache of the spools, so restoring is never a loss of anything the spools
hold. `recover()` replaces a damaged database (*Corruption and recovery*), and the journal
service calls it by itself. These steps are for choosing a backup yourself:

1. Close SMT Studio and stop the journal service, so nothing has `smt.db` open.
2. Either copy a verified backup from `data\backup\` over `data\smt.db` (check its `.sha256`
   first, and move `smt.db-wal` and `smt.db-shm` out of the folder, or a stale WAL is applied
   to the copy), or run `python journal_store.py --rebuild` to rebuild from scratch, which
   keeps the old file as `smt.db.before-rebuild-<utc>`.
3. Re-read the spools. `--rebuild` has already done it. After copying a backup, starting the
   journal service re-reads whatever is newer than the restored copy's cursors: starting SMT
   Studio does that (the launcher starts the service from step 8), or, with SMT Studio still
   closed, run it by hand from the code folder: `python journal_service.py --once` reads
   everything and exits (`SMT_DATA_ROOT` or `--data-root` names another data folder).

A configuration file is restored the same way, by hand, with SMT Studio closed: from its
`config-YYYYMMDD.zip` (`sha256sum -c MANIFEST` checks it) or from the version the journal
recorded (`config_version`, which `/api/config/version` downloads).

Keep the spool folder: it is the record. A rebuild from it gives the same rows, which
`scripts/test_journal_store.py` checks table by table.

## The server's SAFE STATE line

Step 4 records nothing. It is in the journal's plan because the server's recording (step 5)
puts its `safe_state` hook inside `Enter-SafeState`, and that hook must write nothing to the
PowerShell pipeline. `Enter-SafeState` itself did, and that was a bug of its own.

A PowerShell function's pipeline output **is** its return value. `Enter-SafeState` printed its
two lines, `Stop cancelled queued feeder strokes: …` and `SAFE STATE: <reason>`, with
`Write-Output`, so the text joined the return of whichever function called it:

- `Test-EncoderLimits` returned `@("SAFE STATE: …", $false)` after a following error or racking,
  so `-not (Test-EncoderLimits)` in `Sync-Hardware-State` was false. The AXISSTATUS checks then
  still ran after the safe state had been entered, and an axis alarm read there would have
  entered it a second time and replaced the reason in `last`. This was dormant, because no
  encoder is wired (`x_encoder_wired` and `y_encoders_wired` are false).
- `Test-StopRequested` returned `@("SAFE STATE: Software STOP", $true)` for a STOP or disarm taken
  during homing. Its callers only test it with `if`, so they behaved correctly, but the line
  was consumed there and never reached `logs\server.log`.

Since step 4, both lines go to `[Console]::Out`, which the launcher redirects to
`logs\server.log` just as it does the server's other output. Each write sits in its own
`try`/`catch`, so a console that cannot be written to drops the line and the stop goes on.
`Test-EncoderLimits` now returns exactly `$false` and `Test-StopRequested` exactly `$true` or
`$false`. The SAFE STATE line of a STOP taken during homing is now in `server.log`, and the two
existing server tests that take one show it (`test_stop_during_homing.ps1` and
`test_homing_sim.ps1` each print two more `SAFE STATE: Software STOP` lines, and pass as
before).

Nothing else changes. `Enter-SafeState` clears the feeder queue, calls `Disable-Drives` and
clears `armed`, `armed_by`, `gantry_enabled` and `datum_set` in the same order, with the same
`last`. `Invoke-SoftwareStop` sends the same frames in the same order, and every answer and
refusal is the same. The callers in the main loop printed the line to `server.log` before, and
still do.

⚠ This is the software's stop, and it is not made any safer here. It reaches the ZMC and the
feeder queue only, and nothing it sends is acknowledged. The residuals stand as stated at the
top of this document: a single-channel E-stop that needs a person; no external device
monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking
(Y1 against Y2) undetected; no software stop reaches the head board's Z lifts or rotations. The
comment above `Enter-SafeState` restates them, and `scripts/test_safe_state_output.ps1` fails
if any of them leaves it.

## What the server records

From step 5, `webui-server.ps1` writes its own events to a spool file in the v1 format, through
code of its own (PowerShell, not `journal_client.py`). Step 6 added the rest of the server's
hooks: settings changes, calibration and job saves, the production-counter reset, ZMC commands
answered with an error, cross-origin refusals, and the usage counts. This section describes
only what is built and tested.

⚠ **The journal is a RECORD, not a safety function.** It stops nothing, prevents nothing and
detects nothing in time. The machine's protection is unchanged by it: a single-channel E-stop
that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
drive-enforced travel limit; racking (Y1 against Y2) undetected; no software stop reaches the
head board's Z lifts or rotations. The E-stop input is mapped to no controller, so pressing it
is not recorded and there is no E-stop kind. The comment on the journal block in the server and
the header of `scripts/test_event_log.ps1` say the same, and `scripts/test_event_log.ps1` and
`scripts/test_journal_store.py` fail if a residual leaves them.

**Where.** `<data root>\spool\ps-<yyyymmddThhmmssZ>-<boot>.jsonl`, one file per server start.
The data root is the server's new `-DataRoot` parameter, else `SMT_DATA_ROOT`, else `data\`
beside the server script, which is `journal_client.data_root()`'s rule with the parameter in
front. The paths are built by concatenation, not `Join-Path`, which in Windows PowerShell 5.1
throws on a drive that does not exist: a bad data root shows as a journal error, and never
keeps the server from starting.

**How, and why a hook cannot hold up a stop.** Every hook is one call, to `Write-Journal` or to
a helper that calls it, placed after the action it records (a refusal goes in just before its
answer is sent; see the table). `Write-Journal` only puts the event (kind, msg, subj, data, the UTC
time, the monotonic clock, the request's path and number, and `st`: armed, gantry enabled,
datum, x, y copied from memory) in a synchronized queue. It touches no file, waits on nothing,
writes nothing to the pipeline (a PowerShell function's pipeline output is its return value,
*The server's SAFE STATE line*) and swallows its own errors; with no journal set up it returns
at once. One worker runspace, started like the feeder worker and given only the journal's
synchronized state, does the rest every 20 ms: it takes up to 2000 events, numbers them (`seq`
from 1 for this start, contiguous), serialises each with the invariant culture (so a
Persian-calendar Windows still writes Gregorian `t`) and `ConvertTo-Json -Compress -Depth 6`,
appends the batch through a `FileStream` opened `Append`, `Write`, `FileShare.Read`, 64 KB,
`WriteThrough`, and calls `Flush($true)`. A line over 1 MB, or one that cannot be serialised,
is written with its `data` replaced by `{journal_note}` saying why. The main thread's cost per
event, printed by the test as an INFO line, was 50 to 90 µs on PowerShell 7.4 here, and 68 to
273 µs in step 6's runs on a busier sandbox; one `Add-JournalCount` cost about 25 µs.

**When the disk refuses.** The worker keeps the failed batch, with its numbers, and tries it
again every second, reopening the file with the newline guard (a fragment left by a half-done
write stays on its own line). This differs from `journal_client.py`, where a failed line uses
its number up: here the same lines are written again, and the store keeps the first copy of a
number it has read, so a half-written batch written again in full loses nothing and doubles
nothing (`--check-spool` would report the repeat as a seq problem). While it waits, new events
queue up to 20,000; past that they are counted as dropped, by kind, except that `stop.software`
and `safe_state` may go 1,000 further. Once the disk takes writes again, the events queued
meanwhile are written in order and then, once the queue is empty, a `log.gap` line (`dropped`,
`by_kind`, `from_ms`, `to_ms`) for what was dropped (*The worker's own lines*). Nothing is
refused because the journal cannot write (*Decisions and defaults*).

**Health.** `/api/status` carries `journal`: `state` (`ok`, `error`, or `off` when the journal
was not set up), `error` (why, in English), `queued` (waiting, including a batch being retried),
`dropped`, `written`, `spool` and `boot`. A worker that has not looped for 5 s (a disk hanging
inside a write), or has not started 10 s after the server did, is an `error`. From step 9 the
page reads it from the status it already polls every second and, every 10 s while it is visible,
shows «⚠ ثبت سوابق» with the `spool_error` banner for an `error`, the `journal_not_set_up` banner for `off`, and the `dropped` banner
while `dropped` is above zero, dated from the session's `log.gap` lines (*The page: tab 9 and the
header*).

**The worker's own lines.** `counters` every 10 s when something was counted, and in the batch
that writes a `stop.software` or a `safe_state`, so the counts up to a stop do not wait for the
next 10 s (the usage counts below; `Add-JournalCount` checks each name against the store's
rule, case and range included, and refuses a fraction of a count, so that one bad count
cannot spoil the line);
`alive` every 60 s (not stored); `log.gap` as above; and `spool.close` when the server's request
loop ends: `server.stop` is queued, the existing shutdown runs as before, and then the worker is
given at most 1 s to write what is queued and `spool.close`. The loop ends only when the
listener fails, so a closed window or a kill leaves no `spool.close`, which the store reads as a
session that did not end cleanly (*What can still be lost*).

These lines are formed only once the queue is empty, so none is put in the file ahead of an
event queued before it, and each is stamped with the latest of: the last line put in the file,
the start of the worker's previous 20 ms cycle, and, for `log.gap`, its last drop. The request
thread queues its events in the order it stamps them, so an event stamped before the previous
cycle began is already in the file: times in the spool never go back, unless the request thread
stalls for a whole cycle between taking an event's time and queuing it. Even then the store
counts no stretch of enabled time twice (*How the store reads the spools*).

What each hook records (`msg`, `subj`, `data`), with `route` and `req` the request being
served:

| kind | where | msg | subj | data |
|---|---|---|---|---|
| `refusal` | `Send-Refusal`, before its answer goes out, so a refusal whose answer fails is still recorded | the refusal text | | |
| `refusal` | `Test-StopRequested`, the busy answer while homing, and during `/api/head/z-home`'s head reset, which the same watch serves; a status poll is not recorded | `Busy: the gantry is homing. …` (in both) | | `during` = `homing` or `head_reset`, `path` |
| `safe_state` | the end of `Enter-SafeState`, after its actions and assignments | the reason | `machine` | `feeders_cancelled`, `zmc_connected`, `follows_stop` (true when the same request already took a software stop: the homing route entering the safe state again for that STOP) |
| `stop.software` | the end of `Invoke-SoftwareStop`, after `safe_state` | `Software STOP: stop frames sent, none acknowledged.` | `machine` | `via` (`api/stop`, `homing_watch_stop`, `homing_watch_disarm`, and `sentinel` for the second stop door, step 10), `path`, `frames_sent`, `not_reached` = `head Z lifts and rotations`, `zmc_connected`, `shown` (what the page was told) |
| `zmc.connected` | `Try-ConnectZmc`, on success, after the connect's own actions | `Connected to the ZMC at <ip>.` | `zmc` | `ip` |
| `zmc.connect_failed` | `Try-ConnectZmc`: the first failure at start or after a success; the retries every 10 s are not recorded | `No connection to the ZMC at <ip> (ping: …). …` | `zmc` | `ip`, `rc` (null when the ping failed), `ping` |
| `zmc.connection_lost`, `zmc.not_answering`, `zmc.program_restarted` | the three bypasses in `Sync-Hardware-State`, each once per transition | with the default flag and the machine armed or the gantry enabled, the stop (its `safe_state` row is the stop, cause `zmc_lost`, `zmc_not_answering` or `zmc_restarted`); with the flag false, only the server's own flags are cleared and nothing is sent | `zmc` | `armed_left`, `gantry_was_enabled`, `shown`; `ping` for `not_answering` |
| `arm` | the end of `Invoke-Arm` | what happened to the gantry | `machine` | `gantry_enabled`, `zmc_connected` |
| `datum.set` | the end of `Set-Datum` | the source | `gantry` | `source`, `id`, `x_mm`, `y_mm` |
| `homing.done` | the Reset homing cycle, after its result is set and before it is answered | the result shown | `gantry` | `seconds`, `past_x_mm`, `past_y_mm`, `ms_per_read`, `head_problem`, `stop_x`, `stop_y` |
| `head.reset` | after both `Invoke-HeadInit` calls (`Write-JournalHeadReset`); when a STOP ended the Reset homing cycle's head reset, after the route's own safe state, never before a stop action | the head reset's message | `head` | `ok`, `homed`, `missing`, `z_factor`, `via` (`homing`, `api/head/z-home`), `head_backend` and `homed_basis` (`sensor` under vendor-udp, `count_zero` under plc-sim and plc-bench: see the paragraph on the group "server" review fixes above) |
| `head.z_zero_asserted` | `/api/head/z-zero-here`, which stays ungated | the result shown | `head` | `nozzle_count` |
| `head.z_timing` | `/api/head/z-timing`, after both strokes (a measurement that a STOP ended, or that was refused, writes no such row: its refusal is a `refusal` row, and a STOP is the STOP's) | `Z timing, nozzle N to M mm: down stroke: …; up stroke: …. The timing model (assumed) is unchanged.` | `head` | `nozzle`, `mm`, `home_pulses`, `depth_pulses`, `window_ms` (the least window), `down_window_ms`, `up_window_ms`, `source` (the timing model's, `assumed` until measured), `down_first_after_ms`, `down_first_pulses`, `down_matches` (the SIZE equals the commanded size), `up_first_after_ms`, `up_first_pulses`, `up_matches`, `predicted_ms`, `sign_checked` = false, `changed_model` = false |
| `board.report` | `Add-BoardReportRecord`, for each report taken from the listener's queues, at most one per sender and kind every 10 s; `Update-BoardReports`, the listener's bind changing (at most one a second; a change that meets the gate is written once it opens, never dropped) and a foreign sender (at most one every 10 s) *(step 8)* | `The <board> board reported '<text>' (<kind>).`; the listener's and the foreign sender's own texts | `board:head`, `board:gantry`, `board:listener`, `board:foreign` | `board`, `kind`, `text`, `ip`, `port`, `seq`, `at` (the UTC time the listener took it), `suppressed`; for the listener `port`, `bind_tries` and, when unbound, `bind_error` and `bind_code`; for a foreign sender `n` |
| `board.motion_token` | `Add-BoardReportRecord`, a `KK` or `by`, at most one per board and token every 10 s *(step 8)* | `The <board> board sent '<token>' (<kind>). Recorded only: this server never acts on it.` | `board:head`, `board:gantry` | `board`, `token`, `kind`, `ip`, `port`, `seq`, `at`, `acted_on` = false, `suppressed` |
| `board.restarted` | `Register-BoardLinkUp`, from `Add-BoardReportRecord`, for a `link_up` outside the board's init window (from its first frame to its last, and 5 s after) once that board has been initialised this session; at most one per board every 10 s *(step 9)* | `The <board> board announced itself again (<text>) after this session's <head reset | gantry-board init>. Refused until <the head reset (101w) | the gantry-board init> succeeds. Nothing was sent.` | `board:head`, `board:gantry` | `board`, `text`, `ip`, `port`, `seq`, `at`, `suppressed`, `refused_until` |
| `board.stream_silent` | `Update-BoardLiveness`, the gantry's stream silent for more than 1 s after it was first heard; once per silence, at most one every 10 s *(step 9)* | `The gantry board's position stream (x,X,Y,s) has been silent for <n> ms. ...` | `board:gantry` | `board`, `age_ms`, `suppressed` |
| `board.stream_resumed` | `Update-BoardLiveness`, the stream heard again after a `board.stream_silent` (held back by the same 10 s gate and written at a later pass, never dropped) *(step 9)* | `The gantry board's position stream (x,X,Y,s) is heard again.` | `board:gantry` | `board`, `suppressed` |
| `server.exception` | the loop's 500 catch, after the 500 answer; also a tick step that throws (route `tick`, at most one a minute per step, *(step 9)*) | the error | | `route`, `method`, `type`, `line` |
| `state.write_failed` | `Save-MachineState`, when `Write-JsonAtomic` throws, at most one every 60 s *(step 9)* | `machine-state.json was not written (<error>). The previous file is kept, and the next sync tries again.` | `system` | `error`, `suppressed` |
| `server.main_gap` | `Write-MainGapRow`, called at the end of the tick (after `Step-Run`); one row for each minute in which at least one gap was noted; never from a stop poll and never from the worker's thread *(head-backend step S1)* | `Main thread gaps over the last <n> s: largest <x> ms, p50 <x> ms, p99 <x> ms, p99.9 <x> ms (<n> samples).` | `system` | `window_ms`, `samples`, `kept`, `max_ms`, `p50_ms`, `p99_ms`, `p999_ms`, `hi_res` |
| `server.start` | once the listener is up | `Server started on port <n>.` | | `ps_version`, `clr`, `is64`, `culture`, `tz`, `port`, `pid`, `script_sha256`, `data_root`, `spool`, `zmc_connected`, `wdog_at_start`, `machine_state_load`, `wdog_cleared`, `feeders_rested` *(production-cycle step 11)* |
| `config.file_unreadable` | with `server.start`, when `machine-state.json` was missing or not read | `machine-state.json: <why>. …` | | `file`, `load` |
| `gantry.move_error` | `Test-GantryArrived` (the tick's read-back), when both axes report idle, past the predicted time, with X or Y off the target; the move is then not awaited, and nothing is stopped; a later motion is refused until the datum is set again *(step 12)* | `Gantry move ended off target by <n> pulses (X <x>, Y <y> pulses from the target).` | `zmc` | `off_x`, `off_y`, `target_x`, `target_y`, `predicted_ms`, `elapsed_ms` |
| `zmc.execute_error` | `Zmc-Exec`, after the call, when it returned a non-zero code or threw; at most one every 10 s per command head (the text before `(` or `=`); a command answered with 0 is never recorded *(step 6)* | the command | `zmc` | `rc` (null when the call threw), `head`, `suppressed` (how many under that head were held back since the last one), `error` (when it threw) |
| `request.forbidden` | the loop's cross-origin check, after `StatusCode = 403` and before the answer is written, as `Send-Refusal` records; at most one every 10 s *(step 6)* | `Forbidden: cross-origin request` | | `origin`, `fetch_site`, `path`, `method` (each cut to 200 characters), `suppressed` |
| `config.changed` | seven routes, once the change is applied and before the answer (the next table) *(step 6)* | the route's own message (`machineState.last`) | | `what`, `section`, the new values |
| `feeder.taught` | `Invoke-FeederTeach`, after `feeders.json` is written and before the answer; the same teach is also a `config.changed` *(step 15)* | `Feeder <n> taught at X <x>, Y <y> mm, datum <id>` | | `feeder`, `x_mm`, `y_mm`, `datum_id`, `datum_source` |
| `calibration.saved` | `Write-CalibFile`, once the new file is in place, just before it returns `""`; a refused write records nothing *(step 6)* | `nozzle-calibration.json written.` | | `route` (the request that wrote it), `file`, `previous_kept_as` (`""` for a first file, `nozzle-calibration.json.bak`, or `.unreadable`) |
| `job.saved` | `/api/job/save`, after `job.json` is written and before the answer *(step 6)* | `job.json written: <n> bytes.` | | `file`, `sha256` and `bytes` of exactly the bytes written, `name` (the job's, cut to 200 characters) |
| `production.counters_reset` | `/api/production/reset-counters`, after the file is written and before the answer *(step 6)* | `Production counters zeroed; production-log.jsonl is kept.` | | `previous` (the counters it replaced, with their `since`), `since` (the new one) |
| `stop.legs` | `Invoke-Stop`, once per software stop, after its `safe_state` row; its summary is made under a guard, and a summary that cannot be made is written as `(summary not made)`. Under plc-sim and plc-bench the tick (`Update-HeadPlcStopVerdict`) writes a second row when the head leg's verdict of that stop is final *(steps S4 and S6; combined review fixes, group docs, item g1-39)* | `STOP legs: ZMC <word>, gantry <word>, head <word> (<n>/3)`, each word `ACK`, `SENT-NC` or `NOT SENT` (`ACK` is a return code, not a stopped axis; the gantry board and the vendor head board acknowledge nothing, so only the ZMC leg, or a head PLC leg that the PLC latched, can be `ACK`) | `machine` | `cause`, `legs` (a deep copy: `zmc`, `gantry`, `head`, each with `st` = `ACKNOWLEDGED`, `SENT NOT CONFIRMED` or `NOT SENT` and `why`; `gantry` and `head` also `unsent`, the frames that did not leave this PC; `head` also `verdict_ms` and `coalesced`; and `acknowledged`, `total`, `backend`). The verdict row also has `head_verdict` = `final` and, when a head frame did not leave, `frames_not_sent`. Severity `info`: it describes the stop that `safe_state` records, and the store counts one stop |
| `head.reset_declared` | `Write-JournalHeadResetDeclared`, from the head PLC branch of `Invoke-HeadInit`, once per Reset or `/api/head/z-home` that raised, asked for or declared a nozzle (the row is built by `New-HeadPlcInitJournalRow` in `headplc.ps1`, which writes no journal row); under plc-sim and plc-bench only *(step S11d; item g1-37 added `route`)* | `Head PLC reset: <clauses>.`, its clauses are for example `declared nozzles 1, 2 at the top (SET_COUNT 0)`, `raised nozzle 3 by count`, `the suspect mark of nozzle 4 cleared`, `the parked nozzles 5 and 7 declared by a look` | `head` | `via` (`reset` or `z-home`, the init source), `route` (`homing`, `api/head/z-home`, or empty), `declared`, `asked`, `raised`, `assisted`, `by_count`, `r8_parked`, `boot`, `by` (`operator tick in the Reset dialog`, or `no dialog: this route carries no tick`), `undeclared`, `timed_out`, `valves_cleared`, `stopped`, `ok`, `suspect_cleared`, `valve_policy` (`hold`, `drop` or empty). It records the route and not a person, and proves only that the server wrote it |
| `head.z_suspect` | `Write-JournalHeadZSuspect`, from `Apply-HeadPlcSuspectRows` (the tick, and the Reset route after its declaration), for each row `headplc.ps1` queued with `Add-HeadPlcSuspectRow`: once per event that marks a nozzle suspect and once per Reset declaration that clears one; under plc-sim and plc-bench only *(step S11e)* | `Head PLC Z of <nozzles> marked suspect: <cause words>. ...` for a mark, `Head PLC Z of <nozzles> suspect mark cleared by the operator declaration in the Reset dialog ...` for a clear | `head` | `event` (`mark` or `clear`), `cause`, `axes`, `nozzles`, `via` (`event` on a mark, `reset_declaration` on a clear). The `estop_proxy:<event>` causes are a guess about an event the server saw, not a reading of the E-stop |
| `head.plc_ticket` | `Apply-HeadPlcTicketRows` (the tick, and `Invoke-Stop` before the stop's `safe_state` row) for the rows queued on the link; `Apply-HeadPlcRestartLoss` (the tick) for the LOST rows of a sidecar restart; under plc-sim and plc-bench only *(steps S9b to S9d and S11b; item g1-39)*. The two shapes below are told apart by the keys `kind`, `lost` and `restart`, which only the restart shape has | the queued shape: `head PLC ticket <id>: <outcome> (op <op>, seq <seq or none>)`; the restart shape: `head PLC ticket <id> LOST at a sidecar restart: <outcome> (result <result>)` | | queued shape: `ticket`, `op`, `seq` (-1 when the ticket has none), `state` (`DONE`, `REFUSED`, `EXPIRED` or `LOST`), `why` (`''` on a DONE; the reason on a REFUSED; the sidecar's `why` on a LOST, or `sidecar_gone`), `outcome`, `result`, `queued_at`, `queued_mono_ms`; restart shape: the same keys, with `why` = `sidecar_restart`, and `kind`, `lost` (how many tickets the plan took) and `restart` (the plan's kind). `data.outcome` begins `done:`, `refused:`, `expired:`, `refused_after_done:`, `expired_after_done:` or `lost:`. The four meanings of a DONE are in the paragraph "Four meanings of `state` = `DONE`" below |
| `head.plc_link` | `Write-JournalHeadPlcLinkRows`, from `Update-HeadPlcLink` in the tick, armed or not; under plc-sim and plc-bench only *(step S8b; item g1-33)*; at most one row of a kind a second, and a change inside that second is held and written at the first pass after it | `Head PLC link up (it was down).`, `Head PLC link down (it was up): <why>.`, `Head PLC restart reported on the link (a RESTART line).` | `head` | `event` (`link_up`, `link_down` or `restart`); for a link row `state`, `was`, `why`, `contract_mismatch`, `armed`, `head_backend`; for a restart row `fields` (the RESTART line's words), `armed`, `head_backend` |
| `head.plc_fault` | `Write-JournalHeadPlcLinkRows`, as the row above *(step S8b; item g1-33)* | `Head PLC reports a fault: FAULT <n>, state <state>, cause <cause>.`, `Head PLC reports a watchdog trip: state <state>, cause <cause>.`, `Head PLC BOOT_COUNT changed from <a> to <b> (the PLC restarted).` | `head` | `event` (`fault` or `boot_count_changed`); for a fault row `fault`, `state`, `cause`, `fcode`, `armed`, `head_backend`; for a boot row `boot_was`, `boot`, `armed`, `head_backend`. The state `STOP_LATCHED` alone is not a fault; a row written disarmed has `armed` false though the Persian title says "in ARM state" |
| `server.stop` | when the request loop ends | `The server's request loop ended.` | | `suppressed`: what the rate limit still held back, by key (`zmc:<head>`, `forbidden`) *(step 6)* |

`config.changed` comes from these routes, with `section` naming the `machine-state.json`
section the value lives in and each value under its name there. The old values are the journal
service's to know, from its copy of the file (`machine-state.json` is only rewritten while the
ZMC answers, so for a change made with the ZMC off, this event is the record):

| route | `what` | `section` | data |
|---|---|---|---|
| `/api/motion/profile` | `motion_profile` | `motion` | `level`, `x_speed`, `x_accel`, `x_decel`, `y_speed`, `y_accel`, `y_decel`, `sramp_ms`, `z_factor`; a value refused is a `refusal`, not a change |
| `/api/topcam/cal` | `camera_scale` | `gantry` | `camera` (`top`, `bottom`), `cam_xx` … `cam_yy` or `bcam_xx` … `bcam_yy` |
| `/api/refmark/set-here` | `reference_mark` | `gantry` | `mark_x_mm`, `mark_y_mm`, `datum_id` |
| `/api/park/set-here` | `park_position` | `gantry` | `park_x_mm`, `park_y_mm`, `datum_id` |
| `/api/head/pick-depth/set` | `pick_depth` | `head` | `pick_depth_mm`, `nozzle` |
| `/api/io/datum-check`, the sensor found on another input | `home_input` | `homing` | `axis`, `x_datum_in` or `y1_datum_in` (the new input), `asked`, `confirmed` = false. The route changes the number and answers with a refusal, so both are recorded, the change first |
| `/api/io/datum-check`, confirmed | `home_input_confirmed` | `homing` | `axis`, `input`, `x_input_confirmed` or `y1_input_confirmed` = true, `x_home_active_level` or `y1_home_active_level`, `method` |
| `/api/gantry-board/init` | `gantry_board_parameters` | | `frames_commanded` (the frames, in order), `acknowledged` = false: the board acknowledges nothing and keeps none of it through a power-off |
| `/api/feeder/teach` | `feeder_position` | `feeders` | `file`, `feeder`, `x_mm`, `y_mm`, `datum_id` *(step 15)* |
| `/api/feeder/depth` | `feeder_pick_depth` | `feeders` | `file`, `feeder`, `nozzle`, `pick_depth_mm` (referred to the reference nozzle), `depth_delta_mm` *(step 15)* |
| `/api/feeder/set` | `feeder_settings` | `feeders` | `file`, `feeder`, `changed` (the names set) *(step 15)* |
| `/api/cycle/board-touch` | `board_touch` | `cycle` | `file`, `nozzle`, `x_mm`, `y_mm`, `depth_mm`, `points` *(step 15)* |
| `/api/cycle/board-clear` | `board_clear` | `cycle` | `file`, `removed` *(step 15)* |
| `/api/cycle/tip` | `tip` | `cycle` | `file`, `nozzle`, `delta_mm`, `source` (`bottom_focus` or `touch`) *(step 15)* |
| `/api/cycle/package` | `package_thickness` | `cycle` | `file`, `package`, `thickness_mm` *(step 15)* |
| `/api/cycle/reject/set-here` | `reject_station` | `cycle` | `file`, `x_mm`, `y_mm`, `datum_id` *(step 15)* |
| `/api/cycle/reject/drop-depth` | `reject_drop_depth` | `cycle` | `file`, `drop_depth_mm` *(step 15)* |
| `/api/cycle/z-timing/set` | `z_timing_model` | `cycle` (the subject is `head`) | `file`, `base_ms`, `ms_per_mm`, `source` = `measured` *(step 15)* |
| `/api/cycle/set` | `cycle_settings` | `cycle` | `file`, `changed` (the names set) *(step 15)* |

**The rate limit.** The two hooks that can repeat as fast as something else calls them, a ZMC
command answered with an error and a cross-origin request, go through `Test-JournalRate`: one
event per key every 10 s, on the journal's monotonic clock. The ones in between are counted, and
the next event under the key carries the count as `suppressed`; what is still held when the
loop ends goes out with `server.stop`. The key table is the main thread's alone and holds at
most 256 keys; a 257th and later share the key `overflow`, so a controller that rejects many
different commands cannot grow it. What a ZMC return code means on this controller is not
verified, so a code is recorded as it came, and it is acted on in one place only: a MOVE whose
return code is non-zero (or absent) refuses the gantry move and cancels both axes
(`Invoke-GantryMoveCommand`, production-cycle plan step 12, refusal `zmc_refused`). That is a
refusal of one move, never an inference about the controller. What an ordinary MOVE answers on
this controller is the precondition for shipping that path and is not yet verified
(docs/SAFETY-RESIDUALS.md, 2026-10-21). Every other command's code is recorded and changes nothing.

**Usage counts are COMMANDS sent, never actions confirmed.** The vendor boards acknowledge
nothing, no vacuum sensor is read and the head board reports no height. The worker sums the
counts into the `counters` line every 10 s and with a stop or a safe state, `item|metric` → n:

| `item\|metric` | counted when |
|---|---|
| `feeder:<n>\|strokes_cmd` | `Add-FeederStroke`, once per stroke commanded (its three frames: off, on, off) |
| `feeder:<n>\|send_errors` | a feeder frame the PC could not send: the stroke's first frame on the request thread, when `Send-Gantry-Udp` returned false, and the other two in the feeder worker's `catch`, which the journal worker reads from the feeder worker's own synchronized table and writes as the increase since the last line |
| `nozzle:<n>\|vacuum_open_cmd` | `/api/head/valve` with the vacuum turned on, and each nozzle of `/api/head/all-valves` `vacuum_on` |
| `nozzle:<n>\|z_down_cmd` | `Move-NozzleZ`, a move down (steps > 0) whose frame `Send-Head-Udp` reported sent |

`send_errors` counts only what failed on this PC (a bad address, no network): a UDP datagram
that leaves the PC and is lost on the wire, or sent to a subnet with no live port, raises no
error and is counted as sent. A count is the one thing a feeder stroke or a Z move records: it
is never an event of its own.

- **Nothing is recorded per `/api/status` poll or per successful `Zmc-Exec`**, and an
  unsuccessful one at most once per command head every 10 s. The bypasses in
  `Sync-Hardware-State` record a transition, not a state; `zmc.connection_lost` is written when the
  connection is found lost while the gantry is enabled or, with the default `gantry.zmc_lost_stops`,
  while the machine is armed, which is when that bypass changes anything.
- **The three ZMC bypasses are recorded. With the default `gantry.zmc_lost_stops`, and the machine
  armed or the gantry enabled, each also enters the safe state first.** With the flag false the server clears `gantry_enabled` (and `datum_set`, where the gantry
  was enabled) and leaves `armed` as it was (`armed_left`); it clears no feeder queue and sends
  nothing to the drives, because it cannot reach the ZMC. A ZMC that accepts a connection and
  then does not answer gives a `zmc.connected` and a `zmc.not_answering` at most every 10 s,
  the connect throttle.
- **`wdog_at_start` is a read-only `?WDOG` query**, whose syntax is not verified on this
  controller; it is recorded and never acted on. It is the one query the server makes at start
  that it did not make before step 5. *(step 11)* When the start block ran, it is the `?WDOG` that
  block read BEFORE its stop, so it is the state as found; `WDOG=0` would have cleared it. It is
  read here only when the block did not run.
- **`wdog_cleared` and `feeders_rested` (production-cycle step 11)** say what the server sent
  before its listener started, and nothing else at start is sent. When the ZMC was connected,
  `?WDOG` (read, as found), `RAPIDSTOP(2)`, a 300 ms wait and `WDOG=0` went to it; `wdog_cleared`
  is true only when `WDOG=0` returned 0. Then `01<n>k` went to each of the 80 feeders on the gantry
  board, and a frame whose first send failed was sent once more. `feeders_rested` counts the frames
  that left this PC (the boards acknowledge nothing, so it is not a count of what they received).
  Both are `false` and `0` when that block did not run. No vacuum or head frame is sent at start,
  and the start block never relinks Y2.
- `frames_sent` lists the commands the stop sent, in the order sent: the ZMC's only while it was
  connected, since `Disable-Drives` sends nothing otherwise; the homing watch's own
  `RAPIDSTOP(2)` first; then `RAPIDSTOP(2)`, `WDOG=0` and, when `Lock-Gantry` found Y2 unlinked
  and relinked it, `BASE(2)`, `AXIS_MODE=0`, `CLUTCH_RATE=1000000` and `CONNECT(<ratio>, 1)`,
  which gear Y2 to Y1 again with the drives off; then the four UDP frames. The read-only
  queries (`?LINK_AXIS(2)` and the like) are not listed. Nothing acknowledges any of them.
- **One STOP during homing enters the safe state twice.** The homing watch takes the STOP
  (`safe_state` `Software STOP`, then `stop.software`), and the homing route, finding its step
  ended by it, calls `Enter-SafeState` again with `Stopped by the operator during …`. That is
  what the server does, unchanged. The second record carries `follows_stop` = true (the server
  notes the request in which `Invoke-SoftwareStop` ran), and the store keeps it as a `warning`
  with its cause, out of `v_stop` and the stop count, so one press is one stop.

What did not change: every stop runs the same actions in the same order; every refusal, answer
and return value is the same (`Test-EncoderLimits` exactly `$false`, `Test-StopRequested`
exactly `$true` or `$false`, `Try-ConnectZmc` exactly one bool); the ZMC-stopped-answering
line in the server log still carries the ping status, now kept for the record as well. From
step 6: `Zmc-Exec` returns the same text whatever the code; the cross-origin answer is the same
403 and still ends the request; each settings route, `Write-CalibFile`, `/api/job/save` and the
reset answer as before; `Add-FeederStroke` and `Move-NozzleZ` send the same frames and return
the same, and the feeder worker's loop carries on after a frame it could not send exactly as
before. `scripts/test_event_log.ps1` checks each of these.

Production-cycle plan step 6 (2026-10-19) adds no event kind and no cause, and three things a
reader will see differ. (1) The busy refusal (`refusal`, text `Busy: the gantry is <what>. Only STOP
is served until it finishes.`) now names what holds the thread in `data.during`: `homing`,
`head_reset` (the same watch serving `/api/head/z-home`), `parking`, `moving to the bottom camera` or
`purging`. Its Persian title, which still reads as the machine being busy with Home, is not changed in
this step: the title and its row above are not rewritten here, and `data.during` is the field that says
what was running. (2) A STOP served during a park, a bottom-camera move or a purge is recorded as the
other STOPs the watch takes: a `stop.software` with `data.via` = `homing_watch_stop` and a
`safe_state` with cause `software_stop`. The `via` name is the watch's, not the work's. `VIA_902` reads
`homing_watch_stop`, so such a STOP is still an operator STOP (902). A disarm taken in the same wait is
recorded with `data.via` = `homing_watch_disarm`, which `VIA_902` does not read: it is a `stop.software`
without fault 902, with cause `software_stop`, as a homing watch's disarm already was (step 5; decision
(a) in the review paragraph below). The closing frame of a blow the STOP closes is listed in its `frames_sent` as `00<n+12>q head`, for nozzle 3 as `0015q head`.
(3) A purge refused for its time (`Purge ms must be a whole number from 20 to 300 - nothing was sent.`)
is a `refusal` with cause `request_invalid`, and no frame is recorded because none was sent. A park
or bottom-camera move that times out still records its `safe_state` with cause `move_timeout`.

Review of steps 6 and 7 (2026-10-19, commits `fd6f037` and `57c5677`). The corrections are in the commit
"Review fixes for production-cycle steps 6 and 7", and neither commit is rewritten. Four things above are
corrected or added here.
- **Item (2) is corrected.** Only `homing_watch_stop` carries fault 902, and never `homing_watch_disarm`,
  as the step 5 rule says. A disarm taken in a park, a bottom-camera move, a purge or a homing wait is a
  `stop.software` with `data.via` = `homing_watch_disarm` and cause `software_stop`, and no fault code.
- **Decision (a), awaiting the owner's confirmation: a disarm in a wait is a software stop.** The drain
  records the same disarm as `operator_disarm`, which the store shows in category arm and does not count as
  a stop. The two rules differ in the stop count, depending on whether a wait was running. The owner may
  prefer the drain's rule for all disarms, which would also change the homing watch's records from step 5.
- **Decision (b), awaiting the owner's confirmation: a foreign STOP is refused in a wait, as in the drain.**
  A request from another origin (an `Origin` other than this server's, a `Sec-Fetch-Site` other than
  `same-origin` or `none`, or an OPTIONS) is answered 403 `Forbidden: cross-origin request` when it is taken,
  and recorded as `request.forbidden`. Before this review a wait served such a STOP. A page on another origin
  can no longer stop the machine during a wait; the operator's own STOP is not affected.
- **Records made outside a request carry request number 0.** A request queued before a STOP and refused as
  superseded is a `refusal` with its own text, which no rule names, so the store files it as `refusal_other`.
  A queued cross-origin refusal carries the refused request's path, and the listener's failures (route
  `listener`) and the tick's (route `tick`) carry their route. All three carry request number 0, so none is
  taken for the request before it. The plan's sentence that a request taken by `Test-StopRequested` is returned by the next
  pass is not what was built: the wait answers what it takes (a STOP is served, a status poll is answered,
  anything else is refused busy), and the next pass serves only what a wait left pending. The plan file is
  outside this repository and is not edited here.

## What the launcher records

From journal plan step 8, `Launch-SMT-Studio.ps1` (the "SMT Studio" desktop shortcut) keeps a
spool of its own, `<data root>\spool\launcher-<yyyymmddThhmmssZ>-<boot>.jsonl`, in the v1
format: src `launcher`, `boot` a new GUID (32 hex digits) at every launch, `seq` contiguous from
1. Each line is formed, given its number, and appended by `Write-LauncherEvent`, which opens the
file per line (`FileMode.Append`, `FileOptions.WriteThrough`, shared for reading), writes it,
calls `Flush($true)` and closes it. A fragment left by a torn write gets a newline first, so it
stays a line of its own. The number is spent once the line is formed, so a line that never
reached the disk shows as a `journal.gap`. A line over 1 MB, or data that cannot be written as
JSON, is replaced by `{journal_note}` saying why. Times are written in the invariant culture,
so a Persian-calendar Windows still writes a Gregorian `t`. `mono_ms` is the launcher's own
`Stopwatch`. Every failure is kept and swallowed: the launch is never refused because of the
journal and never waits for the journal service. It does wait for each of its own lines to reach
the disk, which is the point of writing them through: a data folder that is slow to answer (an
unreachable network share, where Windows waits tens of seconds) delays the launch, and at the
window's close it delays the kill that follows the disarm POST, by as long as each write takes.
The spool is set up once the splash shows, so such a delay is one the operator can see.

⚠⚠ Like every part of the journal, this is a **record, not a safety function**. In particular
the disarm at the window's close is the software's disarm, and `disarm_post` = `ok` means the
server took the request, never that a drive switched off. The standing residuals are unchanged:
a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected;
the vendor boards acknowledge nothing; no software stop reaches the head board's Z lifts or
rotations, and the effect of 106r on a Z lift is unproven.

The launch, in order:

1. The data root (`Get-DataRoot`: `SMT_DATA_ROOT` made a full path, a relative one taken from
   the code folder; one that is not a usable path, or none, gives `<code folder>\data`), before
   anything else; the launcher's spool once the splash shows.
2. `Stop-Ours` stops what an earlier session left running from this folder: the server
   (`webui-server.ps1`), the camera service (`camera_service.py`) and, from step 8, the journal
   service (`journal_service.py`), all by `Stop-Process -Force`, matched by their command lines,
   so whichever launch started them. What it stopped is recorded as `stopped_at_start`. ⚠ This is
   a kill without a disarm, as before step 8: SMT Studio started while it is already running
   kills the running session's server, armed or not, and leaves the gantry as the ZMC was last
   told.
3. Port 8080 held by another program: `launcher.session_end` {`ended` = `port_busy`, `port`,
   `port_owner_pid`, `stopped_at_start`} with `msg` `start failed: port_busy`, `spool.close`,
   then the message box, exit 1.
4. `Invoke-LogRotation` moves each non-empty `logs\server.log`, `server.err.log`, `camera.log`,
   `camera.err.log`, `journal.log` and `journal.err.log` to
   `logs\old\<base>-<yyyyMMdd-HHmmss>.log`, named by its last write in UTC (that is, when its
   session ended), with `-1`, `-2` ... when the name is taken, and keeps the 30 newest of each
   base there, ordered by that name. Before step 8, `Start-Process` redirection overwrote a
   crashed session's log at the next start. It touches no other file: not an empty log, not a
   file under any other name in `logs\`, and in `logs\old` only names of exactly that form. What
   it moved, removed and failed to do is recorded as `rotation`.
5. The journal service, first (*The journal service*): hidden, `pythonw.exe journal_service.py
   --data-root <data root> --code-root <code folder>`, stdout to `logs\journal.log`, stderr to
   `logs\journal.err.log`, with no readiness gate. Then the camera service as before, and then
   the server, now given `-DataRoot <data root>`. A path with a space, a quote or a trailing
   backslash is quoted as Windows splits a command line (`ConvertTo-LauncherArg`).
6. `launcher.start`, once the three are started and before the wait for the server.
7. The wait for `/api/status` (40 s), as before. The server gone before it answered:
   `launcher.session_end` {`ended` = `server_exited`, `ps_pid`, `exit_code`}; no answer in 40 s:
   {`ended` = `server_timeout`, `ps_pid`, `waited_s`}; each with `msg` `start failed: <how>`.
   Each is followed by `Stop-Started`, which kills exactly the server, camera service and journal
   service this launch started, through the `Process` objects its own `Start-Process -PassThru`
   returned, each made to keep its process's handle right after its start (`Open-ProcessHandle`),
   so never a process another launch started, nor one that took a reused PID; then
   `spool.close` {`stopped`}, and only then the message box and exit 1. The box is modal and
   may stay up while the operator starts SMT Studio again; nothing runs after it but the exit,
   so it cannot kill what that later launch started. ⚠ The server killed here gets no disarm: it
   never answered `/api/status`, so this launch opened no page on it.
   A server that never started at all (`Start-Process` threw, so there is no process to wait on)
   is `launcher.session_end` {`ended` = `server_not_started`, `ps_pid` null, `error`}, with `msg`
   `start failed: server_not_started`. There is no wait: the box shows at once, after the same
   `Stop-Started` and `spool.close` as the others.
8. The app window. When it closes: `Invoke-DisarmPost` posts `/api/arm?on=0` (5 s, as before);
   `launcher.session_end` {`ended` = `window_closed`, `disarm_post`, `ps_pid`, `server_running`};
   500 ms for the server's journal worker to write the disarm's own records; `Stop-Ours`;
   `spool.close` {`stopped`}.
   If the browser could not be started, the record is `ended` `ui_not_started` (with `error`) in
   place of `window_closed`, and the disarm POST and the kill follow as above. ⚠ No box is shown:
   the operator is not told that the window did not open, and the services are stopped at once.
   Before this, the same close recorded `window_closed` for a window that had never opened.
9. No Edge or Chrome found: the page opens in the default browser, nothing waits for it and
   nothing disarms the machine when that tab closes (as before step 8), and the launcher's spool
   ends with `spool.close` {`ui` = `default_browser`, `services_left_running` = true}. ⚠ An armed
   machine then stays armed, the ZMC's drive enable (`WDOG=1`) left on, until someone presses
   STOP or Disarm on a page, or the E-stop; the next launch's `Stop-Ours` kills the services
   without a disarm.

| kind | data |
|---|---|
| `launcher.start` | `python_found`, `pythonw`, `data_root`, `data_root_problem` (`""`, or why `SMT_DATA_ROOT` was not used), `code_root`, `pids` {`server`, `journal`, `camera`; null for one not started}, `pid` (the launcher's own, which the store keeps as the boot's pid), `journal_error`, `camera_error` (`""` when it started), `rotation` {`moved`, `pruned`, `errors`, `keep`}, `stopped_at_start` [{`pid`, `what`}], `port`, `ui` (the browser's path, or `default_browser`), `ps_version`, `is64`, `spool_error` (`""`, or the last failure to write this spool) |
| `launcher.session_end` | `ended`: `window_closed` (with `disarm_post`, `ps_pid` and `server_running`; `msg` empty), `ui_not_started` (the same fields, with `error`; `msg` `the window did not open: <error>`), `port_busy`, `server_exited`, `server_timeout` or `server_not_started` (with the fields above; `msg` `start failed: <ended>`) |
| `spool.close` | `stopped` [{`pid`, `what`}] as `Stop-Ours` returned it at the window's close, or as `Stop-Started` did after a failed start (`[]` for a busy port), or `ui` and `services_left_running` |

`disarm_post` is one of:

- `ok`: the server answered the POST with a success status. That is the `/api/arm` route's
  `Enter-SafeState` "Operator disarmed" (the stop core): the feeders to rest, the vendor boards'
  stop frames (106r to the head; 101n, 102n and 106r to the gantry), then `RAPIDSTOP(2)` and
  `WDOG=0` to a ZMC that is connected. A server waiting in a homing, park, bottom-camera or purge
  wait serves the disarm there as a stop (`stop.software`, `data.via` = `homing_watch_disarm`)
  and answers it too. Nothing acknowledges any of it.
- `timeout`: no answer within 5 s (Windows PowerShell 5.1: a `WebException` with status
  `Timeout`; PowerShell 7: `TaskCanceledException`, with or without a `TimeoutException` inside;
  the launcher cancels no request itself). The server is then killed regardless, as before step
  8, so the gantry is left as the ZMC was last told.
- `error: <message>`: anything else, on one line, at most 300 characters: the server answered
  with an error status, or it was already gone (connection refused).

`launcher.session_end` is a `warning` when `disarm_post` is there and not `ok`, and `info`
otherwise (*What is recorded*). The launcher's session ends with `spool.close` at every end, so
it never counts as an unclean boot; the server's and the journal service's sessions, which
`Stop-Ours` kills, still do (*What can still be lost*).

What step 8 changed in what the launcher does, beyond recording: the 500 ms wait between the
disarm POST and the kill (before, the kill came at once); the journal service as a third
process, started first and stopped with the others; the log rotation; a failed start's stop
(before, a server that exited while starting stopped nothing and left the camera service
running, and a server silent for 40 s was followed by the message box and then `Stop-Ours`,
which, matching by command line, could kill what a later launch had started meanwhile; now both
run `Stop-Started` on what this launch started, before the box, each started process's handle
kept from its start by `Open-ProcessHandle`); the spool closed before every failed start's
message box; the `-DataRoot` argument and a data root that is always a full
path; and the browser's path is looked up before the wait for the server instead of after it.
The disarm POST itself, its URL, its 5 s timeout and the `Stop-Ours` kill after it are
unchanged, and the launcher sends nothing to the machine.

Merge note, 2026-10-21 (journal step 8 merged with production-cycle plan step 10). Two things above were written before the
launcher also posted a STOP to the server's second stop door, and are not the whole of the close any more: the close's order
(item 8 above) and "the launcher sends the machine nothing new". At the window's close the launcher now first POSTs
`http://localhost:<Port+1>/stop` (2 s, no `Origin`, in a `try` of its own: a door it cannot reach does not stop the rest), and
only then does what item 8 says: `Invoke-DisarmPost` (5 s, also in a `try` of its own at its call site, as
`scripts/test_stop_sentinel.ps1` reads the launcher's syntax tree for it), `launcher.session_end`, 500 ms, `Stop-Ours`,
`spool.close`. The launcher records nothing about the door's POST: a door it could not reach leaves no launcher record, and a STOP
the door accepts is journalled by the server (`safe_state` with cause `sentinel_stop`, and `stop.software` with `data.via` =
`sentinel`; *Where the production-cycle plan was silent (step 10)*). The disarm POST, its URL, its 5 s timeout and the kill after
it are as step 8 left them; what changed is that the disarm no longer goes first, and that a door that does not answer costs up
to 2 s before it. A data folder that is slow to answer still delays neither POST, since the launcher writes nothing between
the window's exit and the disarm's result. The by-hand smoke test below was written without the door's STOP: its step 5 now also
finds that STOP's rows in the session's events, ahead of the disarm's own `safe_state`. It has not been run since the merge. The door's STOP at each close also counts as one stop in the
record, and the disarm that follows does not: see the merge note on the stop count above.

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
| `stop.software` with `data.via` = `api/stop` or `homing_watch_stop` | 902 `OperatorStopRequest` | "the operator pressed the software stop in the UI": the STOP button, served by `/api/stop` or, while a homing search, a park, a bottom-camera move or a purge is waiting, by that wait (recorded as the homing watch; item (2) of the review of steps 6 and 7 above) |
| `safe_state` with cause `following_error` | 203 `AxisFollowingError` | the dormant encoder following-error safe state |
| every other event, every `zmc.*` event included | none | no contract code means it exactly |

- **102 `LinkTimeout` is never attached to a ZMC link loss.** The contract defines 102 as "no
  valid frame from the MCU", with an EmergencyStop / ImmediateStop policy. The server's ZMC
  bypasses are warnings, and with the default flag their stop is the `safe_state` row (cause
  `zmc_lost`, `zmc_not_answering` or `zmc_restarted`), so that mapping would invent a classification.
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
  code folder must not be under OneDrive or a redirected Desktop or Documents folder. In effect
  for the server's spool from step 5, where the server's `-DataRoot` parameter overrides both.
  From step 7 the service takes `--data-root`, else `SMT_DATA_ROOT`, else `<code folder>\data\`,
  shows the folder in its health report, and warns `data_root_risky` for a UNC, OneDrive,
  network or removable one. From step 8 the launcher resolves it once by the same rule, made
  a full path (a relative `SMT_DATA_ROOT` taken from the code folder; one that is not a usable
  path falls back to `<code folder>\data\`, and `launcher.start` says why in
  `data_root_problem`), and passes it to both, so under the shortcut the server's `-DataRoot`
  and the service's `--data-root` always name the launcher's folder, and `launcher.start`
  records it as `data_root`.
- **A journal that cannot write only warns.** *Default, the owner may change it.* When the
  journal or its spool cannot write, the page shows a Persian banner saying why and what clears
  it. No command is refused and no button is disabled. **This deviates from the contract**,
  whose `EvidenceWriteFailure` (503) policy is a ControlledStop, and the deviation stands
  pending hamed's word. The alternative on offer is to refuse to START the next board (never a
  STOP, a disarm or a jog), and only while events are actually being dropped. In effect in the
  server from step 5: a spool it cannot write is reported in `/api/status` (`journal.state`
  `error`) and refuses nothing; from step 9 the page shows it as the `spool_error` banner and
  disables nothing. From step 7 in the service: every
  failure it meets is a warning in `/api/health`, and it refuses nothing on the machine; it could
  not, since it talks to nothing but its own files. A POST its spool refuses is answered 503
  `spool_error`, which the page is to keep in its outbox and post again. From step 8 in the
  launcher: a spool it cannot write costs its own record and nothing else, the launch goes on
  and no message box is shown; the failure is kept, and `launcher.start` carries the last one as
  `spool_error` when a later line does reach the disk. A journal service that cannot be started
  (no `pythonw.exe`, or `Start-Process` failing) is recorded in `launcher.start` as
  `journal_error`. One that starts and then exits at once, because `journal.lock` is held
  (exit 3) or the data folder cannot be used (exit 1), says so in one `{"ok": false, "error":
  ...}` line in `logs\journal.log` (its stdout), since nothing waits for it; a running service's
  own log lines, a database that did not open among them, are in `logs\journal.err.log` (its
  stderr). Neither stops anything.
- **Shifts.** *Default, the owner may change it.* A from 07:00, B from 15:00, C from 23:00,
  Tehran time. A shift belongs to the local day it started on, so shift C of 19 October runs
  into the morning of the 20th. In effect from step 3 in `production_report`; the setting
  `shifts` replaces it, and from step 7 `/api/settings` sets it.
- **No second backup target.** *Default, the owner may change it.* Backups stay on the
  machine PC's own disk until hamed names a second one (a USB stick or a second disk) for
  `backup_mirror_dir`. Until then the journal's health reports warn that the backups live on
  one disk: they survive bugs and a corrupt database, but not a failed disk. In effect from
  step 3: every `backup_now` without a mirror reports `mirror_unset`. From step 7 the health
  report shows `mirror_missing` with `reason: unset` and the `mirror_unset` text, and
  `/api/settings` names a folder.

### Where the plan was silent (step 2)

Implementation choices taken in step 2, each the conservative one. Each can change with a
`CLASSIFIER_VERSION` bump or a migration, never by editing stored rows by hand.

- The refusal fallback is `refusal_other`, and the refusal group for a homing cycle stopped
  midway is `homing_aborted`: a cause is its own primary key, and `other` and `homing_failed`
  are the safe-state causes.
- A homing cycle's own failures are `homing_failed` even when the text names Y2, and the head
  reset's operator stop is `head_reset_stopped`; `y2_unlinked` is the monitor's LINK_AXIS
  check. The cause says where the stop came from; the text keeps the detail.
- The severity adjustments listed under *What is recorded* beyond `head.reset` (a failed
  disarm at session end) and the disarm shown under ARM. The ZMC bypass kinds are never a
  stop.
- `counters` lines are stored as events as well as summed, so that a re-read cannot count them
  twice.
- An event with empty `data` stores NULL; an unknown kind gets severity `notice`; a production
  line with neither `finished_ms` nor `started_ms` goes to `bad_line`.
- `run.paused`, `run.resumed` and `cycle.place` are stored as events only: the `run` table has no column for them (and, from
  production-cycle step 18, neither has it a value for a `run.end` that says `stopped` or `interrupted`). A `run.end`
  that arrives before its `run.start` (an outbox retry) makes a row the start then completes:
  the start's kind and day replace the end's guesses, so the order does not matter.
- Three Persian health texts beyond the plan's banner list, in the same form (why, and what
  clears it): `mirror_unset` (no second backup target named yet), `bad_lines` and `db_foreign`.

### Where step 2 reads the plan more strictly (after review)

- **Finishing a file.** The plan finishes a file "when a newer file of the same src exists and
  this one has not grown for 10 s". "Newer" is read as what the ingester saw (another file of
  the producer seen growing since), and the 10 s on its own monotonic clock; the file times,
  with 120 s, stand in only until it has seen a file grow. A file name's stamp is never used:
  a PC that booted with a dead CMOS battery names its live file 2019 and would otherwise have
  it finished, and the crashed session's hint pinned on the live one.
- **Gantry enabled time** reaches the plan's "closes at `boot.last_ms` for a boot that ended
  uncleanly" step by step (see *How the store reads the spools*), so a finish adds nothing,
  and a clock that jumps cannot turn minutes into years.
- **Times.** A time outside 1980..2100 is a bad line rather than a row, so a unit error can
  never stop the lines after it.
- **Titles** state what the server asked for or saw, and the ZMC bypass kinds are warnings,
  never stops (see *What is recorded*).

### Where the plan was silent (step 3)

Implementation choices taken in step 3, each the conservative one.

- **One production day for both groupings.** A day starts with the first shift (07:00 by
  default), so a run started at 02:00 counts on the day before in `group=day` as well as in
  `group=shift`, and a day's total is the sum of its shifts. A calendar-midnight day would have
  counted shift C in two days.
- `production_report` takes one `kind`, `production` by default, and never mixes route tests
  into production figures. It gives a row only for a day or shift that has a run.
- The summary's stops come from `v_stop`, which leaves out the `stop.software` request; the
  requests are counted apart.
- `usage` shows the gantry's enabled time in hours, and every other counter as a count.
- `config_version` returns the recorded content pretty-printed: the sha256 names the file as it
  was read, and its original spacing is not kept.
- **Exports are refused, never cut.** Over 100,000 rows raises `TooManyRows`; a cell over
  Excel's limit is cut at 32,000 UTF-16 code units and ends in `…`, so the cut shows (*Where the
  plan was silent (step 11)*). The
  `production`, `runs` and `usage` exports carry their own notes after the safety note. The
  workbook of each view follows the same rules, row limit included.
- **`backup.done` and `backup.failed` can both be written** for one backup: done when the
  database copy was verified, and failed once per stage that failed (a mirror, the archive).
- **Retention counts days and months that have a backup**, not calendar age, so a machine left
  off keeps its last 14. Configuration archives keep 30 such days plus the newest of every
  month, without a limit on months. Pre-migration backups are never pruned. The mirror is
  pruned the same way.
- Backup and archive names carry **UTC**, as the plan's `<utc>` names do, so a clock change
  or a day boundary in Tehran never reorders them.
- **Below 500 MB free, no backup is written** (`disk_space`, with the `disk_critical` banner):
  a backup that fills the disk would stop the spools.
- **A named mirror that is not there is never created** (`mirror_missing`).
- The configuration archive is made even when the database copy failed, and is read back before
  it is kept. A JSON file caught mid-write is read again before it is archived as read.
- `journal.lock` exists from this step, because the command line needs it; the journal service
  takes the same lock (step 7). A held lock is exit 3 with nothing written.
  `DataLock.acquire(wait_s)` can try again for a while, for Windows, where the lock of a killed
  holder is freed late; the command line does not wait.
- **`check_db(path)`**, which the plan does not list: `PRAGMA quick_check` through a read-only
  connection, answering ok, damaged (with why), or no verdict when the file could not be
  checked (none there, locked). It is the corruption probe the journal service runs at start
  before it calls `recover()` (step 7).
- **A backup's sidecar is renamed after the file it describes**, and the configuration archive
  and mirror copies follow the same order, so a failed rename never pairs a file with another
  file's sha256.
- **A configuration file that stays unreadable** is named in the MANIFEST and the archive is kept
  with the others; one sharing violation never loses the day's archive. The missing file is
  still a `config` failure, so the day's record says the archive is incomplete.
- **Retention that fails is its own stage**, in `backup\` and in the mirror, and goes on past
  the file it could not remove.
- The `params` export decodes the JSON values, and the `usage` export labels the count since
  a reset as counted from the reset's hour (see *CSV export*).
- `recover()` passes over a backup made by a newer version or one that fails its check, and
  takes a pre-migration backup when it is the newest that verifies. It moves the side files
  (`-wal`, `-shm`, `-journal`) aside before the main file.
- A rebuild with no backup re-reads the spools and `production-log.jsonl`. `vision-cal\` is
  re-read by the journal service's index (step 7), not by `recover()`.
- `db.recovered`'s Persian title is «بانک سوابق بازسازی شد» rather than «بانک سوابق از پشتیبان
  بازسازی شد», because a rebuild with no backup writes it too.
- Two Persian health texts beyond the plan's banner list, in the same form: `db_rebuilt` (no
  usable backup, rebuilt from the spools) and `migration_edited` (an applied migration's text
  changed since; the database still opens, and the migration is not run again).
- `backup_now` and `recover` write their events through the spool they are given, else through
  a `journal` spool writer of their own that they close at once. `journal_client` is loaded from
  beside `journal_store.py`, since `python -I` leaves that folder off the import path.

### Where the plan was silent (step 5)

Implementation choices taken in step 5, each the conservative one.

- **The data root also honours `SMT_DATA_ROOT`** when `-DataRoot` is not given, as
  `journal_client.data_root()` does; the plan names only the parameter and the code folder.
- **A failed write keeps its numbers.** The worker writes the same batch again rather than
  spending the numbers as `journal_client.py` does, since the store keeps the first copy of a
  number; nothing is lost and nothing is doubled.
- **The shutdown wait comes last.** `server.stop` is queued as soon as the loop ends, but the
  worker's wait of at most 1 s comes after the existing feeder-worker shutdown and `ZMC_Close`,
  so the journal does not delay them.
- **`frames_sent` is what was sent**, not the plan's fixed list: the ZMC's frames only while
  the ZMC was connected, the homing watch's own `RAPIDSTOP(2)` ahead of them, and the Y2 relink
  `Lock-Gantry` sends after `WDOG=0` when it sends one. The plan's
  `Invoke-SoftwareStop` parameter `$via` is joined by `$path`, the request that asked for the
  stop, which the homing watch knows and the route of the request being served does not.
- **Messages say what the server did.** `stop.software` and the three ZMC bypass kinds carry a
  `msg` stating what was sent or which of the server's own flags changed, and keep the text the
  page was shown in `data.shown`: the page's "ZMC axes stopped and disabled" and "SAFE STATE:
  ZMC connection lost" would otherwise be recorded as claims.
- **`Send-Refusal` records before it answers**, so a refusal whose answer fails (the page went
  away) is recorded, with the failure's own `server.exception` after it.
- **`config.file_unreadable` also when `machine-state.json` is missing**, as the plan says
  ("when it is not ok"), with `data.load` saying which; a file that parses to nothing is
  `unreadable` rather than `ok`.
- **The worker's health has two more checks**: a worker that has not looped for 5 s, or has not
  started 10 s after the server, makes `journal.state` `error`.
- **A count with a name the store would refuse is not counted** (`Add-JournalCount` checks the
  item and metric patterns and refuses a negative or non-finite number), so one bad name cannot
  turn a whole `counters` line into a bad line.
- **The two existing tests that take named functions out of the server**
  (`test_safe_state_output.ps1` and `test_calibration_file.ps1`) now take `Write-Journal` too,
  because the functions they test call it; with no journal set up there it returns at once.

### Where step 5 changed after review

- **One STOP during homing is one stop.** The homing watch takes the STOP and the homing route
  then enters the safe state again for it (`Stopped by the operator during …`), as it did
  before; what the server does is unchanged. The second `safe_state` carries `follows_stop` =
  true, from the request number `Invoke-SoftwareStop` notes (`$journalStopReq`), and the store
  keeps it as a `warning` with its cause, out of `v_stop` and `machine|stops`
  (`CLASSIFIER_VERSION` 2 applies this to rows already stored).
- **`frames_sent` lists the Y2 relink.** `Disable-Drives` calls `Lock-Gantry` after `WDOG=0`,
  which can send `BASE(2)`, `AXIS_MODE=0`, `CLUTCH_RATE=1000000` and `CONNECT(<ratio>, 1)`.
  `Lock-Gantry` notes what it sent (`$journalRelinkSent`, which `Disable-Drives` empties first)
  and the stop lists it. Its read-only queries are not listed.
- **The worker's own lines come after the backlog.** The plan writes `log.gap` first. A line
  formed while events were still queued was stamped later than they and put ahead of them, so
  a file's times went back and the store counted that stretch of enabled time twice. Now
  `log.gap`, `counters`, `alive` and `spool.close` are formed only once the queue is empty and
  stamped no earlier than any line before them, so `log.gap` follows the events queued while
  the disk refused. The store also takes a line behind on the monotonic clock as no step.
- **The counts go out with a stop.** The batch that writes a `stop.software` or a `safe_state`
  also writes the `counters` line, so the counts up to the launcher's disarm at a close are not
  left for a 10 s cycle that the kill cuts short.
- **The loss window at a close is stated as built** (*What can still be lost*): the launcher
  does not wait after its disarm POST, so the 500 ms the plan gives it is not there.
- **`during` names what was running.** The homing watch also serves `/api/head/z-home`'s head
  reset, whose busy answer still says homing; the record says `head_reset` there.
- **`head.reset` comes after the safe state** when a STOP ended the Reset homing cycle's head
  reset (`Write-JournalHeadReset`, called after the route's `Enter-SafeState`), so no hook
  comes before a stop action.
- **Every `Write-Journal` call names its kind as a constant**, checked from the parse in
  `test_event_log.ps1` and in either quote style in `test_journal_store.py`, so the checks that
  each kind is registered and none is an E-stop kind cannot miss a call they cannot read.

### Where the plan was silent (step 6)

Implementation choices taken in step 6, each the conservative one.

- **Send errors are counted per feeder**, as `feeder:<n>|send_errors`. The plan's
  `feeder:*|send_errors` is a name the store refuses (`*` is not a subject, and a feeder needs
  its number), and one refused name turns the whole `counters` line into a bad line. The feeder
  worker therefore keeps a synchronized table, feeder → total, rather than one number, and the
  journal worker writes the increase since its last line.
- **The stroke's first frame counts too.** It goes out on the request thread, not through the
  feeder worker, so `Add-FeederStroke` keeps `Send-Gantry-Udp`'s answer (instead of discarding
  it with `Out-Null`, which behaves the same) and counts a `send_errors` when it was false.
- **`send_errors` has a row title of its own** in `journal_store.USAGE_METRICS`, «فرمان فیدر که
  از این رایانه فرستاده نشد (خطای ارسال)»: the feeder frames this PC did NOT send, so the
  maintenance view cannot read it as strokes. The fixed note above that view (`USAGE_NOTE_FA`)
  is the plan's text and is unchanged. (After review: the step first left it unlabelled.)
- **`Add-JournalCount` checks names as the store does**: case-sensitive (`Feeder:3` would be a
  bad line there), and a nozzle or feeder needs its number within the store's ranges (nozzle
  1 to 12, feeder 1 to 80). Step 5 checked the patterns without case or range. It also refuses
  a fraction of a count (after review): only a duration, a metric ending in `_s`, may hold one,
  and the store refuses the whole `counters` line otherwise.
- **The rate limit hands back what it held** through a `[ref]` parameter, its key table is
  bounded at 256 keys plus `overflow`, and what is still held when the loop ends goes out with
  `server.stop`, so nothing held back goes uncounted. It is the main thread's alone, as
  `Zmc-Exec` and the cross-origin check are.
- **`zmc.execute_error` adds `head`** (the key it was limited under), and `error` for a call
  that threw. A command not sent because the ZMC is not connected is never recorded: nothing
  was asked of the controller.
- **`request.forbidden` adds `method`** (an `OPTIONS` preflight is refused too) and is recorded
  before the 403 answer is written, as `Send-Refusal` records before its answer.
- **`config.changed` adds `section`**, the `machine-state.json` section the values live in, and
  names each value as the file does. The datum check's renumber adds `asked` and `confirmed`
  and is recorded as a change as well as the refusal the route answers with. The gantry-board
  init records `frames_commanded` and `acknowledged` = false: what was sent, not what the board
  took.
- **`calibration.saved` adds `file` and `previous_kept_as`**, and `job.saved` adds `file`. The
  job is hashed on the request thread: an operator's save, never on the stop path.
- **The reset reads the counters it replaces** inside a `try`, so a file it cannot read gives
  `previous` = null and the reset goes on as before. It adds the new `since`.
- **A vacuum open is counted when it is commanded**, as the route sends it, whatever
  `Send-Head-Udp` answered (the routes leave that answer as they found it). A Z down is counted
  only when `Send-Head-Udp` reported the frame sent and the move was down.
- **Found while adding the hooks, not changed here**: `/api/motion/profile` lets a `NaN` query
  value through its range checks (a comparison with `NaN` is false). Refusing it would change
  what the server accepts, which this step does not do. Its record is safe (after review):
  PowerShell 5.1's `ConvertTo-Json` writes a `NaN` or an infinite number bare, which is not
  JSON and would make the store refuse the line, so the worker writes such a line again from a
  copy with each one as the string PowerShell 7 writes (`"NaN"`, `"Infinity"`, `"-Infinity"`);
  the event's own data is not changed.
- **`test_calibration_file.ps1` also takes `Add-JournalCount`** out of the server, as it took
  `Write-Journal` in step 5, because `Move-NozzleZ` now calls it; with no journal set up it
  returns at once.
### Where the plan was silent (step 7)

Implementation choices taken in step 7, each the conservative one.

- **`mirror_missing` for a folder never named.** The plan lists `mirror_missing` and the owner's
  default is "no second folder until hamed names one", so health shows `mirror_missing` with
  `reason: unset` and the `mirror_unset` text, which says what is true: nothing is missing, none
  was named. `reason: not_there` and `reason: copy_failed` use the `mirror_missing` text.
- **The lock is tried for 5 s** (`--lock-wait`) before exit 3, because Windows frees a killed
  holder's lock late; `--lock-wait 0` is the plan's single non-blocking try. `--port 0` picks a
  free port, for the tests, and the bound port is printed on stdout.
- **Requests without an Origin** (a local program) are accepted, as camera_service accepts
  them; a browser sends one with a POST. One without an Origin that a browser marked with a
  `Sec-Fetch-Site` other than `same-origin` or `none` is refused like a foreign Origin.
  **A foreign `Host`** is refused 403 `host_refused`, which the plan does not list: it closes DNS
  rebinding, and a page that reaches the port that way is not the console.
- **Every POST is checked as the store will check it** before it is spooled, so a POST that
  would become a bad line is refused instead: `journal_store.parse_line`, data no deeper than 100
  levels, no whole number beyond SQLite's INTEGER (400), and a `uid` already recorded with another
  body (409 `uid_conflict`, which the plan does not list). The last needs a readable database and
  the first POST already ingested; otherwise the store keeps the first and quarantines the other.
- **Every answer is JSON**, the HTTP layer's own refusals included (no HTML page). A query
  parameter given twice counts with its last value, except the events filters that take several;
  a search phrase is at most 200 characters, and a number SQLite cannot hold is 400, not 503.
- **The page posts only what the plan gives it.** `/api/page-event` takes `run.start`,
  `run.end` and `run.paused`, and nothing else, so the page can never write an arm, a stop or a
  safe state. `/api/settings` takes `shifts` (checked with `parse_shifts`) and
  `backup_mirror_dir` (an absolute folder or null; it is not created, and not required to be
  there when it is named, since a USB stick may be out).
- **`uid`** is required for a measurement, a page event, a note and a usage reset, and minted
  by the service for a setting, which is idempotent. A note is 1 to 4000 characters and may name
  a subject; a usage reset's action defaults to `reset`.
- **`/api/backup/now`** answers 409 `backup_busy` while a backup or a recovery runs, 503
  `backup_failed` when no verified copy was made, and 200 for a verified copy whose mirror
  failed, with that failure listed. A scheduled backup that failed is tried again after an hour,
  not every minute. A backup whose name is dated after the clock (more than 5 minutes ahead: a
  CMOS reset, a wrong date corrected) does not count as the newest, so one is taken under the
  clock as it is, and not one at every tick. A clean end waits up to 60 s for a running backup.
- **The config watcher's first sight is a baseline**, with no changes, because nobody changed
  anything; a file that appears while it watches has every value new. A deleted file is no
  event (no kind records one) and shows in health as `absent`. A `cam_*` or `bcam_*` key that
  disappears counts as gone to null. More than 2000 changed paths are counted
  (`changes_omitted`), not listed. Against a database made by a newer version, the latest
  version is read read-only, so a change is still recorded with what it changed.
- **The vision-cal index** checks only that a file name has an id's form, and reports a record
  whose file changes after it was indexed instead of overwriting the row. It reads every record
  again after a recovery.
- **Recovery is not repeated in a loop, and not given up either.** A database damaged again
  within 10 minutes of a recovery that succeeded stops the writing until a restart
  (`recovery_failed`). A recovery that failed is no recovery: it is tried again after 5 s, 30 s,
  then every 2 minutes. Recovery closes the write connection at once, lets a running backup
  finish, and waits for open reads, asking again at every tick while a long export still reads.
  A read that finds damage asks for recovery too, but only in a database this software writes,
  and so does a backup whose copy fails its check when the live file fails it too.
- **`previous_session_armed`** is cleared by an `arm`, a `safe_state` or a `stop.software` in a
  server session that started after the one that ended armed, which are the "arm, safe_state or
  stop" of the plan. The step's words check only the session before the newest, so a restart
  in which nobody armed or disarmed would clear it; its Persian text (the plan's) promises it
  goes at the first ARM or DISARM, and a session that did neither changed nothing about the
  drives, so the text's promise is what is kept. Sessions are ordered by their first record's
  time.
- **More health codes than the plan's list**, in the same form (why, and what clears it): the
  store's `db_rebuilt`, `db_foreign` and `migration_edited`, and the service's own
  `ingest_failed`, `journal_spool_error`, `db_open_failed` and `recovery_failed`. The two disk
  thresholds can be set through `SMT_JOURNAL_DISK_LOW_MB` and `SMT_JOURNAL_DISK_CRITICAL_MB`; the
  Persian text then names the threshold that was set, not the plan's 2 GB.
- **`tz_mismatch`** compares this PC's UTC offset now with the database's `meta.tz_offset_min`
  (+210).
- **Downloads** expose `Content-Disposition` to the page (`Access-Control-Expose-Headers`), so
  a fetch can read the file name. `/api/config/version` names its file
  `<file stem>-<first 12 of sha256>.json`.
- `/api/events/summary` defaults to today, and `/api/production/report` to today for both
  `from` and `to` (Tehran days). `/api/kinds` falls back to this software's catalogue while the
  database cannot be read, and carries the warning and refusal texts too.
- One request per connection (HTTP/1.0), so no idle connection holds a thread; a chunked body
  is 411 `length_required`. A port that cannot be bound is tried again every second (logged once
  a minute): `journal.lock` keeps a second service out, so trying often is safe, and after a quick
  restart the API is back the moment the old service's closed connections let the port go. On
  Linux only, the socket sets `SO_REUSEADDR`, which there means only "bind past those closed
  connections" and never lets a second socket listen on the port; on Windows
  `allow_reuse_address` stays off and `SO_EXCLUSIVEADDRUSE` is set.

### Where the plan was silent (step 8)

Implementation choices taken in step 8, each the conservative one, and where the code differs
from the plan's words.

- **The launcher closes its spool at every end.** The plan names `launcher.start` and
  `launcher.session_end`; the launcher also writes `spool.close` last, so a launcher session is
  closed and finished and never counted as an unclean boot, which keeps that count for the
  sessions that really ended without a close (the server's and the journal service's, which are
  killed).
- **A start that fails is recorded too**, as `launcher.session_end` with `data.ended`
  (`port_busy`, `server_exited`, `server_timeout`), `msg` `start failed: <how>` and no
  `disarm_post`, so the store keeps it `info` and a search for "start failed" finds it.
  **Open item for the owner:** a failed start, a server that crashed while starting among them,
  is shown under the same title as a normal close ("SMT Studio بسته شد") and is `info`. Making
  it a `warning` needs a classifier change and a `CLASSIFIER_VERSION` bump in `journal_store.py`,
  which step 8 does not make (its files are the launcher and its test).
- **A failed start stops only what it started, before its message box.** The plan says nothing
  of the failed starts. Before step 8, `server_exited` stopped nothing (the camera service was
  left running) and `server_timeout` showed its message box and then ran `Stop-Ours`. With the
  journal service started first, `server_exited` must stop something too, or a failed start
  leaves the service and its `journal.lock` running. But `Stop-Ours` matches every server,
  camera and journal service whose command line names the code folder, whichever launch started
  them, and the message box is modal: an operator who starts SMT Studio again while it is up
  gets a second launch whose services the first one's `Stop-Ours` kills when its box is
  dismissed, the second launch's server too, possibly armed and with no disarm. So both failed
  starts now run `Stop-Started`, which kills only the `Process` objects this launch's own
  `Start-Process -PassThru` returned, and they do it, write `spool.close` and only then show the
  box. Each start is followed at once by `Open-ProcessHandle`, which reads the object's `.Handle`
  so that the object keeps it: `Start-Process` with redirected output creates the process itself
  and hands back `Process.GetProcessById(id)`, an object that holds no handle, so every
  `.HasExited`, `.ExitCode` or `.Kill()` would open the process again by its id (the known reason
  `ExitCode` reads `$null` in Windows PowerShell 5.1 unless `.Handle` was read first). With the
  handle kept, `Kill()` cannot reach a process that later took the id, and `server_exited`'s
  `exit_code` can be read. A busy
  port, where nothing has started, closes its spool before its box too, so a launcher killed
  while its box is up still leaves a closed spool.
- **`Stop-Ours` stays where the plan puts it**, at the start for the leftovers and at the
  window's close after the disarm POST, matching by command line as before step 8. ⚠ So starting
  SMT Studio while it is already running still kills the running session's server, camera and
  journal service at the second launch's start, with no disarm (as before step 8). That is the
  launcher's way of taking the port and the ZMC connection back, and it is recorded as
  `stopped_at_start`; changing it needs the owner's decision.
- **`launcher.start` carries more than the plan's three fields** (`python_found`,
  `data_root`, `pids`): the launcher's own `pid` (which the store keeps as the boot's pid), the
  `journal_error` and `camera_error` of a process that could not be started, the rotation's
  result, what was stopped at start, the port, the UI, the PowerShell version and bitness, and
  the spool's last error. It is written after the three starts, so `pids` is filled, and before
  the wait for the server, so a start that hangs is still recorded.
- **`launcher.session_end` carries `ended` and `server_running`** beside the plan's
  `disarm_post` and `ps_pid`. `ps_pid` is null when the server could not be started.
- **A server that never started, and a browser that never opened, are recorded.** The plan does not
  say what a launch records when `Start-Process` itself throws. The server's start is now in a `try`
  with `-ErrorAction Stop`, and a server that did not start is `server_not_started`, recorded before
  the wait, so its box shows at once. Before this, `$srv` was null, the wait read it as a server
  still starting, and the box came 40 s later saying the server did not answer. A browser that did
  not start is `ui_not_started`. Before this, `$uiProc` was null and the close recorded
  `window_closed` for a window that had never opened. In both cases the close or the failed start
  goes on as it did: the disarm POST, then the kill, or the kill of what the launch started.
- **`Stop-Ours` matches the journal service by `\journal_service.py`**, not by the bare file name. The
  bare name also matched a run of `scripts\test_journal_service.py` from this folder, which a launch
  would have stopped. The launcher starts the service as `"$root\journal_service.py"`, which still
  matches. The server and camera service are matched as before.
- **Open for the owner: the window's close writes `launcher.session_end` before its 500 ms wait and
  the kill.** The plan gives that order, and `scripts/test_launcher_journal.ps1` checks it. A write
  that waits on a slow data folder therefore delays the kill by as long as the write takes (the
  step-8 residuals in `docs/SAFETY-RESIDUALS.md`). Writing the record after the kill would end that
  delay, but it changes an order the plan states and a check holds, so it is left to the owner.
- **The rotated logs are named by their last write, in UTC**, not by the launch's time: that is
  when the session that wrote them ended, and two launches in one second cannot collide (a taken
  name gets `-1`, `-2` ...). Only the six names the plan lists are moved. In `logs\old` only names of exactly the rotated
  form are ever removed, and only the 30 newest of each base are kept there: a file under any other
  name is never touched, but a file of the rotated form is taken to be the launcher's own and is
  pruned, oldest first, once more than 30 exist.
- **`SMT_DATA_ROOT` is made a full path, once.** The plan says `Join-Path $root 'data'` for the
  default; the launcher builds paths by concatenation, because Windows PowerShell 5.1's
  `Join-Path` throws for a drive that does not exist. It resolves every `SMT_DATA_ROOT` with
  `GetFullPath(Combine(<code folder>, value))`: a relative value is taken from the code folder,
  which is the folder the server and the service are started in, and a drive-relative `D:` or
  `D:data` (which `IsPathRooted` accepts, and which the launcher, the server's concatenation and
  the service's `os.path.abspath` would otherwise each read their own way) is resolved here, so
  all three get the same full path. A value `GetFullPath` refuses falls back to
  `<code folder>\data` rather than being passed on raw, and `launcher.start` records the reason
  as `data_root_problem`.
- **The launcher's spool is set up once the splash shows**, not before it: its folder is created
  synchronously, and a data folder on a slow or unreachable share would otherwise hold the launch
  with nothing on the screen, inviting a second double-click.
- **The journal service's stderr goes to `logs\journal.err.log`.** The plan names only
  `logs\journal.log`; `Start-Process` cannot send both streams to one file. The service's stdout,
  so `logs\journal.log`, carries its JSON lines: the `listening` line once it listens, or the
  one `{"ok": false, "error": ...}` line of a start that failed (exit 3 for `journal.lock` held,
  exit 1 for a data folder it cannot use). Its running log, a database that did not open among
  it, is on stderr, so in `logs\journal.err.log`.
- **The disarm result is classified by a function of its own** (`Get-DisarmPostResult`), so the
  exceptions Windows PowerShell 5.1 and PowerShell 7 raise can be tested without a server: a
  `TimeoutException`, a `TaskCanceledException` (PowerShell 7's HttpClient timeout; the
  launcher cancels no request itself) and a `WebException` with status `Timeout` are `timeout`;
  everything else is `error: <message>`, one line, at most 300 characters.
- **The plan's premise for the disarm result** was that the POST times out while the server sits
  in a 30 s park wait. Since production-cycle plan step 6 the homing, park, bottom-camera and
  purge waits serve a disarm as a stop (`homing_watch_disarm`) and answer it, so a park no longer
  makes it time out; a request the server is busy with past 5 s still can, and the record shows
  it either way.
- **No `NaN` guard.** The server's worker writes a `NaN` or an infinite number as a string,
  because 5.1's `ConvertTo-Json` writes it bare; the launcher's data holds no floating-point
  number, so it needs none.
- **The browser is looked up before the wait for the server** instead of after it, so
  `launcher.start` can name the UI. The lookup only tests three paths.
- **The test runs without `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT`**, which the plan's test
  line sets: the check that `t` stays Gregorian under fa-IR needs the culture data that setting
  removes.
- **`Stop-Ours` still kills the journal service** (`Stop-Process -Force`), as the plan says:
  its session then ends without `spool.close`, and it loses nothing it had written. A clean end
  for it (Ctrl+Break to its process group) is not built.

### Where the plan was silent (step 9)

Implementation choices taken in step 9, each the conservative one, and where the code differs
from the plan's words.

- **The test is `scripts/test_page_journal.mjs`**, not the plan's `.js`: `scripts/run_ps_tests.ps1`
  runs `scripts/test_*.mjs` (and CI with it), and the file is an ES module like
  `scripts/test_page_stop.mjs`. It runs the page's whole script in node vm contexts rather than
  extracting single functions, so the functions are tested as they call each other, and its last
  section runs the page's code against the real `journal_service.py` on 127.0.0.1.
- **No second `<script>` block.** The plan's "new script block" is a delimited section at the end
  of the page's one inline script, after `boot();`: `scripts/test_page_stop.mjs` requires exactly
  one inline script, and a second would also run after the first's errors.
- **Beyond the three places the plan names** (tab-evidence, the header, the script section):
  a `<style id="journalStyles">` block of the section's own, with the page's tokens; the
  evidence tab's button gets `id="tabBtnEvidence"`, so the stop chip can open the tab as a click
  does (`setTab` reads the click's event); and `setTab`'s one line for tab 9 now calls
  `journalViewShown()`, which loads the evidence grid in «📸 عکس قطعه‌ها» as that line did before.
- **`scripts/test_page_stop.mjs`'s section 9 is unchanged.** The journal's requests go through `serverFetch`, into their own registry, so the rule holds for them as for every request, and the journal section makes no `fetch()` of its own. A new section 9b, beside it, pins `CAM` and `JOURNAL` to their ports and checks the origin of every request. A first build widened section 9 to allow `${JOURNAL}` outside `serverFetch`. That changed an existing check, so it was withdrawn; the reasoning is in the SAFETY-RESIDUALS entry of 2026-10-20 (journal step 9).
- **Warnings beyond the plan's list**, in the same form (why, and what clears it): `health_refused`
  (an answer that is not the health report, kept apart from `journal_down`, which would say the
  service does not answer), and the outbox's `outbox_dropped`, `outbox_refused` and
  `storage_unavailable`, which also show «⚠ ثبت سوابق»; and `warning_unknown` for a code the page
  has no text for. A server journal block in `state` `off` (the journal never set up) shows
  `journal_not_set_up`, not `spool_error`: that journal keeps nothing, so the text says events are not recorded.
- **The page keeps the Persian; the service's filled text is read back.** The service sends each
  warning with its values in its own copy of the text. The page's table is the authority (one
  place to fix a word), so it reads the values back out against its template and fills its own;
  it shows the service's text as sent only when that does not match, which a disk threshold set
  through the environment does.
- **The closed banners are remembered** in `localStorage` `smtJournalBannersClosed`, per code
  (and reason), and forgotten once their source was read without them, so a warning that clears
  and returns opens the banners again.
- **The outbox's retry rules the plan leaves open**: 408 and 429 are not permanent; a network
  failure ends a pass, a single 5xx moves on, three in a row end the pass; the outbox is also
  flushed after every successful health read, so a service that comes back gets what waits
  within 10 s rather than 30.
- **«💾 پشتیبان‌گیری الان» is not posted through the outbox**: it is an action whose answer the
  operator waits for, not a record to deliver later.
- **The four views step 10 builds** are present in the bar now, each with a Persian sentence and
  a button to «📒 رویدادها» with its chip, rather than missing or empty.
- **The stop chip shows 0** whenever the summary was read, and hides while it cannot be.
- **The calibration badge in «📸 عکس قطعه‌ها»** is neutral: `evOutcomeBg` gives `ok` green, `calibration` a neutral colour, and any other outcome red, as the grid always had. The first build painted calibration red; the page test checks the badge.
- **`disk_low` and `disk_critical`** name «🧹 آزادسازی فضا» in «📸 عکس قطعه‌ها», the button that exists. The first build named «پاک‌سازی تصاویر», which no control carries. The store's text changed with the page's, and the page test checks that the label is in the markup.
- **translateRefusal's coverage**, as the plan's INFO line asks: 76 of the server's 98 literal
  `Send-Refusal` messages have a Persian translation today (42 of 61 written as one string, 34 of
  37 built with `+`; the plan counted 61 of 86). The others show the server's English under the
  cause's Persian title.

### Where the plan was silent (step 10)

Implementation choices taken in step 10, each the conservative one, and where the code differs
from the plan's words.

- **The test is still `scripts/test_page_journal.mjs`**, as in step 9. Step 10 adds sections 11
  to 18 and an extension of section 10 against the real service. `scripts/test_journal_store.py`
  gains section 22: the measurement bodies as the page sends them, the kind filter, `run.paused`
  writing no run row, and the route-test report's totals.
- **The run's identity is on `runJ`, not on the clock.** `runJ = {uid, started}` is set only by
  `journalRunBegin`, after the fiducial read has passed, and cleared by `journalRunClose` and by
  `finishRun`. The plan put `run_uid` on `newRunClock`. A run whose marks cannot be read starts
  nothing, so it has no run_uid, no `run.start` and nothing to end.
- **`run.start` waits for the fiducial read.** A run that the page refuses or cannot start leaves no
  start row. The plan's new-run branch of `prepareRun` is read as the point where the run is
  established, which is after the read. A STOP, Disarm, pause or cancel during the read, the last
  mark's included, leaves no start row either.
- **`runJ` is cleared before the production POST** in `finishRun`, so nothing after that point can
  end the run. A completed run therefore gets no `run.end`; the production line ends it.
- **`run.end` only for an established run.** A stop, a replacement or a zero-move run that never
  had a `runJ` writes nothing. A replaced run (a new list while a paused one waits) ends as
  `replaced` with the placements it reached. A zero-move run ends as `no_moves`.
- **`run.paused` only from a run that was going.** A pause pressed while the run is stopped records
  nothing, and the run stays open. A resume past the first placement goes on under the same
  `run_uid`: no new `run.start` and no `run.end`.
- **A global STOP ends a run's step, not the run.** The STOP button does not call ⏹ لغو. The placement
  step it lands in fails, and the runner pauses the run, recording `run.paused` with where it stood.
  The run stays open until ⏹ لغو ends it (`run.end`, `cancelled`, `why: 'stop'`) or «▶ شروع تست مسیر» resumes it under
  the same `run_uid`.
- **Pre-confirm refusals are not tests, and are not recorded.** No datum yet, no mark configured
  and a declined confirmation end before the record exists. A STOP after the confirmation is
  recorded as `stop_before_start`, aborted, because the operator did confirm the test.
- **The wobble's exception path is recorded, and the button comes back.** An exception out of
  `rotateNozDeg` ends the test as `aborted`, reason `exception`, and the button is enabled again. The
  pre-existing routine had neither: its button stayed disabled until the page was reloaded, and no
  record was written. The `api()` helper catches its own errors, so this path is not expected to run.
- **A STOP ends the wobble sequence before its next move.** The routine checks the STOP count before
  each rotation and before its return to zero, and asks for neither after a STOP. Before this, it went
  on and turned the nozzle back to zero, and the nozzle is now left where the stop found it. The
  on-screen line says so.
- **The shift editor sends directly.** Its answer must show the operator, including a refusal, so
  the editor posts to `/api/settings` itself and queues through the outbox only when the service
  cannot be reached or does not answer within 8 s.
- **A reset needs a note.** The plan asks «چه کاری انجام شد؟» but does not say it must be answered.
  An empty answer records nothing, and so does a cancelled prompt.
- **The production view opens on seven days** (`JOURNAL_PROD_DAYS`). The plan gave no default range.
- **Hours keep one decimal; counts are whole.** A gantry's hours are shown to one decimal place, so
  1.5 h is not shown as 2 h. A count, or a unit this page does not know, is shown whole.
- **The migration's uid has a fallback.** An entry with no `when`, or whose uid would be over 128
  characters (the service's limit), takes a hash of its contents. The flag is set once the rows
  are in the outbox, so a storage refusal can cause a second move but never a missing row.
- **A repeat test that succeeds clears its reason.** The record's `reason` is `''` on a done test;
  before this, a stale default `exception` could be sent with a good result.
- **The on-screen wobble line keeps its Latin digits.** The line «تست ناموفق: فقط N از ۴ نقطه دیده
  شد» predates the journal and writes N with `${pts.length}`. The record's verdict uses Persian
  digits. Neither was changed here, and the test checks both as written.

### Where the plan was silent (step 11)

Implementation choices taken in step 11, each the conservative one, and where the code differs
from the plan's words.

- **`write_xlsx` takes the plan's arguments and two more.** `write_xlsx(rows, columns, title_fa)`
  is there, with `notes` and `sheet_name` after it. The plan puts the note in row 1 and the headers
  in row 2, which is what the events view gets, since it has one note. The production, runs and
  usage views have more notes, which the CSV carries; the workbook carries them too, one row each,
  above the headers. Leaving them out would take the production view's «تست مسیر» note out of the
  workbook.
- **The formula guard is `quotePrefix`, not an apostrophe in the text.** The CSV writes an
  apostrophe because Excel's CSV reader strips it. In a workbook it would stay visible, so the text
  is written without it and the cell is flagged `quotePrefix`, which is how Excel stores a typed
  apostrophe. The rule (which texts, and that they are text) is `_text_cell`'s, which `csv_cell` also
  uses, so the two cannot drift apart.
- **The format is a parameter of the existing route.** The plan says "the export endpoint gains
  `format=xlsx`", so `/api/export.csv` keeps its name, as the page's links and the CSV use it.
  An unknown `format` is a 400, and `raw=1` with `format=xlsx` is a 400: a workbook keeps its notes,
  so `raw` is refused rather than quietly ignored.
- **The sheet names and the headers' bold and frozen panes are not in the plan.** The sheet is named
  for its view in Persian (رویدادها and so on), its header row is bold, and the rows above the header
  and the header itself are frozen, so a long export keeps its headers in view. Each column is as
  wide as its widest text, up to 60 characters. These are the workbook's presentation and carry no
  data the CSV lacks.
- **An integer of more than 15 digits is text.** Excel keeps 15 significant digits; a longer integer
  written as a number would be rounded in the sheet without a sign. None of the journal's integers
  is that long today, but the rule costs nothing. A negative one is not quoted in the workbook
  either, since it is a number and not a formula, and the CSV writes it raw; the two files agree.
- **The cut counts UTF-16 code units, and the CSV's cut changes with it.** Excel's 32,767-character
  limit is in UTF-16 units, where a character outside the Basic Multilingual Plane (an emoji, some
  CJK) is two. The cut was counted in Python characters, so a text of 40,000 emoji became a cell of
  64,001 units that Excel cannot hold in full, in the CSV as well as the workbook. Both outputs now
  cut at 32,000 units and never split a character. A CSV cell changes only when its text is more
  than 32,000 units long and has a character outside the Basic Multilingual Plane; every other CSV
  is as it was.
- **A bool is `1` or `0`, as in the CSV**, not a Boolean cell, so that the two files read alike.
- **XML's illegal characters become U+FFFD.** A text from a note or a server message can hold a
  control character, and one such character in a part makes Excel refuse the whole file. The CSV
  keeps the character; the workbook cannot.
- **The test files.** The plan named `scripts/test_journal_store.py` only. Two more files gained
  checks, because the behaviour they prove is theirs: `scripts/test_journal_service.py` (the
  endpoint: `format`, the refusals, the zip served with its name and CORS header), and the page
  test, which is `scripts/test_page_journal.mjs` (the plan's `.js` name is the `.mjs` file that exists;
  it checks both links, and fetches the workbook from the real service and reads it). The
  `openpyxl` cross-check runs wherever openpyxl imports (python3 3.13 here), and prints SKIP
  elsewhere, as the page test does for a missing Python.
- **No `docs/SAFETY-RESIDUALS.md` entry.** The change alters no behaviour of the machine, the server
  or a stop, and no safety path. It adds a file format for the same records, which carry the same
  not-a-safety-function note on row 1.
- **What was checked outside the suite.** Headless LibreOffice opens a workbook exported from a small
  journal: the Persian reads right to left, the formula-looking texts stay text and are not
  evaluated, the numbers are numbers, and the rendered sheet has its headers in bold. openpyxl reads
  the same file cell for cell as the CSV. **Excel itself has not been run, and this is not verified
  in Excel.**
- **Cost at the row limit.** 100,000 rows of 24 columns take about 3.2 s and 9.1 MB in the workbook
  writer here, against about 0.5 s for the same rows as CSV cells. The read itself is not part of
  that figure, and holds the database only for the query. Measured on this development machine only,
  on synthetic rows of that shape, not on the machine PC.

The sections below are the production-cycle plan's (its steps 8, 9, 10, 12, 13 and 15). The journal plan's own steps 8 to 11
are above, under "Where the plan was silent (step N)", which other paragraphs of this file refer to by name. The two plans
number their steps separately, so each section below says in its heading which plan it belongs to.

### Where the production-cycle plan was silent (step 8)

Production-cycle plan step 8 names the two kinds and that they are rate-limited; these choices are
the rest, each the conservative one.

- **Category `zmc`, the communication category.** Both kinds are what came in over a link, which is
  what that category's chip (`⚙ ZMC و ارتباط`) holds; no new category was added for two kinds.
- **`board.report` is `info` and `board.motion_token` a `warning`.** A board asking for a placement
  cycle or for the rails to widen is the one report the vendor's software moved the machine on, so it
  is shown above the others even though this server never acts on it. Neither is a stop.
- **The listener's own changes and the foreign senders are `board.report` rows**, with `data.board`
  `listener` or `foreign`, rather than two more kinds: they are reports about the same port.
  `BOARD_KIND_FA` in the page has a Persian entry for each `data.kind` (`listener_bound`,
  `listener_unbound`, `foreign`), ready for a view of these rows; no page view shows `board.report`
  rows yet, and the journal's own views show them by their kind's title.
- **Subjects are `board:head`, `board:gantry`, `board:listener` and `board:foreign`**, the schema's
  `board:head` form.
- **The rate keys**: `board.report:<board>:<kind>` and `board.motion_token:<board>:<token>` every 10 s,
  `board.report:foreign` every 10 s, and `board.report:listener` every second. The listener tries its
  bind once a second, so its change often falls inside the second after the change before it: that
  change waits for the gate and is written then, never dropped (the first build of this step dropped
  it, review of step 8).
  `bc` is a `board.report` (kind `outputs_request`) and not a motion token: the plan names only `KK` and
  `by` for `board.motion_token`.
- **The refusal has its own cause, `board_reports_unbound`**, a warning: a head reset or a Reset refused
  because another program holds the port is something to fix on the PC, not an operator's mistake.

### Where the production-cycle plan was silent (step 9)

Production-cycle plan step 9 names the restarts, the stream and the state file's atomic write; these
choices are the rest, each the conservative one. `CLASSIFIER_VERSION` is 9.

- **A restart is a `link_up` outside the board's own init window**, and only once that board has been
  initialised this session. The window runs from the first frame the init sends to its last, and five
  seconds after the last (`boardInitGraceMs`), because a board's answer can arrive after its last frame.
  A `link_up` before any init of that board is not a restart. Whether the boards repeat `ok` or `OK`
  unprompted after connect is **not established** (`docs/udp-protocol.md` section 10.38): if they do, any
  repeat outside a window is read as a restart and refuses motion until the head reset or the gantry-board
  init succeeds. That is the conservative reading, and it is recorded for hamed in
  `docs/SAFETY-RESIDUALS.md` (2026-10-21, step 9) rather than decided here.
- **The two refusals are causes of `refusal`, both warnings**: `head_rebooted` (the head's `/api/head/z`,
  and every other head command, until the head reset succeeds) and `gantry_board_restarted` (the feeders,
  the conveyor, the clamp, the rail and the pump **on**, until the gantry-board init succeeds). The head
  reset and the init are not refused, since they are the cure; nor is the pump **off**, nor any stop. The
  head refusal is decided before the head ping is looked at.
- **`board.restarted` is a warning and `board.stream_silent` a warning; `board.stream_resumed` is info.**
  A restart is shown above the reports because it refuses motion. A silent position stream refuses
  nothing: the server does not know where the gantry is, and the page says so (`BOARD_ALERT_FA`).
- **The restart flag is set whether or not its row is written.** A second `board.restarted` for the same
  board inside 10 s is not written; it is counted in the `suppressed` of the next row written for that
  board. The refusal does not depend on the row.
- **`board.stream_resumed` is held back, not dropped, when the gate is closed**: the change is not recorded
  as done until its row is written, so the next pass writes it.
- **`state.write_failed` is a system row, at most one a minute, with `data.suppressed`.** A failed write
  keeps the file on disk and the state in memory; the next sync tries again. The file is written
  atomically (a temp file in the same folder, then a swap), so a failed write leaves the previous file
  whole rather than half of the new one.
- **The page shows the restarts and the silence as chips** (`#boardAlertBar`), keyed by code, not by the
  server's English. A code the page does not know shows as unknown, with its text escaped.

### Where the production-cycle plan was silent (step 10)

Production-cycle plan step 10 names the door, its port and what it sends; these choices are the rest, each the
conservative one. `CLASSIFIER_VERSION` is unchanged: no classifier rule was added, since `sentinel_stop` already had one.

- **The door's codes are the board listener's.** `port_held`, `port_denied` and `bind_failed` are the listener's
  problem codes, so the page's existing table covers them. A door whose senders did not load says `not_started`, with
  the reason in `bindError`. A failed bind is tried again once a second until the server stops.
- **The door's stop is recorded as a stop of its own**: `safe_state` with cause `sentinel_stop`, and `stop.software`
  with `data.via` = `sentinel`, whose `frames_sent` start with the door's frames (the continued record that
  `Stop-HomingSearch` also hands on). It carries no fault 902: `VIA_902` reads `api/stop` and `homing_watch_stop` only.
  The press's own `/api/stop` carries 902, so an operator's press is counted once (decision 2 in
  `docs/SAFETY-RESIDUALS.md`, 2026-10-20, step 10).
- **A press runs the full stop twice, so it leaves two `safe_state` rows**: `sentinel_stop` (the door's carry-out) and
  `software_stop` (the `/api/stop` the page also sends). The journal does not merge them, because that needs a rule for
  which request a door STOP belongs to (decision 3 in the same entry).
- **A refused POST is `request.forbidden`** with `data.path` = `/stop`, at the same rate limit (`forbidden`, 10 s) as
  the other cross-origin refusals. The door keeps at most 64 refusals between two ticks and counts the rest.
- **A carry-out that throws is recorded as `server.exception`, with `data.route` = `/stop`, and is not retried.** A failure
  in refusing the queued requests is recorded and the stop still runs. A failure after the stop has run is recorded, and
  the STOP is marked handled, so no second `safe_state` follows it (decision 6 in `docs/SAFETY-RESIDUALS.md`, 2026-10-20,
  step 10).

### Where the production-cycle plan was silent (step 12)

Production-cycle plan step 12 names the functions; these choices are the rest. `CLASSIFIER_VERSION` is 10.

- **`stop_pending`, `stop_halted` and `zmc_refused` are refusal causes.** A gantry move, a vacuum or blow opening, a
  rotation, the purge and a lamp's ON are refused while a STOP is pending (the second door accepted it, the main thread
  has not carried it out) or while a STOP halts the machine until ARM. Closes are never refused. `zmc_down` also takes
  `ZMC not answering`, the text of a MOVE, a `?DPOS` read or an `?IDLE` read that got no answer.
  Third review (2026-10-21): `zmc_refused` also takes `The X|Y profile was not written` and `The Y MOVE was not sent`
  (the write the ZMC refused), and `zmc_down` takes those two texts when the reason is `ZMC not answering`. `gantry_state`
  takes `A gantry move is still being checked` (a move the arrival read-back has not judged yet) and
  `The last gantry move ended off target` (a move that ended off target, until the datum is set again).
- **`move_timeout` also takes `Gantry move did not arrive within`.** The arrival read-back's stop is the stop core's,
  with that cause, and the text names the time and the prediction it missed.
- **`gantry.move_error` is an event, not a stop.** An off-target arrival is recorded once and the move is no longer
  awaited. Nothing is stopped by it: the controller reports idle, and nothing says the carriage moved. A later motion
  is refused until the datum is set again (`Get-GantryOffTargetRefusal`), because the position is not confirmed. That
  gate covers `/api/moveto`, jog, park and the bottom-camera move. The datum-from-mark route and the homing cycle
  (Reset, `/api/datum/home`) are not gated by it, since they are how the datum is set again.
- **A vacuum open that a STOP overtakes is journaled as the STOP.** A STOP accepted after the vacuum open's gate and
  before its frame is answered with the STOP's text, so the row is `stop_pending` or `stop_halted`, not `head_link`.
  Nothing was sent in either case.

### Where the production-cycle plan was silent (step 13)

Production-cycle plan step 13 names the functions and the refusals; these choices are the rest. `CLASSIFIER_VERSION` is 11.

- **`z_timing` is a refusal cause.** Its texts begin `Z timing refused` (the measurement's own gates: a nozzle not fitted,
  not homed, a depth outside the range or not deeper than the nozzle, the reports not heard, the gantry moving) and
  `Z timing stopped` (a Z frame that did not leave, and an up stroke that was refused after the nozzle went down, which
  also says the nozzle was left down). Its codes are `z_timing_nozzle`, `z_timing_not_homed`, `z_timing_depth`,
  `z_timing_not_heard`, `z_timing_gantry_busy` and `z_timing_not_sent`; a STOP pending refuses it as `stop_pending`.
- **`gantry_state` also takes `Gantry moving - Z down waits`.** A Z DOWN is refused while the gantry moves (the route
  gates and Move-NozzleZ both say it). A Z UP is never refused by that rule.
- **`nozzle_down` takes the board gate's text.** `Nozzle down: … - the feeders, the conveyor, the clamp and the rail
  wait until every nozzle is raised.` is the refusal of the feeder advance, the conveyor, the clamp and the rail while a
  nozzle is believed below clear. `zmc_down` already takes `ZMC not connected - Z down waits …`. A held nozzle reads
  `Nozzle down: 3 (raise not sent, last height 33 mm) - raise it …`, a move whose frame did not leave.
- **`z_down_wait` is a refusal cause.** `Feeder stroke still running - Z down waits until it has finished.` is the Z DOWN
  refused while a feeder stroke's frames are still queued (code `z_down_feeder_stroke`). It is a separate cause from
  `gantry_state` because the feeder is not the gantry, and from `nozzle_down` because no nozzle is down yet.
- **A STOP refuses a Z move in both directions.** `stop_pending` and `stop_halted` (the STOP rows above) take a Z UP as
  well as a Z DOWN. Those rows already name the STOP; no new cause was needed.
- **The measurement writes one row, `head.z_timing`, when both strokes went.** It records what the head board said and
  when, not where the lift is: `down_matches` and `up_matches` say whether the SIZE of the first `z,<pulses>,s` after each
  stroke equals the commanded size; `sign_checked` is `false` (the head board's sign convention is unverified, so the
  sign is reported and not compared). `down_window_ms` and `up_window_ms` are the windows each stroke was timed in: at
  least 3 s, and its predicted time plus 1 s when that is longer. A stroke that timed nothing is written with no
  `first_after_ms`.

### Where the production-cycle plan was silent (step 15)

Production-cycle plan step 15 names the functions and the routes; these choices are the rest. `CLASSIFIER_VERSION` is 12.

- **One prefix, one rule.** Every refusal of a cycle route is `Cycle data refused: <why>. Nothing was written.`, built by
  `New-CycleProblem`, and `REFUSAL_RULES` takes that prefix first, as `cycle_data`. The gates' own texts (the arm, the datum,
  the ZMC, the soft limits, a move's refusal) are not rewritten, so they keep their causes.
- **A teach is two rows.** It writes `config.changed` (`what` = `feeder_position`, the form every settings change takes) and
  `feeder.taught`, which is filed under its own kind so a teach can be found without reading each `what`. Every other step-15
  route writes `config.changed` only.
- **`section` names the file's part, and `file` the file.** Feeder routes say `feeders`, cycle routes say `cycle`. The Z timing
  model is the head's, so its row's subject is `head`, as the head's own rows are.
- **The gantry routes synchronise first.** The teach, the visit, the board touch and the reject station call
  `Sync-Hardware-State` before their gate, as the move route does, so a refusal is answered from the state the controller
  reported.
- **Start-up reads each file once.** An unreadable `cycle.json` leaves the built-in Z timing model (`assumed`) in use and
  journals `config.file_unreadable` once; an unreadable `feeders.json` journals the same and no feeder is used until it is
  readable. Neither file is written over.
- **The watcher reads both files whole** (`feeders.json` and `cycle.json`, both with no sections), so a hand edit is a
  `config.file_changed`, as `nozzle-calibration.json`'s is.

### Where the head-backend design was silent (step S1)

Step S1 of `docs/HEAD-BACKEND.md` names the measurement (`server.main_gap`, §7.2) and where it is called from; these choices
are the rest. `CLASSIFIER_VERSION` stays 18. The row is a measurement of the server's main thread and nothing else: it is not a
safety function, it changes no behaviour, and no stop, move or datagram depends on it (`docs/SAFETY-RESIDUALS.md`, 2026-11-03,
step S1). The standing residuals are unchanged.

- **What a gap is.** The time between two calls of `Note-MainAlive`, read from `Stopwatch.GetTimestamp` (monotonic, not the
  wall clock). The calls are at the lease points: the tick (right after `Update-BoardReports`), and one call in
  `Test-StopRequested` and one in `Wait-AxesIdle`. Every other stop-serving wait reaches `Test-StopRequested` on each
  iteration, so each iteration is counted once through that call and none of them has a call of its own. A gap that runs from
  the last call of one minute to the first of the next is counted in the new minute.
- **Where the row is written.** At the end of the tick, after `Step-Run`, in a block of its own: a failure is a tick fault
  (`Write-TickFault`, at most one a minute). Never inside a stop poll, and never from a background thread. The minute closes at
  a tick, so `window_ms` can be a little over 60 000 after a long handler; the row carries the real figure.
- **No row without a sample.** A minute with no gap writes nothing. The first call after the server starts has no previous call
  and records no gap. About 1 440 rows a day while the server runs; the kind is stored (not like `alive`), because the rows
  are the evidence for the lease numbers.
- **Percentiles are nearest-rank.** `p50_ms`, `p99_ms` and `p999_ms` are the sorted value at rank ceil(kept × q), so every
  figure is a gap that really happened, never an interpolation; `max_ms` is the largest of the minute. Figures are rounded to
  0.01 ms.
- **The buffer holds 65 536 gaps.** `samples` is how many gaps were noted in the minute and `kept` how many the percentiles
  are over: the newest 65 536 when more arrived (a tight poll loop can), otherwise all of them. `max_ms` is exact in both
  cases.
- **Resolution.** The counter is finer than a millisecond when `hi_res` is true. What limits a gap measured inside a wait is
  the sleep: a `Start-Sleep` of 10 or 50 ms is rounded up to the system timer tick, about 15.6 ms on Windows unless another
  process has raised the resolution, so the p50 inside a wait is expected near 15.6 ms. Known limit, not corrected.
- **A served STOP is a long gap.** The stop core's `WDOG=0` wait runs inside the poll that serves a STOP, so a gap of at least
  300 ms around a STOP is the stop being carried out, not a stall.
- **A hung server writes nothing.** The row is written by the thread it measures; a stall that never ends leaves no row.
- **Nothing was measured when this was written.** No row of the kind exists yet, and nothing here gives a lease or a watchdog
  number: `docs/HEAD-BACKEND.md` §12, decision 4, waits for two weeks of rows from the machine PC under Windows PowerShell 5.1.
- **No version bump.** The kind adds no rule and no cause, and the store registers every kind at each start, so a database
  stored under 18 needs no re-classification and no stored row of the kind can predate it.

### Where the head-backend design was silent (step S3b)

Step S3b of `docs/HEAD-BACKEND.md` finishes the journal items that step S3 left open: three causes and their rules. `CLASSIFIER_VERSION` goes from 18 to 19, because the three causes add rules to `REFUSAL_RULES` and `SAFE_STATE_RULES`, and `docs/HEAD-BACKEND.md` §8.4 gives 19 to the head backend's refusal rules (`docs/SAFETY-RESIDUALS.md`, 2026-11-03, step S3b). The standing residuals are unchanged. Nothing here is a safety function.

- **The causes and their kinds.** `head_backend_evidence` and `head_backend_t13_expired` are `safe_state` causes at severity `stop`: the server enters the safe state on either, and the latch that calls it is a proxy for the machine's presence (`docs/HEAD-BACKEND.md` §1.5). `head_backend_refused` is a `refusal` at severity `warning`, for the text `head_backend_refused: ...` that `Get-HeadArmRefusal` makes. Its rule stands before `arm_not_taken`, because an arm refusal may carry the text after "Arm did not take.".
- **Which texts the rules read.** The two safe-state causes arrive as `data.cause`, which the classifier reads first, so their reason texts matter only for a row written without it. Their rules are `^machine evidence under plc-(sim|bench):` and `^the T13 window has ended`. The store's own equality test needs one rule per safe-state cause.
- **The head.backend kind is not registered.** No row of that kind is written in S3b, so no kind is added. The T13 expiry row and the startup row that `docs/HEAD-BACKEND.md` §1.4 and §1.6 name are later steps' work.
- **Stored rows.** Nothing is fitted, so no production database should hold these causes. A development database written by a `plc-sim` server may hold the two safe-state rows under cause `other`; a database stored under 18 is re-classified at its next start, and the rows take the new causes.

### Where the head-backend design was silent (step S8b)

Step S8b of `docs/HEAD-BACKEND.md` registers the three head-PLC causes of section 8.4, and the two kinds of its section 8.4 that its paths name: `head.plc_link` and `head.plc_fault`, both `warning`, both English until step S13 (the Persian strings of the head PLC are that step's). The causes are `safe_state` causes at severity `stop`; a safe-state row carries them as `data.cause`, and their rules read the server's own texts `Stopped: the head PLC link was lost | watchdog tripped | reported a fault while the machine was armed.`, for a row written without it. `CLASSIFIER_VERSION` goes from 19 to 20, because the three causes add rules. A database stored under 19 is re-classified at its next start. The step S12 bump of the head-backend design becomes 21. Nothing is fitted, so no production database holds these causes.

### Where the head-backend design was silent (step S9b)

Step S9b of `docs/HEAD-BACKEND.md` registers `head.plc_ticket`, which section 8.4 names among its kinds with the rule DONE, REFUSED, EXPIRED and LOST only. The category is `homing`, as for the other head-PLC kinds. The severity is `notice`, because the design gives none. A LOST row reports a ticket whose outcome is unknown, which is more than a notice; raising it to `warning` needs a rule and a bump of `CLASSIFIER_VERSION`, which is the owner's choice and is not made here. The English title is provisional until step S13. The kind adds no cause. ~~The kind adds no refusal rule and no cause, so `CLASSIFIER_VERSION` stays at 20.~~ [Edit: two refusal rules were added after all, for the two texts that step S9 gives under a PLC backend (`head_link` for the vacuum valves, `blow_policy` for the purge), so `CLASSIFIER_VERSION` is 21.] S9b writes only the LOST rows of the restart classification. The rows of DONE, REFUSED and EXPIRED are not written in this step, and no step names their writer yet. [Superseded in place by step S9c: they are written; see the paragraph for step S9c.]

### Where the head-backend design was silent (step S9c)

Step S9c of `docs/HEAD-BACKEND.md` writes the DONE, REFUSED and EXPIRED rows of `head.plc_ticket`, which section 8.4 names. The kind's rule is unchanged. The design gives no outcome text for these three, so each row's `outcome` reads `done: ...`, `refused: <reason>` or `expired: ...`, in the pattern the LOST rows of section 2.3 use. A row carries the ticket id, its `op`, its `seq` (`none` when unknown), its `state`, its `why` and its `outcome`. A DONE row is written when a move ticket reaches DONE. A REFUSED row is written when the sidecar refuses a ticket after its REQ line was written, and when the host's write of a REQ line fails; a refusal before any write has no row. An EXPIRED row is written when the sidecar reports that a queued command passed its bound and was never sent. Each ticket has at most one row. The severity stays `notice`, and `CLASSIFIER_VERSION` stays 21, because the kind takes no cause. The rows are queued where the ticket changes and written by the tick, because most of the changes run inside the waits, which never write to the journal. ~~The LOST rows that a `RES ... st=LOST` line can end are not written by any step yet.~~ [Edit: written in step S9d; see the paragraph for step S9d.] The titles stay English until step S13.

### Where the head-backend design was silent (step S9d)

Step S9d of `docs/HEAD-BACKEND.md` closes three items that the S9c addendum records. A `RES ... st=DONE` line from the sidecar now queues a `head.plc_ticket` DONE row on its state change, and its outcome says the host did not check the DONE rule (`done: the sidecar reported DONE ...`). A `RES ... st=LOST` line now queues a LOST row, with the sidecar's `why` and the outcome `lost: <the sidecar's outcome>`; the sidecar sends it for a command that may have been written, so the row says the outcome is unknown. A REFUSED or EXPIRED that follows a DONE moves the ticket to that state and queues one further row, with outcome `refused_after_done: <why>` or `expired_after_done: ...`. That further row is the one exception to one row per ticket, and the design did not state it until this step. The kind's rule is unchanged: DONE, REFUSED, EXPIRED and LOST. DROPPED is not written. A LOST or a DROPPED that follows a DONE writes no row, and which end wins for a REFUSED or EXPIRED after a DONE is for the owner to decide. The titles stay English until step S13. `CLASSIFIER_VERSION` stays 21, because no refusal text and no cause is added. Entry: `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S9d).

### Four meanings of `state` = `DONE` (combined review fixes, group docs, item g1-36)

A `head.plc_ticket` row whose `data.state` is `DONE` does not say one thing. The field is `DONE` for four different sources, and a reader who filters on `state` alone reads a row as "the move finished" that says nothing of the kind. The meaning is in `data.op` and in the words at the start of `data.outcome`, which come from `New-HeadPlcTicketRow` in `headplc.ps1`, and `data.why` is empty for all four, so it cannot tell them apart:

| `data.outcome` begins | `data.op` | what the host did before it wrote DONE | what the row does not say |
|---|---|---|---|
| `done: DONE_SEQ reached the SEQ, the axis DONE bit is set and ABORTED is clear` | `MOVE_ABS`, `MOVE_REL` | checked the DONE rule of `docs/HEAD-BACKEND.md` section 2.4 against the newest ST, for each axis of the move (`Update-HeadPlcDone`, the DONE sweep) | that the nozzle is where it was sent: a count is a belief, not a measurement |
| `done: the sidecar reported DONE, and the host did not check the DONE rule of section 2.4 for it` | any, in practice none yet | took a `RES ... st=DONE` line from the sidecar at its word. The sidecar sends one only for a CFG job, which the host does not submit | everything: the host checked nothing |
| `done: the sidecar reported ACKED (the PLC consumed the SEQ and accepted the command), and the host did not read its effect from ST for this row` | `ARM`, `CLEAR_FAULT`, `SET_COUNT` | took the sidecar's `ACKED` as the whole of a session command, which has no DONE rule | that the machine armed, that the latch cleared, or that a count became valid: the caller reads those from ST |
| `done: the sidecar answered the verb (outcome=... ack=... err=... boot=... suspect=...), and the host did not check what the PLC did` | `RESOLVE`, `ACKRESTART`, `SUSPECT` | took the sidecar's terminal answer to a verb; the row names the words the answer carried, and a word the line lacked is left out | what the PLC did with the verb |

Only the first row of the table is the host's own check of the PLC's status. The other three are the sidecar's word, and the row is a record of the report, not of an effect. A `VALVE_SET` ticket has no DONE rule of its own (its belief follows the `VALVE_STATE` readback), so a `VALVE_SET` row with `state` = `DONE` can only be the second row of the table.

The code half of this item is not done. The design would be a `data.basis` key (`checked`, `sidecar_word`, `acked`, `verb_answer`) written beside `outcome`, or a state other than `DONE` for the last three, so that a reader does not parse an English sentence to learn what the row means. Either changes a stored row and a consumer's filter, and the choice between them is the owner's; the recommended one is `data.basis`, with `state` left as it is. Until then this paragraph is the only place the four are told apart, and the tests that quote the outcome texts (`scripts/test_head_plc_translate.ps1` for the first two, `scripts/test_head_plc_link.ps1` for the last two) are what would show this paragraph out of date if a text changed. Nothing here is a safety function, and a row proves only that the server wrote it.

### Where the head-backend design was silent (step S10)

Step S10 of `docs/HEAD-BACKEND.md` adds the gantry token (section 5.1) and the sidecar's arbiter (section 5.3). It writes no `head.plc_ticket` row and no new journal kind. A GRANT, a DENY and a REL are answered on the link and write nothing, and a Z move refused at receipt is reported as a `token` refusal on the route or the cycle, with the existing `gantry_token` text. The design gives no journal row for a token refusal, so this step adds none. The departures of the step are in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S10). The model checker found one thing the design did not say: a grant after a stop could rest on the status read taken before it, so `on_stop` now drops the snapshot (departure 11). M4 and M5 cannot fail on their own (departures 9 and 12), which the design had not foreseen.

### Where the head-backend design was silent (step S10b)

Step S10b of `docs/HEAD-BACKEND.md` writes the server side of the gantry token. Five things are not in the design, and each is in the S10b entry of `docs/SAFETY-RESIDUALS.md`: the executor waits up to 1000 ms for G to be released before a Z down, since the tick releases G after the settle time and a Z down right after an arrival would otherwise fault; a grant answered for a `TOK` sent before the last stop is kept as an orphan and released by a `REL` once the gantry is attested idle; the executor maps the `gantry_token` refusal to the existing run code `op_refused`, because a new run code needs its RUN_FA entry and a change to the code count that `scripts/test_run_page.mjs` pins; three new English refusal codes (`z_down_r_busy`, `z_down_unhomed`, `gantry_board_zmc_owns_axes`) wait for their Persian text in step S13; and `cycle.ps1` calls webui helpers and names no headplc function, because the isolation rule of section 9.4 forbids it. The `LEASE` line carries `fit=` (255 when `nozzle_count` is outside 1 to 8) and `r8ok=`, which is 0 until step S11 writes the Reset declaration. Results of step S10c: the full suite passes 64 of 67 scripts. The three that fail are the missing golden file and two page tests that need Persian text for `gantry_board_zmc_owns_axes`, a code this step's S10b code adds. That text is not written here, and the step is not complete until the owner decides it (see the S10c entry of `docs/SAFETY-RESIDUALS.md`). [Superseded in place by the step S10d paragraph below: the text is written there, pending the owner's native review.]

### Where the head-backend design was silent (step S10d)

Step S10d of `docs/HEAD-BACKEND.md` writes the Persian text of `gantry_board_zmc_owns_axes` in the two page tables, `REFUSAL_CODE_FA` and `VCAL_CODE_FA`, pulled forward from step S13 under the S10c blocker and labelled pending the owner's native review. The design has no row for S10d, so the step's scope is the workflow's brief, as its entry in `docs/SAFETY-RESIDUALS.md` (step S10d) states. No journal row, kind, cause or classifier version changes, and the server's refusal and its English text are not touched. The check results are in that entry's addendum.

### Where the head-backend design was silent (step S11)

Step S11 of `docs/HEAD-BACKEND.md` is partial. It writes the datum and arm refusals that need no sidecar verb and no open decision, and leaves the arm sequence, the Reset dialog and the sidecar verbs for later steps. Four things are not in the design as written, and each is in the S11 entry of `docs/SAFETY-RESIDUALS.md`. The Reset route's check on `$script:armRefusal` goes straight after Invoke-Arm and before the drive-state sync, so a refused arm does not touch the ZMC. The ARM route answers `head_plc_not_armed` with the check's text, which the design names but does not word. The two routes clear `$script:armRefusal` before they call Invoke-Arm, not inside it, because the isolation test pins Invoke-Arm's first statement. And the nozzle gate's `nozzle_unconfirmed` is a COUNT_VALID test only until the suspect state of the E-stop proxy exists, which the design gives as the second half of z_unhomed. No journal kind or cause is added.

### Where the head-backend design was silent (step S11b)

Step S11b of `docs/HEAD-BACKEND.md` is S11 part 1: the sidecar side of the arm sequence's vocabulary, with no caller on the server. Section 2.3 names RESOLVE, ACKRESTART and SUSPECT and says nothing about their answers, and section 11.1 leaves open how a SEQ that a previous sidecar wrote and the PLC has not consumed is cleared. Five things are not in the design as written, and each is in the S11b entry of `docs/SAFETY-RESIDUALS.md`. Each verb is answered by one terminal `RES` with an `outcome` word, not by a ticket that walks the states. The three REQ operations carry strict keys, and SET_COUNT carries `val=0` only. ARM and CLEAR_FAULT are refused while a PLC restart is unacknowledged, which plc_link does not do. The lost SEQ is cleared as decision 22, option A, which this step creates and which is not decided: the sidecar waits for the PLC's own consume, reports it consumed with an unknown outcome, marks the Z axes of its mask suspect, and clears it ~~only on a RESOLVE that names the SEQ~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 35): that was false. A RESOLVE with a `seq=` must name the SEQ held, and one with no `seq=` clears it too; the rule is not changed here and awaits the owner (decision 22)]. And a lost SEQ is re-adopted as `next(ACK_SEQ)` when the PLC consumes it, because a command sent under the old `next_seq` would equal ACK_SEQ and be ignored by the PLC as a retransmission while the host read the old ACK_STATUS as its own. No journal kind, cause or classifier version changes, and no refusal code or Persian text is added: the new `why` words are sidecar tokens that no route maps yet.

### Where the head-backend design was silent (step S13)

Step S13 of `docs/HEAD-BACKEND.md` gives the six head-PLC titles that say "(English until step S13)" a Persian title: the kinds `head.plc_link`, `head.plc_fault` and `head.plc_ticket` and the causes `head_plc_link_lost`, `head_plc_watchdog` and `head_plc_fault`. The titles are upserted at every start, so no classifier rule, no row, no severity and no category changes for them, and ~~`CLASSIFIER_VERSION` stays 22~~ [Edit: this was wrong for the step as a whole. S13 also adds the refusal cause `lamp_no_driver` (a row in the cause table above, with the rule "Upper lamp has no driver") and widens the `blow_policy` rule to take "Head PLC: no blow-off valve is fitted", so `CLASSIFIER_VERSION` is 23. See the addendum to the S13 entry of `docs/SAFETY-RESIDUALS.md`.]. Because `scripts/test_journal_store.py` requires each row of the cause table to state its cause exactly as `CAUSES` does, the three cause rows and the three kind rows above are changed in the code commit together with `journal_store.py`, not marked in place, and the kind rows keep the prefix that the test checks. The design names no Persian title; the six are the step's own, pending the owner's native review. The check results are in the addendum to the S13 entry of `docs/SAFETY-RESIDUALS.md`.

### Where the head-backend design was silent (step S11c)

Step S11c of `docs/HEAD-BACKEND.md` is S11 part 2: `Invoke-HeadPlcArm`, the CFG line and the acknowledge path. Section 4.2 is silent on five things, and each is in the S11c entry of `docs/SAFETY-RESIDUALS.md`. The `ST` line did not carry ACTIVE_WDOG_MS, which steps 3 and 9 compare against, so it gains `awdog=`. The CFG line's watchdog window has no config key, so it is a constant of 500 ms and the readback compares against what was sent. The Reset window closes in a `finally` on every path, because the call that would keep it open for the Reset route, `Invoke-HeadInitPlc`, is step S11d's. A stop served inside the sequence is refused with the existing `head_plc_not_armed`, since a new code needs a Persian text and the owner's review. And the ARM route answers with the refusal's own code, because a fixed `head_plc_not_armed` would hide `head_plc_unresolved_command` and `head_plc_restart_unacknowledged`, which the design gives the ARM button. No journal kind or cause is added.

### Where the head-backend design was silent (step S11d)

Step S11d of `docs/HEAD-BACKEND.md` is S11 part 3: `Invoke-HeadInitPlc`, the Reset dialog and the declarations. It adds one kind, `head.reset_declared` (written once per Reset or `/api/head/z-home` that raised or declared a nozzle; its data names the nozzles declared with `SET_COUNT 0`, the nozzles raised by count, the nozzles a tick named that were raised by count instead, whether the parked pair's look was given, the route and the BOOT_COUNT), and one cause, `nozzle_not_declared`, whose rule takes the refusal text "Reset stopped before the gantry moved: nozzle ..." (the homing route and `/api/head/z-home` under a PLC backend). The rule is placed before `nozzle_down`'s, whose texts are about a nozzle left down. `CLASSIFIER_VERSION` is 24. The Persian titles of both are pending the owner's native review. Section 8.4 names the journal row for the declaration ("which nozzles, and who") and does not say who: the server has no operator identity, so the row records the route (`data.via`) and says that the declaration is the operator's tick on the Reset dialog. It does not record a person. None of this is a safety function, and a row proves only that the server wrote it.

### Where the head-backend design was silent (step S11e)

Step S11e of `docs/HEAD-BACKEND.md` is S11 part 4: the suspect state of section 4.5, the E-stop proxy and the gate. It adds one kind, `head.z_suspect`, and no cause. Section 8.4 does not say how a mark or a clear is journaled. The row is written once per event that marks a nozzle suspect, with the cause, and once per Reset declaration that clears one, so the journal can show how long a nozzle was held back and by what. The E-stop proxy's causes are written as `estop_proxy:<event>` and the Persian title does not call the event an E-stop: the host does not read the E-stop, and the five events (an axis alarm, Y2 unlinked, the ZMC lost, the ZMC not answering, the ZMC program restarted) can all follow other things. `head.reset_declared` gains `suspect_cleared`, the nozzles whose mark that Reset cleared. The gate's refusal keeps the existing code `nozzle_unconfirmed`, which already has a Persian text and is not a journal cause, so no cause is added and `CLASSIFIER_VERSION` stays 24. The Persian title of the new kind is pending the owner's native review. None of this is a safety function, and a row proves only that the server wrote it.

### Where the head-backend design was silent (step S14b)

Step S14b of `docs/HEAD-BACKEND.md` finishes the valve policy of step S14 once the arm sequence exists. It adds no kind, no cause and no refusal code, and `CLASSIFIER_VERSION` stays 24. The `head.reset_declared` row gains one data field, `valve_policy` (`hold`, `drop` or empty), so that a Reset's row says which rule for the valves the Reset ran under: under `drop` no nozzle is kept open, and the held parts of a stopped run are counted let go once the readback shows the valves off (those are the existing `cycle.reject` rows of `Resolve-RunAfterHeadReset`). The row is still written only when the Reset raised, asked for or declared something. The policy field is a label of the rule, not a reading of any valve, and `drop` cannot run on this machine while the gate says `open` for G3. None of this is a safety function, and a row proves only that the server wrote it.

## Not yet run on the machine PC

Everything above is tested on Linux. These Windows behaviours are not, and need a run on the
machine PC before the journal service relies on them:

- **The SQLite inside `C:\Python314`.** Run
  `C:\Python314\python.exe -c "import sqlite3; print(sqlite3.sqlite_version)"`: 3.38 or later
  is needed, else the store refuses to start (`sqlite_too_old`) and the spools keep everything.
- **Sizes and times of a spool file another process holds open.** The finish rule reads an
  unfinished file's size and time with `os.stat` and a finished file's growth from its
  directory entry, which NTFS may update late while the writer keeps its handle open: a
  finished file that grows could then be read on later than here.
- **File sharing between the PowerShell writer and Python**: the server opens its spool
  `FileShare.Read` and reads its last byte `FileShare.ReadWrite`; whether Python reads it while
  it writes, and whether an antivirus holding it open makes the worker's retry loop run, is
  untested on Windows.
- **The server's journal worker under the 32-bit Windows PowerShell 5.1.** The runspace, the
  synchronized queue, `FileStream` with `FileOptions.WriteThrough` and `Flush($true)`, and the
  worker's exit at shutdown are tested here on PowerShell 7.4 only. So is what PowerShell 5.1's
  `ConvertTo-Json` writes for the server's own data: `\u003c`-style escapes are accepted, but an
  array wrapped as `{"value": [...], "Count": n}` would be stored as an object (a `NaN` or an
  infinite number is written as a string even there, which the test checks against an emulated
  5.1 `ConvertTo-Json`). Run
  `%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -File scripts\test_event_log.ps1`
  on the PC: it also prints the enqueue cost there, which is the number that matters, and runs
  the worker under fa-IR, which needs ICU and is skipped here.
- **Step 6's hooks under the 32-bit Windows PowerShell 5.1**: the `[ref]` parameter of
  `Test-JournalRate`, the feeder worker's synchronized `sendErrors` table read under its lock
  from the journal worker, `SHA256` and `UTF8Encoding` in `Write-JournalJobSaved`, and what 5.1's
  `ConvertTo-Json` writes for `frames_commanded` (an array in a hashtable) and for the
  `previous` counters. The same `test_event_log.ps1` run on the PC covers them, and prints the
  count cost there.
- **What a failed UDP send looks like on the PC.** `send_errors` counts the exceptions
  `UdpClient.Send` raises on this PC; which failures Windows reports at send time (no route, a
  disabled adapter) and which it does not is untested. A datagram lost on the wire is never an
  error here.
- **FlushFileBuffers** being honoured by the PC's disk (see *What can still be lost*).
- **PowerShell 5.1 itself** writing the format: the accepted shapes are tested from samples.
- **`msvcrt` locking of `journal.lock`**, and how late Windows frees it after a kill.
- **Renames, replaces and removes of files another process holds open**: a backup or archive
  put in place over one Explorer or an antivirus has open, retention removing one, and
  `recover()` moving the damaged database and its side files aside. Here they are simulated by
  making the call fail.
- **Sharing violations while the configuration archive reads** `machine-state.json`, which the
  server rewrites on every status poll; simulated here the same way.
- **The SAFE STATE line in the 32-bit Windows PowerShell 5.1, under the launcher.** Here it is
  tested with PowerShell 7 and a captured `[Console]::Out`. Not proven: that the line reaches
  `logs\server.log` through the launcher's stdout redirect; where it lands among the server's
  other lines, since the host and `[Console]::Out` are two writers on one redirected handle;
  and the code page it is written in (every reason is ASCII today). On the PC, run
  `%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -File
  scripts\test_safe_state_output.ps1`, then press DISARM once and look for
  `SAFE STATE: Operator disarmed` in `logs\server.log`.
- **The journal service against the server's own writes.** The config watcher opens each
  watched file for one read with Python's default sharing (read and write, not delete).
  Whether `os.replace` onto a file it holds at that instant (camera_service writing
  `vision-cal\active.json`, or an editor) fails on Windows, and how the server's in-place rewrite
  of `machine-state.json` interleaves with the read, is untested; here a torn file is written by
  the test.
- **The service under `pythonw.exe`**, which has no console: its stdout line and its stderr log
  go nowhere unless the launcher redirects them. From step 8 it does, to `logs\journal.log` and
  `logs\journal.err.log`; that `pythonw.exe` writes through the redirected handles is untested
  on the PC (the camera service relies on the same).
- **Its port on Windows**: `SO_EXCLUSIVEADDRUSE` on 127.0.0.1:8083, and the drive type
  (`GetDriveTypeW`) behind `data_root_risky`. How long Windows keeps 8083 after the service
  stops (Microsoft documents that an exclusive port stays taken while its accepted connections
  are not fully closed) is not measured: the service tries every second, so the API is back as
  soon as Windows lets it, and here a restart on the same port is tested on Linux only.
- **Its clean end on Windows**: Ctrl+Break (SIGBREAK) is handled, and waits for a running
  backup; a `Stop-Process -Force` (the launcher's `Stop-Ours`) is a kill, after which the session
  shows as one that ended without `spool.close` and a backup it cut leaves a `.part` for
  retention to remove an hour later.
- **A save of `nozzle-calibration.json` while the config watcher reads it.** The server's
  `Write-CalibFile` replaces the file with `[System.IO.File]::Replace`, which needs DELETE access,
  and has no retry. Python's `open()` does not share DELETE, so a save that lands in the
  millisecond of the watcher's one read after a save (or of the daily archive's read) fails with
  "being used by another process". The fix is a short retry in `Write-CalibFile`, as
  `vision_session._atomic_write` already does for its own files: a server change, not this one.
- **A mirror folder on a network share that is off**: how long `os.path.isdir` waits on Windows.
  Health no longer waits for it (the folder is looked for in a thread of its own), so only how
  late `mirror_missing` appears depends on it.
- **The real page origin.** The CORS answers are tested with the allowed origins written into
  the requests, and from step 9 `scripts/test_page_journal.mjs` runs the page's own code against
  the real service with the browser's `Origin: http://localhost:8080` and checks the preflight
  its JSON POST needs. The page in the machine PC's Edge, in the launcher's app window, has not
  called the service yet: whether Edge sends the preflight the test expects, keeps the outbox in
  the launcher's profile (`%LOCALAPPDATA%\SMT-Studio\browser-profile`) across a restart, and
  shows the Persian calendar (`fa-IR-u-ca-persian`) are checked by hand there (*The page on the
  machine PC*).
- **The launcher itself (step 8).** `Launch-SMT-Studio.ps1` runs only on Windows (WinForms,
  `Get-CimInstance`, `Get-NetTCPConnection`), so its top level has never run here: the test takes
  its functions out and runs them under PowerShell 7 on Linux. Untested on the PC: the launcher
  under the shortcut's Windows PowerShell 5.1 (`Invoke-WebRequest -TimeoutSec`'s `WebException`
  and its message text; `ConvertTo-Json` of `launcher.start`'s nested data, where 5.1 writes an
  array a function handed back whole as `{"value": [...], "Count": n}`, which is why `Stop-Ours`
  emits its items one by one and its callers collect them with `@()`); `Get-CimInstance` matching
  `journal_service.py` by its command line; `Start-Process` with `-RedirectStandardOutput` and
  `-RedirectStandardError` for `pythonw.exe`; `File.Move` of a log another program (an editor,
  an antivirus) holds open, which is listed in `rotation.errors` and leaves that log where it
  is, to be overwritten by the start as before step 8; `Stop-Started`'s `Process.Kill()` and
  `WaitForExit(2000)` on the object `Start-Process -PassThru` returns with redirected streams
  (the test kills its own sleepers under PowerShell 7 on Linux; the failed-start branches
  themselves have never run); that 5.1's `Start-Process` hands back an object without a handle,
  which `Open-ProcessHandle` is there for, and that `server_exited`'s `exit_code` is then filled
  (the test shows the effect on an object from `GetProcessById` under PowerShell 7); how long a write-through line takes on the PC's disk; and whether
  500 ms is enough for the server's worker there. Run
  `%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -File scripts\test_launcher_journal.ps1`
  on the PC first, then the smoke test below.

### The launcher's smoke test on the machine PC (step 8, by hand)

With the E-stop within reach and the gantry clear, as for any start. Nothing here moves an
axis; the disarm at the close is the same request as before step 8.

1. Close SMT Studio. Note the files in `logs\` and `logs\old\` (none on a first run).
2. Start SMT Studio from the shortcut. Check: the previous session's non-empty `server.log`,
   `server.err.log`, `camera.log`, `camera.err.log`, `journal.log` and `journal.err.log` are in
   `logs\old\` as `<base>-<yyyyMMdd-HHmmss>.log`; new ones are in `logs\`; `logs\journal.log`
   starts with the `{"listening": "127.0.0.1:8083", ...}` line, not an `{"ok": false, ...}` line
   (a service that exited at its start: 3 for `journal.lock` held, 1 for a data folder it cannot
   use), and `journal.err.log` shows no `database did not open` line.
3. `data\spool\` (or `SMT_DATA_ROOT`'s) holds a new `launcher-<utc>-<boot>.jsonl` whose first
   line is `launcher.start`, with `data_root` the folder expected, `pids` naming three processes
   that Task Manager shows (a `powershell.exe` and two `pythonw.exe`), and empty `journal_error`
   and `spool_error`. A `ps-...` and a `journal-...` spool of the same minute are beside it.
4. `C:\Python314\python.exe journal_store.py --check-spool data\spool\launcher-<...>.jsonl`
   exits 0 (the launcher opens the file only for each line, so it can be read at any time).
5. Close the app window with the machine DISARMED. The launcher's spool ends with
   `launcher.session_end` {`ended` `window_closed`, `disarm_post` `ok`, `ps_pid` the server's} and
   `spool.close`, whose `stopped` lists the server, the camera service and the journal service;
   the three processes are gone; `logs\server.log` shows `SAFE STATE: Operator disarmed`.
6. Start SMT Studio again and open tab 9 «🗂️ سوابق», «📒 رویدادها» (from step 9; before it,
   `http://127.0.0.1:8083/api/events` in the PC's browser): the previous session's `launcher.start` and
   `launcher.session_end` rows are there, titled `SMT Studio باز شد` and `SMT Studio بسته شد`,
   the latter `info`.
7. With the machine DISARMED, end the server's `powershell.exe` from Task Manager, then close
   the window: the session's `launcher.session_end` says `disarm_post` `error: ...` and is a
   `warning` in `/api/events` at the next start.
8. Set `SMT_DATA_ROOT` to a folder with a space in its name (for example `C:\SMT Data`), start
   SMT Studio, and check that the server's, the journal service's and the launcher's spools are all
   under that folder's `spool\` and none under `<code folder>\data\spool\`. Unset it after.
9. With 31 or more files of one base in `logs\old\`, a start leaves the 30 newest.
10. With SMT Studio closed, hold port 8080 with another program (for example, from a command
    prompt in an empty folder, `C:\Python314\python.exe -m http.server 8080 --bind 127.0.0.1`)
    and start SMT Studio. While its message box naming the port is still up, the newest
    `launcher-<utc>-<boot>.jsonl` already ends with `launcher.session_end` {`ended` `port_busy`},
    `msg` `start failed: port_busy`, and `spool.close`: the spool is closed before the box.
    Press OK, then stop that program.

### The page on the machine PC (step 9, by hand)

With the machine DISARMED and nobody near it; none of this moves anything.

1. Start SMT Studio and open tab 9 «🗂️ سوابق». «📒 رویدادها» lists today's events with dates
   like `1405/07/27 11:30:05`. Open one of them with «جزئیات»: the date on the row must be the
   `jalali` value there (`1405/07/27`, the Tehran day of the event). The page reads the date from
   the browser's Persian calendar when Edge has one, and from the store's own arithmetic when it
   does not; the two agree, so a difference is a fault to report, whichever calendar Edge has.
   «⚠ ثبت سوابق» shows `mirror_missing` until a second backup folder is named (the default).
2. «✍ یادداشت»: write a note and press «ثبت یادداشت». It shows in the list within about 5 s.
3. Press STOP with tab 9 open: it stops as before, a STOP row and its safe state appear, and
   «🛑 N توقف امروز» counts one more.
4. End `pythonw.exe` (`journal_service.py`) in Task Manager. Within 10 s «⚠ ثبت سوابق» opens the
   `journal_down` banner, and every other button works as before. Write a note: the health
   view's «صف همین صفحه» says one item waits. Close and start SMT Studio again: the note is in
   the list.
5. «💾 پشتیبان و سلامت سوابق»: «💾 پشتیبان‌گیری الان» says the backup was taken, and the folder
   shown holds the new `smt-YYYYMMDD-HHMMSS.db` with its `.sha256`.
6. «⬇ خروجی Excel (CSV)» downloads a file Excel opens with the Persian intact.

### The records views on the machine PC (step 10, by hand)

With the machine DISARMED and nobody near it, except where a step says otherwise.

1. «🏭 تولید»: the route-test runs of today are listed with their job names. Save the shifts A
   07:00, B 15:00 and C 23:00 with «ذخیرهٔ شیفت‌ها»: the note under the table changes from the
   default shifts to a saved choice. Save an empty or a repeated shift: the form says why and
   nothing is sent.
2. «🔧 نگهداری»: the counters are listed with their lifetime totals. «صفر کن» on one, with no
   note, changes nothing. With a note, the page says it is queued, and the count «از آخرین صفر
   کردن» reads 0 after the next reading, while the lifetime total stays as it was.
3. «📏 اندازه‌گیری‌ها»: after one repeat test (step 5), its row appears with its maximum, mean and
   noise. Failed and aborted tests are listed in red and amber.
4. «🎯 تنظیمات و کالیبراسیون»: the nozzle-offset history shows the last change; «⬇ دانلود این نسخه»
   on a version saves a JSON file with that text.
5. One repeat test, with a person at the E-stop, as the page's own confirmation asks: its record
   appears in «📏» within a few seconds, with its trips and its maximum. A test stopped by hand
   appears as aborted, with its reason.

### The workbooks on the machine PC (step 11, by hand)

Downloading a workbook writes nothing to the journal, so these steps need no machine state. Excel
itself has not yet been run on the machine PC, so each step below is still to be done there.

1. «📒 رویدادها»: «⬇ Excel (.xlsx)» downloads a file named `smt-events-<UTC>Z.xlsx`. Open it in
   Excel. Row 1 is the note in Persian, row 2 the headers in bold, and the sheet reads from the
   right: the Jalali date is the rightmost column, as in the page.
2. Write a note with «✍ یادداشت» whose text starts with `=`, such as `=1+1`. Download the workbook
   again: that cell shows `=1+1` as text, not `2`, and its formula bar shows an apostrophe in front.
3. «🏭 تولید»: «⬇ Excel (.xlsx)» downloads `smt-production-<UTC>Z.xlsx`. Its first rows are the
   three notes (the not-a-safety-function note, the production note and the day note), then the
   headers, then one row per shift and a total row.

## How to test

Run from the repository root. CI runs the workspace-wide `cargo fmt --all --check`,
`cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace`, which
include items 1 to 3. CI runs no Python. [Edit 2026-11-05, no longer true (combined review fix r1-69): the `ps-tests` job now runs every Python test of the repository, through `scripts/test_head_plc_python.ps1`, `scripts/test_python_scripts.ps1` (which runs `scripts/test_journal_store.py` and `scripts/test_journal_service.py`), `scripts/test_python_vision.ps1` and `scripts/test_python_camera.ps1`, with numpy, OpenCV and openpyxl installed from `scripts/requirements-tests.txt`. See `docs/SAFETY-RESIDUALS.md`, 2026-11-05, combined review fixes: tests.] Its `ps-tests` job runs every `scripts/test_*.ps1`
under PowerShell 7 and every `scripts/test_*.mjs` with node, through `scripts/run_ps_tests.ps1`,
so the PowerShell items below run in CI as well. The Python items are run by hand (Python 3.8
or newer, standard library only, where the machine PC has `C:\Python314`), and Windows
PowerShell 5.1 (`powershell.exe`) is exercised only on the machine PC.

1. `cargo test -p smt-contract --test journal_fault_catalogue`: `journal_faults.json` matches
   `FaultCode::ALL` and `default_policy_table()` text for text; 902 `OperatorStopRequest` and
   203 `AxisFollowingError` exist under those names in the file; every code appears once with
   its own number and the fingerprint is the profile's; the file's note keeps every standing
   residual.
2. `cargo clippy -p smt-contract --all-targets -- -D warnings`
3. `cargo fmt --all --check`
4. `python3 -I scripts/test_journal_store.py`: the schema loads, every table is STRICT and
   rejects a wrong type, `application_id` and `user_version` are set, an SQLite older than 3.38
   is refused with the Persian text, a newer database opens read-only and a foreign one is left
   alone, a migration takes a verified backup first; the spool writer's seq, newline guard,
   relays and failed writes; a cursor reset and a rebuild give identical rows; an ingester
   SIGKILLed 20 times while ingesting 20,000 lines ends with exactly 20,000 events, no
   duplicate and every counter summed once; a copy that lost its WAL re-ingests to the full
   count; a torn tail waits for its newline, while a finished file's torn tail and a fused line
   go to `bad_line` with their bytes and a `journal.bad_line` event; unknown kinds are kept with
   `registered = 0`; seq gaps and clock jumps become derived events; PowerShell 5.1 lines are
   accepted; every message `webui-server.ps1` refuses or stops with classifies to a real cause
   (it prints any that does not); 902 and 203 appear only in their exact cases and no ZMC event
   carries a code; counters, reset markers and the gantry's enabled time reach `v_usage` and
   `usage_hour`; runs from the page and `production-log.jsonl` join by `run_uid`, cancelled runs
   stay out of the completed totals and a shrunk or replaced log adds no duplicate; `local_day`
   and `g2j` (against the node fixture); Persian search; the command line; and that every new
   file and this document carry the not-a-safety-function statement with every residual. Also
   what the review asked for: a time in the wrong unit is a bad line that stops nothing; a
   clock set forward or back adds no enabled time that was not measured; a stale-clock file
   name finishes nothing, and once a file was seen growing only another file seen growing
   finishes one; a finished file that grows ends as a rebuild would; a reused identity and a
   negative count are bad lines; a bad line is dated alike however the passes fell; a run's kind
   does not depend on the order its events arrive in; a refused or newer database's file and
   WAL are left byte for byte; and no title claims a physical outcome.
   Step 3 added: events page newest first on `(t_ms, id)` with ties, for every page size, with
   the Persian titles and the fault name joined, and filters that make no sense refused; the
   day's summary, runs, usage, measurements, configuration history and versions and vision-cal
   history; a night shift that runs past midnight is counted on the day it started, in both
   groupings, and cancelled and open runs stay out of the counts but are listed; the CSV starts
   with a BOM, uses CRLF, has the note first (not with `raw=1`), applies the formula guard,
   keeps numbers raw and round-trips Persian, and an export too large is refused; a backup taken
   while another thread ingests passes `quick_check` and keeps `application_id`,
   `user_version` and its sha256 sidecar, its configuration archive matches its MANIFEST, a
   mirror is verified and a missing one is never created, and too little disk space writes
   nothing; retention with an injected clock keeps 14 daily and 12 monthly backups; corrupting
   bytes in pages of `smt.db` leads `recover()` to keep the damaged file and a stale WAL beside
   it, restore the newest backup that verifies (passing over a tampered one and one made by a
   newer version) and replay to an identical `(src, boot, seq)` set and identical tables; with
   no backup a rebuild is identical; a newer `user_version` gives read-only mode with no ingest
   and the `db_newer` warning; a test-only migration 2 takes a pre-migration backup and records
   its sha256; an edited migration is reported as `migration_edited`; and `journal.lock` keeps
   `--rebuild` from running beside another holder. And what the review of step 3 asked for: a
   negative nozzle offset in the `params` export is a number; the `usage` export and `usage()`
   say the count since a reset runs from the reset's hour; an archive or a mirror copy that
   cannot be put in place over a file held open leaves the kept one matching its sidecar, and a
   sidecar that cannot be put in place leaves none; a sharing violation on `machine-state.json`
   is read again, and one that persists is named in the MANIFEST and is a `config` failure while
   the other files are archived; retention goes on past a file it cannot remove, here and in the
   mirror, and says so as stage `retention`; and `DataLock.acquire(wait_s)` waits for a lock
   that is let go and gives up after `wait_s`.
   Step 5 added: every kind `webui-server.ps1` writes (each `Write-Journal "<kind>"` literal,
   and the worker's own `log.gap`, `counters`, `alive` and `spool.close`) is in `EVENT_KINDS`
   with a Persian title, and none is an E-stop kind; the busy answer it records during homing
   classifies as `busy`; the homing watch names its stops so that only `homing_watch_stop`
   carries 902, never `homing_watch_disarm`; the comment on the server's journal block and the
   header of `scripts/test_event_log.ps1` carry the statement with every residual.
   After review: every `Write-Journal` call names its kind as a quoted constant, in either
   quote style; a `safe_state` marked `follows_stop` is a `warning` that keeps its cause, out
   of `v_stop` and `machine|stops`, and a reclassification gives the same; and lines written
   out of order count their enabled time once, with no clock jump or gap. Step 6 added: every
   metric the server counts has a Persian title in `USAGE_METRICS`, and `send_errors`'s says
   the frames were not sent. Step 8 added: every `Write-LauncherEvent` call in
   `Launch-SMT-Studio.ps1` names its kind as a quoted constant, the kinds are exactly
   `launcher.start`, `launcher.session_end` and `spool.close`, all registered with a Persian
   title and none an E-stop kind; the launcher's journal comment and the one over its
   window-close disarm, and the header of `scripts/test_launcher_journal.ps1`, carry the
   statement with every residual, and so do the comments over `Stop-Started`, `Stop-Ours`, the
   failed start and the default-browser branch, each saying what it does not do; each failed
   start (`port_busy`, `server_exited`, `server_timeout`) says `start failed: <how>` in `msg`
   and, after its `launcher.session_end`, runs `Stop-Started $started` (none for a busy port),
   then writes `spool.close`, then shows its message box last, never using `Stop-Ours`; and
   seven launcher sessions as the launcher writes them are read in: a disarm `ok` is `info`,
   `timeout` and `error: ...` are warnings, a failed start (no disarm posted) is `info`, with
   `start failed: <how>` as its `msg` and in its search text; `spool.close` closes a session at once with the launcher's pid
   as the boot's; a launcher killed before its close is finished by the next launch and is the
   only unclean one; no launcher session gets a `session.ended_armed` hint, a gap or a bad
   line; and a reclassification gives the same severities. Step 11 added: every view's workbook
   (`export_xlsx`) is a package whose seven parts parse and whose relationships and content types
   resolve, and holds the CSV's rows cell for cell, with the note in row 1 and bold frozen headers
   under each view's notes; the sheet is right to left; numbers are number cells; text Excel would
   read as a formula is quoted text, and no part holds a formula; Persian is unchanged in
   sharedStrings; the styles are as written; the same rows give the same bytes; an unknown view
   and a workbook over the row limit are refused; `write_xlsx` cuts, replaces and sanitises as
   stated, refuses a sheet Excel cannot hold, and writes 5,000 rows whole; openpyxl, where it is
   installed, reads every view cell for cell as the CSV.
5. `node scripts/gen_jalali_fixture.js --check`: the committed `scripts/fixtures/jalali.json`
   still matches this node's `Intl` (needs a node with full ICU). Without `--check` it
   regenerates the fixture.
6. `python3 journal_store.py --check-spool FILE`: validates one spool file and exits 1 on a bad
   line, an unknown kind or a seq that is not contiguous. The producers' tests use it.
7. `python3 journal_store.py --dump-kinds`: the kinds, causes, chips, warnings and the fixed
   note as UTF-8 JSON, for the page's tests.
8. `python3 journal_store.py --backup-now --data-root DIR`: with SMT Studio closed, one
   verified backup and configuration archive in `DIR\backup\`; exits 0 only when every stage
   succeeded, and 3 without writing anything while `journal.lock` is held.
9. `python3 journal_store.py --rebuild --data-root DIR`: with SMT Studio closed, rebuilds
   `smt.db` from every spool file and `production-log.jsonl` and keeps the old file as
   `smt.db.before-rebuild-<utc>`; exits 3 without changing anything while `journal.lock` is
   held.
10. `pwsh -NoProfile -File scripts/test_safe_state_output.ps1` (step 4): `Test-EncoderLimits`
    returns exactly one `$false` after a following error (`x_encoder_wired`, DPOS - MPOS over
    the limit) and after racking, and exactly one `$true` within the limits and with no encoder
    wired; `Sync-Hardware-State` then reads no AXISSTATUS and enters the safe state once,
    keeping the following error as the reason; `Test-StopRequested` returns exactly one `$true`
    for STOP and for disarm, and exactly one `$false` for a status poll and for a request
    refused as busy; each SAFE STATE line reaches the console and nothing reaches the pipeline;
    `Enter-SafeState` still clears the feeder queue before the drives and sets the same state,
    and `Invoke-SoftwareStop` sends the same frames in the same order, after RAPIDSTOP when
    `Test-StopRequested` takes the STOP; a console that throws on every write keeps no part of
    the safe state from running; `Enter-SafeState` calls no `Write-Output` (nor `echo`,
    `Write-Host`, `Out-Host`, `Out-Default`) and both its console writes sit in a `try` with a
    `catch`; the comment above `Enter-SafeState` names every standing residual, and the test's
    own header carries the statement. Run against the server before step 4, it fails 19 of its
    28 checks: the returns, the console lines, the source checks and `Sync-Hardware-State`'s
    second safe state. The checks of what `Enter-SafeState`, `Invoke-SoftwareStop` and
    `Test-StopRequested` send, and in what order, pass there too. From step 5 it also takes
    `Write-Journal` out of the server, because those functions call it; with no journal set up
    it returns at once, so the checks are unchanged.
11. The server's existing offline tests, re-run whenever `webui-server.ps1` changes:
    `pwsh -NoProfile -File scripts/test_homing_sim.ps1`, `scripts/test_stop_during_homing.ps1`,
    `scripts/test_production_counters.ps1` and `scripts/test_calibration_file.ps1`. Each takes
    the server's real functions from its source, so it must still parse and every top-level
    function must still load without the server running. `Write-Journal` returns at once when
    no journal is set up, which is how these run the hooked code unchanged (and
    `test_calibration_file.ps1` takes it out of the server from step 5, since `Set-Datum`
    calls it, and `Add-JournalCount` from step 6, since `Move-NozzleZ` calls it).
    Step 6 added to `test_production_counters.ps1`, through a stub `Write-Journal` that keeps
    what it is given: recording a run and reading the stats record nothing; a reset records
    `production.counters_reset` once, carrying the counters it replaced (both kinds, with their
    `since`) and the new `since`; and a second reset records zeros as what it replaced, a marker
    every time rather than a silent zero. Run against the server before step 6, those two reset
    checks fail.
12. `pwsh -NoProfile -File scripts/test_event_log.ps1` (step 5; on the PC
    `powershell.exe -NoProfile -File scripts\test_event_log.ps1`): takes the server's real
    journal block (its state, worker and start), the real hooked functions, `Send-Refusal`, the
    `/api/head/z-zero-here` and `/api/head/z-home` bodies and the loop's 500 catch, with the data
    root in a temporary folder, and checks that: `Write-Journal` writes nothing to the pipeline
    or the console; `Test-EncoderLimits` still returns exactly one `$false` after a following
    error, `Test-StopRequested` exactly one `$true` for STOP and disarm and one `$false` for a
    jog and a status poll, `Try-ConnectZmc` exactly one bool, and every hooked function the
    same actions in the same order and the same answer; `Write-Journal` is a no-op with
    `$journalSync = $null` and a broken queue raises nothing; each hook records its kind with
    the data listed under *What the server records* (via `homing_watch_stop`,
    `homing_watch_disarm` and `api/stop` with the request's route and number; the busy refusal
    but no status poll; no event for five steady-state `Sync-Hardware-State` calls; each ZMC
    bypass once; `zmc.connect_failed` for the first failure only, again after a success;
    `server.start` with the script's sha256, and `config.file_unreadable`); the kinds arrive in
    order, a stop's `safe_state` before its `stop.software`; a stop through the REAL
    `Disable-Drives` and `Lock-Gantry` lists every command it sent in order, the Y2 relink after
    `WDOG=0` included, and one that finds Y2 linked lists none; one STOP during the homing
    route's head reset gives the watch's `safe_state` and `stop.software`, then the route's own
    `safe_state` with `follows_stop` true (the only one), then `head.reset` and its refusal; a
    jog during `/api/head/z-home`'s head reset is recorded with `during` = `head_reset`; 10,000
    more events are each written once, with `seq` contiguous from 1, UTF-8 without a BOM, LF
    only, Persian intact, `t` invariant ISO and `t_ms` the same instant, ending in
    `spool.close`, the events' `mono_ms` never going back and no worker line stamped before a
    line ahead of it, and the counts go out in `counters` lines without the name the store
    would refuse; a torn fragment left in the file stays on its own line when the worker
    reopens it; a spool folder that cannot be created raises nothing on the main thread,
    `Get-JournalStatus` says `error` with 55 queued and 10 dropped, and once it can be the 5
    earlier events, the 50 queued and then a `log.gap` of 10 are written in that order, no
    line's time going back; a backlog of 30 events and a safe state, found when the worker
    starts, is written first, then `log.gap` and `counters` in the same batch, well before
    10 s, with neither `mono_ms` nor `t_ms` going back;
    past the queue cap 52 events are dropped and counted while 1,000
    stop-class events still fit; the spools pass `journal_store.py --check-spool` (the torn one
    with exactly its one bad line), when a Python is found; and, in the source, every
    `Write-Journal` call names its kind as a constant (from the parse) and none is an E-stop
    kind, the homing route records `head.reset` after its safe state for a STOP, the journal is
    set up and its worker started before `Add-Type` and the first connect, its clock is made in
    no function, `/api/status` reports the journal and records nothing, `Zmc-Exec` records
    only a non-zero code or a call that throws, and `Enter-SafeState` and `Invoke-SoftwareStop`
    record as their last statement. It prints the enqueue cost as an INFO line. Run against the
    server before step 5, it fails at once: there is no journal block to take.
    Step 6 added a section of its own, with the real `Zmc-Exec` against the stand-in
    controller's `ZMC_Execute` returning a chosen code, the loop's cross-origin check, the
    seven settings routes, `Write-CalibFile`, `/api/job/save`, the feeder block and its worker
    (in a runspace, against an address that cannot be sent to), `Add-FeederStroke`,
    `Move-NozzleZ` and the two valve routes. It checks that: `Test-JournalRate` returns exactly
    one `$true`, then exactly one `$false` each within 10 s, then `$true` handing back the 3 it
    held, keeps at most 256 keys plus `overflow`, and with `$journalSync = $null` every step 6
    helper is a no-op; `Zmc-Exec` answered with code 3 five times returns the same single string
    each time and records one `zmc.execute_error` (rc 3, head `MOVE`, nothing held), the next
    one 10 s on carries the 4 held back, fifty answered with 0 never reach the rate limit, a call
    that throws records its error with no code, and one not sent for want of a connection
    records nothing; five cross-site requests are each answered 403 with the same body, not
    served and nothing on the pipeline, and record one `request.forbidden` with the origin cut
    to 200 characters, the next (an `OPTIONS` preflight, 10 s on) carrying the 4 held back,
    while a same-origin request goes on unrecorded; each settings route records
    `config.changed` once, after its change and before its answer (from the source, and the
    datum check in both branches), and run with fake requests answers as before and records
    the new values under their names, a refused speed as a `refusal` only, and the datum
    check's renumber as a change followed by its refusal; `Write-CalibFile` returns exactly
    `""` for two writes, recording `calibration.saved` with the route and what the previous
    file was kept as, and its refusal for a third with nothing recorded; `/api/job/save`
    records the sha256 and size of the file as written and the job's Persian name, and a body
    that is not JSON only its refusal; three strokes on feeder 7 and one on feeder 9 whose first
    frame failed leave the feeder worker counting 6 and 2 frames it could not send while its
    loop carries on, and it still stops when told to; `Move-NozzleZ` returns exactly one string
    and keeps the same heights for a move down, up, unsent, to nozzle 13 and of zero steps;
    the valve routes answer as before; ten names the store would refuse (`feeder:81`, `Feeder:3`,
    a bare `nozzle`, a metric `Strokes_cmd` and others) and two fractions of a stroke reach no
    `counters` line; `server.stop`,
    run as the statement in the server, carries `{zmc:MOVE: 1, forbidden: 2}` held back; the
    `counters` lines sum to exactly 3 and 1 strokes, 6 and 3 send errors (the worker's and the
    request thread's), one Z down, and one vacuum open per nozzle with two for nozzle 5; the
    spool passes `--check-spool`; the speed route still takes `x_speed=NaN` (found, not
    changed), and a worker whose `ConvertTo-Json` writes a `NaN` or an infinite number bare, as
    5.1's does (emulated), writes each as a string, nested ones and the state's too, leaves a
    text that says `NaN` as it was, and its spool passes `--check-spool`; and, in the source,
    `calibration.saved` is the statement
    before `Write-CalibFile`'s `return ""`, `job.saved` and `production.counters_reset` come
    after their file is written and before the answer, the cross-origin branch records before
    its answer and still ends in `continue`, the feeder worker's `catch` holds only a `try` of
    its own, the journal is handed the feeder state after the feeder block, every count is a
    `*_cmd` or `send_errors`, `Add-FeederStroke` and `Move-NozzleZ` write no event, and each
    step 6 helper returns at once without a journal and does the rest inside a `try`. It also
    prints the count cost as an INFO line. Run against the server before step 6, it fails its
    first check (the step 6 functions are not there) and the `Zmc-Exec` check, and stops at the
    first step 6 call.
13. `python3 -I scripts/test_journal_service.py`: starts the journal service as a subprocess on
    127.0.0.1 with an ephemeral port (never 8083), a data folder and a code folder of its own,
    and stops every process it started, on failure too. It checks:
    - the health JSON's shape, `mirror_missing` while no second folder is named, `tz_mismatch`
      exactly when the clock is not +3:30, and `journal.start` with the three files' sha256s;
    - a POST from a foreign Origin is 403 `origin_refused` with the Persian text and nothing
      spooled, an allowed Origin is echoed and `*` is never sent, OPTIONS preflight answers
      204 or 403, and a foreign `Host` is 403 `host_refused`;
    - a measurement POSTed twice with the same uid is one row, a note and a usage reset reach
      the database within 1 s, page events make a run, and shifts set through `/api/settings`
      reach the production report;
    - events page on `(t_ms, id)` with ties, 7 at a time, identical to one page of 500 while a
      newer event arrives between pages;
    - `export.csv` is `text/csv; charset=utf-8` with a `Content-Disposition` file name and a
      BOM, and the note is left out with `raw=1`;
    - a second instance, and `--once`, exit 3 and write nothing while the lock is held;
    - a rewritten `nozzle-calibration.json` gives a `config_snapshot` and a `param_change`
      within 3 s, after a baseline with no changes; `/api/config/history` and
      `/api/config/version` serve them; a file that appears has every value new;
    - `machine-state.json` is recorded by its configuration sections only, a torn one is
      skipped and then picked up, `config.values_lost` names what went unknown, and a BOM is
      read;
    - a fake `vision-cal\records\` is indexed (not `.samples.json`, not a name that is no id),
      and `active.json` appearing and changing gives `vcal_activation` rows;
    - `/api/backup/now` writes a file whose sha256, sidecar and answer agree and that passes
      `quick_check`; a named mirror receives verified copies, and a missing one is
      `mirror_missing` with its path;
    - `disk_low` and `disk_critical` follow thresholds set through the environment, and below
      the critical one no backup is written;
    - an armed session followed by a new one gives `previous_session_armed` until the new one
      logs an arm, and, in process, until it logs a safe state;
    - a damaged `smt.db` at start is kept and rebuilt (`db_rebuilt`); `SQLITE_CORRUPT` while
      ingesting leads to a restored backup (`db_recovered`), and damage again within 10 minutes
      to `recovery_failed`, not a loop;
    - a database made by a newer version is read only, left byte for byte, and a configuration
      change is still spooled against it;
    - `--once` ingests, records the watched files and exits 0, and a second run adds no
      version;
    - a port already taken is logged while ingesting goes on;
    - SIGTERM ends the service with exit 0, its spool closed with `spool.close` and that close
      in the database;
    - 400, 404, 405, 411 and 413 answers carry their reason and Persian text;
    - this document names every endpoint, health code and refusal with its Persian text, and
      the new files carry the not-a-safety-function statement with every residual.
    And what the review of step 7 asked for:
    - the maintenance schedule on a clock the test moves: no backup at 19 h and one at 21 h, a
      failed one tried again after an hour and not at the next tick, none below
      `disk_critical`, `integrity_check` only after 5 quiet minutes and weekly, `PRAGMA
      optimize` daily; a backup dated 30 days ahead of the clock does not make every tick take
      one;
    - a recovery while a read is open: postponed, asked for again, new reads turned away and
      nothing written into the damaged file, then done once the read ends; a recovery that
      fails (a rename refused) is tried again and arms no loop guard; a backup whose copy fails
      its check has the live file checked and recovered; a clean end waits for a running backup;
    - `previous_session_armed` survives a restart in which nobody armed or disarmed, and a STOP
      in a later session clears it; SQLite's "malformed JSON" is not damage, with its error
      code (Python 3.11 on) or without (3.8);
    - the mirror folder is looked for aside, so a slow share never holds health; `disk_low`
      names a threshold set through the environment;
    - `HEAD`, an unknown method and a request line that does not parse are answered JSON; a POST
      with no Origin is refused when `Sec-Fetch-Site` says another site, and accepted from a
      local program; a parameter given twice, a number SQLite cannot hold and a search phrase
      too long are 200 or 400, never 500 or 503; data nested too deep, a body too deep to read,
      a whole number too large and a `uid` reused with another body are refused (400, 400, 400,
      409) and none of them is spooled or quarantined;
    - a port taken by another program is listened on within seconds of coming free; on Linux, a
      restart on the same port right after a clean end listens at once.
14. `pwsh -NoProfile -File scripts/test_launcher_journal.ps1` (step 8; on the PC
    `%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -File scripts\test_launcher_journal.ps1`):
    parses `Launch-SMT-Studio.ps1` and takes its real `Get-DataRoot`, `ConvertTo-LauncherArg`,
    `Get-MonoMs`, `New-LauncherJournal`, `Write-LauncherEvent`, `Invoke-LogRotation`,
    `Get-DisarmPostResult`, `Invoke-DisarmPost`, `Stop-Started` and `Open-ProcessHandle` out of
    it without running its top level (no window; the only processes it starts and stops are its own sleepers), in a
    temporary folder it removes, with every POST to a loopback port it opens itself. It checks:
    - the source: it parses, has a UTF-8 BOM and uses nothing Windows PowerShell 5.1 lacks;
      `Stop-Ours` matches `journal_service.py` as well; the logs are rotated after the leftovers
      are stopped and before the first process starts; the journal service starts first (hidden,
      `--data-root`, `--code-root`, `logs\journal.log` and `journal.err.log`) with no readiness
      gate, then the camera service, then the server with `-DataRoot`; `launcher.start` follows
      the three starts, before the wait for the server, with `python_found`, `data_root`,
      `data_root_problem` and `pids`, and `$started` holds the three `Process` objects, each
      start followed at once by `Open-ProcessHandle` on its object; the
      launcher's spool is set up once the splash shows and before the first start;
      `Write-LauncherEvent` opens its file as `FileStream(Append, Write, WriteThrough)`, writes,
      calls `Flush($true)` in the try body and `Dispose()` in its finally, in that order (a test on
      Linux cannot see durability, so this source check is the guard); the close is the disarm
      POST (5 s), `launcher.session_end` with `disarm_post` and `ps_pid`, 500 ms, `Stop-Ours` and
      `spool.close`, in that order, once; every `exit` is preceded by `launcher.session_end` and
      `spool.close`; statement by statement, a busy port writes `launcher.session_end`, then
      `spool.close`, then its message box, then exits, stopping nothing, and `server_exited` and
      `server_timeout` each write `launcher.session_end`, then run `Stop-Started $started`, then
      write `spool.close` with what it stopped, then show the box, then exit, with no
      `Stop-Ours` there; each failed start's `msg` is `start failed: <how>`; `Stop-Ours` is called
      only for the leftovers and at the close; every kind is a registered constant (through
      `journal_store.py --dump-kinds`), none an E-stop kind; the clock is one `Stopwatch` read
      only by `Get-MonoMs`; the comments over the journal, `Stop-Started`, `Stop-Ours`, the
      failed start, the window-close disarm and the default-browser branch each carry every
      residual and say what they do not do;
    - `Get-DataRoot`: `<code folder>/data`, no doubled separator, a blank `SMT_DATA_ROOT`
      ignored, one honoured and trimmed, a relative one taken from the code folder, a relative
      and a rooted one with `..` made full paths, a value `GetFullPath` refuses giving
      `<code folder>/data` with the reason (and raising nothing without a dictionary for it),
      and the spool written under it and nothing under the code folder;
    - nine awkward paths (spaces, quotes, trailing backslashes, a drive root, Persian, empty)
      quoted by `ConvertTo-LauncherArg` reach a real program's argv unchanged;
    - `Write-LauncherEvent`: a no-op without a journal and nothing on the pipeline; one file
      `launcher-<utc>-<boot>.jsonl`, UTF-8 without a BOM, LF only; 19 lines with `seq`
      contiguous; `t` Gregorian under fa-IR and the instant of `t_ms`; `mono_ms` from
      `Get-MonoMs`, null without a clock; Persian, nested data and a bare value read back in
      PowerShell and in Python; the lines pass `--check-spool`; a torn fragment stays on its own
      line; a line over 1 MB and data that is not JSON become a note; a folder that cannot be
      written raises nothing, keeps the error and spends the number, so `--check-spool` reports
      the gap;
    - the store reads 12 such lines with no bad line, gap or clock jump: `ok` is `info`,
      `timeout` and `error: ...` are warnings, a failed start is `info` with
      `start failed: server_exited` as its `msg` and in its search text, `spool.close` closes
      every session and none is unclean;
    - `Invoke-LogRotation`: the non-empty logs move to `logs\old` named by their last write
      (UTC), a taken name getting `-1`, with their content, over nothing; an empty log stays; 36
      old server logs become the 30 newest; every other file in `logs\` and `logs\old` is
      untouched byte for byte; a second run moves and removes nothing; names of one second order
      by their suffix; a `logs\old` that cannot be made, and a `logs` that does not exist, raise
      nothing;
    - the disarm result: a `TimeoutException`, PowerShell 7's `TaskCanceledException` (with or
      without a `TimeoutException` inside) and 5.1's `WebException` with status `Timeout` are
      `timeout`; a 500 is `error: <msg>` on one line, cut to 300 characters; a loopback server
      that answers 200 gives `ok` for a `POST /api/arm?on=0`, one that answers 500 `error: ...`,
      one that never answers `timeout` after the time given, and a port nobody listens on
      `error: ...`;
    - `Stop-Started`, against sleepers of the running PowerShell whose command lines both name
      a code folder and `journal_service.py` (so `Stop-Ours` would match both): it kills only the
      one it is given and lists it as {`pid`, `what`}, leaves the other running, skips a `$null`
      entry, a process not started and one that has exited, lists nothing twice, and writes
      nothing else to the pipeline; an object from `GetProcessById` (what 5.1's `Start-Process`
      hands back) holds no handle until `Open-ProcessHandle` makes it keep one, after which
      `Stop-Started` kills through it; for a process already gone neither raises and nothing is
      listed.
    Run against the launcher before step 8, it fails 34 of its 38 source checks, then says the
    functions are missing and stops there with `failures: 35`. Each of these mutations of the
    launcher is caught by at least one check: `WriteThrough` turned to `None` with `Flush($true)`
    removed; the failed starts stopping nothing; the failed starts back on `Stop-Ours`; the
    silent server's stop after its message box; `Kill()` removed from `Stop-Started`; an exited
    process listed; a residual dropped from the default-browser comment; a rooted
    `SMT_DATA_ROOT` left as given; a failed start's `msg` dropped; the spool set up before the
    splash; the fallback passing the raw value on; a busy port's box before its `spool.close`;
    `Open-ProcessHandle` not reading `.Handle`; the server's start not followed by it.
    From the builder's first round: the 500 ms wait removed, the journal service left out of
    `Stop-Ours`, `-DataRoot` dropped, a seq not spent on a failed write, rotation keeping
    everything, no newline guard, a rotated log overwriting another, and a bare
    `TaskCanceledException` read as an error. An error no check expected (a file a broken
    launcher did not write) is printed as a `FAIL` line and counted, so the run still ends with
    its `failures: N` line.
15. `node scripts/test_page_journal.mjs` (step 9; run by `scripts/run_ps_tests.ps1` with the other
    page tests): runs the page's whole inline script, `boot()` included, in node vm contexts with
    fake timers and a fake DOM, against a stand-in for the server on localhost:8080 (every answer
    a status whose `journal` block a section sets), nothing on localhost:8082, and on
    localhost:8083 a stub of the journal service or, in its last section, the real
    `journal_service.py` on 127.0.0.1 with an ephemeral port and a temporary data folder it
    removes. Python (`SMT_PYTHON`, `C:\Python314\python.exe`, `python3` or `python`) gives the texts
    to match; without one, those parts print `SKIP`. It checks:
    - the markup: one inline script that parses; `JOURNAL` next to `CAM`; the seven views in the
      plan's order and labels, only the events view shown at first; `NOTE_FA` verbatim in the
      events view; the ranges, the search, the CSV link, «✍ یادداشت» and «بیشتر…»; the two chips
      hidden at first, and `[hidden]` winning over `.badge`; the banners saying they disable
      nothing; no `data-motion` and no motion handler in tab 9 or the chips; the photos view
      holding the evidence grid with `calibration` in both filters; the health view's backup
      button, folder and four restore steps; the residuals over the chips, the tab and the
      script section;
    - the script section: every `${...}` is `esc(...)`, `JOURNAL` or an `...Html` value; no `fetch()` of its own, one `serverFetch` into `journalInflight`, always to `${JOURNAL}`; nothing disabled and no motion, ARM or STOP control touched; no
      machine address or server port; `setTab` handing tab 9 to `journalViewShown`; `EV_KIND_FA`
      and `EV_OUTCOME_FA` with «کالیبراسیون»;
    - `faDateTime`: 2026-10-19T00:07:31Z is `1405/07/27 03:37` (and `03:37:31` with seconds), by
      Intl and by the arithmetic; Tehran midnight is 00:00 and Nowruz turns the year; every day of
      `scripts/fixtures/jalali.json` both ways; a value that is no instant is «—»;
    - the texts: every warning code of `journal_store.py --dump-kinds` has the page's Persian,
      word for word, as have `journal_service.SERVICE_WARNINGS` and `REFUSAL_FA` (and the page has
      no refusal the service lacks); every category has a chip, in order; every warning the
      service fills (with `$&`, brackets and a backslash among the values) reads back to the
      service's text; `mirror_missing` `unset` shows `mirror_unset`; a changed disk threshold is
      shown as sent; the page's own codes say what clears them; an unknown code shows
      `warning_unknown`; the note limits, subject ranges, default shifts and offset match the
      service's; an `INFO` line counts the server's literal `Send-Refusal` messages
      `translateRefusal` covers;
    - the outbox: a note is stored with its uid, text, subject and time, posted at once as JSON
      to 8083, kept and retried every 30 s with the same body while the service is down, kept on
      a 503 and removed on the 200 that follows; 400, 404, 409 and 413 drop and count it and show
      `outbox_refused`, never posted again; 408, 429, 500 and 503 keep it; «صفر کردن شمارش» clears
      the counts; one uid is one item; three 5xx in a row end a pass and one does not hold the
      rest back; one flush at a time, a hanging POST given up after 8 s; 510 items keep the 500
      newest and count 10, in a red banner; a reloaded page posts what waits at once, oldest
      first, the stored body byte for byte; storage that throws keeps the note in memory, shows
      `storage_unavailable` and still delivers; an outbox that is not JSON is kept aside; a uid
      without `crypto`; the form refuses an empty note, one over 4000 characters and a bad
      subject;
    - the header: hidden when all is well; the stop chip's count and title; a server journal
      error opening the banners; «بستن», a new warning reopening them, the chip toggling them, a
      cleared warning forgotten and reopening when it returns; drops dated from `log.gap`, asked
      once, and «نامعلوم» without one; `journal_down`, `health_refused`, an unknown code, markup
      escaped; `/api/health` three times in 30 s while visible, never while hidden, at once when
      shown again, a hanging one given up after 8 s with never two in flight; the stop chip
      opening today's stops in one request;
    - the events view: opening tab 9 loads today once; newest first, today only; Jalali times;
      titles from `/api/kinds`, a cause's title; stop, refusal and warning classes, «۶۰ ثانیهٔ قبل»
      only on stops; a refusal's Persian with the server's text under it; markup escaped; the
      status and range lines; «جزئیات»; the 60 s before a stop, every category, oldest first;
      chips as repeated `cat`, in the list and the CSV link; an unknown chip ignored; the search
      debounced and cut to 200; «دیروز», «۷ روز», «این شیفت» (and the night shift at 02:00),
      «بازه…» with a bad and a good range; «بیشتر…» through 238 rows, each once; the 5 s refresh
      while in sight, never hidden, on another tab or another view, a hanging request given up
      with never two in flight, the error shown and cleared; a refused list in Persian; a
      delivered note refreshing the list 400 ms later; the chips' labels from `/api/kinds`;
    - the health view: the six figures with their values, the backup folder, the outbox; backup
      now posted once, straight to the service, with its report, `backup_busy`, a failure's stages
      and second copy, a second press posting nothing, a 180 s timeout; the photos view loading
      the camera service's archive; every request to localhost 8080, 8082 or 8083 and none of the
      journal's to the server's port;
    - STOP and DISARM with the service hanging (three of its requests in flight, a note among
      them) and with it down: each is posted to the server on 8080 at the same instant and
      answered, STOP leaves the journal's requests alone, and the `journal_down` that follows shows
      its banner and disables neither ARM nor the chips; `previous_session_armed` says it is a hint
      from the record, not a measurement of drive state, and is urgent;
    - against the real `journal_service.py`: the page reads its health, kinds and summary;
      every warning it gives reads back to its text; the preflight for the page's POST from
      `http://localhost:8080` is answered; a note goes through the outbox and comes back in the
      list escaped, with its time; the same uid again stays one row; another body under it is
      refused 409 and an empty one 400, both set aside; a refused GET's reason has Persian;
      130 notes page through «بیشتر…» each once; the search finds 11; the CSV link's query
      exports a CSV with its BOM; «۶۰ ثانیهٔ قبل»'s query is answered; «💾 پشتیبان‌گیری الان»
      takes a verified backup; with the service stopped the page shows `journal_down` and keeps
      a note, which it delivers at the next 30 s retry once the service is back.
    Each of these mutations of the page is caught: an unescaped `${ev.msg}`; a flush that does
    not yield first (the pass that cleared its own lock before it was set, a bug the test found);
    a cap of 400; 408 and 429 made permanent; one word of `disk_low` changed; the health poll
    running while hidden; a `.disabled` set on ARM; STOP made to wait for the outbox's flush
    before its own request.
16. Step 10 (run by items 4, 13 and 15): `scripts/test_page_journal.mjs` sections 11 to 18, and
    the step-10 checks of section 10 against the real `journal_service.py`. Section 11, the
    production view: the shift editor's defaults and its validation, a valid set sent at once
    with a uid and no `t_ms`, a refusal shown with its reason and nothing queued, a save queued
    while the service is down, and one that hangs for 8 s queued. Section 12, the maintenance
    view: the counters and their escaping, «صفر کن» asked, a cancelled, empty and over-long
    answer each recording nothing, and a reset sent as a marker through the outbox with its item,
    metric, action and trimmed note. Section 13, the measurements: the table, the failed red and
    the aborted amber, the trends from done rows, and the escaping. Section 14, the settings: the
    history of each file, the download of a version, and the vision-calibration activations.
    Section 15, the one-time move of `smtRepeatHist`: the uid from `when`, stable across reloads,
    and the flag. Section 16, the repeat test's rig: a confirmed test that runs to the end writes
    one `repeat_test` record with every trip's error and time; each abort (`move_refused`,
    `marker_lost_after_trip`, `trip_not_stopped`, `exception`, `stop_before_start`,
    `marker_not_seen`) writes its own reason; a STOP or Disarm at the first settle, at a settle after
    a trip, or during a trip writes `stop_during_test`, with no move after it; a test refused before
    it is confirmed writes none. Section 17, the wobble: four points give a done record with
    `wobble_um`, two points a failed record without it; a STOP during a camera read, or before a
    rotation, ends the sequence with no further rotation and no return to zero (`stop_during_test`);
    an exception is recorded and the button comes back. Section 18, the runner: `run.start` once the
    marks are read, the production record carrying the same `run_uid`, a cancelled `run.end` for a
    stop, a paused run's `run.paused`, a resume with no new start, a replaced list's `replaced` end,
    and `no_moves`; a STOP, pause or cancel during the last fiducial mark's read starts no run, which
    is checked in `prepareRun`, in `journalRunBegin`, and in the real `readFiducials` (which stops
    before the next mark); a global STOP during a run is recorded as `run.paused`, and ⏹ لغو then ends
    it. Each of these mutations of the page is caught: the STOP checks in `readFiducials` (before a
    mark, and after the last), `prepareRun`'s STOP count and its `runAbort` check, `journalRunBegin`'s
    guard, the repeat test's `stop_during_test`, the wobble's STOP checks before a rotation and before
    the return, its exception record and its button, `pauseAutoJob`'s `run.paused` record, the counters'
    decimals, and the production refresh after a delivery.
    Section 10 against the real service: the repeat and wobble rows read back, the shifts reach
    the report as a saved setting, the reset appears as a maintenance event, and the move reaches
    the service once.
    `python3 -I scripts/test_journal_store.py`, section 22, on Python 3.8 and 3.13: the
    measurement bodies as the page sends them are stored once each (a retried post is not a
    second row), the kind filter, an unknown kind refused, `run.paused` writing no run row, and
    the route-test report counting a completed run once and listing a cancelled one apart.
17. Step 11 (run by items 4, 13 and 15): `scripts/test_journal_store.py` section 16b, which item 4
    describes. `scripts/test_journal_service.py` section 8b: `export.csv?format=xlsx` is a zip served
    with the workbook's MIME type, an `.xlsx` file name and the CORS expose header, whose first cell
    is the note and whose sheet is right to left; no `format` is the CSV, and an empty one is a 400; an unknown
    format, and `raw=1` with `format=xlsx`, are 400 `bad_request`; the events filters and a
    production range reach the workbook. `scripts/test_page_journal.mjs`: the events and production
    views carry «⬇ Excel (.xlsx)» with the CSV link's query and `format=xlsx`, and the real service
    serves the events workbook for the search that the section runs, which is read back.
