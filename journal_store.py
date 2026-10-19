"""
The SMT journal's store: one SQLite file of what the machine did, filled from spool files.

Standard library only, and no sockets. journal_service.py (a later step), which will be the only
process that writes smt.db, calls into this module; so do the tests. It must never import
vision_core (cv2, numpy).

WARNING The journal is a RECORD, not a safety function. It stops nothing, prevents nothing and
detects nothing in time. The machine's protection is unchanged by it:
  * a single-channel E-stop that needs a person;
  * no external device monitoring (EDM);
  * no guard interlock;
  * no controller- or drive-enforced travel limit;
  * racking (Y1 against Y2) undetected;
  * no software stop reaches the head board's Z lifts or rotations.
The E-stop input is mapped to no controller, so pressing it cannot be recorded, and there is
deliberately no E-stop event kind. A ZMC alarm or link loss that follows an E-stop is recorded
as what it is and is never relabelled.

How a fact reaches smt.db (journal plan sections 4 to 6)
--------------------------------------------------------
Every producer appends JSON lines to its own file under <data root>/spool/ and flushes them
(journal_client.py here; the PowerShell server and the launcher in their own code). ingest_once
reads every COMPLETE line after a per-file cursor, the spool files in name order and then the
server's production-log.jsonl, and inside one BEGIN IMMEDIATE transaction per file and pass:
  1. parses and validates each line. A line that fails goes to bad_line with its raw bytes and
     the reason, and a journal.bad_line event says so: nothing is skipped silently;
  2. inserts it into event with ON CONFLICT (src, boot, seq) DO NOTHING. A line read again is
     silent; one whose identity is stored with other content is a bad line (the stored row
     stands);
  3. only when a row was inserted, runs its projections (runs, measurements, usage counters,
     configuration history) in the same transaction;
  4. advances the cursor, and commits rows and cursor together.
A kill at any instant therefore leaves both or neither, a lost cursor only re-reads, and the
whole database can be rebuilt from the spools, which are never deleted.

Derived events (src 'derived') are not spooled: a seq that skips (journal.gap), a quarantined
line (journal.bad_line), a wall clock that moved against the monotonic one (clock.jump) and a
server session whose last record was armed (session.ended_armed). Each one's identity is
computed from what it describes, so a rebuild finds the same ones.

Conventions
-----------
Time      t_ms, UTC epoch milliseconds, is the clock of record. local_day is the Gregorian date
          at the fixed offset in meta.tz_offset_min (+210, Tehran; Iran has kept no daylight
          saving time since 2022). Jalali dates are rendered (g2j), never stored.
Severity  info < notice < warning < stop. 'stop' marks the server's STOP request and its safe
          state: software asking for the gantry to stop or be disabled, never proof that it did.
          A refused command is never a stop, and neither is a lost ZMC link: the server then only
          clears its own flags and nothing reaches the drives.
Fault     a contract FaultCode only where the code means the event exactly: 902
          OperatorStopRequest for stop.software via api/stop or homing_watch_stop, 203
          AxisFollowingError for the following_error safe state. Everything else is NULL, every
          zmc.* event included: a ZMC link loss is not 102 LinkTimeout. The policy columns of
          fault_code are the contract's policy, never a record of what the server did.
Counters  usage_hour counts COMMANDS the server sent (feeder strokes, vacuum opens, Z downs),
          never confirmed actions: the boards acknowledge nothing and no vacuum sensor is read.
          Gantry enabled time is a lower bound, and deliberately not taken from 'armed', which
          the three ZMC bypass paths leave true. It is summed line by line within one process,
          each step the smaller of its wall-clock and monotonic deltas (none over a day), so a
          clock set forward or back adds no time that was not measured.

WARNING What is NOT claimed here:
  * A stop row records that software asked for a stop and which frames it sent. It does not
    prove that anything stopped, and the stop was carried out before it was recorded.
  * A seq gap shows a line that never reached the disk in the middle of a session. A lost TAIL
    cannot show as a gap; it shows only as a session that ended without spool.close.
  * Refusals and safe states are classified by the server's English text, through versioned
    regular expressions. A text nobody anticipated keeps cause 'other' or 'refusal_other'
    rather than a guess.
  * session.ended_armed is a hint from the record, not a measurement of drive state.
  * "Finished" is inferred, not observed: spool.close; or another file of the same producer
    seen growing since this one last grew, and 10 s of the ingester's monotonic clock without
    growth; or, before any growth has been seen, another file of the producer written later
    and 120 s since this one was written. Never the stamp in a file's name. A finished file
    that grows after all is read on: its session.ended_armed is withdrawn and a torn tail it
    had is read again, so the rows end as one read of the whole file would leave them.
  * A bad line is identified by its file and byte offset. In a replaced production-log.jsonl,
    a second bad line at the same offset as an earlier one keeps only the first.
  * A t_ms outside 1980..2100 (seconds, microseconds or .NET ticks by mistake) makes its line a
    bad line: it is never stored, so it can never stop the lines after it.
"""

import argparse
import hashlib
import json
import math
import os
import pathlib
import re
import sqlite3
import sys
import time
import uuid
from datetime import datetime, timezone

APPLICATION_ID = 0x534D544A          # 'SMTJ' in the database header: a foreign file is refused
SCHEMA_VERSION = 1
MIN_SQLITE = (3, 38, 0)              # STRICT tables and the built-in JSON functions
TZ_OFFSET_MIN = 210                  # Tehran, +3:30, the default for meta.tz_offset_min
READ_MAX_BYTES = 4 * 1024 * 1024     # per source per pass
MAX_LINE_BYTES = 1024 * 1024         # same limit as journal_client.MAX_LINE_BYTES
HEAD_BYTES = 256                     # a replaced file is noticed by a change in its first bytes
FINISH_IDLE_MS = 10_000              # a file superseded by one seen growing, idle this long, is done
WRITE_IDLE_MS = 120_000              # superseded by file times only: idle longer than the server's 60 s alive
CLOCK_JUMP_MS = 2_000                # |wall delta - monotonic delta| above this is a clock.jump
MAX_PIECE_MS = 86_400_000            # enabled time between two lines over a day is not counted
T_MIN_MS = 315_532_800_000           # 1980-01-01Z: a t_ms before this is a unit error, not a clock
T_MAX_MS = 4_102_444_800_000         # 2100-01-01Z: well inside what Windows can format (year 3000)
SEARCH_DATA_CHARS = 4000             # how much of an event's data its search text includes
CLASSIFIER_VERSION = 1               # bump when a rule below changes: old rows are re-classified

SPOOL_DIR = "spool"
DB_FILE = "smt.db"
BACKUP_DIR = "backup"
PRODLOG_FILE = "production-log.jsonl"
PRODLOG_SOURCE = "code:production-log.jsonl"
FAULTS_FILE = "journal_faults.json"

# ==========================================================================================
# Schema v1, applied as migration 1. The text is the plan's, character for character: its
# sha256 is recorded in schema_migration, so an edit to an applied migration can be seen.
# ==========================================================================================

SCHEMA_V1 = """\
-- ⚠ A RECORD, NOT A SAFETY FUNCTION (single-channel E-stop that needs a person; no EDM; no guard
-- interlock; no enforced travel limit; racking undetected; no software stop reaches head Z/R).
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;   -- machine_id, created_ms, data_root, tz_offset_min=210, classifier_version
CREATE TABLE schema_migration (version INTEGER PRIMARY KEY, sha256 TEXT NOT NULL, applied_ms INTEGER NOT NULL, software TEXT NOT NULL) STRICT;
CREATE TABLE event_kind (kind TEXT PRIMARY KEY, category TEXT NOT NULL,
  severity TEXT NOT NULL CHECK (severity IN ('info','notice','warning','stop')),
  title_fa TEXT NOT NULL, registered INTEGER NOT NULL DEFAULT 1 CHECK (registered IN (0,1))) STRICT;
CREATE TABLE cause (cause TEXT PRIMARY KEY, kind TEXT NOT NULL,
  severity TEXT NOT NULL CHECK (severity IN ('info','notice','warning','stop')), title_fa TEXT NOT NULL) STRICT;
CREATE TABLE fault_code (number INTEGER PRIMARY KEY CHECK (number BETWEEN 100 AND 999), name TEXT NOT NULL UNIQUE,
  severity TEXT NOT NULL, response TEXT NOT NULL, latch TEXT NOT NULL, isolation TEXT NOT NULL, reset_authority TEXT NOT NULL) STRICT;
CREATE TABLE boot (src TEXT NOT NULL, boot TEXT NOT NULL, source TEXT, started_ms INTEGER, pid INTEGER,
  info TEXT CHECK (info IS NULL OR json_valid(info)), last_seq INTEGER NOT NULL DEFAULT 0, last_ms INTEGER,
  last_mono_ms INTEGER, last_armed INTEGER, enabled_since_ms INTEGER, closed INTEGER NOT NULL DEFAULT 0,
  finished INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (src, boot)) STRICT;
CREATE TABLE source_cursor (source TEXT PRIMARY KEY, off INTEGER NOT NULL DEFAULT 0, head_sha256 TEXT,
  finished INTEGER NOT NULL DEFAULT 0, updated_ms INTEGER NOT NULL) STRICT;           -- spool basenames, 'code:production-log.jsonl'
CREATE TABLE bad_line (id INTEGER PRIMARY KEY, source TEXT NOT NULL, off INTEGER NOT NULL, raw BLOB NOT NULL,
  reason TEXT NOT NULL, seen_ms INTEGER NOT NULL, UNIQUE (source, off)) STRICT;
CREATE TABLE event (
  id INTEGER PRIMARY KEY, src TEXT NOT NULL, boot TEXT NOT NULL, seq INTEGER NOT NULL,
  t_ms INTEGER NOT NULL, mono_ms INTEGER, off_min INTEGER, local_day TEXT NOT NULL,       -- local_day: Gregorian, meta tz_offset_min (+210)
  kind TEXT NOT NULL REFERENCES event_kind(kind), category TEXT NOT NULL,
  cause TEXT REFERENCES cause(cause), severity TEXT NOT NULL,
  subject TEXT,                                                                            -- 'machine','axis:Y1','nozzle:3','feeder:17','board:head','zmc'
  fault_code INTEGER REFERENCES fault_code(number),                                        -- exact mappings only
  route TEXT, req INTEGER, armed INTEGER, gantry_enabled INTEGER, datum_set INTEGER, x_mm REAL, y_mm REAL,
  msg TEXT NOT NULL DEFAULT '', data TEXT CHECK (data IS NULL OR json_valid(data)),
  search TEXT NOT NULL DEFAULT '', source TEXT, source_off INTEGER, ingested_ms INTEGER NOT NULL,
  UNIQUE (src, boot, seq)) STRICT;
CREATE INDEX event_t ON event (t_ms, id);
CREATE INDEX event_cat_t ON event (category, t_ms);
CREATE INDEX event_kind_t ON event (kind, t_ms);
CREATE INDEX event_day ON event (local_day, category, cause);
CREATE INDEX event_subj_t ON event (subject, t_ms) WHERE subject IS NOT NULL;
CREATE INDEX event_sev_t ON event (severity, t_ms) WHERE severity IN ('warning','stop');
CREATE TABLE run (run_uid TEXT PRIMARY KEY,                     -- page-minted uuid, else 'line:'||sha256(line)
  kind TEXT NOT NULL CHECK (kind IN ('route_test','production')), job_name TEXT, job_key TEXT, panel TEXT,
  started_ms INTEGER, finished_ms INTEGER, local_day TEXT,
  end_state TEXT CHECK (end_state IN ('completed','cancelled')), -- NULL = still open / never closed
  boards INTEGER, placements INTEGER, active_s REAL, fid_s REAL, motion_s REAL, dwell_s REAL, max_move_s REAL,
  moves INTEGER, dist_mm REAL, fiducials TEXT, clean INTEGER, profile_key TEXT,
  record TEXT CHECK (record IS NULL OR json_valid(record)),
  start_event_id INTEGER REFERENCES event(id), end_event_id INTEGER REFERENCES event(id), log_off INTEGER) STRICT;
CREATE INDEX run_day ON run (local_day, kind);
CREATE INDEX run_started ON run (started_ms);
CREATE TABLE measurement (uid TEXT PRIMARY KEY, event_id INTEGER REFERENCES event(id),
  kind TEXT NOT NULL CHECK (kind IN ('repeat_test','wobble','homing')), t_ms INTEGER NOT NULL, local_day TEXT NOT NULL,
  label TEXT, subject TEXT, outcome TEXT NOT NULL CHECK (outcome IN ('done','aborted','failed')), verdict TEXT,
  max_um REAL, mean_um REAL, noise_um REAL, um_per_px REAL, cycle_s REAL, distance_mm REAL, profile_key TEXT,
  data TEXT NOT NULL CHECK (json_valid(data)), imported_from TEXT) STRICT;
CREATE INDEX measurement_k ON measurement (kind, t_ms);
CREATE TABLE usage_hour (item TEXT NOT NULL, metric TEXT NOT NULL, hour_ms INTEGER NOT NULL, value REAL NOT NULL,
  PRIMARY KEY (item, metric, hour_ms)) STRICT;                   -- order-independent, so a rebuild gives the same totals
CREATE TABLE maintenance_action (event_id INTEGER PRIMARY KEY REFERENCES event(id), t_ms INTEGER NOT NULL,
  item TEXT NOT NULL, metric TEXT NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('reset','service','replace','clean','inspect')), note TEXT NOT NULL DEFAULT '') STRICT;
CREATE INDEX maintenance_i ON maintenance_action (item, metric, t_ms);
CREATE VIEW v_usage AS
  WITH r AS (SELECT item, metric, MAX(t_ms) AS t_ms FROM maintenance_action WHERE action='reset' GROUP BY item, metric)
  SELECT u.item, u.metric, SUM(u.value) AS total,
         SUM(CASE WHEN r.t_ms IS NULL OR u.hour_ms >= (r.t_ms/3600000)*3600000 THEN u.value ELSE 0 END) AS since_reset,
         r.t_ms AS last_reset_ms
  FROM usage_hour u LEFT JOIN r USING (item, metric) GROUP BY u.item, u.metric;
CREATE TABLE config_snapshot (file TEXT NOT NULL, sha256 TEXT NOT NULL, first_ms INTEGER NOT NULL, last_ms INTEGER NOT NULL,
  body TEXT NOT NULL CHECK (json_valid(body)), event_id INTEGER REFERENCES event(id), PRIMARY KEY (file, sha256)) STRICT;
CREATE TABLE param_change (id INTEGER PRIMARY KEY, event_id INTEGER NOT NULL REFERENCES event(id), t_ms INTEGER NOT NULL,
  file TEXT NOT NULL, path TEXT NOT NULL, old TEXT, new TEXT) STRICT;          -- old/new as JSON text
CREATE INDEX param_change_p ON param_change (file, path, t_ms);
CREATE TABLE vcal_record (id TEXT PRIMARY KEY, kind TEXT NOT NULL, created_utc TEXT, verdict TEXT, file_sha256 TEXT NOT NULL,
  samples_sha256 TEXT, datum_id TEXT, body TEXT NOT NULL CHECK (json_valid(body)), indexed_ms INTEGER NOT NULL) STRICT;
CREATE TABLE vcal_activation (event_id INTEGER NOT NULL REFERENCES event(id), kind TEXT NOT NULL, record_id TEXT,
  previous_id TEXT, t_ms INTEGER NOT NULL, PRIMARY KEY (event_id, kind)) STRICT;
CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT NOT NULL CHECK (json_valid(value)), event_id INTEGER REFERENCES event(id)) STRICT;
CREATE VIEW v_stop AS SELECT e.id, e.t_ms, e.local_day, e.kind, e.cause, e.msg,
  (SELECT MIN(a.t_ms) FROM event a WHERE a.kind='arm' AND a.t_ms > e.t_ms) - e.t_ms AS ms_to_next_arm
  FROM event e WHERE e.severity='stop' AND e.kind <> 'stop.software';
"""

MIGRATIONS = [(1, SCHEMA_V1)]

# ==========================================================================================
# The catalogue: what each kind is called on the page. Upserted at every start, so a title
# changed here reaches an existing database. A kind nobody registered is still kept: it is
# added with registered = 0 the first time a line carries it.
# ==========================================================================================

SEVERITIES = ("info", "notice", "warning", "stop")

# The events view's chips (journal plan section 8), one per category.
CATEGORIES = [
    ("stop", "🛑 توقف‌ها"),
    ("refusal", "⛔ فرمان‌های ردشده"),
    ("arm", "🔌 ARM/DISARM"),
    ("homing", "⟲ ریست و Home"),
    ("zmc", "⚙ ZMC و ارتباط"),
    ("config", "🛠 تنظیمات و کالیبراسیون"),
    ("run", "🏭 اجرا و تولید"),
    ("measurement", "📏 اندازه‌گیری"),
    ("maintenance", "🔧 نگهداری"),
    ("note", "✍ یادداشت"),
    ("system", "💾 سیستم و سوابق"),
]
CATEGORY_NAMES = tuple(c for c, _ in CATEGORIES)

# (kind, category, severity, title_fa). Who writes each one is in docs/JOURNAL.md. There is
# deliberately no E-stop kind: the E-stop input is mapped to no controller.
EVENT_KINDS = [
    # stops and safe states
    # A title says what the server asked for or saw, never a physical outcome: nothing reports
    # back that a drive switched off or an axis stopped (Disable-Drives sends nothing at all
    # while the ZMC is not connected, and keeps no answer when it is).
    ("stop.software", "stop", "stop", "درخواست توقف نرم‌افزاری (STOP)"),
    ("safe_state", "stop", "stop", "حالت امن: سرور خاموش کردن درایوهای گانتری را خواست (فرستاده شدن یا انجام شدنش تأیید نمی‌شود)"),
    # refused commands
    ("refusal", "refusal", "notice", "فرمان رد شد"),
    ("request.forbidden", "refusal", "warning", "درخواستی از صفحهٔ دیگر رد شد"),
    # arm (a disarm is the safe_state with cause operator_disarm, shown in this category)
    ("arm", "arm", "info", "ARM زده شد"),
    # homing, datum, head
    ("datum.set", "homing", "info", "مرجع گانتری ثبت شد"),
    ("homing.done", "homing", "info", "Home گانتری کامل شد"),
    ("head.reset", "homing", "info", "ریست هد"),
    ("head.z_zero_asserted", "homing", "notice", "اپراتور اعلام کرد همهٔ نازل‌ها بالا هستند"),
    # the ZMC and its link
    ("zmc.connected", "zmc", "info", "به کنترلر ZMC وصل شد"),
    ("zmc.connect_failed", "zmc", "warning", "اتصال به کنترلر ZMC برقرار نشد"),
    # The three ZMC bypass paths: the server only clears its own flags, and nothing reaches the
    # drives. A loss of control, recorded as what it is, and never a stop.
    ("zmc.connection_lost", "zmc", "warning", "ارتباط با کنترلر ZMC قطع شد؛ سرور به گانتری دسترسی ندارد (توقف نیست)"),
    ("zmc.not_answering", "zmc", "warning", "کنترلر ZMC جواب نداد؛ سرور به گانتری دسترسی ندارد (توقف نیست)"),
    ("zmc.program_restarted", "zmc", "warning", "برنامهٔ کنترلر ZMC از نو شروع شد؛ سرور مرجع را پاک کرد (توقف نیست)"),
    ("zmc.execute_error", "zmc", "warning", "کنترلر ZMC فرمانی را با خطا جواب داد"),
    # settings and calibration
    ("config.changed", "config", "info", "تنظیمی از صفحه عوض شد"),
    ("config.file_changed", "config", "info", "فایل تنظیمات عوض شد"),
    ("config.values_lost", "config", "warning", "مقادیری از تنظیمات پاک شد"),
    ("config.file_unreadable", "config", "warning", "فایل تنظیمات خوانده نشد؛ مقادیر پیش‌فرض برگشت"),
    ("calibration.saved", "config", "info", "کالیبراسیون نازل ذخیره شد"),
    ("job.saved", "config", "info", "برنامهٔ برد ذخیره شد"),
    ("setting.changed", "config", "info", "تنظیم سوابق عوض شد"),
    # runs and production
    ("run.start", "run", "info", "اجرا شروع شد"),
    ("run.paused", "run", "info", "اجرا مکث کرد"),
    ("run.end", "run", "info", "پایان اجرا"),
    ("production.record", "run", "info", "اجرا تمام و ثبت شد"),
    ("production.counters_reset", "run", "notice", "شمارنده‌های تولید صفر شد"),
    # measurements, maintenance, notes
    ("measurement", "measurement", "info", "اندازه‌گیری"),
    ("maintenance.action", "maintenance", "info", "کار نگهداری یا صفر کردن شمارنده"),
    ("counters", "maintenance", "info", "شمارش فرمان‌های فرستاده‌شده"),
    ("note", "note", "info", "یادداشت"),
    # the processes and the journal itself
    ("server.start", "system", "info", "سرور شروع به کار کرد"),
    ("server.stop", "system", "info", "سرور بسته شد"),
    ("server.exception", "system", "warning", "خطای داخلی سرور (HTTP 500)"),
    ("launcher.start", "system", "info", "SMT Studio باز شد"),
    ("launcher.session_end", "system", "info", "SMT Studio بسته شد"),
    ("journal.start", "system", "info", "سرویس سوابق شروع به کار کرد"),
    ("spool.close", "system", "info", "فایل صف رویدادها عادی بسته شد"),
    ("alive", "system", "info", "نشانهٔ زنده بودن (ذخیره نمی‌شود)"),
    ("log.gap", "system", "warning", "شکاف ثبت: صف حافظه پر شد و رویدادهایی ثبت نشد"),
    ("journal.gap", "system", "warning", "شکاف ثبت: شمارهٔ رویدادها پیوسته نیست"),
    ("journal.bad_line", "system", "warning", "خط خوانده‌نشده در فایل صف"),
    ("clock.jump", "system", "warning", "ساعت ویندوز جابه‌جا شد"),
    ("session.ended_armed", "system", "warning", "جلسهٔ سرور در حالت ARM تمام شد"),
    ("backup.done", "system", "info", "پشتیبان سالم گرفته شد"),
    ("backup.failed", "system", "warning", "پشتیبان گرفته نشد"),
    ("db.recovered", "system", "warning", "بانک سوابق از پشتیبان بازسازی شد"),
]
KIND_INFO = {k: (c, s, t) for k, c, s, t in EVENT_KINDS}

# Lines that update their boot's last-seen time and are never stored as events.
NOT_STORED = frozenset({"alive"})
# Lines whose data describes the process that wrote them (boot.info, boot.pid).
START_KINDS = frozenset({"server.start", "journal.start", "launcher.start"})

# (cause, kind, severity, title_fa). A cause names one kind; the two fallbacks are separate
# because a cause is its own primary key.
CAUSES = [
    # safe states: the reason Enter-SafeState was given
    ("software_stop", "safe_state", "stop", "توقف نرم‌افزاری (دکمهٔ STOP)"),
    ("operator_disarm", "safe_state", "info", "DISARM به دست اپراتور"),
    ("axis_alarm", "safe_state", "stop", "آلارم درایو محور"),
    ("y2_unlinked", "safe_state", "stop", "Y2 دیگر به Y1 بسته نیست"),
    ("move_timeout", "safe_state", "stop", "حرکت در زمان مقرر نرسید"),
    ("homing_failed", "safe_state", "stop", "Home گانتری ناتمام ماند"),
    ("head_reset_stopped", "safe_state", "stop", "سرور ریست هد را با STOP اپراتور نیمه‌کاره گذاشت"),
    ("following_error", "safe_state", "stop", "خطای تعقیب محور (فقط با انکودر وصل‌شده)"),
    ("racking", "safe_state", "stop", "اختلاف Y1 و Y2 (فقط با انکودرهای وصل‌شده)"),
    ("other", "safe_state", "stop", "حالت امن با علت دسته‌بندی‌نشده"),
    # refused commands, in the groups of the server map
    ("arm_gate", "refusal", "notice", "دستگاه ARM نیست"),
    ("arm_not_taken", "refusal", "warning", "ARM یا ریست نگرفت"),
    ("zmc_down", "refusal", "warning", "کنترلر ZMC وصل نیست"),
    ("head_link", "refusal", "warning", "فرمان به برد هد نرسید"),
    ("lamp_link", "refusal", "warning", "فرمان چراغ دوربین نرسید"),
    ("gantry_state", "refusal", "notice", "وضعیت گانتری اجازه نمی‌دهد"),
    ("soft_limit", "refusal", "notice", "بیرون از محدودهٔ مجاز حرکت"),
    ("nozzle_down", "refusal", "notice", "نازلی پایین است"),
    ("head_state", "refusal", "notice", "ارتفاع یا وضعیت نازل معلوم یا مجاز نیست"),
    ("homing_unavailable", "refusal", "notice", "Home هنوز ممکن نیست"),
    ("homing_aborted", "refusal", "warning", "سرور Home را نیمه‌کاره رها کرد"),
    ("sensor_check", "refusal", "notice", "بررسی سنسور Home: نتیجه یا ترتیب مراحل"),
    ("vision_precondition", "refusal", "notice", "پیش‌نیاز دوربین یا مارک فراهم نیست"),
    ("blow_policy", "refusal", "notice", "باز و بسته کردن شیر باد ارائه نمی‌شود"),
    ("request_invalid", "refusal", "notice", "درخواست نامعتبر"),
    ("calib_file", "refusal", "warning", "فایل کالیبراسیون نازل خوانا یا نوشتنی نیست"),
    ("calib_content", "refusal", "notice", "محتوای کالیبراسیون پذیرفته نشد"),
    ("removed_endpoint", "refusal", "notice", "این فرمان حذف شده است"),
    ("busy", "refusal", "notice", "دستگاه مشغول Home است"),
    ("cross_origin", "request.forbidden", "warning", "درخواست از صفحهٔ دیگری آمده بود"),
    ("refusal_other", "refusal", "notice", "علت دسته‌بندی‌نشده"),
]
CAUSE_INFO = {c: (k, s, t) for c, k, s, t in CAUSES}

# Classifiers, first match wins. The texts are webui-server.ps1's own (Send-Refusal and
# Enter-SafeState); scripts/test_journal_store.py extracts every literal from the server and
# fails if one lands in a fallback. Order matters where texts overlap: "No datum set in this
# session - soft limits would be meaningless" is gantry state, not a soft limit.
REFUSAL_RULES = [
    ("busy", r"^Busy:"),
    ("arm_gate", r"^Machine is DISARMED"),
    ("arm_not_taken", r"^(Arm did not take|Armed, but the gantry is not live|Reset armed the machine but the gantry is not live)"),
    ("zmc_down", r"^ZMC not connected"),
    ("head_link", r"^Head board command not delivered"),
    ("lamp_link", r"^Camera lamp command not delivered"),
    ("removed_endpoint", r"^Plain datum removed"),
    ("blow_policy", r"^Blow valve on/off is not offered"),
    ("homing_unavailable", r"^(Homing is not available|Reset cannot home this machine yet)"),
    ("nozzle_down", r"Nozzle down:|^Reset stopped before the gantry moved"),
    ("calib_file", r"Calibration file (missing|unreadable)|No calibration file yet|could not write nozzle-calibration\.json"
                   r"|there is no nozzle-calibration\.json yet"),
    ("calib_content", r"^(Calibration not saved|Offsets not applied):|^Bottom camera centre not set by the operator"
                      r"|has no offset in nozzle-calibration\.json"),
    ("gantry_state", r"^(Gantry drives are not enabled|No datum set in this session|This datum came from the gantry being pushed"
                     r"|Axes still moving|Y2 is not linked to Y1|Disarm first)"),
    ("soft_limit", r"soft limit"),
    ("sensor_check", r"^(axis must be x or y|No ZMC input is named for the|phase must be |Run step 1 for this axis first"
                     r"|No input changed|More than one input changed|Input \S+ changed, not|The \S+ home sensor is on input)"),
    ("head_state", r"^(No pick depth taught yet|Z position unknown|Nozzle must be 1\.\.)"
                   r"|^Nozzle \S+ (is not fitted|did not reach its home sensor in the last head reset|has no known height"
                   r"|is at home \(0 mm\)|Z limit:|would go above Z home)|did not report its reset within"),
    ("homing_aborted", r"^Stopped by the operator during|home sensor|home search|home input|^Both sensors found|^Homed, but"
                       r"|Y not homed|did not finish within"),
    ("vision_precondition", r"^(Reference mark not taught yet|Top camera not calibrated|The mark was not found"
                            r"|Top camera calibration is degenerate|The mark implies an offset)"),
    ("request_invalid", r"^(Unknown axis|Target X=\S* Y=\S* is not a number|Unknown speed level|Speed setting refused"
                        r"|Bad calibration data|Camera calibration rejected|No mark detection sent|Job is not valid JSON"
                        r"|Production record is not valid JSON|Production record has no boards or placements)"),
]
REFUSAL_FALLBACK = "refusal_other"

# The homing cycle's own failures are homing_failed, a Y2 link lost under it included: the cause
# says where the stop came from, and the text keeps the detail. The monitor's Y2 check in
# Sync-Hardware-State is the one that names LINK_AXIS.
SAFE_STATE_RULES = [
    ("software_stop", r"^Software STOP"),
    ("operator_disarm", r"^Operator disarmed"),
    ("following_error", r"^Axis \S+ following error"),
    ("racking", r"^RACKING"),
    ("axis_alarm", r"^Axis \S+ alarm \(AXISSTATUS"),
    ("y2_unlinked", r"^Y2 is no longer linked to Y1 \(LINK_AXIS"),
    ("head_reset_stopped", r"^Stopped by the operator during the head reset"),
    ("move_timeout", r"^Park: \S+ did not arrive within|^Gantry did not reach the bottom camera within"),
    ("homing_failed", r"^Stopped by the operator during homing|home sensor|home search|home input|^Both sensors found"
                      r"|^Homed, but|Y not homed|did not finish within"),
]
SAFE_STATE_FALLBACK = "other"

_REFUSAL_RX = [(c, re.compile(p)) for c, p in REFUSAL_RULES]
_SAFE_STATE_RX = [(c, re.compile(p)) for c, p in SAFE_STATE_RULES]

# stop.software carries the fault code only for the STOP button: /api/stop, or a STOP the
# homing watch took. A disarm taken by the homing watch stops the same way and is not 902.
VIA_902 = ("api/stop", "homing_watch_stop")
# Every kind _classify() treats specially: reclassify() re-applies it to these rows. The ZMC
# bypass paths in Sync-Hardware-State (zmc.connection_lost, zmc.not_answering,
# zmc.program_restarted) are not among them: the server only clears its own gantry_enabled and
# leaves armed=true, nothing reaches the drives, so they stay warnings and are never a stop,
# whether or not the gantry was live.
RECLASSIFIED_KINDS = ("refusal", "safe_state", "request.forbidden", "stop.software", "head.reset",
                      "launcher.session_end")

MEASUREMENT_KINDS = ("repeat_test", "wobble", "homing")
MEASUREMENT_OUTCOMES = ("done", "aborted", "failed")
MAINTENANCE_ACTIONS = ("reset", "service", "replace", "clean", "inspect")
RUN_END_STATES = ("completed", "cancelled")
# A nozzle or feeder number outside the machine is a bad line, not a new subject.
SUBJECT_RANGES = {"nozzle": (1, 12), "feeder": (1, 80)}

# ==========================================================================================
# Persian texts the journal shows: the fixed note on the events view (the first line of every
# CSV export unless raw=1) and the health warnings, each saying why and what clears it.
# None of them disables a button: nothing is gated on the journal (docs/JOURNAL.md).
# ==========================================================================================

NOTE_FA = ("این فهرست سابقه است، نه سامانهٔ ایمنی: چیزی را متوقف نمی‌کند، جلوی چیزی را نمی‌گیرد و "
           "چیزی را به‌موقع تشخیص نمی‌دهد. تنها توقفی که به هر سه کنترلر می‌رسد کلید E-Stop است؛ "
           "تک‌کاناله است و یک نفر باید آن را بزند. پایش دستگاه خارجی (EDM)، قفل درِ محافظ و حد حرکتی "
           "اجباری وجود ندارد، کج‌شدن گانتری تشخیص داده نمی‌شود و توقف نرم‌افزاری به Z و چرخش نازل‌ها "
           "نمی‌رسد. فشردن E-Stop اینجا ثبت نمی‌شود، چون ورودی آن به هیچ کنترلری وصل نشده است.")

_DISK_LOW_FA = ("فضای آزاد درایو {d} کمتر از ۲ گیگابایت است. رفع: «پاک‌سازی تصاویر» در «📸 عکس قطعه‌ها» "
                "یا خالی کردن درایو.")

WARNINGS = {
    "journal_down": ("سرویس سوابق جواب نمی‌دهد. دستگاه کار می‌کند و سرور رویدادها را روی دیسک (data\\spool) "
                     "نگه می‌دارد؛ با اجرای دوبارهٔ سرویس وارد بانک می‌شوند. رفع: SMT Studio را ببندید و دوباره "
                     "باز کنید؛ اگر نشد، وجود C:\\Python314 را بررسی کنید."),
    "spool_error": ("ثبت رویدادها روی دیسک متوقف شده: {علت}. دستگاه کار می‌کند و تا ۲۰٬۰۰۰ رویداد در حافظه "
                    "نگه داشته می‌شود؛ اگر ادامه پیدا کند رویدادها از دست می‌روند. رفع: روی درایو جا باز کنید یا "
                    "قفل آنتی‌ویروس روی پوشهٔ data را بردارید."),
    "dropped": "{n} رویداد ثبت نشد چون صف حافظه پر شد ({از} تا {تا})؛ در فهرست «شکاف ثبت» نشان داده می‌شود.",
    "db_newer": ("بانک سوابق با نسخهٔ جدیدتری ساخته شده و این نسخه آن را تغییر نمی‌دهد؛ رویدادها روی دیسک نگه "
                 "داشته می‌شوند. رفع: نسخهٔ جدیدتر را نصب کنید."),
    "db_recovered": ("بانک سوابق آسیب دیده بود و از پشتیبان {تاریخ} بازسازی شد؛ رویدادهای بعد از آن دوباره از "
                     "data\\spool خوانده شدند. فایل آسیب‌دیده نگه داشته شد: {نام}."),
    "sqlite_too_old": ("نسخهٔ SQLite پایتون ({v}) قدیمی است (حداقل 3.38)؛ بانک ساخته نشد و رویدادها روی دیسک "
                       "می‌مانند. رفع: پایتون را به‌روز کنید."),
    "disk_low": _DISK_LOW_FA,
    "disk_critical": _DISK_LOW_FA + " پشتیبان‌گیری تا آزاد شدن فضا انجام نمی‌شود.",
    "backup_stale": ("بیش از ۲ روز است پشتیبان سالمی گرفته نشده ({آخرین}، علت: {خطا}). رفع: «💾 پشتیبان‌گیری "
                     "الان» را بزنید."),
    "mirror_missing": ("پوشهٔ پشتیبان دوم ({مسیر}) در دسترس نیست؛ پشتیبان فقط روی همین دیسک است. رفع: فلش یا "
                       "درایو دوم را وصل کنید یا مسیر را عوض کنید."),
    "data_root_risky": ("پوشهٔ سوابق روی OneDrive یا شبکه است و بانک ممکن است خراب شود. رفع: SMT_DATA_ROOT را "
                        "روی یک پوشهٔ محلی مثل C:\\SMT-Data بگذارید."),
    "tz_mismatch": "منطقهٔ زمانی ویندوز تهران (+۳:۳۰) نیست؛ ساعت ویندوز را بررسی کنید.",
    "previous_session_armed": ("جلسهٔ قبلی نرم‌افزار در حالت ARM تمام شد و DISARM شدنش ثبت نشده است؛ ممکن است "
                               "درایوهای گانتری هنوز فعال باشند. پیش از نزدیک شدن به دستگاه یک بار DISARM را "
                               "بزنید. این پیغام بعد از اولین ARM یا DISARM پاک می‌شود. (این یادآوری از روی "
                               "سوابق است، نه اندازه‌گیری وضعیت درایو.)"),
    # Not in the plan's banner list; the same rule applies: why, and what clears it.
    "mirror_unset": ("پشتیبان‌ها فقط روی همین دیسک‌اند، چون پوشهٔ پشتیبان دوم تعیین نشده است؛ از خرابی بانک "
                     "محافظت می‌کنند، نه از خرابی خود دیسک. رفع: فلش یا دیسک دوم را وصل کنید و مسیرش را به عنوان "
                     "پشتیبان دوم تعیین کنید."),
    "bad_lines": ("{n} خط از فایل‌های صف رویدادها خوانده نشد؛ بایت‌هایش در بانک نگه داشته شده و در فهرست «خط "
                  "خوانده‌نشده در فایل صف» آمده است. بیشترِ وقت‌ها از قطع برق یا بسته شدن ناگهانی برنامه است. "
                  "رفع: کاری لازم نیست؛ اگر بی قطع برق تکرار شد، پوشهٔ data\\spool را برای بررسی بفرستید."),
    "db_foreign": ("فایل data\\smt.db بانک سوابق این دستگاه نیست و دست نخورد؛ رویدادها روی دیسک (data\\spool) "
                   "نگه داشته می‌شوند. رفع: آن فایل را از پوشهٔ data بیرون ببرید و SMT Studio را دوباره باز کنید "
                   "تا بانک تازه ساخته شود."),
}


class _Keep(dict):
    def __missing__(self, key):
        return "{" + key + "}"


def warning(code, **values):
    """{code, fa} with the placeholders that were given filled in, the others left visible."""
    return {"code": code, "fa": WARNINGS[code].format_map(_Keep(values))}


# ==========================================================================================
# Small pure helpers: local day, Jalali dates, search keys, classification
# ==========================================================================================

def now_ms():
    return time.time_ns() // 1_000_000


def local_day(t_ms, tz_offset_min=TZ_OFFSET_MIN):
    """The Gregorian date at the fixed offset: 2026-10-18T21:00Z is 2026-10-19 in Tehran."""
    s = int(t_ms) // 1000 + int(tz_offset_min) * 60
    return datetime.fromtimestamp(s, tz=timezone.utc).strftime("%Y-%m-%d")


def g2j(gy, gm, gd):
    """Gregorian (y, m, d) -> Jalali (y, m, d), the 33-year arithmetic of jdf.scr.ir.

    scripts/fixtures/jalali.json holds what the page's Intl (fa-IR-u-ca-persian) says for every
    7th day of 2020-2040 and 19-22 March of each year; the test compares every one."""
    g_d_m = (0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334)
    gy2 = gy + 1 if gm > 2 else gy
    days = 355666 + 365 * gy + (gy2 + 3) // 4 - (gy2 + 99) // 100 + (gy2 + 399) // 400 + gd + g_d_m[gm - 1]
    jy = -1595 + 33 * (days // 12053)
    days %= 12053
    jy += 4 * (days // 1461)
    days %= 1461
    if days > 365:
        jy += (days - 1) // 365
        days = (days - 1) % 365
    if days < 186:
        jm, jd = 1 + days // 31, 1 + days % 31
    else:
        jm, jd = 7 + (days - 186) // 30, 1 + (days - 186) % 30
    return jy, jm, jd


def jalali(day):
    """'2026-10-19' -> '1405/07/27'."""
    return "%04d/%02d/%02d" % g2j(int(day[0:4]), int(day[5:7]), int(day[8:10]))


_DIGITS = str.maketrans("۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩", "01234567890123456789")


def normalize_search(s):
    """The search key, for stored text and query alike: Arabic yeh and kaf as Persian, no ZWNJ,
    Persian and Arabic digits as ASCII, lower case. 'نازل ۳' and 'نازل 3' are the same key."""
    s = (s or "").replace("\u064a", "\u06cc").replace("\u0643", "\u06a9").replace("\u200c", "")
    return s.translate(_DIGITS).lower()


def classify_refusal(msg):
    for cause, rx in _REFUSAL_RX:
        if rx.search(msg or ""):
            return cause
    return REFUSAL_FALLBACK


def classify_safe_state(reason):
    for cause, rx in _SAFE_STATE_RX:
        if rx.search(reason or ""):
            return cause
    return SAFE_STATE_FALLBACK


def _raise_severity(a, b):
    return a if SEVERITIES.index(a) >= SEVERITIES.index(b) else b


def _classify(kind, msg, data, kind_row):
    """(category, cause, severity, fault_code) of one event. Re-applied by reclassify()."""
    category, severity = kind_row[0], kind_row[1]
    cause = None
    if kind == "refusal":
        cause = classify_refusal(msg)
    elif kind == "safe_state":
        cause = classify_safe_state(msg)
    elif kind == "request.forbidden":
        cause = "cross_origin"
    if cause is not None:
        severity = CAUSE_INFO[cause][1]
        if cause == "operator_disarm":
            category = "arm"          # a disarm is shown with ARM, and is not a stop
    if kind == "head.reset" and (data.get("missing") or data.get("ok") is False):
        severity = _raise_severity(severity, "warning")
    elif kind == "launcher.session_end" and "disarm_post" in data and data.get("disarm_post") != "ok":
        severity = _raise_severity(severity, "warning")
    fault = None
    if kind == "stop.software" and data.get("via") in VIA_902:
        fault = 902
    elif kind == "safe_state" and cause == "following_error":
        fault = 203
    return category, cause, severity, fault


def _search_text(kind, kind_title, cause, msg, subject, data_text):
    parts = [kind, kind_title, cause or "", CAUSE_INFO[cause][2] if cause in CAUSE_INFO else "",
             subject or "", msg or "", (data_text or "")[:SEARCH_DATA_CHARS]]
    return normalize_search(" ".join(p for p in parts if p))


# ==========================================================================================
# Opening, migrating and seeding the database
# ==========================================================================================

def _software_id():
    try:
        with open(os.path.abspath(__file__), "rb") as f:
            return "journal_store.py sha256:" + hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return "journal_store.py"


def _utc_stamp(t_ms):
    return datetime.fromtimestamp(int(t_ms) // 1000, tz=timezone.utc).strftime("%Y%m%d-%H%M%S")


def _header(path):
    """The database file's application_id, read from its header without opening it in SQLite.

    None for a missing or empty file. A file that is not SQLite raises DatabaseError: the
    caller (journal_service) treats that as corruption and recovers, never as a new file."""
    try:
        size = os.path.getsize(path)
    except OSError:
        return None
    if size == 0:
        return None
    with open(path, "rb") as f:
        h = f.read(100)
    if len(h) < 100 or not h.startswith(b"SQLite format 3\x00"):
        raise sqlite3.DatabaseError("file is not a database: %s" % path)
    return int.from_bytes(h[68:72], "big")


def _open_read_only(path):
    uri = pathlib.Path(os.path.abspath(path)).as_uri() + "?mode=ro"
    conn = sqlite3.connect(uri, uri=True, isolation_level=None, timeout=5.0, check_same_thread=False)
    conn.execute("PRAGMA query_only=1")
    return conn


def _pragmas(conn):
    conn.execute("PRAGMA journal_mode=WAL").fetchone()
    conn.execute("PRAGMA synchronous=FULL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA busy_timeout=5000")
    conn.execute("PRAGMA trusted_schema=OFF")
    conn.execute("PRAGMA journal_size_limit=67108864")


def verified_backup(conn, dest, expect_user_version=None):
    """Copy the live database to dest through SQLite's online backup, check the COPY, keep it.

    The copy is written as dest.part, checked (quick_check, application_id, user_version) and
    fsynced; its sha256 goes to dest.sha256.part; then the copy is renamed to dest and only then
    its sidecar to dest.sha256, so a rename that fails never leaves a file at dest beside a
    sidecar that describes another. A copy that fails a check is deleted and the error raised:
    a backup that was not verified does not exist."""
    os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
    part = dest + ".part"
    if os.path.exists(part):
        os.remove(part)
    dst = sqlite3.connect(part)
    try:
        conn.backup(dst)
        qc = dst.execute("PRAGMA quick_check").fetchone()[0]
        app = dst.execute("PRAGMA application_id").fetchone()[0]
        uv = dst.execute("PRAGMA user_version").fetchone()[0]
        dst.execute("PRAGMA journal_mode=DELETE").fetchone()   # one self-contained file
    finally:
        dst.close()
    problem = ""
    if qc != "ok":
        problem = "quick_check: %s" % qc
    elif app != APPLICATION_ID:
        problem = "application_id %d" % app
    elif expect_user_version is not None and uv != expect_user_version:
        problem = "user_version %d, expected %d" % (uv, expect_user_version)
    if problem:
        os.remove(part)
        raise sqlite3.DatabaseError("backup copy failed its check (%s)" % problem)
    h = hashlib.sha256()
    with open(part, "r+b") as f:          # r+: FlushFileBuffers needs a handle that may write
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
        os.fsync(f.fileno())
    side = dest + ".sha256.part"
    with open(side, "w", encoding="ascii", newline="\n") as f:
        f.write("%s  %s\n" % (h.hexdigest(), os.path.basename(dest)))
        f.flush()
        os.fsync(f.fileno())
    try:
        os.replace(part, dest)
    except OSError:
        os.remove(side)
        raise
    os.replace(side, dest + ".sha256")
    return {"path": dest, "sha256": h.hexdigest(), "bytes": os.path.getsize(dest), "user_version": uv}


def _migrate(conn, path, from_version, t_ms):
    """Apply every migration above from_version, each in one transaction with its bookkeeping.

    A database that already holds data (from_version >= 1) is copied first, verified, to
    backup/smt-premigration-v<from>-to-v<to>-<utc>.db."""
    pending = [(v, sql) for v, sql in MIGRATIONS if v > from_version]
    if not pending:
        return None
    backup = None
    if from_version >= 1:
        dest = os.path.join(os.path.dirname(os.path.abspath(path)), BACKUP_DIR,
                            "smt-premigration-v%d-to-v%d-%s.db" % (from_version, pending[-1][0], _utc_stamp(t_ms)))
        backup = verified_backup(conn, dest, expect_user_version=from_version)
    software = _software_id()
    for version, sql in pending:
        sha = hashlib.sha256(sql.encode("utf-8")).hexdigest()
        script = ("BEGIN IMMEDIATE;\n%s\n;\nPRAGMA application_id = %d;\nPRAGMA user_version = %d;\n"
                  "INSERT INTO schema_migration (version, sha256, applied_ms, software) VALUES (%d, '%s', %d, '%s');\n"
                  "COMMIT;\n") % (sql, APPLICATION_ID, version, version, sha, int(t_ms), software.replace("'", "''"))
        try:
            conn.executescript(script)
        except BaseException:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise
    return backup


def _load_faults(faults_path):
    with open(faults_path, encoding="utf-8") as f:
        doc = json.load(f)
    codes = doc["codes"]
    names = {int(c["number"]): c["name"] for c in codes}
    # The two codes the journal attaches. A rename in the contract must stop here, loudly.
    if names.get(902) != "OperatorStopRequest" or names.get(203) != "AxisFollowingError":
        raise ValueError("%s does not hold 902 OperatorStopRequest and 203 AxisFollowingError" % faults_path)
    return doc["fingerprint"], codes


def seed_catalogue(conn, faults_path=None, data_root=None, t_ms=None):
    """Upsert the kinds, causes and fault codes, and the meta rows. Runs at every start.

    Kinds and causes come from this module; fault codes from journal_faults.json, which the
    contract's own test keeps equal to FaultCode::ALL and default_policy_table()."""
    t_ms = now_ms() if t_ms is None else int(t_ms)
    if faults_path is None:
        faults_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), FAULTS_FILE)
    fingerprint, codes = _load_faults(faults_path)
    conn.execute("BEGIN IMMEDIATE")
    try:
        for kind, category, severity, title in EVENT_KINDS:
            conn.execute("INSERT INTO event_kind (kind, category, severity, title_fa, registered) VALUES (?,?,?,?,1) "
                         "ON CONFLICT(kind) DO UPDATE SET category=excluded.category, severity=excluded.severity, "
                         "title_fa=excluded.title_fa, registered=1", (kind, category, severity, title))
        for cause, kind, severity, title in CAUSES:
            conn.execute("INSERT INTO cause (cause, kind, severity, title_fa) VALUES (?,?,?,?) "
                         "ON CONFLICT(cause) DO UPDATE SET kind=excluded.kind, severity=excluded.severity, "
                         "title_fa=excluded.title_fa", (cause, kind, severity, title))
        for c in codes:
            conn.execute("INSERT INTO fault_code (number, name, severity, response, latch, isolation, reset_authority) "
                         "VALUES (?,?,?,?,?,?,?) ON CONFLICT(number) DO UPDATE SET name=excluded.name, "
                         "severity=excluded.severity, response=excluded.response, latch=excluded.latch, "
                         "isolation=excluded.isolation, reset_authority=excluded.reset_authority",
                         (int(c["number"]), c["name"], c["severity"], c["response"], c["latch"], c["isolation"], c["reset"]))
        for key, value in (("machine_id", uuid.uuid4().hex), ("created_ms", str(t_ms)), ("tz_offset_min", str(TZ_OFFSET_MIN))):
            conn.execute("INSERT OR IGNORE INTO meta (key, value) VALUES (?,?)", (key, value))
        upserts = [("fault_fingerprint", fingerprint)]
        if data_root is not None:
            upserts.append(("data_root", str(data_root)))
        for key, value in upserts:
            conn.execute("INSERT INTO meta (key, value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                         (key, value))
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise


def reclassify(conn, force=False):
    """Re-apply the classifiers to every stored refusal, safe state and stop when
    meta.classifier_version differs from CLASSIFIER_VERSION (or force). Returns rows changed.

    machine|stops is counted from the causes, so it is rebuilt from the events afterwards;
    usage_hour is order-independent, so the rebuilt figure is what a fresh ingest would give."""
    row = conn.execute("SELECT value FROM meta WHERE key='classifier_version'").fetchone()
    if not force and row is not None and row[0] == str(CLASSIFIER_VERSION):
        return 0
    kinds = {k: (c, s, t) for k, c, s, t in conn.execute("SELECT kind, category, severity, title_fa FROM event_kind")}
    changed = 0
    conn.execute("BEGIN IMMEDIATE")
    try:
        marks = ",".join("?" * len(RECLASSIFIED_KINDS))
        rows = conn.execute("SELECT id, kind, msg, data, subject, category, cause, severity, fault_code, search FROM event "
                            "WHERE kind IN (%s)" % marks, RECLASSIFIED_KINDS).fetchall()
        for eid, kind, msg, data_text, subject, category0, cause0, severity0, fault0, search0 in rows:
            data = json.loads(data_text) if data_text else {}
            krow = kinds.get(kind) or KIND_INFO.get(kind)
            category, cause, severity, fault = _classify(kind, msg, data, krow)
            search = _search_text(kind, krow[2], cause, msg, subject, data_text)
            if (category, cause, severity, fault, search) != (category0, cause0, severity0, fault0, search0):
                conn.execute("UPDATE event SET category=?, cause=?, severity=?, fault_code=?, search=? WHERE id=?",
                             (category, cause, severity, fault, search, eid))
                changed += 1
        conn.execute("DELETE FROM usage_hour WHERE item='machine' AND metric='stops'")
        conn.execute("INSERT INTO usage_hour (item, metric, hour_ms, value) "
                     "SELECT 'machine', 'stops', (t_ms / 3600000) * 3600000, COUNT(*) FROM event "
                     "WHERE kind='safe_state' AND cause IS NOT 'operator_disarm' GROUP BY 3")
        conn.execute("INSERT INTO meta (key, value) VALUES ('classifier_version', ?) "
                     "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(CLASSIFIER_VERSION),))
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise
    return changed


def open_db(path, faults_path=None, sqlite_version_info=None, t_ms=None):
    """Open (creating or migrating) the journal database. Returns (conn, info).

    info = {state, path, warnings: [{code, fa}], schema_version, sqlite_version, backup}, and
    state is one of:
      'ok'         writable, at SCHEMA_VERSION, catalogue seeded;
      'read_only'  made by a newer version: opened read-only, never changed (db_newer);
      'refused'    conn is None: SQLite older than 3.38 (sqlite_too_old), or a file with another
                   application's id or another application's tables (db_foreign). The file is
                   never touched, and the spools keep every event meanwhile.
    An existing file is looked at through a read-only connection first. Only one that is the
    journal's, at a version this software knows, is opened for writing: a read-write
    connection would checkpoint a pending WAL into the main file when it closes.
    A file that is not a database at all raises sqlite3.DatabaseError."""
    t_ms = now_ms() if t_ms is None else int(t_ms)
    ver = tuple(sqlite_version_info or sqlite3.sqlite_version_info)
    info = {"state": "ok", "path": path, "warnings": [], "schema_version": None,
            "sqlite_version": ".".join(str(v) for v in ver), "backup": None}
    if ver < MIN_SQLITE:
        info["state"] = "refused"
        info["warnings"].append(warning("sqlite_too_old", v=info["sqlite_version"]))
        return None, info
    app = _header(path)
    if app is not None and app not in (0, APPLICATION_ID):
        info["state"] = "refused"
        info["warnings"].append(warning("db_foreign"))
        return None, info
    if app is not None:
        # The header's id can lag a WAL that is not checkpointed yet: ask SQLite, read-only.
        ro = _open_read_only(path)
        try:
            app = ro.execute("PRAGMA application_id").fetchone()[0]
            uv = ro.execute("PRAGMA user_version").fetchone()[0]
            objects = ro.execute("SELECT COUNT(*) FROM sqlite_master").fetchone()[0]
        except BaseException:
            ro.close()
            raise
        if app not in (0, APPLICATION_ID) or (app == 0 and objects > 0):
            ro.close()
            info["state"] = "refused"
            info["warnings"].append(warning("db_foreign"))
            return None, info
        if uv > SCHEMA_VERSION:
            info["state"] = "read_only"
            info["schema_version"] = uv
            info["warnings"].append(warning("db_newer"))
            return ro, info
        ro.close()
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    conn = sqlite3.connect(path, isolation_level=None, timeout=5.0, check_same_thread=False)
    try:
        uv = conn.execute("PRAGMA user_version").fetchone()[0]
        _pragmas(conn)
        info["backup"] = _migrate(conn, path, uv, t_ms)
        seed_catalogue(conn, faults_path, data_root=os.path.dirname(os.path.abspath(path)), t_ms=t_ms)
        reclassify(conn)
    except BaseException:
        conn.close()
        raise
    info["schema_version"] = SCHEMA_VERSION
    return conn, info


# ==========================================================================================
# Parsing and validating one spool line
# ==========================================================================================

class BadLine(Exception):
    """A line that cannot be ingested as it is. It goes to bad_line, never away."""


_SRC_RE = re.compile(r"^[a-z]{1,16}$")
_KIND_RE = re.compile(r"^[a-z][a-z0-9_]*(\.[a-z0-9_]+)*$")
_ITEM_RE = re.compile(r"^[a-z][a-z0-9_]*(:[A-Za-z0-9_]+)?$")
_METRIC_RE = re.compile(r"^[a-z][a-z0-9_]{0,63}$")
_RESERVED_SRC = ("derived", "prodlog")


def _int(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float) and math.isfinite(v) and v.is_integer():
        return int(v)
    return None


def _num(v):
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    v = float(v)
    return v if math.isfinite(v) else None


def _text(v, limit=None):
    if v is None:
        return None
    s = v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)
    return s[:limit] if limit else s


def _bool(v):
    return v if isinstance(v, bool) else None


def _time_ok(v):
    """v as epoch milliseconds when it is a whole number from 1980 up to 2100, else None.

    Outside that window a figure is a unit error (seconds, microseconds, .NET ticks), not a
    clock that is wrong; and a date past the year 3000 cannot even be formatted on Windows."""
    v = _int(v)
    return v if v is not None and T_MIN_MS <= v < T_MAX_MS else None


def _check_time(d, key, what):
    """BadLine when d[key] is given and is not epoch milliseconds from 1980 up to 2100."""
    if d.get(key) is not None and _time_ok(d.get(key)) is None:
        raise BadLine("%s %s %r is not epoch milliseconds from 1980 up to 2100" % (what, key, d.get(key)))


def _reject_constant(name):
    raise ValueError("%s is not JSON" % name)


def check_subject(s, what="subject"):
    """'nozzle:N' must be 1..12 and 'feeder:N' 1..80; anything else of the item form passes."""
    if not isinstance(s, str) or not _ITEM_RE.match(s):
        raise BadLine("%s %r is not a name like 'machine' or 'nozzle:3'" % (what, s))
    head, _, num = s.partition(":")
    if head in SUBJECT_RANGES:
        lo, hi = SUBJECT_RANGES[head]
        if not num.isdigit() or not lo <= int(num) <= hi:
            raise BadLine("%s %r is outside %s %d..%d" % (what, s, head, lo, hi))
    return s


def _need_str(d, key, kind, limit=200):
    v = d.get(key)
    if not isinstance(v, str) or not v.strip() or len(v) > limit:
        raise BadLine("%s needs data.%s as text of 1..%d characters" % (kind, key, limit))
    return v


def _validate_data(kind, d):
    """The shape each projected kind needs. Checked before anything is written."""
    if kind == "counters":
        delta = d.get("delta")
        if not isinstance(delta, dict) or not delta:
            raise BadLine("counters needs a non-empty data.delta object")
        for key, value in delta.items():
            item, sep, metric = key.partition("|")
            if not sep or not _METRIC_RE.match(metric):
                raise BadLine("counters key %r is not 'item|metric'" % key)
            check_subject(item, "counters item")
            # A count only goes up, by whole commands; a '_s' metric is a duration in seconds.
            v = _num(value)
            if v is None or v < 0 or (not metric.endswith("_s") and not v.is_integer()):
                raise BadLine("counters value %r for %r is not a %s" % (
                    value, key, "duration >= 0" if metric.endswith("_s") else "whole number >= 0"))
    elif kind == "measurement":
        _need_str(d, "uid", kind)
        if d.get("kind") not in MEASUREMENT_KINDS:
            raise BadLine("measurement kind must be one of %s" % ", ".join(MEASUREMENT_KINDS))
        if d.get("outcome") not in MEASUREMENT_OUTCOMES:
            raise BadLine("measurement outcome must be one of %s" % ", ".join(MEASUREMENT_OUTCOMES))
        _check_time(d, "t_ms", "measurement data")
    elif kind == "maintenance.action":
        check_subject(_need_str(d, "item", kind), "maintenance item")
        if not _METRIC_RE.match(_need_str(d, "metric", kind)):
            raise BadLine("maintenance.action metric %r is not a metric name" % d.get("metric"))
        if d.get("action") not in MAINTENANCE_ACTIONS:
            raise BadLine("maintenance.action action must be one of %s" % ", ".join(MAINTENANCE_ACTIONS))
    elif kind == "setting.changed":
        _need_str(d, "key", kind, 64)
        if "value" not in d:
            raise BadLine("setting.changed needs data.value")
    elif kind == "config.file_changed":
        _need_str(d, "file", kind)
        _need_str(d, "sha256", kind, 128)
        if "body" not in d:
            raise BadLine("config.file_changed needs data.body")
        changes = d.get("changes", [])
        if not isinstance(changes, list) or not all(isinstance(c, dict) and isinstance(c.get("path"), str) for c in changes):
            raise BadLine("config.file_changed data.changes must be a list of {path, old, new}")
    elif kind in ("run.start", "run.end"):
        _need_str(d, "run_uid", kind)
        _check_time(d, "started_ms", kind + " data")
        if kind == "run.end" and d.get("end_state") not in RUN_END_STATES:
            raise BadLine("run.end end_state must be one of %s" % ", ".join(RUN_END_STATES))


def parse_line(raw):
    """One spool line (bytes, no LF) -> its normalised envelope, or BadLine saying why not.

    Accepts what PowerShell 5.1 and 7 write: \\u003c-style escapes, \\/Date(...)\\/ strings
    inside data (kept as text), a UTF-8 BOM, integral numbers written as floats."""
    if len(raw) > MAX_LINE_BYTES:
        raise BadLine("line of %d bytes is over the %d byte limit" % (len(raw), MAX_LINE_BYTES))
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise BadLine("not UTF-8: %s" % e)
    if text.startswith("\ufeff"):
        text = text[1:]
    try:
        obj = json.loads(text, parse_constant=_reject_constant)
    except ValueError as e:
        raise BadLine("not JSON: %s" % e)
    if not isinstance(obj, dict):
        raise BadLine("not a JSON object")
    if obj.get("v") != 1:
        raise BadLine("spool version %r is not 1" % (obj.get("v"),))
    src, boot = obj.get("src"), obj.get("boot")
    if not isinstance(src, str) or not _SRC_RE.match(src):
        raise BadLine("src %r is not a producer name" % (src,))
    if src in _RESERVED_SRC:
        raise BadLine("src %r is the store's own, never a spool line's" % src)
    if not isinstance(boot, str) or not boot or len(boot) > 128:
        raise BadLine("boot is missing or longer than 128 characters")
    seq, t_ms = _int(obj.get("seq")), _time_ok(obj.get("t_ms"))
    if seq is None or seq < 0:
        raise BadLine("seq is missing or not a whole number >= 0")
    if t_ms is None:
        raise BadLine("t_ms %r is missing or not epoch milliseconds from 1980 up to 2100" % (obj.get("t_ms"),))
    kind = obj.get("kind")
    if not isinstance(kind, str) or len(kind) > 64 or not _KIND_RE.match(kind):
        raise BadLine("kind %r is not a kind name" % (kind,))
    data = obj.get("data")
    if data is not None and not isinstance(data, dict):
        raise BadLine("data is not an object")
    data = data or {}
    subj = obj.get("subj")
    if subj is not None and not isinstance(subj, str):
        raise BadLine("subj is not text")
    subj = check_subject(subj) if subj else None
    st = obj.get("st")
    if st is not None and not isinstance(st, dict):
        raise BadLine("st is not an object")
    off = _int(obj.get("off"))
    _validate_data(kind, data)
    return {"src": src, "boot": boot, "seq": seq, "t_ms": t_ms, "mono_ms": _int(obj.get("mono_ms")),
            "off": off if off is not None and -1440 <= off <= 1440 else None, "kind": kind,
            "msg": _text(obj.get("msg")) or "", "subj": subj, "route": _text(obj.get("route")) or None,
            "req": _int(obj.get("req")), "st": st, "data": data}


def _parse_prodlog(raw):
    """One production-log.jsonl line, as the server appended it, -> an envelope.

    Its identity is the line's own sha256, so re-reading the file (after it was replaced or
    shrank) finds the same rows. The run it describes is keyed by run_uid when the page sent
    one, else 'line:' + that sha256."""
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise BadLine("not UTF-8: %s" % e)
    if text.startswith("\ufeff"):
        text = text[1:]
    try:
        rec = json.loads(text, parse_constant=_reject_constant)
    except ValueError as e:
        raise BadLine("not JSON: %s" % e)
    if not isinstance(rec, dict):
        raise BadLine("production record is not a JSON object")
    _check_time(rec, "finished_ms", "production record")
    _check_time(rec, "started_ms", "production record")
    t_ms = _time_ok(rec.get("finished_ms")) or _time_ok(rec.get("started_ms"))
    if t_ms is None:
        raise BadLine("production record has neither finished_ms nor started_ms")
    sha = hashlib.sha256(raw).hexdigest()
    return {"src": "prodlog", "boot": sha, "seq": 0, "t_ms": t_ms, "mono_ms": None, "off": None,
            "kind": "production.record", "msg": _text(rec.get("job"), 200) or "", "subj": None, "route": None,
            "req": None, "st": None, "data": rec, "line_sha256": sha}


# ==========================================================================================
# Ingest
# ==========================================================================================

class _Pass:
    """What one ingest_once call carries between files."""

    def __init__(self, conn, t_ms, read_max):
        self.now = now_ms() if t_ms is None else int(t_ms)
        self.read_max = int(read_max)
        row = conn.execute("SELECT value FROM meta WHERE key='tz_offset_min'").fetchone()
        self.tz = int(row[0]) if row else TZ_OFFSET_MIN
        self.kinds = {k: (c, s, t) for k, c, s, t in conn.execute("SELECT kind, category, severity, title_fa FROM event_kind")}
        self.cursors = {s: (o, h, f) for s, o, h, f in conn.execute("SELECT source, off, head_sha256, finished FROM source_cursor")}
        self.last_t = {}           # per source: t_ms of the last line stored in this pass, in file order
        self.reopen = {}           # finished files that grew: name -> offset of a torn tail to re-read, or None
        self.stats = {"events": 0, "derived": 0, "bad_lines": 0, "lines": 0, "bytes": 0, "resets": 0,
                      "finished": 0, "reopened": 0, "backlog_bytes": 0, "pending_files": 0, "progress": False}


def _kind_row(cur, kind, ctx):
    row = ctx.kinds.get(kind)
    if row is None:
        # Never dropped: an unknown kind is registered as such and its line is kept.
        prefix = kind.split(".", 1)[0]
        row = (prefix if prefix in CATEGORY_NAMES else "system", "notice", "رویداد ناشناخته: " + kind)
        cur.execute("INSERT OR IGNORE INTO event_kind (kind, category, severity, title_fa, registered) VALUES (?,?,?,?,0)",
                    (kind, row[0], row[1], row[2]))
        ctx.kinds[kind] = row
    return row


def _insert_event(cur, env, source, source_off, ctx):
    """Insert one event; (id, cause) when it is new, (None, cause) when it was already there.

    Already there means the same line: a writer's line whose identity is stored with another
    time, kind, text or data raises BadLine, so a writer that reused its numbers is quarantined
    rather than dropped. A relayed line (seq 0) is compared without its time, which a retried
    POST may restamp. Derived events are the store's own and are never compared."""
    kind, data = env["kind"], env["data"] or {}
    krow = _kind_row(cur, kind, ctx)
    category, cause, severity, fault = _classify(kind, env["msg"], data, krow)
    data_text = json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False) if data else None
    st = env["st"] or {}
    armed, en, datum = _bool(st.get("armed")), _bool(st.get("en")), _bool(st.get("datum"))
    cur.execute(
        "INSERT INTO event (src, boot, seq, t_ms, mono_ms, off_min, local_day, kind, category, cause, severity, subject, "
        "fault_code, route, req, armed, gantry_enabled, datum_set, x_mm, y_mm, msg, data, search, source, source_off, "
        "ingested_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(src, boot, seq) DO NOTHING",
        (env["src"], env["boot"], env["seq"], env["t_ms"], env["mono_ms"], env["off"], local_day(env["t_ms"], ctx.tz),
         kind, category, cause, severity, env["subj"], fault, env["route"], env["req"],
         None if armed is None else int(armed), None if en is None else int(en), None if datum is None else int(datum),
         _num(st.get("x")), _num(st.get("y")), env["msg"], data_text,
         _search_text(kind, krow[2], cause, env["msg"], env["subj"], data_text), source, source_off, ctx.now))
    if cur.rowcount != 1:
        if env["src"] != "derived":
            row = cur.execute("SELECT t_ms, kind, msg, subject, data FROM event WHERE src=? AND boot=? AND seq=?",
                              (env["src"], env["boot"], env["seq"])).fetchone()
            same = (row is not None and (env["seq"] == 0 or row[0] == env["t_ms"]) and row[1] == kind
                    and row[2] == env["msg"] and row[3] == env["subj"]
                    and (json.loads(row[4]) if row[4] else None) == (data or None))
            if not same:
                raise BadLine("identity %s/%s/%d is already stored with a different time, kind, text or data; "
                              "the stored row stands" % (env["src"], env["boot"], env["seq"]))
        return None, cause
    return cur.lastrowid, cause


def _derived(cur, kind, key, seq, t_ms, msg, data, source, source_off, ctx):
    env = {"src": "derived", "boot": key, "seq": int(seq), "t_ms": int(t_ms), "mono_ms": None, "off": None,
           "kind": kind, "msg": msg, "subj": None, "route": None, "req": None, "st": None, "data": data}
    eid, _ = _insert_event(cur, env, source, source_off, ctx)
    if eid is not None:
        ctx.stats["derived"] += 1


def _add_usage(cur, item, metric, t_ms, value):
    hour = int(t_ms) - int(t_ms) % 3_600_000
    cur.execute("INSERT INTO usage_hour (item, metric, hour_ms, value) VALUES (?,?,?,?) "
                "ON CONFLICT(item, metric, hour_ms) DO UPDATE SET value = value + excluded.value",
                (item, metric, hour, float(value)))


def _add_interval(cur, item, metric, start_ms, end_ms):
    """Seconds between two instants, split across the hours they cover. Nothing if end <= start.
    Callers pass at most MAX_PIECE_MS, so the loop runs at most 25 times."""
    t, end = int(start_ms), int(end_ms)
    while t < end:
        hour = t - t % 3_600_000
        nxt = min(end, hour + 3_600_000)
        _add_usage(cur, item, metric, hour, (nxt - t) / 1000.0)
        t = nxt


def _elapsed(wall_ms, mono_ms):
    """The time between two lines of one process, as a lower bound: the smaller of the wall-clock
    and monotonic deltas that are not negative. Nothing when neither is usable, and nothing for
    a step over MAX_PIECE_MS, which no running server leaves between two lines (it writes alive
    every 60 s): a clock set forward never turns minutes into years."""
    deltas = [d for d in (wall_ms, mono_ms) if d is not None and d >= 0]
    if not deltas or min(deltas) > MAX_PIECE_MS:
        return 0
    return min(deltas)


def _track_boot(cur, env, source, source_off, ctx):
    """Per-process bookkeeping for a writer's line (seq >= 1). False for a line already seen.

    Finds seq gaps and clock jumps, and sums the gantry-enabled time: a stretch opens at the
    first line with st.en true and closes at the first with st.en false, and every step between
    two lines inside it is counted as it is read (_elapsed), ending on the later line's hour.
    The time after a process's last line is never counted, so a finish adds nothing and a file
    that grows after it was finished goes on exactly where a single read would."""
    src, boot, seq, t = env["src"], env["boot"], env["seq"], env["t_ms"]
    row = cur.execute("SELECT last_seq, last_ms, last_mono_ms, enabled_since_ms FROM boot WHERE src=? AND boot=?",
                      (src, boot)).fetchone()
    if row is None:
        cur.execute("INSERT INTO boot (src, boot, source, started_ms) VALUES (?,?,?,?)", (src, boot, source, t))
        row = (0, None, None, None)
    last_seq, last_ms, last_mono, since = row
    if seq <= last_seq:
        return False
    if seq > last_seq + 1:
        _derived(cur, "journal.gap", "gap:%s:%s" % (src, boot), last_seq + 1, t,
                 "seq %d..%d of %s %s never reached the journal" % (last_seq + 1, seq - 1, src, boot),
                 {"src": src, "boot": boot, "from_seq": last_seq + 1, "to_seq": seq - 1, "missing": seq - 1 - last_seq},
                 source, source_off, ctx)
    mono = env["mono_ms"]
    mono_delta = mono - last_mono if last_mono is not None and mono is not None else None
    if last_ms is not None and mono_delta is not None:
        jump = (t - last_ms) - mono_delta
        if abs(jump) > CLOCK_JUMP_MS:
            _derived(cur, "clock.jump", "clock:%s:%s" % (src, boot), seq, t,
                     "the wall clock moved %+d ms against the monotonic clock between two lines" % jump,
                     {"src": src, "boot": boot, "seq": seq, "jump_ms": jump, "prev_t_ms": last_ms, "t_ms": t,
                      "wall_delta_ms": t - last_ms, "mono_delta_ms": mono_delta},
                     source, source_off, ctx)
    if since is not None and last_ms is not None:
        piece = _elapsed(t - last_ms, mono_delta)
        if piece:
            _add_interval(cur, "gantry", "enabled_s", t - piece, t)        # a lower bound
    st = env["st"] or {}
    en, armed = _bool(st.get("en")), _bool(st.get("armed"))
    if en is True and since is None:
        since = t
    elif en is False:
        since = None
    cur.execute("UPDATE boot SET last_seq=?, last_ms=?, last_mono_ms=?, last_armed=COALESCE(?, last_armed), "
                "enabled_since_ms=?, closed=CASE WHEN ? THEN 1 ELSE closed END WHERE src=? AND boot=?",
                (seq, t, mono, None if armed is None else int(armed), since, env["kind"] == "spool.close", src, boot))
    if env["kind"] in START_KINDS:
        d = env["data"] or {}
        cur.execute("UPDATE boot SET pid=?, info=? WHERE src=? AND boot=?",
                    (_int(d.get("pid")), json.dumps(d, ensure_ascii=False, separators=(",", ":")), src, boot))
    return True


def _profile_key(p):
    """The page's profileKey(): 'L<level>' for a speed level, else 'C<x_speed>/<x_accel>/...'."""
    def js(v, present=True):
        if not present:
            return "undefined"
        if v is None:
            return "null"
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, float) and v.is_integer():
            return str(int(v))
        return str(v)
    if not isinstance(p, dict) or not p:
        return "-" if not isinstance(p, dict) else "C" + "/".join(js(None, False) for _ in range(5))
    lvl = p.get("level")
    try:
        lv = float(lvl) if lvl is not None and not isinstance(lvl, bool) else 0.0
    except (TypeError, ValueError):
        lv = float("nan")
    if lv and not math.isnan(lv):
        return "L" + js(lvl)
    keys = ("x_speed", "x_accel", "y_speed", "y_accel", "sramp_ms")
    return "C" + "/".join(js(p.get(k), k in p) for k in keys)


def _measurement(cur, uid, eid, kind, t_ms, ctx, d, label=None, subject=None, outcome="done"):
    cur.execute(
        "INSERT INTO measurement (uid, event_id, kind, t_ms, local_day, label, subject, outcome, verdict, max_um, mean_um, "
        "noise_um, um_per_px, cycle_s, distance_mm, profile_key, data, imported_from) "
        "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(uid) DO NOTHING",
        (uid, eid, kind, t_ms, local_day(t_ms, ctx.tz), label, subject, outcome, _text(d.get("verdict"), 200),
         _num(d.get("max_um")), _num(d.get("mean_um")), _num(d.get("noise_um")), _num(d.get("um_per_px")),
         _num(d.get("cycle_s", d.get("seconds"))), _num(d.get("distance_mm")), _text(d.get("profile_key"), 100),
         json.dumps(d, ensure_ascii=False, separators=(",", ":"), allow_nan=False), _text(d.get("imported_from"), 100)))


def _project(cur, env, eid, cause, source_off, ctx):
    """Projections of a NEW event, in its transaction. Never run for a line seen before."""
    kind, d, t = env["kind"], env["data"] or {}, env["t_ms"]
    if kind == "safe_state":
        if cause != "operator_disarm":
            _add_usage(cur, "machine", "stops", t, 1)
    elif kind == "homing.done":
        _measurement(cur, "homing:%s:%s:%d" % (env["src"], env["boot"], env["seq"]), eid, "homing", t, ctx, d,
                     subject="gantry")
        _add_usage(cur, "gantry", "homings", t, 1)
    elif kind == "head.reset":
        _add_usage(cur, "head", "resets", t, 1)
    elif kind == "counters":
        for key, value in d["delta"].items():
            item, _, metric = key.partition("|")
            _add_usage(cur, item, metric, t, _num(value))
    elif kind == "measurement":
        mt = _int(d.get("t_ms"))
        _measurement(cur, d["uid"], eid, d["kind"], mt if mt and mt > 0 else t, ctx, d,
                     label=_text(d.get("label"), 200), subject=_text(d.get("subject"), 64), outcome=d["outcome"])
    elif kind == "maintenance.action":
        cur.execute("INSERT INTO maintenance_action (event_id, t_ms, item, metric, action, note) VALUES (?,?,?,?,?,?)",
                    (eid, t, d["item"], d["metric"], d["action"], _text(d.get("note"), 2000) or ""))
    elif kind == "setting.changed":
        cur.execute("INSERT INTO setting (key, value, event_id) VALUES (?,?,?) ON CONFLICT(key) DO UPDATE SET "
                    "value=excluded.value, event_id=excluded.event_id WHERE "
                    "COALESCE((SELECT t_ms FROM event WHERE id = setting.event_id), 0) <= "
                    "(SELECT t_ms FROM event WHERE id = excluded.event_id)",
                    (d["key"], json.dumps(d["value"], ensure_ascii=False, allow_nan=False), eid))
    elif kind == "config.file_changed":
        _project_config(cur, d, eid, t)
    elif kind in ("run.start", "run.end"):
        _project_run_page(cur, env, eid, ctx)
    elif kind == "production.record":
        _project_production(cur, env, eid, source_off, ctx)


def _project_config(cur, d, eid, t):
    body = json.dumps(d["body"], ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    cur.execute("INSERT INTO config_snapshot (file, sha256, first_ms, last_ms, body, event_id) VALUES (?,?,?,?,?,?) "
                "ON CONFLICT(file, sha256) DO UPDATE SET first_ms = MIN(config_snapshot.first_ms, excluded.first_ms), "
                "last_ms = MAX(config_snapshot.last_ms, excluded.last_ms)", (d["file"], d["sha256"], t, t, body, eid))
    for c in d.get("changes") or []:
        old = json.dumps(c["old"], ensure_ascii=False, allow_nan=False) if "old" in c else None
        new = json.dumps(c["new"], ensure_ascii=False, allow_nan=False) if "new" in c else None
        cur.execute("INSERT INTO param_change (event_id, t_ms, file, path, old, new) VALUES (?,?,?,?,?,?)",
                    (eid, t, d["file"], c["path"], old, new))
        # vision-cal/active.json maps {kind: record id}: its history is what active.json cannot give.
        if d["file"] == "vision-cal/active.json":
            cur.execute("INSERT OR IGNORE INTO vcal_activation (event_id, kind, record_id, previous_id, t_ms) "
                        "VALUES (?,?,?,?,?)", (eid, c["path"], _text(c.get("new")), _text(c.get("old")), t))


def _project_run_page(cur, env, eid, ctx):
    d, t = env["data"], env["t_ms"]
    uid = d["run_uid"]
    if env["kind"] == "run.start":
        started = _time_ok(d.get("started_ms")) or t
        # A run.end can arrive first (an outbox retry): the row it made carries only its guesses,
        # so the start's kind and day replace them, and the result does not depend on the order.
        cur.execute(
            "INSERT INTO run (run_uid, kind, job_name, job_key, panel, started_ms, local_day, start_event_id) "
            "VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(run_uid) DO UPDATE SET "
            "kind = CASE WHEN run.start_event_id IS NULL AND run.record IS NULL THEN excluded.kind ELSE run.kind END, "
            "start_event_id = COALESCE(run.start_event_id, excluded.start_event_id), "
            "job_name = COALESCE(run.job_name, excluded.job_name), job_key = COALESCE(run.job_key, excluded.job_key), "
            "panel = COALESCE(run.panel, excluded.panel), started_ms = COALESCE(run.started_ms, excluded.started_ms), "
            "local_day = CASE WHEN run.started_ms IS NULL THEN excluded.local_day ELSE run.local_day END",
            (uid, "production" if d.get("kind") == "production" else "route_test", _text(d.get("job_name"), 200),
             _text(d.get("job_key"), 100), _text(d.get("panel"), 50), started, local_day(started, ctx.tz), eid))
    else:
        # A run the page ended. 'completed' from the production record is never overwritten.
        cur.execute(
            "INSERT INTO run (run_uid, kind, finished_ms, local_day, end_state, end_event_id) VALUES (?,?,?,?,?,?) "
            "ON CONFLICT(run_uid) DO UPDATE SET end_state = COALESCE(run.end_state, excluded.end_state), "
            "finished_ms = COALESCE(run.finished_ms, excluded.finished_ms), "
            "end_event_id = COALESCE(run.end_event_id, excluded.end_event_id)",
            (uid, "route_test", t, local_day(t, ctx.tz), d["end_state"], eid))


def _project_production(cur, env, eid, log_off, ctx):
    """A finished run, as the server appended it to production-log.jsonl: completed, with its
    figures. It is keyed by the page's run_uid when there is one, so the run.start the page
    posted and this line are one run."""
    rec, t = env["data"], env["t_ms"]
    uid = rec.get("run_uid")
    if not isinstance(uid, str) or not uid.strip():
        uid = "line:" + env["line_sha256"]
    started = _int(rec.get("started_ms"))
    clean = rec.get("clean")
    cur.execute(
        "INSERT INTO run (run_uid, kind, job_name, job_key, panel, started_ms, finished_ms, local_day, end_state, boards, "
        "placements, active_s, fid_s, motion_s, dwell_s, max_move_s, moves, dist_mm, fiducials, clean, profile_key, record, "
        "end_event_id, log_off) VALUES (?,?,?,?,?,?,?,?,'completed',?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) "
        "ON CONFLICT(run_uid) DO UPDATE SET kind = excluded.kind, job_name = COALESCE(excluded.job_name, run.job_name), "
        "job_key = COALESCE(excluded.job_key, run.job_key), panel = COALESCE(excluded.panel, run.panel), "
        "started_ms = COALESCE(excluded.started_ms, run.started_ms), finished_ms = excluded.finished_ms, "
        "local_day = CASE WHEN excluded.started_ms IS NOT NULL THEN excluded.local_day "
        "ELSE COALESCE(run.local_day, excluded.local_day) END, end_state = 'completed', boards = excluded.boards, "
        "placements = excluded.placements, active_s = excluded.active_s, fid_s = excluded.fid_s, "
        "motion_s = excluded.motion_s, dwell_s = excluded.dwell_s, max_move_s = excluded.max_move_s, "
        "moves = excluded.moves, dist_mm = excluded.dist_mm, fiducials = excluded.fiducials, clean = excluded.clean, "
        "profile_key = excluded.profile_key, record = excluded.record, end_event_id = excluded.end_event_id, "
        "log_off = excluded.log_off",
        (uid, "production" if rec.get("kind") == "production" else "route_test", _text(rec.get("job"), 200),
         _text(rec.get("job_key"), 100), _text(rec.get("panel"), 50), started, _int(rec.get("finished_ms")),
         local_day(started or t, ctx.tz), _int(rec.get("boards")), _int(rec.get("placements")),
         _num(rec.get("active_s")), _num(rec.get("fid_s")), _num(rec.get("motion_s")), _num(rec.get("dwell_s")),
         _num(rec.get("max_move_s")), _int(rec.get("moves")), _num(rec.get("dist_mm")), _text(rec.get("fiducials"), 50),
         None if not isinstance(clean, bool) else int(clean), _profile_key(rec.get("profile")),
         json.dumps(rec, ensure_ascii=False, separators=(",", ":"), allow_nan=False), eid, log_off))


_NAME_STAMP_RE = re.compile(r"^[a-z]{1,16}-(\d{8}T\d{6})Z-")
TORN_REASON = "torn final line: the writer is gone and the line never ended"


def _name_ms(source):
    """The UTC start stamp in a spool file's name, as epoch ms; None for any other source."""
    m = _NAME_STAMP_RE.match(source)
    if not m:
        return None
    try:
        d = datetime.strptime(m.group(1), "%Y%m%dT%H%M%S").replace(tzinfo=timezone.utc)
    except ValueError:
        return None
    return _time_ok(int(d.timestamp()) * 1000)


def _bad_line(cur, source, off, raw, reason, ctx):
    """Quarantine one line and record a journal.bad_line for it. Never raises over the line.

    The event is dated by the last line stored before it in file order: the one this pass read
    last, else the stored line of the same source with the highest offset below it, so passes
    and a rebuild date it alike. With none, the stamp in the spool file's name, else now."""
    cur.execute("INSERT INTO bad_line (source, off, raw, reason, seen_ms) VALUES (?,?,?,?,?) "
                "ON CONFLICT(source, off) DO NOTHING", (source, off, bytes(raw[:MAX_LINE_BYTES]), reason, ctx.now))
    if cur.rowcount == 1:
        ctx.stats["bad_lines"] += 1
    t = ctx.last_t.get(source)
    if t is None:
        row = cur.execute("SELECT t_ms FROM event WHERE source=? AND source_off < ? AND src <> 'derived' "
                          "ORDER BY source_off DESC LIMIT 1", (source, off)).fetchone()
        t = row[0] if row else None
    t = _time_ok(t) or _name_ms(source) or ctx.now
    _derived(cur, "journal.bad_line", "bad_line:" + source, off, t,
             reason, {"source": source, "off": off, "bytes": len(raw), "reason": reason}, source, off, ctx)


def _ingest_line(cur, raw, source, off, mode, ctx):
    if raw.endswith(b"\r"):
        raw = raw[:-1]
    if not raw.strip():
        return
    ctx.stats["lines"] += 1
    cur.execute("SAVEPOINT line")
    try:
        env = _parse_prodlog(raw) if mode == "prodlog" else parse_line(raw)
        if env["seq"] >= 1:
            _track_boot(cur, env, source, off, ctx)
        if env["kind"] not in NOT_STORED:
            eid, cause = _insert_event(cur, env, source, off, ctx)
            if eid is not None:
                ctx.stats["events"] += 1
                _project(cur, env, eid, cause, off, ctx)
    except BadLine as e:
        reason = str(e)
    except sqlite3.IntegrityError as e:
        reason = "refused by the database: %s" % e
    except sqlite3.Error:
        # A disk or lock problem is not the line's fault: the whole pass rolls back and retries.
        cur.execute("ROLLBACK TO line")
        cur.execute("RELEASE line")
        raise
    except Exception as e:
        reason = "could not be ingested: %s: %s" % (type(e).__name__, e)
    else:
        cur.execute("RELEASE line")
        if env["kind"] not in NOT_STORED:
            ctx.last_t[source] = env["t_ms"]        # dates a bad line after it (_bad_line)
        return
    cur.execute("ROLLBACK TO line")
    cur.execute("RELEASE line")
    _bad_line(cur, source, off, raw, reason, ctx)


def _finish_file(cur, name, end_off, tail, ctx):
    """A spool file whose writer is gone: its torn tail is quarantined, its sessions closed.

    Nothing is summed here (_track_boot counts enabled time line by line), so a file that grows
    after all is reopened by withdrawing what this adds: the session.ended_armed hints and the
    torn tail (_ingest_source)."""
    if tail:
        _bad_line(cur, name, end_off, tail, TORN_REASON, ctx)
    rows = cur.execute("SELECT src, boot, last_ms, last_armed FROM boot WHERE source=? AND finished=0",
                       (name,)).fetchall()
    for src, boot, last_ms, last_armed in rows:
        if src == "ps" and last_armed == 1:
            _derived(cur, "session.ended_armed", "ended_armed:%s:%s" % (src, boot), 0, last_ms or ctx.now,
                     "the last record of this server session had armed=true and no disarm followed it; a hint "
                     "from the record, not a measurement of drive state",
                     {"src": src, "boot": boot, "last_ms": last_ms}, name, None, ctx)
        cur.execute("UPDATE boot SET finished=1 WHERE src=? AND boot=?", (src, boot))
    ctx.stats["finished"] += 1


def _head_sha(path, n):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read(min(HEAD_BYTES, n))).hexdigest()


def _find_newline(f, start):
    f.seek(start)
    pos = start
    while True:
        block = f.read(1 << 20)
        if not block:
            return None
        i = block.find(b"\n")
        if i >= 0:
            return pos + i
        pos += len(block)


def _ingest_source(conn, path, source, mode, superseded, ctx, st=None):
    """Read one source on from its cursor, in one transaction. superseded: ingest_once judged
    the file's writer gone (another file of the producer took over and this one is idle)."""
    try:
        st = os.stat(path) if st is None else st
    except OSError:
        return
    size = st.st_size
    cursor = ctx.cursors.get(source)
    if cursor is not None and cursor[2]:
        return
    off, head = (cursor[0], cursor[1]) if cursor else (0, None)
    start_off = off
    with open(path, "rb") as f:
        # A shrunk file, or one whose first bytes changed, was replaced: read it from the start.
        # The identities make that harmless: (src, boot, seq) for spools, the line's sha256 for
        # production-log.jsonl.
        if off > size or (off > 0 and head is not None and _head_sha(path, off) != head):
            off = 0
            ctx.stats["resets"] += 1
        avail = max(0, size - off)
        f.seek(off)
        chunk = f.read(min(ctx.read_max, avail))
        lf = chunk.rfind(b"\n")
        if lf < 0 and len(chunk) < avail and len(chunk) <= MAX_LINE_BYTES:
            # One line longer than read_max: read on to its end, or to just past the line limit.
            chunk += f.read(min(avail, MAX_LINE_BYTES + 1) - len(chunk))
            lf = chunk.rfind(b"\n")
        long_end = None
        if lf < 0 and len(chunk) > MAX_LINE_BYTES:
            long_end = _find_newline(f, off + len(chunk))
    complete = chunk[:lf + 1] if lf >= 0 else b""
    if lf < 0 and long_end is None and len(chunk) > MAX_LINE_BYTES:
        # An over-long line that has not ended: everything to the end of the file is its tail.
        tail, tail_len, covered = chunk[:MAX_LINE_BYTES], avail, True
    else:
        tail = chunk[lf + 1:]
        tail_len, covered = len(tail), off + len(chunk) >= size
    finishable = False
    if mode == "spool" and covered and long_end is None:
        closed = conn.execute("SELECT MAX(closed) FROM boot WHERE source=?", (source,)).fetchone()[0]
        finishable = bool((closed and not tail) or superseded)
    if not complete and long_end is None and not finishable and off == start_off:
        ctx.stats["backlog_bytes"] += size - off
        ctx.stats["pending_files"] += 1 if size > off else 0
        return
    conn.execute("BEGIN IMMEDIATE")
    try:
        cur = conn.cursor()
        if source in ctx.reopen:
            # It was finished and then grew: its writer was not gone after all. What the finish
            # added is withdrawn, so the rows end as one read of the whole file would leave them:
            # its sessions are open again, their session.ended_armed hints are gone, and a torn
            # tail is read again from its start (ingest_once rewound the cursor to it).
            cur.execute("UPDATE boot SET finished=0 WHERE source=?", (source,))
            cur.execute("DELETE FROM event WHERE src='derived' AND kind='session.ended_armed' AND boot IN "
                        "(SELECT 'ended_armed:' || src || ':' || boot FROM boot WHERE source=?)", (source,))
            torn = ctx.reopen[source]
            if torn is not None:
                cur.execute("DELETE FROM bad_line WHERE source=? AND off=?", (source, torn))
                cur.execute("DELETE FROM event WHERE src='derived' AND boot=? AND seq=?", ("bad_line:" + source, torn))
            ctx.stats["reopened"] += 1
        pos = off
        for raw in complete.split(b"\n")[:-1]:
            _ingest_line(cur, raw, source, pos, mode, ctx)
            pos += len(raw) + 1
        if long_end is not None:
            _bad_line(cur, source, pos, chunk[:MAX_LINE_BYTES],
                      "line of %d bytes is over the %d byte limit (its first %d bytes are kept)"
                      % (long_end - pos, MAX_LINE_BYTES, MAX_LINE_BYTES), ctx)
            pos = long_end + 1
        if mode == "spool" and covered and long_end is None and not finishable and not tail:
            # The spool.close just read finishes the file in this same pass.
            finishable = bool(cur.execute("SELECT MAX(closed) FROM boot WHERE source=?", (source,)).fetchone()[0])
        finished = 0
        if finishable:
            _finish_file(cur, source, pos, tail, ctx)
            pos += tail_len
            finished = 1
        cur.execute("INSERT INTO source_cursor (source, off, head_sha256, finished, updated_ms) VALUES (?,?,?,?,?) "
                    "ON CONFLICT(source) DO UPDATE SET off=excluded.off, head_sha256=excluded.head_sha256, "
                    "finished=excluded.finished, updated_ms=excluded.updated_ms",
                    (source, pos, _head_sha(path, pos) if pos > 0 else None, finished, ctx.now))
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise
    ctx.cursors[source] = (pos, None, finished)
    ctx.stats["bytes"] += max(0, pos - off)
    ctx.stats["progress"] = True
    if not finished:
        ctx.stats["backlog_bytes"] += max(0, size - pos)
        ctx.stats["pending_files"] += 1 if size > pos else 0


# What this process has seen of each unfinished spool file, per spool folder and database:
# name -> [size, monotonic ms of its last change (or of its first sighting), seen growing].
_WATCH = {}


def _reopen_cursor(conn, path, name, cursor, ctx):
    """The cursor of a finished file that grew. Rewound to the torn tail its finish quarantined,
    when it had one and the file was not replaced, so that line is read again whole."""
    off, head, _ = cursor
    row = conn.execute("SELECT off FROM bad_line WHERE source=? AND reason=? AND off < ? ORDER BY off DESC LIMIT 1",
                       (name, TORN_REASON, off)).fetchone()
    torn = None
    if row is not None:
        try:
            if head is None or _head_sha(path, off) == head:
                torn = row[0]
        except OSError:
            pass
    ctx.reopen[name] = torn
    if torn is None:
        return (off, head, 0)
    return (torn, _head_sha(path, torn) if torn > 0 else None, 0)


def ingest_once(conn, data_root, code_root, t_ms=None, read_max=READ_MAX_BYTES, mono_ms=None):
    """One pass: every spool file in name order, then production-log.jsonl, at most read_max
    bytes of each. Returns counts; 'progress' is False once there was nothing left to read.

    A spool file without spool.close is finished when its writer is taken to be gone: this
    process has seen another file of the same producer grow since this one last changed, and
    this one has not changed for FINISH_IDLE_MS of this process's monotonic clock (mono_ms, for
    tests). The stamp in a file's name is never used: a PC that booted with a wrong date names
    its files wrongly. Only while this process has seen no file of that producer grow (just
    after it started, or a rebuild) do the file times stand in: another file of the producer
    written later than this one, and WRITE_IDLE_MS since this one's last write, which is longer
    than the server's 60 s alive interval, so a live server's file is never idle that long.

    Refuses (returns {'skipped': ...}) a database not at SCHEMA_VERSION: one made by a newer
    version is never written, and the spools keep everything meanwhile."""
    uv = conn.execute("PRAGMA user_version").fetchone()[0]
    if uv != SCHEMA_VERSION:
        return {"skipped": "db_newer" if uv > SCHEMA_VERSION else "not_migrated", "progress": False}
    ctx = _Pass(conn, t_ms, read_max)
    mono = int(time.monotonic() * 1000) if mono_ms is None else int(mono_ms)
    spool = os.path.join(data_root, SPOOL_DIR)
    try:
        with os.scandir(spool) as it:
            entries = sorted((e.name, e) for e in it if e.name.endswith(".jsonl"))
    except OSError:
        entries = []
    watch = _WATCH.setdefault((os.path.abspath(spool), conn.execute("PRAGMA database_list").fetchone()[2] or ""), {})
    latest, todo = {}, []
    for n, entry in entries:
        src = n.split("-", 1)[0]
        path = os.path.join(spool, n)
        cursor = ctx.cursors.get(n)
        grew = False
        if cursor is not None and cursor[2]:
            # A finished file costs one directory entry per pass (no open on Windows).
            try:
                est = entry.stat()
            except OSError:
                continue
            latest[src] = max(latest.get(src, 0), est.st_mtime_ns)
            grew = est.st_size > cursor[0]
            if not grew:
                watch.pop(n, None)
                continue
            ctx.cursors[n] = _reopen_cursor(conn, path, n, cursor, ctx)
        try:
            st = os.stat(path)                  # the open file's own size, not the directory's
        except OSError:
            continue
        latest[src] = max(latest.get(src, 0), st.st_mtime_ns)
        w = watch.get(n)
        if grew or (w is not None and w[0] != st.st_size):
            watch[n] = [st.st_size, mono, True]
        elif w is None:
            watch[n] = [st.st_size, mono, False]
        todo.append((n, src, path, st))
    for n in set(watch) - {n for n, _, _, _ in todo}:
        del watch[n]
    for n, src, path, st in todo:
        w = watch[n]
        others = [watch[m] for m, s, _, _ in todo if s == src and m != n]
        if w[2] or any(o[2] for o in others):
            superseded = any(o[2] and o[1] > w[1] for o in others) and mono - w[1] >= FINISH_IDLE_MS
        else:
            superseded = latest[src] > st.st_mtime_ns and ctx.now - st.st_mtime_ns // 1_000_000 >= WRITE_IDLE_MS
        _ingest_source(conn, path, n, "spool", superseded, ctx, st)
    prodlog = os.path.join(code_root, PRODLOG_FILE)
    if os.path.isfile(prodlog):
        _ingest_source(conn, prodlog, PRODLOG_SOURCE, "prodlog", False, ctx)
    return ctx.stats


# ==========================================================================================
# Command line: --check-spool FILE (producers' tests), --dump-kinds (the page's test)
# ==========================================================================================

def check_spool(path):
    """Validate every complete line of one spool file without a database. ok is False when a
    line is bad, a kind is unknown, or a writer's seq is not contiguous from 1."""
    with open(path, "rb") as f:
        data = f.read()
    lf = data.rfind(b"\n")
    report = {"file": path, "lines": 0, "valid": 0, "bad": [], "kinds": {}, "unknown_kinds": [], "boots": {},
              "seq_problems": [], "torn_tail_bytes": len(data) - (lf + 1)}
    pos = 0
    for raw in data[:lf + 1].split(b"\n")[:-1]:
        o, pos = pos, pos + len(raw) + 1
        r = raw[:-1] if raw.endswith(b"\r") else raw
        if not r.strip():
            continue
        report["lines"] += 1
        try:
            env = parse_line(r)
        except BadLine as e:
            report["bad"].append({"off": o, "reason": str(e)})
            continue
        report["valid"] += 1
        report["kinds"][env["kind"]] = report["kinds"].get(env["kind"], 0) + 1
        if env["seq"] >= 1:
            key = env["src"] + ":" + env["boot"]
            last = report["boots"].get(key, 0)
            if env["seq"] != last + 1:
                report["seq_problems"].append({"boot": key, "after": last, "seq": env["seq"], "off": o})
            report["boots"][key] = max(last, env["seq"])
    report["unknown_kinds"] = sorted(k for k in report["kinds"] if k not in KIND_INFO)
    report["ok"] = not report["bad"] and not report["unknown_kinds"] and not report["seq_problems"]
    return report


def dump_kinds():
    return {"schema_version": SCHEMA_VERSION, "classifier_version": CLASSIFIER_VERSION, "note_fa": NOTE_FA,
            "severities": list(SEVERITIES),
            "categories": [{"category": c, "chip_fa": t} for c, t in CATEGORIES],
            "kinds": [{"kind": k, "category": c, "severity": s, "title_fa": t, "stored": k not in NOT_STORED}
                      for k, c, s, t in EVENT_KINDS],
            "causes": [{"cause": c, "kind": k, "severity": s, "title_fa": t} for c, k, s, t in CAUSES],
            "warnings": [{"code": code, "fa": fa} for code, fa in WARNINGS.items()]}


def _print_json(obj):
    # Bytes, not text: a Windows console code page cannot print Persian.
    sys.stdout.buffer.write((json.dumps(obj, ensure_ascii=False, indent=1) + "\n").encode("utf-8"))
    sys.stdout.flush()


def main(argv=None):
    p = argparse.ArgumentParser(description="SMT journal store. A record, not a safety function.")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--check-spool", metavar="FILE", help="validate one spool file; exit 0 when every line is good")
    g.add_argument("--dump-kinds", action="store_true", help="print the kinds, causes and warnings as JSON")
    a = p.parse_args(argv)
    if a.dump_kinds:
        _print_json(dump_kinds())
        return 0
    report = check_spool(a.check_spool)
    _print_json(report)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
