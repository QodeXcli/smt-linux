# The journal: one SQLite record of what the machine did

The owner (hamed) asked for one place that records what the machine did: stops and their
causes, refused commands, arm and disarm, homing and head-reset results, ZMC errors,
calibration and setting changes, production runs, measurements and maintenance counters. The
answer is one SQLite file on the machine PC, written by one stdlib Python process, fed by
append-only spool files that the server, the launcher and the page write.

The journal is built in the steps of its implementation plan. This document grows with them
and describes only what exists. **Today that is steps 1 to 4**: the fault catalogue; the core
that every later step builds on, the spool writer (`journal_client.py`) and the store
(`journal_store.py`), which turns spool files into the database exactly once; the store's
reading and keeping: the queries, the production report, CSV export, verified backups and
corruption recovery; and, in the server, the fix the server's recording will stand on:
`Enter-SafeState` prints its lines to the console instead of returning them (*The server's
SAFE STATE line*). No process runs the store yet, and the server, the launcher and the page
write no spool yet, so nothing on the machine is recorded. Step 4 is the only one that changes
what runs on the machine: where two lines are printed and, in a path that is dormant while no
encoder is wired, what `Test-EncoderLimits` returns. The stop's own actions are unchanged. A
backup or a rebuild can be run by hand from the command line. The journal service, the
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

"Written by" is the producer the plan assigns. **Only the store's derived events,
`production.record`, and the store's own `backup.done`, `backup.failed` and `db.recovered`
exist after step 4** (step 4 adds no kind and writes no event); the server, the launcher, the
journal service and the page start writing in later steps.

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
| `backup.done` | system | info | پشتیبان سالم گرفته شد | `journal_store.backup_now`, through the journal's spool (this step) |
| `backup.failed` | system | warning | پشتیبان گرفته نشد | `journal_store.backup_now`, one per failed stage (this step) |
| `db.recovered` | system | warning | بانک سوابق بازسازی شد | `journal_store.recover`, after a restore or a rebuild (this step) |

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
| `backup\smt-YYYYMMDD-HHMMSS.db` and `.sha256` | a verified database backup; the name is UTC | by retention: the newest of each of the 14 most recent days and of the 12 most recent months are kept |
| `backup\config-YYYYMMDD.zip` and `.sha256` | the configuration files, with a `MANIFEST` of their sha256s | by retention: the 30 most recent days, and the newest of every month |
| `backup\smt-premigration-v<from>-to-v<to>-<utc>.db` and `.sha256` | the verified copy taken before a migration | kept |
| `backup\*.part` | a copy being written; one left by a crash | after an hour, by the next backup |
| `smt.db.corrupt-<utc>`, with `-wal`, `-shm` | a damaged database and its side files, moved aside by recovery | never by the journal |
| `smt.db.before-rebuild-<utc>`, with `-wal`, `-shm` | the database a `--rebuild` replaced | never by the journal |
| `journal.lock` | held by the one process that writes `smt.db` | never; the lock, not the file, is what counts |
| `<code folder>\production-log.jsonl` | the server's own run log, read in place (source `code:production-log.jsonl`) | never by the journal |

The journal service (a later step) takes the daily backups on its schedule; until then
`python journal_store.py --backup-now` takes one by hand.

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
  reset's hour (the plan's SQL, kept as written; hours are cut on UTC, so in Tehran at minute
  30): up to an hour of use before the reset is included, so a count does not read 0 right
  after it is reset.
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
| not a database at all | raises `sqlite3.DatabaseError`: corruption, for `recover()`, never a silent new file | |
| an applied migration whose text has changed since (`schema_migration.sha256`) | opened and written as usual; the migration is not run again | `migration_edited` |

SQLite may still rebuild the `smt.db-shm` index of a file it only read; that file holds no data.
Meanwhile the spools keep every event. The warnings' Persian texts are `journal_store.WARNINGS`;
each says why and what clears it, and none disables a button.

## Reading it back

The query functions only read, so they run on a read-only connection
(`journal_store.read_only_connection(path)`: `mode=ro` and `query_only`). They are what the
journal service's API serves in a later step. A filter that makes no sense raises `ValueError`,
which the API is to answer with HTTP 400. Times are UTC epoch milliseconds, and every row also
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
- A cell longer than Excel keeps (32,767 characters) is cut at 32,000 and ends in `…`.
- An export of more than 100,000 rows is refused (`TooManyRows`, a `ValueError`) and a shorter
  range asked for. A file is never cut short.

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

The journal service takes a backup on its own schedule in a later step. Until then
`python journal_store.py --backup-now` takes one by hand.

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
`vision-cal\` itself in a later step.

Recovery is exact only while the spool files are kept, and v1 never deletes them.

## The command line

Each of these takes `journal.lock` in the data folder first. It is the lock the journal service
will hold for its whole life, so **close SMT Studio first**. While the lock is held by anything
else, the command prints why, changes nothing and exits **3**. The OS releases the lock when
its holder dies, so a killed process never leaves it stuck for long. **On Windows the release
can lag a kill** (the OS frees a dead process's locks when it gets to it), so a command run
right after one may exit 3 once: run it again. The journal service will wait a few seconds for
the lock (`DataLock.acquire(wait_s)`) before it gives up.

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
hold. `recover()` replaces a damaged database (*Corruption and recovery*), and the journal
service will call it by itself in a later step. These steps are for choosing a backup yourself:

1. Close SMT Studio, so nothing has `smt.db` open.
2. Either copy a verified backup from `data\backup\` over `data\smt.db` (check its `.sha256`
   first, and move `smt.db-wal` and `smt.db-shm` out of the folder, or a stale WAL is applied
   to the copy), or run `python journal_store.py --rebuild` to rebuild from scratch, which
   keeps the old file as `smt.db.before-rebuild-<utc>`.
3. Re-read the spools. `--rebuild` has already done it. After copying a backup: once the
   journal service runs (a later step), starting SMT Studio re-reads whatever is newer than the
   restored copy's cursors. Until then nothing runs the store, so run it by hand from the code
   folder (with `SMT_DATA_ROOT` set, that folder in place of `data`):
   `python -c "import journal_store as js; c = js.open_db(r'data\smt.db')[0]; [0 for _ in iter(lambda: js.ingest_once(c, 'data', '.')['progress'], False)]"`

A configuration file is restored the same way, by hand, with SMT Studio closed: from its
`config-YYYYMMDD.zip` (`sha256sum -c MANIFEST` checks it) or from the version the journal
recorded (`config_version`).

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
  into the morning of the 20th. In effect from step 3 in `production_report`; the setting
  `shifts` replaces it.
- **No second backup target.** *Default, the owner may change it.* Backups stay on the
  machine PC's own disk until hamed names a second one (a USB stick or a second disk) for
  `backup_mirror_dir`. Until then the journal's health reports warn that the backups live on
  one disk: they survive bugs and a corrupt database, but not a failed disk. In effect from
  step 3: every `backup_now` without a mirror reports `mirror_unset`.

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
  Excel's limit is cut at 32,000 characters and ends in `…`, so the cut shows. The
  `production`, `runs` and `usage` exports carry their own notes after the safety note.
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
  takes the same lock in a later step. A held lock is exit 3 with nothing written.
  `DataLock.acquire(wait_s)` can try again for a while, for Windows, where the lock of a killed
  holder is freed late; the command line does not wait.
- **`check_db(path)`**, which the plan does not list: `PRAGMA quick_check` through a read-only
  connection, answering ok, damaged (with why), or no verdict when the file could not be
  checked (none there, locked). It is the corruption probe the journal service will run before
  it calls `recover()`, in a later step; nothing calls it yet but the tests.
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
  re-read by the journal service's index in a later step, not by `recover()`.
- `db.recovered`'s Persian title is «بانک سوابق بازسازی شد» rather than «بانک سوابق از پشتیبان
  بازسازی شد», because a rebuild with no backup writes it too.
- Two Persian health texts beyond the plan's banner list, in the same form: `db_rebuilt` (no
  usable backup, rebuilt from the spools) and `migration_edited` (an applied migration's text
  changed since; the database still opens, and the migration is not run again).
- `backup_now` and `recover` write their events through the spool they are given, else through
  a `journal` spool writer of their own that they close at once. `journal_client` is loaded from
  beside `journal_store.py`, since `python -I` leaves that folder off the import path.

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

## How to test

Run from the repository root. CI runs the workspace-wide `cargo fmt --all --check`,
`cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace`, which
include items 1 to 3. CI runs no Python. Its `ps-tests` job runs every `scripts/test_*.ps1`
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
    `Test-StopRequested` send, and in what order, pass there too.
11. The server's existing offline tests, re-run whenever `webui-server.ps1` changes:
    `pwsh -NoProfile -File scripts/test_homing_sim.ps1`, `scripts/test_stop_during_homing.ps1`,
    `scripts/test_production_counters.ps1` and `scripts/test_calibration_file.ps1`. Each takes
    the server's real functions from its source, so it must still parse and every top-level
    function must still load without the server running.
