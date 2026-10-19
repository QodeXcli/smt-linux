# The journal: one SQLite record of what the machine did

The owner (hamed) asked for one place that records what the machine did: stops and their
causes, refused commands, arm and disarm, homing and head-reset results, ZMC errors,
calibration and setting changes, production runs, measurements and maintenance counters. The
answer is one SQLite file on the machine PC, written by one stdlib Python process, fed by
append-only spool files that the server, the launcher and the page write.

The journal is built in the steps of its implementation plan. This document grows with them
and describes only what exists. **Today that is steps 1 and 2**: the fault catalogue, and the
core that every later step builds on: the spool writer (`journal_client.py`) and the store
(`journal_store.py`), which turns spool files into the database exactly once. No process runs
the store yet, and the server, the launcher and the page write no spool yet, so nothing on the
machine is recorded and nothing that runs on the machine has changed. The journal service, the
producers and the page arrive in later steps.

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

## What is recorded

One row per event in `event`, with a **kind**, a **category** (the events view's chips), a
**severity** (`info` < `notice` < `warning` < `stop`) and a Persian title. `stop` marks the
server's STOP request and its safe state: software asking for the gantry to stop or be
disabled, never proof that it did. A refused command is never a stop, and neither is a lost ZMC
link, after which the server only clears its own flags and nothing reaches the drives. The
kinds are `journal_store.EVENT_KINDS`, seeded into `event_kind` at every start, and `python3
journal_store.py --dump-kinds` prints them as JSON.

A title says what the server asked for or saw, **never a physical outcome**: nothing reports
back that a drive switched off or an axis stopped. `Disable-Drives` sends nothing at all while
the ZMC is not connected, and keeps no answer when it is, so a `safe_state` row cannot know
that the drives went off, and its title does not say so. The test fails on a kind or cause
title that claims a drive off, an axis stopped or a frame sent.

"Written by" is the producer the plan assigns. **Only the store's derived events and
`production.record` exist after step 2**; the server, the launcher, the journal service and
the page start writing in later steps.

| kind | category | severity | Persian title | written by |
|---|---|---|---|---|
| `stop.software` | stop | stop | درخواست توقف نرم‌افزاری (STOP) | server: `/api/stop`, and the homing watch (`data.via`) |
| `safe_state` | stop | stop | حالت امن: سرور خاموش کردن درایوهای گانتری را خواست (فرستاده شدن یا انجام شدنش تأیید نمی‌شود) | server: `Enter-SafeState` |
| `refusal` | refusal | notice | فرمان رد شد | server: `Send-Refusal` |
| `request.forbidden` | refusal | warning | درخواستی از صفحهٔ دیگر رد شد | server: cross-origin check |
| `arm` | arm | info | ARM زده شد | server |
| `datum.set` | homing | info | مرجع گانتری ثبت شد | server |
| `homing.done` | homing | info | Home گانتری کامل شد | server |
| `head.reset` | homing | info | ریست هد | server |
| `head.z_zero_asserted` | homing | notice | اپراتور اعلام کرد همهٔ نازل‌ها بالا هستند | server |
| `zmc.connected` | zmc | info | به کنترلر ZMC وصل شد | server |
| `zmc.connect_failed` | zmc | warning | اتصال به کنترلر ZMC برقرار نشد | server |
| `zmc.connection_lost` | zmc | warning | ارتباط با کنترلر ZMC قطع شد؛ سرور به گانتری دسترسی ندارد (توقف نیست) | server: ZMC bypass in `Sync-Hardware-State` |
| `zmc.not_answering` | zmc | warning | کنترلر ZMC جواب نداد؛ سرور به گانتری دسترسی ندارد (توقف نیست) | server: ZMC bypass |
| `zmc.program_restarted` | zmc | warning | برنامهٔ کنترلر ZMC از نو شروع شد؛ سرور مرجع را پاک کرد (توقف نیست) | server: ZMC bypass |
| `zmc.execute_error` | zmc | warning | کنترلر ZMC فرمانی را با خطا جواب داد | server |
| `config.changed` | config | info | تنظیمی از صفحه عوض شد | server |
| `config.file_changed` | config | info | فایل تنظیمات عوض شد | journal service: config watcher |
| `config.values_lost` | config | warning | مقادیری از تنظیمات پاک شد | journal service: config watcher |
| `config.file_unreadable` | config | warning | فایل تنظیمات خوانده نشد؛ مقادیر پیش‌فرض برگشت | server |
| `calibration.saved` | config | info | کالیبراسیون نازل ذخیره شد | server |
| `job.saved` | config | info | برنامهٔ برد ذخیره شد | server |
| `setting.changed` | config | info | تنظیم سوابق عوض شد | journal service |
| `run.start` | run | info | اجرا شروع شد | page |
| `run.paused` | run | info | اجرا مکث کرد | page |
| `run.end` | run | info | پایان اجرا | page |
| `production.record` | run | info | اجرا تمام و ثبت شد | the server's `production-log.jsonl`, read by the store (this step) |
| `production.counters_reset` | run | notice | شمارنده‌های تولید صفر شد | server |
| `measurement` | measurement | info | اندازه‌گیری | page |
| `maintenance.action` | maintenance | info | کار نگهداری یا صفر کردن شمارنده | page, through the journal service |
| `counters` | maintenance | info | شمارش فرمان‌های فرستاده‌شده | server's journal worker, every 10 s when non-empty |
| `note` | note | info | یادداشت | page, through the journal service |
| `server.start` | system | info | سرور شروع به کار کرد | server |
| `server.stop` | system | info | سرور بسته شد | server |
| `server.exception` | system | warning | خطای داخلی سرور (HTTP 500) | server |
| `launcher.start` | system | info | SMT Studio باز شد | launcher |
| `launcher.session_end` | system | info | SMT Studio بسته شد | launcher, with the disarm POST's result |
| `journal.start` | system | info | سرویس سوابق شروع به کار کرد | journal service |
| `spool.close` | system | info | فایل صف رویدادها عادی بسته شد | every writer, on a clean close (`journal_client.SpoolWriter.close`) |
| `alive` | system | info | نشانهٔ زنده بودن (ذخیره نمی‌شود) | server's journal worker, every 60 s |
| `log.gap` | system | warning | شکاف ثبت: صف حافظه پر شد و رویدادهایی ثبت نشد | server's journal worker, after its queue dropped events |
| `journal.gap` | system | warning | شکاف ثبت: شمارهٔ رویدادها پیوسته نیست | the store (derived) |
| `journal.bad_line` | system | warning | خط خوانده‌نشده در فایل صف | the store (derived) |
| `clock.jump` | system | warning | ساعت ویندوز جابه‌جا شد | the store (derived) |
| `session.ended_armed` | system | warning | جلسهٔ سرور در حالت ARM تمام شد | the store (derived) |
| `backup.done` | system | info | پشتیبان سالم گرفته شد | journal service |
| `backup.failed` | system | warning | پشتیبان گرفته نشد | journal service |
| `db.recovered` | system | warning | بانک سوابق از پشتیبان بازسازی شد | journal service |

Adjustments the store makes to a kind's row:

- `safe_state` with cause `operator_disarm` is severity `info` in category `arm`: a disarm is
  shown with ARM and is not a stop.
- `head.reset` is a `warning` when `data.missing` is non-empty or `data.ok` is false.
- `zmc.connection_lost`, `zmc.not_answering` and `zmc.program_restarted` stay `warning` and
  are **never a stop**, whether or not `data.gantry_was_enabled` is true. These are the
  server's ZMC bypass paths in `Sync-Hardware-State`: the server clears its own
  `gantry_enabled` and `datum_set`, leaves `armed=true`, and sends nothing, because it cannot
  reach the ZMC. They are a loss of control, recorded as what it is; their titles say so, and
  they are not in `v_stop` or the day's stop count.
- `launcher.session_end` is a `warning` when `data.disarm_post` is present and not `ok`.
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
| `other` | `safe_state` | stop | حالت امن با علت دسته‌بندی‌نشده |
| `arm_gate` | `refusal` | notice | دستگاه ARM نیست |
| `arm_not_taken` | `refusal` | warning | ARM یا ریست نگرفت |
| `zmc_down` | `refusal` | warning | کنترلر ZMC وصل نیست |
| `head_link` | `refusal` | warning | فرمان به برد هد نرسید |
| `lamp_link` | `refusal` | warning | فرمان چراغ دوربین نرسید |
| `gantry_state` | `refusal` | notice | وضعیت گانتری اجازه نمی‌دهد |
| `soft_limit` | `refusal` | notice | بیرون از محدودهٔ مجاز حرکت |
| `nozzle_down` | `refusal` | notice | نازلی پایین است |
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
| `cross_origin` | `request.forbidden` | warning | درخواست از صفحهٔ دیگری آمده بود |
| `refusal_other` | `refusal` | notice | علت دسته‌بندی‌نشده |

## Where the data lives

The data root is `<code folder>\data\` unless `SMT_DATA_ROOT` names another folder (see
*Decisions and defaults*). `journal_client.data_root()` resolves it.

| path | what | deleted? |
|---|---|---|
| `spool\<src>-<yyyymmddThhmmssZ>-<boot>.jsonl` | one append-only file per producer process start | never, in v1 |
| `smt.db`, `smt.db-wal`, `smt.db-shm` | the database, in WAL mode | never by the journal |
| `backup\smt-premigration-v<from>-to-v<to>-<utc>.db` and `.sha256` | the verified copy taken before a migration | kept |
| `<code folder>\production-log.jsonl` | the server's own run log, read in place (source `code:production-log.jsonl`) | never by the journal |

The daily backups, `journal.lock` and the configuration archive arrive with the journal service
in later steps.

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
- The store accepts what PowerShell 5.1 and 7 write: a BOM, `<`-style escapes,
  `\/Date(...)\/` strings inside `data` (kept as text), CRLF, integral numbers written as
  floats.

`python3 journal_store.py --check-spool FILE` validates one file without a database and exits
1 if a line is bad, a kind is unknown or a writer's seq is not contiguous.

## How the store reads the spools

`journal_store.ingest_once(conn, data_root, code_root)` is one pass (the journal service will
call it every 250 ms). For every spool file in name order, then `production-log.jsonl`:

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
  reset's hour (the plan's SQL, kept as written): up to an hour of use before the reset is
  included, so a count does not read 0 right after it is reset.
- **Gantry enabled time** runs, within one process, from the first record with `st.en = true`
  to the first with `st.en = false`, or to the last record of a process that ended uncleanly.
  It is summed step by step as the records are read: each step between two records counts the
  smaller of its wall-clock and monotonic deltas that is not negative, nothing when neither
  is, and nothing for a step over a day. So a clock set forward or back adds no time that was
  not measured, and the time after a process's last record is never counted. It is split
  across hours into `gantry|enabled_s` and is a **lower bound**. It deliberately does not use
  `armed`, which the three ZMC bypass paths leave true.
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
| not a database at all | raises `sqlite3.DatabaseError`: corruption, for recovery (step 3), never a silent new file | |

SQLite may still rebuild the `smt.db-shm` index of a file it only read; that file holds no data.
Meanwhile the spools keep every event. The warnings' Persian texts are `journal_store.WARNINGS`;
each says why and what clears it, and none disables a button.

## What can still be lost

An event is durable once its spool line is flushed. From then on it survives a kill or crash
of any process (the journal's included), a corrupt database and a lost WAL. These windows
remain:

- **Before the line is written.** Events still in a producer's memory: for the server, about one
  20 ms cycle plus serialisation, at a power cut or `Stop-Process -Force` (the launcher waits
  500 ms after its disarm POST to cover the normal close); for the page, between a click and its
  outbox write. When a queue overflows, the drops are counted and written as `log.gap`.
- **A STOP is carried out before it is recorded.** A `stop.software` row says that software
  asked for a stop and which frames it sent, never that anything stopped.
- **A disk that ignores FlushFileBuffers** (Windows write-cache policy, consumer SSDs) can lose
  a flushed line at a power cut. A UPS is the real mitigation.
- **A lost tail is not a gap.** A seq gap shows a line lost in the middle of a session; lines
  lost at the end show only as a session that ended without `spool.close`.

## Restoring by hand

The database is a cache of the spools, so restoring is never a loss of anything the spools
hold:

1. Close SMT Studio, so nothing has `smt.db` open.
2. Either copy a verified backup from `data\backup\` over `data\smt.db` (check its `.sha256`
   first, and delete `smt.db-wal` and `smt.db-shm`), or delete `smt.db`, `smt.db-wal` and
   `smt.db-shm` to rebuild from scratch.
3. Re-read the spools. Once the journal service runs (a later step), starting SMT Studio does
   this. Until then nothing runs the store, so run it by hand from the code folder (with
   `SMT_DATA_ROOT` set, that folder in place of `data`):
   `python -c "import journal_store as js; c = js.open_db(r'data\smt.db')[0]; [0 for _ in iter(lambda: js.ingest_once(c, 'data', '.')['progress'], False)]"`
   It re-reads whatever is newer than the restored copy's cursors, or every spool file and
   `production-log.jsonl` for a rebuild.

Keep the spool folder: it is the record. A rebuild from it gives the same rows, which
`scripts/test_journal_store.py` checks table by table.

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
- `run.paused` is stored as an event only: the `run` table has no column for it. A `run.end`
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
- **File sharing between the PowerShell writer and Python**: whether the server opens its spool
  so that Python can read it while it writes.
- **FlushFileBuffers** being honoured by the PC's disk (see *What can still be lost*).
- **PowerShell 5.1 itself** writing the format: the accepted shapes are tested from samples.

## How to test

Run from the repository root. CI runs the workspace-wide `cargo fmt --all --check`,
`cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace`, which
include items 1 to 3. CI runs no Python or node: items 4 to 7 are run by hand (Python 3.8 or
newer, standard library only; the machine PC has `C:\Python314`).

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
5. `node scripts/gen_jalali_fixture.js --check`: the committed `scripts/fixtures/jalali.json`
   still matches this node's `Intl` (needs a node with full ICU). Without `--check` it
   regenerates the fixture.
6. `python3 journal_store.py --check-spool FILE`: validates one spool file and exits 1 on a bad
   line, an unknown kind or a seq that is not contiguous. The producers' tests use it.
7. `python3 journal_store.py --dump-kinds`: the kinds, causes, chips, warnings and the fixed
   note as UTF-8 JSON, for the page's tests.
