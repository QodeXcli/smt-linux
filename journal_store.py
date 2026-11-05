"""
The SMT journal's store: one SQLite file of what the machine did, filled from spool files.

Standard library only, and no sockets. journal_service.py, the only process that writes smt.db
while SMT Studio runs, calls into this module; so do the tests, and
the command line (--rebuild, --backup-now), which takes the same journal.lock and so never runs
beside the service. It must never import vision_core (cv2, numpy).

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

Reading it back, keeping it (journal plan sections 7 and 9)
-----------------------------------------------------------
The query functions (events_page, events_summary, runs, production_report, usage,
measurements, config_history, config_version, vcal_history) and export_csv and export_xlsx only
read, so they run on read-only connections. backup_now copies smt.db through SQLite's online backup, keeps
the copy only once it is verified, archives the configuration files beside it, mirrors both to
a second folder when one is named, and prunes to 14 daily and 12 monthly copies. recover keeps
a damaged smt.db under a new name, restores the newest backup whose sha256 still verifies and
replays the spools from that backup's own cursors; with no usable backup it rebuilds from every
source. Both say what they did through the journal's own spool (backup.done, backup.failed,
db.recovered).

Conventions
-----------
Time      t_ms, UTC epoch milliseconds, is the clock of record. local_day is the Gregorian date
          at the fixed offset in meta.tz_offset_min (+210, Tehran; Iran has kept no daylight
          saving time since 2022). Jalali dates are rendered (g2j), never stored.
Severity  info < notice < warning < stop. 'stop' marks the server's STOP request and its safe
          state: software asking for the gantry to stop or be disabled, never proof that it did.
          A refused command is never a stop. A lost ZMC link is never a stop as a zmc.* row: with
          the default gantry.zmc_lost_stops the server first enters the safe state, and that
          safe_state row is the stop; with the flag false it only clears its own flags, and nothing
          is sent.
Fault     a contract FaultCode only where the code means the event exactly: 902
          OperatorStopRequest for stop.software via api/stop or homing_watch_stop, 203
          AxisFollowingError for the following_error safe state. Everything else is NULL, every
          zmc.* event included: a ZMC link loss is not 102 LinkTimeout. The policy columns of
          fault_code are the contract's policy, never a record of what the server did.
Counters  usage_hour counts COMMANDS the server sent (feeder strokes, vacuum opens, Z downs),
          never confirmed actions: the boards acknowledge nothing and no vacuum sensor is read.
          Gantry enabled time is a lower bound, and deliberately not taken from 'armed', which
          the three ZMC bypass paths leave true with the flag false. It is summed line by line
          within one process,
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
  * The production report counts runs as the page and production-log.jsonl recorded them. Until
    a pick-and-place cycle exists every run is a route test, and its placements are positions
    the gantry visited, not parts placed.
  * Backups survive bugs and a corrupt database. Until the owner names a second folder
    (backup_mirror_dir), they live on the same disk and do not survive that disk failing.
  * Recovery and --rebuild are exact only while the spool files are kept. v1 never deletes them.
"""

import argparse
import csv
import hashlib
import importlib.util
import io
import json
import math
import os
import pathlib
import re
import shutil
import sqlite3
import sys
import time
import uuid
import zipfile
from datetime import datetime, timedelta, timezone
from xml.sax.saxutils import escape as _xml_escape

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
# Production-cycle plan step 15 (CLASSIFIER_VERSION 12): the cycle_data rule, the first refusal rule.
# Merge of the journal track (version 6, which added a head_reports_unheard rule) with the production-cycle track
# (version 12): that rule and its cause are removed, because the same condition is board_reports_unbound (a head reset,
# Reset or /api/head/z-home refused before anything moved, UDP 6666 not heard), so the merged version is 13: it is
# above both sides' values, and a database stored under either re-classifies on its next start.
# Merge of the 0201 track (version 5, whose commit "The journal classifies the head reset's refusal when the boards' reports
# cannot be heard" added a third name for the same condition, the cause head_reports with a rule on the text "The head reset
# cannot hear the boards' reports", without a version bump) into the merged app (version 13): that cause, its rule and its row
# in docs/JOURNAL.md are removed too, because board_reports_unbound's rule already matches that text and the condition keeps
# one name. The merged version is 14, above both sides' values (13 and 5), so a database stored under either re-classifies on
# its next start. Nothing else of the 0201 track's journal side is lost: it added that one cause and nothing else.
# Production-cycle plan step 17 (CLASSIFIER_VERSION 15): the run_plan cause and its rule, for the four refusals of POST /api/run/check
# (run_plan_unavailable, run_plan_body, run_plan_failed, run_plan_stopped). Their texts began "Run plan " and fell to refusal_other, which
# the store's own check forbids (scripts/test_journal_store.py reads every Send-Refusal literal of the server).
# Production-cycle plan step 18 (CLASSIFIER_VERSION 16): the cycle executor's events. run.resumed and cycle.place are registered
# kinds (category run, info), and a run.end may say 'stopped' or 'interrupted' besides 'completed' and 'cancelled': those two are
# stored as events and project no row, because the run table's end_state has no value for them (a stopped run stays open there until
# it is abandoned, and the abandon is a run.end 'cancelled'). No cause is new: a stop the executor takes is cycle_fault, whose rule
# (^Cycle fault) the stop's reason already begins with.
# Production-cycle plan step 21 (CLASSIFIER_VERSION 18, bumped with the registry as at step 18: a database stored under 17 is re-classified at its
# next start; no stored row changes cause): one new registered kind, cycle.reject (category run, info), written when a stop
# recovery carries a part that was still on a nozzle to the reject station (outcome 'rejected'), or settles one a head reset let go (outcome 'lost')
# or the operator took off by hand (outcome 'removed'); a part counted placed but unverified is a cycle.place (outcome 'placed_unverified'), not a cycle.reject; run.resumed also says a recovery (data.recovered, data.from) and
# cycle.place also says a part placed in production mode (data.part_check, data.outcome 'placed_unchecked'). No cause and no rule is new: the
# three new Send-Refusal texts of the recovery begin "Run refused: " as the run routes' do. A run.start carries data.kind ('production' for a
# production run, else 'route_test'), which the store already reads (the run table's kind).
# Production-cycle plan step 19 (CLASSIFIER_VERSION 17): the run routes and the busy allowlist. Two refusal causes and their rules:
# run_busy, for a request the allowlist refused while a run held the machine ("Busy: a run is in progress - pause or stop it first"),
# which stands BEFORE the old busy rule (^Busy:, the homing watch's "Busy: the gantry is homing ...") because both begin "Busy:"; and
# run_refused, for a start, pause, resume or abandon the executor refused ("Run refused: <why>"). A start refused for its body ("Run
# plan refused: ...") keeps run_plan. A console that was not heard pauses the run (run.paused with data.reason console_lost) and is
# not a safe state: the console_lost safe-state cause stays reserved, as before, for a stop (hamed decided it is a pause).
# Head-backend step S1 (CLASSIFIER_VERSION stays 18): one new registered kind, server.main_gap (category system, info), written once a minute by
# the server's tick. No rule and no cause is new, seed_catalogue upserts the kind at every start, and RECLASSIFIED_KINDS does not involve it, so
# no database needs re-classifying and no stored row of the kind can predate it. A bump would also take the 19 that docs/HEAD-BACKEND.md sections 8.1 and
# 8.4 reserve for the head backend's refusal rules.
# Head-backend step S3b (CLASSIFIER_VERSION 19): three causes and their rules. head_backend_evidence and head_backend_t13_expired are
# safe_state causes (stop); head_backend_refused is a refusal (warning), for the text Get-HeadArmRefusal makes. The 19 is the one
# docs/HEAD-BACKEND.md sections 8.1 and 8.4 reserve for the head backend's refusal rules; step S12 of its section 10 is then 20. A row
# stored under 18 is re-classified at its next start (safe_state and refusal are in RECLASSIFIED_KINDS).
# Head-backend step S8b (CLASSIFIER_VERSION 20): three causes that the head PLC link raises (head_plc_link_lost, head_plc_watchdog and
# head_plc_fault, all safe_state at stop), their rules for a row written without data.cause, and the texts of the two generic S8 safe-state
# lines. The 20 is not the 19 of step S3b, which took it; step S12's bump becomes 21 (docs/HEAD-BACKEND.md section 10). The kinds
# head.plc_link and head.plc_fault are registered with no writer yet [Edit, combined review fixes, group server, 2026-11-05 (item g1-33): the server's Write-JournalHeadPlcLinkRows writes them from the tick now]. Their titles were English until step S13, as the causes' were.
# Head-backend step S9b (CLASSIFIER_VERSION 21): two refusal texts that step S9 gives under a PLC backend had no rule, so the journal's
# refusal_other count went up by two. "Head PLC command not sent for the vacuum valves" now reads as head_link (the head board command
# did not reach the board), and "Head PLC: purge needs a blow-off valve" as blow_policy (the blow valve is not offered). The 21 takes the
# number that docs/HEAD-BACKEND.md section 10 reserved for step S12; S12's own bump is therefore 22. A row stored under 20 is re-classified.
# Head-backend step S12 (CLASSIFIER_VERSION 22): four refusal causes and their rules, nozzle_not_on_plc, nozzle_r8_parked, gantry_token and
# gantry_board_zmc_owns_axes (the gantry board's init refusal of step S10b). Three texts that earlier steps gave had no rule and are
# classified here: S11's "Nothing was armed. The head PLC was not armed" reads as arm_not_taken, S10b's init refusal as the new cause, and
# the STOP that arrived during a nozzle raise (commit 04ad433) as stop_pending. They take the number that section 10 reserved for S12,
# after S9b's 21; a row stored under 21 is re-classified at the next start.
# Head-backend step S13 (CLASSIFIER_VERSION 23): two refusal texts that step S13 gives under a PLC backend had no rule, and the scan of this
# store's own test found them (refusal_other). "Upper lamp has no driver" is the new cause lamp_no_driver (a refusal, a notice: nothing was
# sent to a board that is out), and "Head PLC: no blow-off valve is fitted" joins blow_policy with the purge refusal of S9b. The entry of step S13
# had said the classifier stayed at 22 for the six titles that become Persian; that was true of the titles and not of these two rules, and the
# addendum to the S13 entry corrects it. A row stored under 22 is re-classified at the next start.
# Head-backend step S11d (CLASSIFIER_VERSION 24): one refusal cause, nozzle_not_declared, for the stop that the homing route and /api/head/z-home give under a
# PLC backend when the Reset left a nozzle with no declared top (its text names each nozzle and what clears it), placed before nozzle_down, whose rule takes
# every text that begins "Reset stopped before the gantry moved". The head PLC reset's own refusal text ("Head PLC reset NOT done: ...") joins head_link. That
# cause's Persian title says the command did not reach the head board, which is approximate for a refusal such as an unconfirmed command; no second cause was added.
# Combined review fixes, group server (CLASSIFIER_VERSION 25, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): one new refusal cause, head_plc_refused,
# at warning, for the refusals a PLC backend gives that the vendor equivalents have as warnings and that read refusal_other until now (report item r1-56): the
# head-not-ready text, the Z-down gate's text, "Head PLC refused the Z move" (and the R move), "Head PLC scale not set", the motion-window texts and the
# unknown-height text. Its Persian title is NEW and is pending the owner's native review; it is built from the words of the head_backend_refused title. The single-valve
# text of the vacuum route joins head_link, and the Reset route's two "head PLC was not armed / already reports ARMED" refusals read as arm_not_taken and no longer as
# board_reports_unbound (report item g1-41). A row stored under 24 is re-classified at the next start.
# One event kind, head.reset_declared, is registered with its writer (no bump of its own: seed_catalogue registers a kind at every start). A row stored under 23
# is re-classified at the next start.
# Head-backend step S11e (CLASSIFIER_VERSION stays 24): one event kind, head.z_suspect, is registered with its writer (a kind is registered at every start, so it is no
# bump) and no cause is added. The work gate's refusal of a suspect nozzle keeps the code nozzle_unconfirmed, which is a code of the page and not a cause here, and its
# text reads as refusal_other, as the gate's other texts do. The Persian title of the kind is pending the owner's native review.
CLASSIFIER_VERSION = 25              # bump when a rule below changes: old rows are re-classified

SPOOL_DIR = "spool"
DB_FILE = "smt.db"
BACKUP_DIR = "backup"
LOCK_FILE = "journal.lock"
PRODLOG_FILE = "production-log.jsonl"
PRODLOG_SOURCE = "code:production-log.jsonl"
FAULTS_FILE = "journal_faults.json"

EVENTS_MAX_LIMIT = 500               # rows per events_page call
EXPORT_MAX_ROWS = 100_000            # a CSV export larger than this is refused, never cut short
EXCEL_CELL_CHARS = 32_000            # Excel keeps at most 32,767 characters of a cell
BACKUP_KEEP_DAILY = 14               # the newest copy of each of the 14 most recent days...
BACKUP_KEEP_MONTHLY = 12             # ...and of each of the 12 most recent months
CONFIG_KEEP_DAILY = 30               # configuration archives: 30 days, plus the newest of every month
MIN_FREE_BYTES = 500 * 1024 * 1024   # below this no backup is taken (the disk_critical banner)
STALE_PART_S = 3600                  # an unfinished .part this old was left by a crash
REPLAY_MAX_PASSES = 1_000_000        # recover() stops replaying after this many passes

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
    # The legs of a software stop, one row after its safe_state (docs/HEAD-BACKEND.md section 8.4, step S4). Severity info, not stop: the
    # v_stop view counts every stop-severity row as a stop, and this row describes the stop safe_state already records.
    ("stop.legs", "stop", "info", "نتیجهٔ توقف برای هر کنترلر: پذیرفته یعنی کنترلر فرمان را پاسخ داد، نه اینکه حرکتی را متوقف کرده باشد"),
    # refused commands
    ("refusal", "refusal", "notice", "فرمان رد شد"),
    ("request.forbidden", "refusal", "warning", "درخواستی از صفحهٔ دیگر رد شد"),
    # arm (a disarm is the safe_state with cause operator_disarm, shown in this category)
    ("arm", "arm", "info", "ARM زده شد"),
    # homing, datum, head
    ("datum.set", "homing", "info", "مرجع گانتری ثبت شد"),
    ("homing.done", "homing", "info", "Home گانتری کامل شد"),
    ("head.reset", "homing", "info", "ریست هد"),
    # Head-backend step S11d (docs/HEAD-BACKEND.md section 8.4): the nozzles a PLC Reset declared at the top (SET_COUNT 0, the operator's tick), raised by count, or
    # looked at (the parked pair). The title is pending the owner's native review. A row says what the operator declared and what the PLC reported, not that a lift is up.
    ("head.reset_declared", "homing", "notice", "نازل‌های اعلام‌شده یا بالا برده‌شده در ریست هد"),
    # Head-backend step S11e (docs/HEAD-BACKEND.md sections 4.5 and 8.4): a nozzle marked suspect after an event that suggests the motor power may have gone (data.event is
    # mark, and data.cause names the cause; an estop_proxy cause is a GUESS about an event the server saw, not a reading of the E-stop), or the mark cleared by a Reset
    # declaration (data.event is clear). The title is pending the owner's native review. A row says what the host did, not that any lift is where its count says.
    ("head.z_suspect", "homing", "notice", "نازل‌های مشکوک پس از رویداد توقف"),
    ("head.z_zero_asserted", "homing", "notice", "اپراتور اعلام کرد همهٔ نازل‌ها بالا هستند"),
    # Production-cycle plan step 13: a measurement of how the head board answers a Z move (GET /api/head/z-timing). It
    # changes no model value: the timing model stays as it was.
    ("head.z_timing", "homing", "info", "اندازه‌گیری زمان Z روی برد هد (مدل زمان تغییری نکرد)"),
    # Head-backend step S8b: registered with no writer yet (docs/HEAD-BACKEND.md section 8.4). Persian titles from step S13 (they were English
    # in S8b), pending the owner's native review. A title says what the server saw, never what an axis did.
    ("head.plc_link", "homing", "warning", "وضعیت ارتباط با PLC هد عوض شد"),
    ("head.plc_fault", "homing", "warning", "PLC هد در حالت ARM خطا یا تریپ نگهبان گزارش داد"),
    # Head-backend step S9b (docs/HEAD-BACKEND.md section 8.4): a ticket that ended. The rule is DONE, REFUSED, EXPIRED and LOST only.
    # S9b writes the LOST rows of the restart classification. This kind adds no cause; the refusal rules S9b does add are at CLASSIFIER_VERSION 21.
    # Its title was English until step S13 and is Persian from it, pending the owner's native review.
    ("head.plc_ticket", "homing", "notice", "یک فرمان PLC هد به پایان رسید"),
    # the ZMC and its link
    ("zmc.connected", "zmc", "info", "به کنترلر ZMC وصل شد"),
    ("zmc.connect_failed", "zmc", "warning", "اتصال به کنترلر ZMC برقرار نشد"),
    # The three ZMC bypass paths: a loss of control, recorded as what it is, and never a stop as a
    # zmc.* row. What the server does about it is the safe_state row written before that row
    # (below), or, with gantry.zmc_lost_stops false, only its own flags.
    # Production-cycle plan step 5: while gantry.zmc_lost_stops is true (the default), the server
    # first enters the safe state - for a lost connection, a ZMC not answering or its program
    # running again, while the machine is armed or the gantry enabled (the restart check while the
    # datum is set or, from 2026-10-20, while armed; an armed machine with no ZMC is disarmed at the
    # next sync) - recorded as its own safe_state with cause zmc_lost,
    # zmc_not_answering or zmc_restarted; that row is the stop, and the zmc.* row after it
    # (data.safe_state true) stays a warning, so it is counted once.
    ("zmc.connection_lost", "zmc", "warning", "ارتباط با کنترلر ZMC قطع شد؛ سرور به گانتری دسترسی ندارد (توقف نیست)"),
    ("zmc.not_answering", "zmc", "warning", "کنترلر ZMC جواب نداد؛ سرور به گانتری دسترسی ندارد (توقف نیست)"),
    ("zmc.program_restarted", "zmc", "warning", "برنامهٔ کنترلر ZMC از نو شروع شد؛ سرور مرجع را پاک کرد (توقف نیست)"),
    ("zmc.execute_error", "zmc", "warning", "کنترلر ZMC فرمانی را با خطا جواب داد"),
    # Production-cycle plan step 12: a gantry move the ZMC reports idle for, with its counters off the target. Written by
    # Test-GantryArrived, once per move; the move is then not awaited. The title is what the server saw.
    ("gantry.move_error", "zmc", "warning", "ZMC گانتری را بیکار گزارش کرد، ولی شمارنده‌های X و Y روی هدف نیستند"),
    # Production-cycle plan step 8: what the vendor boards SAID on UDP 6666, attributed by source
    # address - never proof that anything moved. board.report is one per sender and kind every 10 s
    # (the rest counted in data.suppressed), and also records the listener gaining or losing the
    # port and foreign senders. board.motion_token is KK (a board asking for a placement cycle) or
    # by (asking for the rails to widen): recorded, and never acted on.
    ("board.report", "zmc", "info", "گزارشی از برد هد یا گانتری رسید"),
    ("board.motion_token", "zmc", "warning", "بردی درخواست حرکت کرد (KK یا by)؛ سرور هرگز به آن عمل نمی‌کند"),
    # Production-cycle plan step 9: a board that announced itself again after this session's init of it
    # (board.restarted, a refusal until its reset or init succeeds: see the refusal causes below), the gantry
    # board's position stream silent for more than 1 s (board.stream_silent) and heard again
    # (board.stream_resumed). None of them stops anything: the server only refuses the commands listed.
    ("board.restarted", "zmc", "warning", "برد هد یا گانتری دوباره خودش را معرفی کرد؛ فرمان‌های آن تا ریست یا راه‌اندازی دوباره رد می‌شوند"),
    ("board.stream_silent", "zmc", "warning", "گزارش موقعیت گانتری بیش از ۱ ثانیه نرسیده است (جریان x,X,Y,s)؛ موقعیت روی صفحه به‌روز نمی‌شود"),
    ("board.stream_resumed", "zmc", "info", "گزارش موقعیت گانتری دوباره رسید"),
    # settings and calibration
    ("config.changed", "config", "info", "تنظیمی از صفحه عوض شد"),
    # Production-cycle plan step 15: a feeder's position taught from the gantry; the same change is also a config.changed.
    ("feeder.taught", "config", "info", "موقعیت فیدر از گانتری ثبت شد"),
    ("config.file_changed", "config", "info", "فایل تنظیمات عوض شد"),
    ("config.values_lost", "config", "warning", "مقادیری از تنظیمات پاک شد"),
    ("config.file_unreadable", "config", "warning", "فایل تنظیمات خوانده نشد؛ مقادیر پیش‌فرض برگشت"),
    ("calibration.saved", "config", "info", "کالیبراسیون نازل ذخیره شد"),
    ("job.saved", "config", "info", "برنامهٔ برد ذخیره شد"),
    ("setting.changed", "config", "info", "تنظیم سوابق عوض شد"),
    # runs and production
    ("run.start", "run", "info", "اجرا شروع شد"),
    ("run.paused", "run", "info", "اجرا مکث کرد"),
    # Production-cycle plan step 18: the cycle executor (cycle.ps1) writes run.start, run.paused and run.end itself, and these two.
    # cycle.place says the commands of one placement were SENT; the vendor boards acknowledge nothing, so it says nothing of what the
    # machine did, and in air mode no part is picked.
    # Production-cycle plan step 21: run.resumed is also a recovery after a STOP or a server restart (data.recovered), cycle.place is also a part
    # in production mode (its vacuum was told to close at the place depth), and cycle.reject is a part a recovery carried to the reject station.
    ("run.resumed", "run", "info", "اجرا ادامه یافت (از مکث، یا بعد از توقف یا راه افتادن دوبارهٔ سرور)"),
    ("cycle.place", "run", "info", "نوبت چیدن یک قطعه در چرخهٔ خودکار پایان یافت (فقط فرمان‌هایش داده شد؛ نتیجه تأیید نمی‌شود: در حالت هوایی قطعه‌ای برداشته نمی‌شود و در حالت تولید «گذاشته‌شده» فقط یعنی فرمان بستن وکیوم روی عمق گذاشتن رفت)"),
    ("cycle.reject", "run", "info", "قطعه‌ای که بعد از توقف روی نازل مانده بود به محل دورریز برده و رها شد (فقط فرمان‌هایش داده شد؛ نتیجه تأیید نمی‌شود)"),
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
    # Production-cycle plan step 9: machine-state.json could not be written (the previous file is kept and
    # the next sync tries again). Recorded at most once a minute; the state itself is not lost from memory.
    ("state.write_failed", "system", "warning", "فایل وضعیت ماشین نوشته نشد؛ فایل قبلی نگه داشته شد و همگام‌سازی بعدی دوباره تلاش می‌کند"),
    # Head-backend step S1 (docs/HEAD-BACKEND.md section 7.2): once a minute the server's tick writes the largest gap, p50, p99 and p99.9 of the
    # time between the main thread's lease points (the tick, Test-StopRequested, Wait-AxesIdle). A measurement of a thread, not a safety
    # function, and it changes no behaviour. Stored (not in NOT_STORED): the rows are the evidence the head PLC's lease numbers are set from.
    # No CLASSIFIER_VERSION bump: no rule and no cause, seed_catalogue registers the kind at every start, and no stored row can predate it.
    ("server.main_gap", "system", "info", "فاصلهٔ زمانی رشتهٔ اصلی سرور در دقیقهٔ گذشته (فقط اندازه‌گیری؛ رفتاری عوض نمی‌شود)"),
    ("journal.gap", "system", "warning", "شکاف ثبت: شمارهٔ رویدادها پیوسته نیست"),
    ("journal.bad_line", "system", "warning", "خط خوانده‌نشده در فایل صف"),
    ("clock.jump", "system", "warning", "ساعت ویندوز جابه‌جا شد"),
    ("session.ended_armed", "system", "warning", "جلسهٔ سرور در حالت ARM تمام شد"),
    ("backup.done", "system", "info", "پشتیبان سالم گرفته شد"),
    ("backup.failed", "system", "warning", "پشتیبان گرفته نشد"),
    ("db.recovered", "system", "warning", "بانک سوابق بازسازی شد"),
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
    # Production-cycle plan step 5: the ZMC losses Sync-Hardware-State stops on (while
    # gantry.zmc_lost_stops is true), and the causes the later steps' callers pass.
    ("zmc_lost", "safe_state", "stop", "ارتباط با کنترلر ZMC از دست رفت"),
    ("zmc_not_answering", "safe_state", "stop", "کنترلر ZMC جواب نداد"),
    ("zmc_restarted", "safe_state", "stop", "برنامهٔ کنترلر ZMC از نو اجرا شد (کنترلر ریست شد؟)"),
    ("cycle_fault", "safe_state", "stop", "خطا در چرخهٔ خودکار"),
    ("board_restarted", "safe_state", "stop", "برد هد یا گانتری از نو راه‌اندازی شد"),
    ("console_lost", "safe_state", "stop", "صفحهٔ کنترل اپراتور مدتی به سرور سر نزد"),
    ("sentinel_stop", "safe_state", "stop", "STOP از درِ دوم توقف"),
    ("server_error", "safe_state", "stop", "خطای داخلی سرور در میانهٔ کار"),
    # Head-backend step S3b (CLASSIFIER_VERSION 19): the machine was seen under a backend that forbids it, or the T13 window ended, and the
    # server latched refused. Both enter the safe state (docs/HEAD-BACKEND.md sections 1.4 and 1.5). Named in data.cause by headplc.ps1.
    ("head_backend_evidence", "safe_state", "stop", "ماشین دیده شد، در حالتی که نباید دیده شود؛ پشتیبان هد رد شد"),
    ("head_backend_t13_expired", "safe_state", "stop", "پنجرهٔ آزمون T13 تمام شد؛ پشتیبان هد رد شد"),
    # Head-backend step S8b (CLASSIFIER_VERSION 20): the three head-PLC causes, named in data.cause by Enter-HeadPlcSafeState (webui-server.ps1).
    # English titles until step S13, Persian from it (pending the owner's native review). They are safe_state at stop: the head PLC's link, watchdog
    # or fault ends a run while the machine is armed. No title claims what an axis did: each says what the server saw.
    ("head_plc_link_lost", "safe_state", "stop", "ارتباط با PLC هد در حالت ARM از دست رفت"),
    ("head_plc_watchdog", "safe_state", "stop", "نگهبان PLC هد تریپ کرد یا PLC قفل توقف گرفت، در حالت ARM"),
    ("head_plc_fault", "safe_state", "stop", "PLC هد در حالت ARM خطا یا تغییر BOOT_COUNT گزارش داد"),
    ("other", "safe_state", "stop", "حالت امن با علت دسته‌بندی‌نشده"),
    # refused commands, in the groups of the server map
    ("arm_gate", "refusal", "notice", "دستگاه ARM نیست"),
    ("arm_not_taken", "refusal", "warning", "ARM یا ریست نگرفت"),
    ("zmc_down", "refusal", "warning", "کنترلر ZMC وصل نیست"),
    # Production-cycle plan step 12: a MOVE the ZMC refused (a non-zero return code), and the two STOP gates the
    # actuators refuse at (a STOP the second door accepted and not yet carried out; a machine halted by a STOP until ARM).
    ("zmc_refused", "refusal", "warning", "کنترلر ZMC فرمان حرکت را رد کرد"),
    ("stop_pending", "refusal", "notice", "یک STOP هنوز اجرا می‌شود؛ فرمان روشن‌کردن یا حرکت فرستاده نشد"),
    ("stop_halted", "refusal", "notice", "STOP ماشین را متوقف کرده؛ تا ARM دوباره، فرمان روشن‌کردن یا حرکت فرستاده نمی‌شود"),
    ("head_link", "refusal", "warning", "فرمان به برد هد نرسید"),
    ("lamp_link", "refusal", "warning", "فرمان چراغ دوربین نرسید"),
    ("lamp_no_driver", "refusal", "notice", "چراغ بالا راه‌انداز ندارد (PLC هد)"),
    ("gantry_not_delivered", "refusal", "warning", "فرمان به برد گانتری نرسید"),
    ("gantry_state", "refusal", "notice", "وضعیت گانتری اجازه نمی‌دهد"),
    ("soft_limit", "refusal", "notice", "بیرون از محدودهٔ مجاز حرکت"),
    ("nozzle_down", "refusal", "notice", "نازلی پایین است"),
    # Head-backend step S11d (CLASSIFIER_VERSION 24): the Reset (or the head reset) under a PLC backend stopped before the gantry moved because a nozzle's top
    # is not declared. Its Persian title is pending the owner's native review.
    ("nozzle_not_declared", "refusal", "notice", "نازلی هنوز بالا اعلام نشده است"),
    # Production-cycle plan step 13: the measurement of a Z move's timing was refused, or stopped part-way (its own texts
    # begin "Z timing refused" or "Z timing stopped").
    ("z_timing", "refusal", "notice", "اندازه‌گیری زمان Z رد شد یا نیمه‌کاره ماند"),
    # Production-cycle plan step 13: a Z DOWN waits while a feeder stroke's frames are still queued (its own text, below).
    ("z_down_wait", "refusal", "notice", "پایین رفتن Z منتظر حرکت فیدر است"),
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
    ("feeders_halted", "refusal", "warning", "فیدرها پس از توقف، تا ARM دوباره قفل‌اند"),
    ("board_reports_unbound", "refusal", "warning", "پورت 6666 در دست برنامهٔ دیگری است؛ گزارش بردها شنیده نمی‌شود"),
    # Production-cycle plan step 9: the head or the gantry board restarted after this session's init of it.
    ("head_rebooted", "refusal", "warning", "برد هد دوباره راه افتاده؛ تا ریست هد، حرکت آن رد می‌شود"),
    ("gantry_board_restarted", "refusal", "warning", "برد گانتری دوباره راه افتاده؛ تا راه‌اندازی برد، فیدر، پمپ، نوار، کلمپ و ریل رد می‌شوند"),
    ("cross_origin", "request.forbidden", "warning", "درخواست از صفحهٔ دیگری آمده بود"),
    # Production-cycle plan step 15 (CLASSIFIER_VERSION 12): a cycle-data route refused by its own checks; nothing was written.
    ("cycle_data", "refusal", "notice", "داده‌های چرخهٔ تولید (فیدر، ته‌نشانی، تخته، نوک، بسته) نامعتبر یا خوانده‌نشدنی است"),
    # Production-cycle plan step 17 (CLASSIFIER_VERSION 15): the run-plan check was refused or did not finish; nothing was started or moved.
    ("run_plan", "refusal", "notice", "بررسی برنامهٔ اجرا انجام نشد (برنامه خوانده نشد، سرور بررسی را نداشت، بررسی با خطا تمام شد، یا STOP آن را قطع کرد)"),
    # Production-cycle plan step 19 (CLASSIFIER_VERSION 17): the busy allowlist and the run routes. Nothing was started, moved or sent.
    ("run_busy", "refusal", "notice", "درخواست رد شد: یک اجرا ماشین را در دست دارد (اول مکث یا STOP)"),
    ("run_refused", "refusal", "notice", "اجرا شروع یا ادامه نیافت، یا مکث و پایان آن پذیرفته نشد (برنامه، آمادگی دستگاه یا وضعیت اجرا)"),
    # Head-backend step S3b (CLASSIFIER_VERSION 19): a head backend other than vendor-udp refused a head command, or the arm. Its text is
    # "head_backend_refused: ..." (headplc.ps1's Get-HeadArmRefusal). Nothing was sent to the head.
    ("head_backend_refused", "refusal", "warning", "پشتیبان هد فرمان را رد کرد: چیزی به هد فرستاده نشد"),
    # Head-backend step S12 (CLASSIFIER_VERSION 22): three refusals that a PLC backend gives and that had no cause. Their Persian texts
    # are pending the owner's native review (docs/SAFETY-RESIDUALS.md, step S12).
    ("nozzle_not_on_plc", "refusal", "warning", "نازل روی PLC هد نیست (PLC هد نازل ۱ تا ۸ را دارد): چیزی فرستاده نشد"),
    # Combined review fixes, group page (report item r1-58): decision 17 (option A, parked) is decided, so the title no longer says it is awaited; it follows the words of the page's
    # REFUSAL_CODE_FA.nozzle_r8_parked. The Persian title is pending the owner's native review. A cause title is upserted at every start, so CLASSIFIER_VERSION is not bumped for it.
    ("nozzle_r8_parked", "refusal", "warning", "نازل ۵ یا ۷ تا روشن شدن آزمون T15-14 (قاعدهٔ R8) روی PLC هد پارک است و حرکت نمی‌کند: چیزی فرستاده نشد"),
    ("gantry_token", "refusal", "warning", "توکن گانتری داده نشد: حرکت گانتری تا وقتی همهٔ Z بالا و بی‌حرکت نیستند انجام نمی‌شود: چیزی فرستاده نشد"),
    ("gantry_board_zmc_owns_axes", "refusal", "warning", "مقداردهی برد گانتری رد شد: ZMC وصل است و X و Y را در دست دارد؛ چیزی فرستاده نشد"),
    # Combined review fixes, group server (CLASSIFIER_VERSION 25): a refusal by the head PLC backend. The Persian title is pending the owner's native review.
    ("head_plc_refused", "refusal", "warning", "PLC هد فرمان هد را رد کرد: چیزی فرستاده نشد"),
    ("refusal_other", "refusal", "notice", "علت دسته‌بندی‌نشده"),
]
CAUSE_INFO = {c: (k, s, t) for c, k, s, t in CAUSES}

# Classifiers, first match wins. The texts are webui-server.ps1's own (Send-Refusal and
# Enter-SafeState); scripts/test_journal_store.py extracts every literal from the server and
# fails if one lands in a fallback. Order matters where texts overlap: "No datum set in this
# session - soft limits would be meaningless" is gantry state, not a soft limit.
REFUSAL_RULES = [
    # Production-cycle plan step 15 (CLASSIFIER_VERSION 12): every refusal of the cycle-data routes begins with this text,
    # so it is the first rule and no later one can take it.
    ("cycle_data", r"^Cycle data refused"),
    # Production-cycle plan step 17 (CLASSIFIER_VERSION 15): the four refusals of POST /api/run/check begin with these words, so the
    # rule stands second, after cycle_data and before every rule that matches a word anywhere in a text (a check that failed
    # carries the exception's own words, which no other rule may take).
    ("run_plan", r"^Run plan (refused|check (unavailable|failed|stopped)):"),
    # Production-cycle plan step 19 (CLASSIFIER_VERSION 17): the busy allowlist's text begins "Busy:" like the homing watch's, so its rule
    # stands before busy; "Run refused:" is the run routes' own prefix (start, pause, resume, abandon), and nothing else begins with it.
    ("run_busy", r"^Busy: a run is in progress"),
    ("run_refused", r"^Run refused:"),
    ("busy", r"^Busy:"),
    ("feeders_halted", r"^Feeder stroke refused: the feeders are halted"),
    ("arm_gate", r"^Machine is DISARMED"),
    # Head-backend step S3b (CLASSIFIER_VERSION 19): the head backend's refusal text. It stands before arm_not_taken, whose "Arm did not
    # take." may begin the same message.
    ("head_backend_refused", r"head_backend_refused: "),
    # Head-backend step S12 (CLASSIFIER_VERSION 22): the nozzle the head PLC does not have or parks (decision 17, option A), and the
    # gantry token that was not granted. Unanchored, so a message that wraps the text still classifies.
    ("nozzle_not_on_plc", r"nozzle \d+ is not on the head PLC"),
    ("nozzle_r8_parked", r"Nozzle \d+ is parked \(decision 17"),
    ("gantry_token", r"The gantry token was not granted \("),
    ("gantry_board_zmc_owns_axes", r"^Gantry board init refused: the ZMC is connected"),
    # Combined review fixes, group server (CLASSIFIER_VERSION 25, report item r1-56): the head PLC backend's own refusals. The head-not-ready text, the Z-down gate's text
    # ("Z down refused (nozzle N): ..."), the refused Z or R move, the unset scale, the motion-window texts of a Z move ("nozzle N: SPEED outside ...") and the unknown-height
    # text. They stand before arm_not_taken and the rules that read a word anywhere in a text.
    ("head_plc_refused", r"^The head PLC is not ready for head motion|^Z down refused[: (]|^Head PLC refused the [ZR] move|^Head PLC scale not set"
                         r"|^plc\.motion has no z_speed or z_accel|nozzle \d+: (SPEED outside|ACCEL outside|\|DELTA\| over|t \S+ ms outside)"
                         r"|^Nozzle \d+ height is unknown: only up moves are allowed"),
    # Combined review fixes, group server (report item g1-41): the Reset route's refusal when the arm check refused ("the head PLC was not armed", or r1-29's "already reports ARMED")
    # is an arm that did not take, and stands here, before board_reports_unbound's "^Reset stopped before anything moved".
    ("arm_not_taken", r"^(Arm did not take|Armed, but the gantry is not live|Reset armed the machine but the gantry is not live|Nothing was armed\. The head PLC was not armed"
                      r"|Reset stopped before anything moved: the head PLC (was not armed|already reports ARMED))"),
    ("zmc_down", r"^ZMC not connected|^ZMC not answering|^The \S+ (profile was not written|MOVE was not sent): ZMC not answering"),
    # Production-cycle plan step 12 (CLASSIFIER_VERSION 10): the actuators' STOP gates, and a MOVE or a profile write the
    # ZMC refused, or that was not sent because it was. Each text starts with its own words, so no earlier rule takes it.
    ("stop_pending", r"^A STOP is being carried out|^A STOP arrived during the raise"),
    ("stop_halted", r"^A STOP halted the machine"),
    ("zmc_refused", r"^ZMC refused MOVE|^The \S+ (profile was not written|MOVE was not sent)"),
    # Production-cycle plan step 13 (CLASSIFIER_VERSION 11): the measurement of a Z move's timing, refused or stopped part-way.
    # Its texts begin with "Z timing", so no earlier rule takes them.
    ("z_timing", r"^Z timing (refused|stopped)"),
    # Production-cycle plan step 13 (CLASSIFIER_VERSION 11): a Z DOWN waits while a feeder stroke is still running.
    ("z_down_wait", r"^Feeder stroke still running - Z down waits"),
    # Production-cycle plan step 9 (CLASSIFIER_VERSION 9): a board that restarted after this session's init of it.
    # Each text names its board first, so no earlier rule can take it.
    ("head_rebooted", r"^The head board restarted"),
    ("gantry_board_restarted", r"^The gantry board restarted"),
    # Production-cycle plan step 8, review 2: a head reset whose 101w did not leave this PC is a head link
    # failure, as "Head board command not delivered" is (CLASSIFIER_VERSION 7). Review 3 (CLASSIFIER_VERSION 8):
    # the phrase is matched wherever it stands, so the same cause is the same cause whatever else the message
    # says, and whether or not the head board said anything in the reset's wait.
    # Head-backend step S9b (CLASSIFIER_VERSION 21): the vacuum valves' refusal under a PLC backend says the head PLC command was not sent.
    ("head_link", r"^Head board command not delivered|^Head reset NOT done\.|The reset command 101w did not leave this PC"
                  r"|^Head PLC command not sent for the vacuum valve"
                  # Head-backend step S11d (CLASSIFIER_VERSION 24): the head PLC reset's own refusal, unanchored so the homing route's lead does not hide it.
                  r"|Head PLC reset NOT done:"),
    ("lamp_link", r"^Camera lamp command not delivered"),
    # Head-backend step S13 (CLASSIFIER_VERSION 23): the upper lamp under a PLC backend has no driver. Nothing was sent to the head.
    ("lamp_no_driver", r"^Upper lamp has no driver"),
    ("gantry_not_delivered", r"^Gantry board command not delivered"),
    ("removed_endpoint", r"^Plain datum removed"),
    # Head-backend step S9b (CLASSIFIER_VERSION 21): the purge under a PLC backend needs the blow-off valve, which the head PLC does not carry.
    # Head-backend step S13 (CLASSIFIER_VERSION 23): the two blow routes under a PLC backend say no blow-off valve is fitted.
    ("blow_policy", r"^Blow valve on/off is not offered|^Head PLC: purge needs a blow-off valve|^Head PLC: no blow-off valve is fitted"),
    ("homing_unavailable", r"^(Homing is not available|Reset cannot home this machine yet)"),
    # Production-cycle plan step 8: UDP 6666 not bound, so the head reset could not hear the boards.
    # Before nozzle_down, whose "Reset stopped before" texts are about a nozzle left down. "Reset armed
    # the machine, then stopped" is Reset that armed the machine before it found the port lost (the
    # review of step 8); arm_not_taken's "Reset armed the machine but" is a different text.
    # Head-backend step S11d (CLASSIFIER_VERSION 24): unanchored, and before nozzle_down, whose "Reset stopped before the gantry moved" would take it.
    ("nozzle_not_declared", r"nozzles? \d+(, \d+)* not declared at the top"),
    ("board_reports_unbound", r"cannot hear the boards' reports|^Reset stopped before anything moved"
                              r"|^Reset armed the machine, then stopped before anything moved"),
    ("nozzle_down", r"Nozzle down:|^Reset stopped before the gantry moved"),
    ("calib_file", r"Calibration file (missing|unreadable)|No calibration file yet|could not write nozzle-calibration\.json"
                   r"|there is no nozzle-calibration\.json yet"),
    ("calib_content", r"^(Calibration not saved|Offsets not applied):|^Bottom camera centre not set by the operator"
                      r"|has no offset in nozzle-calibration\.json"),
    # Production-cycle plan step 12: a gantry move still awaited, and a move that ended off target until the datum is set again.
    ("gantry_state", r"^(Gantry drives are not enabled|No datum set in this session|This datum came from the gantry being pushed"
                     r"|Axes still moving|Y2 is not linked to Y1|Disarm first|A gantry move is still being checked"
                     r"|The last gantry move ended off target"
                     r"|Gantry moving - Z down waits)"),  # plan step 13 (CLASSIFIER_VERSION 11): a Z down waits for the gantry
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
                        r"|Production record is not valid JSON|Production record has no boards or placements"
                        r"|Feeder stroke refused: the (feeder|interval) must be|Purge ms must be)"),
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
    ("move_timeout", r"^Park: \S+ did not arrive within|^Gantry did not reach the bottom camera within|^Gantry move did not arrive within"),
    ("zmc_lost", r"^ZMC connection lost"),
    ("zmc_not_answering", r"^ZMC stopped answering"),
    ("zmc_restarted", r"^ZMC program restarted"),
    ("cycle_fault", r"^Cycle fault"),
    ("board_restarted", r"^(Head|Gantry) board restarted"),
    ("console_lost", r"^Console lost"),
    ("sentinel_stop", r"^Sentinel STOP"),
    ("server_error", r"^Server error"),
    ("homing_failed", r"^Stopped by the operator during homing|home sensor|home search|home input|^Both sensors found"
                      r"|^Homed, but|Y not homed|did not finish within"),
    # Head-backend step S3b (CLASSIFIER_VERSION 19): the reason texts headplc.ps1 gives the two latches, for a row written without data.cause.
    ("head_backend_evidence", r"^machine evidence under plc-(sim|bench):"),
    ("head_backend_t13_expired", r"^the T13 window has ended"),
    # Head-backend step S8b (CLASSIFIER_VERSION 20): the texts Get-HeadPlcSafeStateText gives, for a row written without data.cause. The
    # generic text is the one a cause the link does not name would get; the link names only the three causes (Get-HeadPlcStepCause).
    ("head_plc_link_lost", r"^Stopped: the head PLC link was lost while the machine was armed"),
    ("head_plc_watchdog", r"^Stopped: the head PLC watchdog tripped while the machine was armed"),
    ("head_plc_fault", r"^Stopped: the head PLC reported a (fault|problem) while the machine was armed"),
]
SAFE_STATE_FALLBACK = "other"
# The safe-state causes a server may name itself in data.cause (production-cycle plan step 5:
# Enter-SafeState and Invoke-Stop pass their caller's). One of these other than the fallback is
# preferred to the rules above; anything else (absent, unknown, a refusal's cause, or "other",
# which is Enter-SafeState's default) leaves the reason to the rules.
SAFE_STATE_CAUSES = frozenset(c for c, k, _, _ in CAUSES if k == "safe_state" and c != SAFE_STATE_FALLBACK)

_REFUSAL_RX = [(c, re.compile(p)) for c, p in REFUSAL_RULES]
_SAFE_STATE_RX = [(c, re.compile(p)) for c, p in SAFE_STATE_RULES]

# stop.software carries the fault code only for the STOP button: /api/stop, or a STOP the
# homing watch took. A disarm taken by the homing watch stops the same way and is not 902.
VIA_902 = ("api/stop", "homing_watch_stop")
# Every kind _classify() treats specially: reclassify() re-applies it to these rows. The ZMC
# bypass paths in Sync-Hardware-State (zmc.connection_lost, zmc.not_answering,
# zmc.program_restarted) are not among them: they stay warnings and are never a stop, whether or
# not the gantry was live. (Production-cycle plan step 5: with gantry.zmc_lost_stops true, which is
# the default, the stop is the safe_state row the server writes before them, cause zmc_lost,
# zmc_not_answering or zmc_restarted; with it false the server clears only its own flags, and an
# armed machine stays armed.)
RECLASSIFIED_KINDS = ("refusal", "safe_state", "request.forbidden", "stop.software", "head.reset",
                      "launcher.session_end")

MEASUREMENT_KINDS = ("repeat_test", "wobble", "homing")
MEASUREMENT_OUTCOMES = ("done", "aborted", "failed")
MAINTENANCE_ACTIONS = ("reset", "service", "replace", "clean", "inspect")
RUN_END_STATES = ("completed", "cancelled")
# Production-cycle plan step 18: a run.end event may also say that a STOP ended the run ('stopped') or that a server restart found it
# running ('interrupted'). The run table's end_state has no value for either (its CHECK allows the two above), so those two are events
# only: the run row stays open until the run is abandoned, which is a run.end 'cancelled'.
RUN_END_EVENT_STATES = RUN_END_STATES + ("stopped", "interrupted")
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

_DISK_LOW_FA = ("فضای آزاد درایو {d} کمتر از ۲ گیگابایت است. رفع: «🧹 آزادسازی فضا» در «📸 عکس قطعه‌ها» "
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
    "db_rebuilt": ("بانک سوابق آسیب دیده بود و پشتیبان سالمی از آن نبود؛ از نو از همهٔ فایل‌های data\\spool و "
                   "production-log.jsonl ساخته شد. فایل آسیب‌دیده نگه داشته شد: {نام}. رفع: کاری لازم نیست."),
    "migration_edited": ("متن مرحلهٔ {n} ساختار بانک سوابق در این نسخهٔ نرم‌افزار با متنی که روی این بانک اجرا شده "
                         "فرق دارد. ثبت ادامه دارد و چیزی پاک نشده است. رفع: همان نسخه‌ای از نرم‌افزار را نصب کنید "
                         "که بانک را ساخته، یا این پیغام را به سازندهٔ نرم‌افزار بفرستید."),
}

# The notes the plan puts on the production and maintenance views; the CSV exports of those
# views carry them on their second line.
PRODUCTION_NOTE_FA = "تا وقتی چرخهٔ برداشتن و گذاشتن قطعه ساخته نشده، همهٔ اجراها «تست مسیر» هستند."
USAGE_NOTE_FA = ("این شمارنده‌ها فرمان‌های فرستاده‌شده را می‌شمارند، نه کارهای انجام‌شده را: بردها چیزی را تأیید "
                 "نمی‌کنند و سنسور وکیوم خوانده نمی‌شود.")
# v_usage (the plan's SQL) counts "since the last reset" from the start of the reset's UTC hour,
# so up to an hour of use before the reset is in it. Said wherever the figure is shown.
SINCE_RESET_NOTE_FA = ("شمارش از آخرین صفر کردن از ابتدای همان ساعتی شروع می‌شود که صفر کردن در آن ثبت شد (ساعت‌ها "
                       "به وقت UTC بریده می‌شوند، یعنی در تهران از دقیقهٔ 30): تا یک ساعتِ پیش از صفر کردن هم در آن "
                       "هست و درست بعد از صفر کردن صفر نمی‌شود.")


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


def classify_safe_state(reason, data=None):
    """The cause of a safe state: data.cause when it names a safe-state cause other than the
    fallback (the server's own, production-cycle plan step 5), else the rules over the reason."""
    named = data.get("cause") if isinstance(data, dict) else None
    if isinstance(named, str) and named in SAFE_STATE_CAUSES:
        return named
    for cause, rx in _SAFE_STATE_RX:
        if rx.search(reason or ""):
            return cause
    return SAFE_STATE_FALLBACK


# A safe state the server entered a second time for a stop it had already taken in the same
# request (data.follows_stop: the homing route's "Stopped by the operator ..." after the homing
# watch's software stop). It is kept and shown, as a warning, and is not a second stop: it is
# not in v_stop and adds nothing to machine|stops. (Version 2 of the classifier.)
def _follows_stop(kind, data):
    return kind == "safe_state" and isinstance(data, dict) and data.get("follows_stop") is True


def _raise_severity(a, b):
    return a if SEVERITIES.index(a) >= SEVERITIES.index(b) else b


def _classify(kind, msg, data, kind_row):
    """(category, cause, severity, fault_code) of one event. Re-applied by reclassify()."""
    category, severity = kind_row[0], kind_row[1]
    cause = None
    if kind == "refusal":
        cause = classify_refusal(msg)
    elif kind == "safe_state":
        cause = classify_safe_state(msg, data)
    elif kind == "request.forbidden":
        cause = "cross_origin"
    if cause is not None:
        severity = CAUSE_INFO[cause][1]
        if cause == "operator_disarm":
            category = "arm"          # a disarm is shown with ARM, and is not a stop
        elif severity == "stop" and _follows_stop(kind, data):
            severity = "warning"      # the same press as the stop before it, never a second stop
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


class BackupFailed(Exception):
    """A backup that did not happen, and the stage it stopped at ('copy', 'verify', 'write')."""

    def __init__(self, stage, error):
        super().__init__("%s: %s" % (stage, error))
        self.stage = stage
        self.error = error


def _remove_quietly(path):
    try:
        os.remove(path)
    except OSError:
        pass


def _fsync_dir(path):
    """Make a rename durable where the OS allows it (POSIX). Windows has no directory handle
    to flush; NTFS journals the rename itself."""
    if os.name == "nt":
        return
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def _write_sidecar(side, sha, name):
    """A sidecar file in the form sha256sum -c reads: '<hex>  <name>'."""
    with open(side, "w", encoding="ascii", newline="\n") as f:
        f.write("%s  %s\n" % (sha, name))
        f.flush()
        os.fsync(f.fileno())


def _install(part, dest, sha):
    """Put a checked file in place with its sidecar. The sidecar is written as
    <dest>.sha256.part, the file renamed onto dest, and only then the sidecar onto
    <dest>.sha256. A rename onto dest that fails (on Windows: dest held open by another
    process) leaves dest and its old sidecar as they were; a sidecar rename that fails leaves
    no sidecar rather than one that describes another file. Raises OSError; the caller removes
    part."""
    side = dest + ".sha256.part"
    _write_sidecar(side, sha, os.path.basename(dest))
    try:
        os.replace(part, dest)
    except OSError:
        _remove_quietly(side)
        raise
    try:
        os.replace(side, dest + ".sha256")
    except OSError:
        _remove_quietly(dest + ".sha256")
        _remove_quietly(side)
        raise
    _fsync_dir(os.path.dirname(os.path.abspath(dest)))


def _read_sidecar(path):
    """The sha256 that <path>.sha256 records, or None when there is no readable one."""
    try:
        with open(path + ".sha256", encoding="ascii") as f:
            token = f.read(200).split()
    except (OSError, UnicodeDecodeError):
        return None
    if token and re.match(r"^[0-9a-f]{64}$", token[0]):
        return token[0]
    return None


def _sha256_file(path, fsync=False):
    h = hashlib.sha256()
    with open(path, "r+b" if fsync else "rb") as f:     # r+: FlushFileBuffers needs a handle that may write
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
        if fsync:
            os.fsync(f.fileno())
    return h.hexdigest()


def verified_backup(conn, dest, expect_user_version=None):
    """Copy the live database to dest through SQLite's online backup, check the COPY, keep it.

    The copy is written as dest.part, checked (quick_check, application_id, user_version) and
    fsynced, and put in place with its sha256 by _install: the copy is renamed to dest before its
    sidecar to dest.sha256, so a rename that fails never leaves a file at dest beside a sidecar
    that describes another. A copy that fails a check is deleted and BackupFailed raised: a
    backup that was not verified does not exist. conn may be read-only; the backup reads it in
    one step, so a writer committing meanwhile cannot leave the copy half old and half new."""
    os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
    part = dest + ".part"
    try:
        if os.path.exists(part):
            os.remove(part)
        dst = sqlite3.connect(part)
        try:
            conn.backup(dst)
        finally:
            dst.close()
    except (sqlite3.Error, OSError) as e:
        _remove_quietly(part)
        raise BackupFailed("copy", "%s: %s" % (type(e).__name__, e))
    problem = ""
    try:
        dst = sqlite3.connect(part)
        try:
            qc = [r[0] for r in dst.execute("PRAGMA quick_check").fetchall()]
            app = dst.execute("PRAGMA application_id").fetchone()[0]
            uv = dst.execute("PRAGMA user_version").fetchone()[0]
            dst.execute("PRAGMA journal_mode=DELETE").fetchone()   # one self-contained file
        finally:
            dst.close()
    except sqlite3.Error as e:
        qc, app, uv = ["%s: %s" % (type(e).__name__, e)], None, None
    if qc != ["ok"]:
        problem = "quick_check: %s" % "; ".join(qc[:5])
    elif app != APPLICATION_ID:
        problem = "application_id %s" % app
    elif expect_user_version is not None and uv != expect_user_version:
        problem = "user_version %s, expected %d" % (uv, expect_user_version)
    if problem:
        _remove_quietly(part)
        raise BackupFailed("verify", "the copy failed its check (%s)" % problem)
    try:
        sha = _sha256_file(part, fsync=True)
        _install(part, dest, sha)
    except OSError as e:
        _remove_quietly(part)
        raise BackupFailed("write", "%s: %s" % (type(e).__name__, e))
    return {"path": dest, "sha256": sha, "bytes": os.path.getsize(dest), "user_version": uv}


def _migrate(conn, path, from_version, t_ms):
    """Apply every migration above from_version, each in one transaction with its bookkeeping.

    A database that already holds data (from_version >= 1) is copied first, verified, to
    backup/smt-premigration-v<from>-to-v<to>-<utc>.db. When that copy cannot be verified,
    BackupFailed is raised and nothing is migrated."""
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
                     "WHERE kind='safe_state' AND cause IS NOT 'operator_disarm' "
                     "AND json_type(data, '$.follows_stop') IS NOT 'true' GROUP BY 3")
        conn.execute("INSERT INTO meta (key, value) VALUES ('classifier_version', ?) "
                     "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(CLASSIFIER_VERSION),))
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise
    return changed


def check_migrations(conn):
    """Applied migrations whose recorded sha256 is not the sha256 of this software's text for
    the same version: [{version, recorded, expected}]. An applied migration is never edited;
    when one was, open_db reports it (migration_edited) and changes nothing."""
    try:
        rows = conn.execute("SELECT version, sha256 FROM schema_migration ORDER BY version").fetchall()
    except sqlite3.Error:
        return []
    texts = dict(MIGRATIONS)
    out = []
    for version, recorded in rows:
        if version in texts:
            expected = hashlib.sha256(texts[version].encode("utf-8")).hexdigest()
            if expected != recorded:
                out.append({"version": version, "recorded": recorded, "expected": expected})
    return out


def _report_migrations(conn, info):
    edited = check_migrations(conn)
    info["migrations_edited"] = edited
    if edited:
        info["warnings"].append(warning("migration_edited", n=", ".join(str(e["version"]) for e in edited)))


def open_db(path, faults_path=None, sqlite_version_info=None, t_ms=None):
    """Open (creating or migrating) the journal database. Returns (conn, info).

    info = {state, path, warnings: [{code, fa}], schema_version, sqlite_version, backup,
    migrations_edited}, and state is one of:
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
            "sqlite_version": ".".join(str(v) for v in ver), "backup": None, "migrations_edited": []}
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
            _report_migrations(ro, info)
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
        _report_migrations(conn, info)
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
        if kind == "run.end" and d.get("end_state") not in RUN_END_EVENT_STATES:
            raise BadLine("run.end end_state must be one of %s" % ", ".join(RUN_END_EVENT_STATES))
    elif kind in ("run.resumed", "cycle.place", "cycle.reject"):
        _need_str(d, "run_uid", kind)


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
    that grows after it was finished goes on exactly where a single read would.

    A line whose monotonic time is earlier than the line read before it was written out of
    order (a writer's own line put ahead of an event that was still queued): one process's
    monotonic clock never goes back. Its time lies inside what was already counted up to that
    later line, so it adds no step, is no clock jump, and leaves last_ms / last_mono_ms where
    they are: no stretch is counted twice, and the figure stays a lower bound."""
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
    behind = mono_delta is not None and mono_delta < 0
    if not behind and last_ms is not None and mono_delta is not None:
        jump = (t - last_ms) - mono_delta
        if abs(jump) > CLOCK_JUMP_MS:
            _derived(cur, "clock.jump", "clock:%s:%s" % (src, boot), seq, t,
                     "the wall clock moved %+d ms against the monotonic clock between two lines" % jump,
                     {"src": src, "boot": boot, "seq": seq, "jump_ms": jump, "prev_t_ms": last_ms, "t_ms": t,
                      "wall_delta_ms": t - last_ms, "mono_delta_ms": mono_delta},
                     source, source_off, ctx)
    if not behind and since is not None and last_ms is not None:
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
                (seq, last_ms if behind else t, last_mono if behind else mono, None if armed is None else int(armed),
                 since, env["kind"] == "spool.close", src, boot))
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
        if cause != "operator_disarm" and not _follows_stop(kind, d):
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
    elif kind == "run.start" or (kind == "run.end" and d.get("end_state") in RUN_END_STATES):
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
# Reading the record. Every function here only reads, so it runs on the read-only connections
# the service's HTTP threads hold (read_only_connection); filters may arrive as query-string
# text. A filter that makes no sense raises ValueError, which the service answers with 400.
# ==========================================================================================

_DAY_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_HHMM_RE = re.compile(r"^([01]\d|2[0-3]):([0-5]\d)$")

# The production report's default shifts (docs/JOURNAL.md, Decisions and defaults): a default
# the owner may change through setting 'shifts' = [{"name": "A", "start": "07:00"}, ...].
DEFAULT_SHIFTS = (("A", "07:00"), ("B", "15:00"), ("C", "23:00"))

RUN_KIND_FA = {"production": "تولید واقعی", "route_test": "تست مسیر"}
RUN_STATUS_FA = {"completed": "تمام‌شده", "cancelled": "لغوشده", "open": "ناتمام"}
MEASUREMENT_KIND_FA = {"repeat_test": "تست دقت", "wobble": "تست لنگی شفت ۴ نقطه‌ای", "homing": "Home گانتری"}
MEASUREMENT_OUTCOME_FA = {"done": "انجام شد", "aborted": "نیمه‌کاره متوقف شد", "failed": "ناموفق"}

# The maintenance view's rows (journal plan section 8). Every one counts COMMANDS the server
# sent, or what the record shows; none is a confirmed action (USAGE_NOTE_FA). send_errors is
# the opposite: feeder frames this PC could NOT send, and its label says so.
# metric: (label_fa, unit, unit_fa, divisor from the stored figure to the unit)
USAGE_METRICS = {
    "strokes_cmd": ("فرمان ضربهٔ فیدر", "count", "بار", 1),
    "vacuum_open_cmd": ("فرمان باز شدن وکیوم", "count", "بار", 1),
    "z_down_cmd": ("فرمان پایین رفتن Z", "count", "بار", 1),
    "send_errors": ("فرمان فیدر که از این رایانه فرستاده نشد (خطای ارسال)", "count", "بار", 1),
    "homings": ("تعداد Home گانتری", "count", "بار", 1),
    "resets": ("تعداد ریست هد", "count", "بار", 1),
    "stops": ("تعداد توقف/حالت امن", "count", "بار", 1),
    "enabled_s": ("ساعت فعال بودن درایو گانتری (حد پایین)", "h", "ساعت", 3600),
}
USAGE_ITEMS_FA = {"machine": "دستگاه", "gantry": "گانتری", "head": "هد", "feeder": "فیدر", "nozzle": "نازل"}


def read_only_connection(path):
    """A connection that can only read (mode=ro, query_only): for queries, exports, backups."""
    return _open_read_only(path)


def _check_day(day, what="day"):
    if not isinstance(day, str) or not _DAY_RE.match(day):
        raise ValueError("%s must be a date like 2026-10-19, got %r" % (what, day))
    try:
        datetime.strptime(day, "%Y-%m-%d")
    except ValueError:
        raise ValueError("%s %r is not a date" % (what, day))
    return day


def _opt_int(v, what):
    """None for an absent filter; an int from an int or from decimal text; ValueError otherwise."""
    if v is None or v == "":
        return None
    if isinstance(v, bool):
        raise ValueError("%s must be a whole number" % what)
    if isinstance(v, int):
        return v
    if isinstance(v, str) and re.match(r"^-?\d{1,19}$", v.strip()):
        return int(v.strip())
    raise ValueError("%s must be a whole number, got %r" % (what, v))


def _as_list(v):
    """A filter that may name several values: a list, or comma-separated text."""
    if v is None or v == "":
        return []
    if isinstance(v, str):
        return [p.strip() for p in v.split(",") if p.strip()]
    if isinstance(v, (list, tuple)):
        return [str(p) for p in v if str(p)]
    raise ValueError("expected text or a list, got %r" % (v,))


def _limit(v, default, cap):
    n = _opt_int(v, "limit")
    return max(1, min(cap, default if n is None else n))


def _like(text):
    return "%" + text.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def _tz(conn):
    try:
        row = conn.execute("SELECT value FROM meta WHERE key='tz_offset_min'").fetchone()
        return int(row[0]) if row else TZ_OFFSET_MIN
    except (sqlite3.Error, ValueError):
        return TZ_OFFSET_MIN


def get_setting(conn, key, default=None):
    """A journal setting's value (decoded JSON), or default when it was never set."""
    row = conn.execute("SELECT value FROM setting WHERE key=?", (key,)).fetchone()
    if row is None:
        return default
    try:
        return json.loads(row[0])
    except ValueError:
        return default


def day_start_ms(day, tz_offset_min=TZ_OFFSET_MIN):
    """The UTC instant a local day begins: 2026-10-19 in Tehran begins at 2026-10-18T20:30Z."""
    d = datetime.strptime(_check_day(day), "%Y-%m-%d").replace(tzinfo=timezone.utc)
    return int(d.timestamp()) * 1000 - int(tz_offset_min) * 60_000


def local_time(t_ms, tz_offset_min=TZ_OFFSET_MIN):
    """'HH:MM:SS' at the fixed offset."""
    s = int(t_ms) // 1000 + int(tz_offset_min) * 60
    return datetime.fromtimestamp(s, tz=timezone.utc).strftime("%H:%M:%S")


def utc_iso(t_ms):
    """2026-10-19T05:00:00.000Z, whatever the locale."""
    t_ms = int(t_ms)
    return datetime.fromtimestamp(t_ms // 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S") + ".%03dZ" % (t_ms % 1000)


def _when(t_ms, tz):
    """The three ways every row carries its instant: Jalali day, Tehran clock, UTC."""
    if t_ms is None:
        return {"jalali": None, "time_local": None, "utc": None}
    return {"jalali": jalali(local_day(t_ms, tz)), "time_local": local_time(t_ms, tz), "utc": utc_iso(t_ms)}


def _json_or_none(text):
    if text is None:
        return None
    try:
        return json.loads(text)
    except ValueError:
        return text


_EVENT_COLS = ("e.id", "e.t_ms", "e.local_day", "e.src", "e.boot", "e.seq", "e.kind", "k.title_fa", "e.category",
               "e.cause", "c.title_fa", "e.severity", "e.subject", "e.fault_code", "f.name", "e.route", "e.req",
               "e.armed", "e.gantry_enabled", "e.datum_set", "e.x_mm", "e.y_mm", "e.msg", "e.data")
EVENT_FIELDS = ("id", "t_ms", "local_day", "src", "boot", "seq", "kind", "title_fa", "category", "cause", "cause_fa",
                "severity", "subject", "fault_code", "fault_name", "route", "req", "armed", "gantry_enabled",
                "datum_set", "x_mm", "y_mm", "msg", "data")
_EVENT_FROM = (" FROM event e LEFT JOIN event_kind k ON k.kind = e.kind LEFT JOIN cause c ON c.cause = e.cause "
               "LEFT JOIN fault_code f ON f.number = e.fault_code")


def _event_where(from_ms=None, to_ms=None, cat=None, kind=None, severity=None, subject=None, q=None):
    where, args = [], []
    lo, hi = _opt_int(from_ms, "from_ms"), _opt_int(to_ms, "to_ms")
    if lo is not None:
        where.append("e.t_ms >= ?")
        args.append(lo)
    if hi is not None:
        where.append("e.t_ms < ?")
        args.append(hi)
    cats = _as_list(cat)
    bad = [c for c in cats if c not in CATEGORY_NAMES]
    if bad:
        raise ValueError("unknown category %s (one of %s)" % (", ".join(bad), ", ".join(CATEGORY_NAMES)))
    kinds = _as_list(kind)
    bad = [k for k in kinds if len(k) > 64 or not _KIND_RE.match(k)]
    if bad:
        raise ValueError("%r is not a kind name" % bad[0])
    sevs = _as_list(severity)
    bad = [s for s in sevs if s not in SEVERITIES]
    if bad:
        raise ValueError("unknown severity %s (one of %s)" % (", ".join(bad), ", ".join(SEVERITIES)))
    for col, values in (("e.category", cats), ("e.kind", kinds), ("e.severity", sevs)):
        if values:
            where.append("%s IN (%s)" % (col, ",".join("?" * len(values))))
            args += values
    if subject:
        if not isinstance(subject, str) or not _ITEM_RE.match(subject):
            raise ValueError("subject %r is not a name like 'machine' or 'nozzle:3'" % (subject,))
        where.append("e.subject = ?")
        args.append(subject)
    key = " ".join(normalize_search(q).split()) if q else ""
    if key:
        # One phrase, normalised like the stored text: 'نازل 3' finds 'نازل ۳'.
        where.append("e.search LIKE ? ESCAPE '\\'")
        args.append(_like(key))
    return where, args


def _event_dict(row, tz):
    d = dict(zip(EVENT_FIELDS, row))
    d.update(_when(d["t_ms"], tz))
    d["data"] = _json_or_none(d["data"]) or {}
    return d


def events_page(conn, from_ms=None, to_ms=None, cat=None, kind=None, severity=None, subject=None, q=None,
                before_t=None, before_id=None, limit=100):
    """Events newest first, with their Persian titles joined: {events, next, limit}.

    Paging is keyset on (t_ms, id): pass next's before_t and before_id for the page before this
    one. from_ms is inclusive, to_ms exclusive. cat, kind and severity may each name several
    values (a list, or comma-separated text). q is one phrase, found in the kind, its title, the
    cause and its title, the subject, the message and the data, normalised (normalize_search)."""
    where, args = _event_where(from_ms, to_ms, cat, kind, severity, subject, q)
    bt, bi = _opt_int(before_t, "before_t"), _opt_int(before_id, "before_id")
    if bt is not None and bi is not None:
        where.append("(e.t_ms < ? OR (e.t_ms = ? AND e.id < ?))")
        args += [bt, bt, bi]
    elif bt is not None:
        where.append("e.t_ms < ?")
        args.append(bt)
    elif bi is not None:
        raise ValueError("before_id needs before_t: events are paged on (t_ms, id)")
    n = _limit(limit, 100, EVENTS_MAX_LIMIT)
    sql = ("SELECT " + ", ".join(_EVENT_COLS) + _EVENT_FROM + (" WHERE " + " AND ".join(where) if where else "")
           + " ORDER BY e.t_ms DESC, e.id DESC LIMIT ?")
    rows = conn.execute(sql, args + [n + 1]).fetchall()
    tz = _tz(conn)
    events = [_event_dict(r, tz) for r in rows[:n]]
    nxt = {"before_t": events[-1]["t_ms"], "before_id": events[-1]["id"]} if len(rows) > n else None
    return {"events": events, "next": nxt, "limit": n}


def events_summary(conn, day):
    """One Tehran day at a glance: stops by cause, the 10 most frequent refusals, counts by
    category, runs left open, sessions that ended uncleanly, and the gaps in the record.

    'stops' are the rows of v_stop (every severity-stop event except the stop.software
    request, whose safe_state is the stop); the requests are counted apart."""
    _check_day(day)
    tz = _tz(conn)
    lo = day_start_ms(day, tz)
    hi = lo + 86_400_000
    stops = [{"kind": k, "title_fa": t, "cause": c, "cause_fa": cf, "n": n} for k, t, c, cf, n in conn.execute(
        "SELECT s.kind, k.title_fa, s.cause, c.title_fa, COUNT(*) FROM v_stop s LEFT JOIN event_kind k ON k.kind = s.kind "
        "LEFT JOIN cause c ON c.cause = s.cause WHERE s.local_day = ? GROUP BY s.kind, s.cause ORDER BY 5 DESC, 1, 3",
        (day,))]
    refusals = [{"cause": c, "cause_fa": cf, "msg": m, "n": n, "last_t_ms": t} for c, cf, m, n, t in conn.execute(
        "SELECT e.cause, c.title_fa, e.msg, COUNT(*), MAX(e.t_ms) FROM event e LEFT JOIN cause c ON c.cause = e.cause "
        "WHERE e.local_day = ? AND e.kind IN ('refusal', 'request.forbidden') GROUP BY e.cause, e.msg "
        "ORDER BY 4 DESC, 5 DESC LIMIT 10", (day,))]
    categories = dict(conn.execute("SELECT category, COUNT(*) FROM event WHERE local_day = ? GROUP BY category", (day,)))
    open_runs = [{"run_uid": u, "kind": k, "job_name": j, "started_ms": s} for u, k, j, s in conn.execute(
        "SELECT run_uid, kind, job_name, started_ms FROM run WHERE local_day = ? AND end_state IS NULL "
        "ORDER BY started_ms", (day,))]
    unclean = [{"src": s, "boot": b, "started_ms": st, "last_ms": lm, "last_armed": la} for s, b, st, lm, la in conn.execute(
        "SELECT src, boot, started_ms, last_ms, last_armed FROM boot WHERE finished = 1 AND closed = 0 "
        "AND last_ms >= ? AND last_ms < ? ORDER BY last_ms", (lo, hi))]
    gaps = {"journal_gap": 0, "missing_lines": 0, "log_gap": 0, "dropped": 0, "bad_lines": 0, "ended_armed": 0}
    for kind, data_text in conn.execute(
            "SELECT kind, data FROM event WHERE local_day = ? AND kind IN "
            "('journal.gap', 'log.gap', 'journal.bad_line', 'session.ended_armed')", (day,)):
        d = _json_or_none(data_text) or {}
        if kind == "journal.gap":
            gaps["journal_gap"] += 1
            gaps["missing_lines"] += _int(d.get("missing")) or 0
        elif kind == "log.gap":
            gaps["log_gap"] += 1
            gaps["dropped"] += _int(d.get("dropped")) or 0
        elif kind == "journal.bad_line":
            gaps["bad_lines"] += 1
        else:
            gaps["ended_armed"] += 1
    stop_requests = conn.execute("SELECT COUNT(*) FROM event WHERE local_day = ? AND kind = 'stop.software'",
                                 (day,)).fetchone()[0]
    return {"day": day, "jalali": jalali(day), "stops": sum(s["n"] for s in stops), "stops_by_cause": stops,
            "stop_requests": stop_requests, "top_refusals": refusals, "by_category": categories,
            "open_runs": open_runs, "unclean_boots": unclean, "gaps": gaps}


_RUN_COLS = ("run_uid", "kind", "job_name", "job_key", "panel", "started_ms", "finished_ms", "local_day", "end_state",
             "boards", "placements", "active_s", "fid_s", "motion_s", "dwell_s", "max_move_s", "moves", "dist_mm",
             "fiducials", "clean", "profile_key")


def _run_kind(kind):
    if kind in (None, ""):
        return None
    if kind not in RUN_KIND_FA:
        raise ValueError("run kind must be one of %s" % ", ".join(RUN_KIND_FA))
    return kind


def runs(conn, from_ms=None, to_ms=None, kind=None, limit=500):
    """Runs newest first, by the instant they started (or ended, for one never seen starting).
    status is the end state, or 'open' for a run that has no end: still running, or never
    closed because the page or the PC stopped first."""
    where, args = [], []
    lo, hi = _opt_int(from_ms, "from_ms"), _opt_int(to_ms, "to_ms")
    if lo is not None:
        where.append("COALESCE(started_ms, finished_ms) >= ?")
        args.append(lo)
    if hi is not None:
        where.append("COALESCE(started_ms, finished_ms) < ?")
        args.append(hi)
    k = _run_kind(kind)
    if k:
        where.append("kind = ?")
        args.append(k)
    n = _limit(limit, 500, EXPORT_MAX_ROWS + 1)
    rows = conn.execute("SELECT " + ", ".join(_RUN_COLS) + " FROM run" + (" WHERE " + " AND ".join(where) if where else "")
                        + " ORDER BY COALESCE(started_ms, finished_ms) DESC, run_uid LIMIT ?", args + [n]).fetchall()
    tz = _tz(conn)
    out = []
    for r in rows:
        d = dict(zip(_RUN_COLS, r))
        d["status"] = d["end_state"] or "open"
        d.update(_when(d["started_ms"] if d["started_ms"] is not None else d["finished_ms"], tz))
        out.append(d)
    return out


def parse_shifts(value):
    """[{"name": "A", "start": "07:00"}, ...] -> [(name, start minute)] sorted by start time.
    ValueError when the value is not one to six shifts with distinct names and start times."""
    if not isinstance(value, list) or not 1 <= len(value) <= 6:
        raise ValueError("shifts must be a list of 1 to 6 {name, start}")
    out = []
    for s in value:
        if not isinstance(s, dict):
            raise ValueError("a shift must be {name, start}")
        name, start = s.get("name"), s.get("start")
        if not isinstance(name, str) or not name.strip() or len(name) > 20:
            raise ValueError("a shift name must be text of 1..20 characters")
        m = _HHMM_RE.match(start) if isinstance(start, str) else None
        if not m:
            raise ValueError("shift %s: start must be HH:MM, got %r" % (name, start))
        out.append((name.strip(), int(m.group(1)) * 60 + int(m.group(2))))
    if len({n for n, _ in out}) != len(out) or len({m for _, m in out}) != len(out):
        raise ValueError("shift names and start times must be distinct")
    return sorted(out, key=lambda s: s[1])


def shifts(conn):
    """(shifts, source): setting 'shifts' when it is usable, else DEFAULT_SHIFTS. source says
    which, so the report never presents a fallback as the owner's choice."""
    default = parse_shifts([{"name": n, "start": s} for n, s in DEFAULT_SHIFTS])
    value = get_setting(conn, "shifts")
    if value is None:
        return default, "default"
    try:
        return parse_shifts(value), "setting"
    except ValueError as e:
        return default, "default (setting 'shifts' not usable: %s)" % e


def _day_name(day_no):
    return (datetime(1970, 1, 1) + timedelta(days=int(day_no))).strftime("%Y-%m-%d")


def shift_of(t_ms, shift_list, tz_offset_min=TZ_OFFSET_MIN):
    """(production day, shift name) of an instant. A shift belongs to the local day it STARTED:
    with A 07:00, B 15:00 and C 23:00, 02:00 on the 20th is shift C of the 19th. The production
    day therefore starts with the first shift, and 06:59 still belongs to the day before."""
    day_no, minute = divmod(int(t_ms) // 60_000 + int(tz_offset_min), 1440)
    if minute < shift_list[0][1]:
        return _day_name(day_no - 1), shift_list[-1][0]
    name = shift_list[0][0]
    for n, start in shift_list:
        if start <= minute:
            name = n
    return _day_name(day_no), name


def _hhmm(minute):
    return "%02d:%02d" % divmod(int(minute), 60)


def production_report(conn, day_from, day_to, group="day", kind="production"):
    """Runs by production day (group='day') or by shift (group='shift'), day_from..day_to
    inclusive, of one kind: 'production' or 'route_test', never mixed.

    A run counts in the shift, and the production day, it STARTED in (shift_of); one never seen
    starting counts where it ended. Only completed runs are counted in runs, boards, placements,
    work time and the average per board. Cancelled runs and open runs (no end recorded) are
    counted apart in every row and listed apart, with the shift each belongs to."""
    _check_day(day_from, "from")
    _check_day(day_to, "to")
    if day_from > day_to:
        raise ValueError("from %s is after to %s" % (day_from, day_to))
    if group not in ("day", "shift"):
        raise ValueError("group must be day or shift")
    if kind not in RUN_KIND_FA:
        raise ValueError("kind must be one of %s" % ", ".join(RUN_KIND_FA))
    tz = _tz(conn)
    sl, source = shifts(conn)
    first = sl[0][1] * 60_000
    lo = day_start_ms(day_from, tz) + first
    hi = day_start_ms(day_to, tz) + 86_400_000 + first
    starts = dict(sl)
    groups, cancelled, opened = {}, [], []
    for uid, job, st, fi, end, boards, placements, active, clean in conn.execute(
            "SELECT run_uid, job_name, started_ms, finished_ms, end_state, boards, placements, active_s, clean FROM run "
            "WHERE kind = ? AND COALESCE(started_ms, finished_ms) >= ? AND COALESCE(started_ms, finished_ms) < ? "
            "ORDER BY COALESCE(started_ms, finished_ms), run_uid", (kind, lo, hi)):
        t = st if st is not None else fi
        day, shift = shift_of(t, sl, tz)
        key = (day, shift if group == "shift" else None)
        g = groups.setdefault(key, {"runs": 0, "boards": 0, "placements": 0, "active_s": 0.0, "clean_runs": 0,
                                    "cancelled": 0, "open": 0})
        if end == "completed":
            g["runs"] += 1
            g["boards"] += boards or 0
            g["placements"] += placements or 0
            g["active_s"] += active or 0.0
            g["clean_runs"] += 1 if clean == 1 else 0
        else:
            g["cancelled" if end == "cancelled" else "open"] += 1
            (cancelled if end == "cancelled" else opened).append(
                {"run_uid": uid, "job_name": job, "started_ms": st, "finished_ms": fi, "day": day, "jalali": jalali(day),
                 "shift": shift})
    rows = []
    for (day, shift), g in sorted(groups.items(), key=lambda kv: (kv[0][0], starts.get(kv[0][1], -1))):
        start_min = starts[shift] if shift is not None else sl[0][1]
        start_ms = day_start_ms(day, tz) + start_min * 60_000
        g["active_s"] = round(g["active_s"], 3)
        rows.append(dict({"day": day, "jalali": jalali(day), "shift": shift, "start_local": _hhmm(start_min),
                          "start_ms": start_ms, "avg_board_s": round(g["active_s"] / g["boards"], 3) if g["boards"] else None},
                         **g))
    totals = {k: sum(r[k] for r in rows) for k in ("runs", "boards", "placements", "clean_runs", "cancelled", "open")}
    totals["active_s"] = round(sum(r["active_s"] for r in rows), 3)
    totals["avg_board_s"] = round(totals["active_s"] / totals["boards"], 3) if totals["boards"] else None
    return {"group": group, "kind": kind, "kind_fa": RUN_KIND_FA[kind], "from": day_from, "to": day_to,
            "shifts": [{"name": n, "start": _hhmm(m)} for n, m in sl], "shifts_source": source,
            "day_starts_at": _hhmm(sl[0][1]), "rows": rows, "totals": totals, "cancelled_runs": cancelled,
            "open_runs": opened, "note_fa": PRODUCTION_NOTE_FA}


def _item_key(item):
    head, _, num = item.partition(":")
    return head, int(num) if num.isdigit() else -1, item


def _shown(value, div):
    v = round(float(value) / div, 3)
    return int(v) if div == 1 and v.is_integer() else v


def usage(conn):
    """Every usage counter: lifetime total and the part since its last reset, in the unit its
    row is shown in (gantry enabled time in hours), with Persian labels. A reset is a marker
    (maintenance_action), never a zeroing: the lifetime total survives it.

    since_reset counts from the start of the reset's UTC hour (since_reset_from_ms), as v_usage
    does: up to an hour of use before the reset is in it. since_reset_note_fa says so, for
    wherever the figure is shown."""
    order = {m: i for i, m in enumerate(USAGE_METRICS)}
    tz = _tz(conn)
    out = []
    for item, metric, total, since, last_reset in conn.execute(
            "SELECT item, metric, total, since_reset, last_reset_ms FROM v_usage"):
        label, unit, unit_fa, div = USAGE_METRICS.get(metric, (metric, "", "", 1))
        head, _, num = item.partition(":")
        out.append({"item": item, "metric": metric, "item_fa": USAGE_ITEMS_FA.get(head, head) + (" " + num if num else ""),
                    "label_fa": label, "known": metric in USAGE_METRICS, "unit": unit, "unit_fa": unit_fa,
                    "total": _shown(total, div), "since_reset": _shown(since, div), "last_reset_ms": last_reset,
                    "since_reset_from_ms": last_reset - last_reset % 3_600_000 if last_reset is not None else None,
                    "last_reset": _when(last_reset, tz) if last_reset is not None else None})
    out.sort(key=lambda r: (order.get(r["metric"], len(order)), r["metric"], _item_key(r["item"])))
    return {"rows": out, "note_fa": USAGE_NOTE_FA, "since_reset_note_fa": SINCE_RESET_NOTE_FA}


_MEASUREMENT_COLS = ("uid", "event_id", "kind", "t_ms", "local_day", "label", "subject", "outcome", "verdict", "max_um",
                     "mean_um", "noise_um", "um_per_px", "cycle_s", "distance_mm", "profile_key", "data", "imported_from")


def measurements(conn, kind=None, limit=200, from_ms=None, to_ms=None):
    """Measurements newest first: repeat tests, wobble tests and homings, failed and aborted
    ones included."""
    where, args = [], []
    if kind not in (None, ""):
        if kind not in MEASUREMENT_KINDS:
            raise ValueError("measurement kind must be one of %s" % ", ".join(MEASUREMENT_KINDS))
        where.append("kind = ?")
        args.append(kind)
    lo, hi = _opt_int(from_ms, "from_ms"), _opt_int(to_ms, "to_ms")
    if lo is not None:
        where.append("t_ms >= ?")
        args.append(lo)
    if hi is not None:
        where.append("t_ms < ?")
        args.append(hi)
    n = _limit(limit, 200, EXPORT_MAX_ROWS + 1)
    tz = _tz(conn)
    out = []
    for r in conn.execute("SELECT " + ", ".join(_MEASUREMENT_COLS) + " FROM measurement"
                          + (" WHERE " + " AND ".join(where) if where else "") + " ORDER BY t_ms DESC, uid LIMIT ?",
                          args + [n]):
        d = dict(zip(_MEASUREMENT_COLS, r))
        d["data"] = _json_or_none(d["data"])
        d.update(_when(d["t_ms"], tz))
        out.append(d)
    return out


def config_history(conn, file, path=None, prefix=None, limit=500):
    """What changed in one configuration file: {changes, versions}.

    changes are param_change rows newest first, old and new decoded (None where the value was
    absent), for one path or every path that starts with prefix. versions are the distinct
    contents seen, newest first; config_version returns one of them."""
    if not isinstance(file, str) or not file:
        raise ValueError("file is needed")
    where, args = ["file = ?"], [file]
    if path:
        where.append("path = ?")
        args.append(path)
    if prefix:
        where.append("path LIKE ? ESCAPE '\\'")
        args.append(_like(prefix)[1:])
    n = _limit(limit, 500, EXPORT_MAX_ROWS + 1)
    tz = _tz(conn)
    changes = []
    for cid, eid, t, p, old, new in conn.execute(
            "SELECT id, event_id, t_ms, path, old, new FROM param_change WHERE " + " AND ".join(where)
            + " ORDER BY t_ms DESC, id DESC LIMIT ?", args + [n]):
        d = {"id": cid, "event_id": eid, "t_ms": t, "file": file, "path": p, "old": _json_or_none(old),
             "new": _json_or_none(new), "had_old": old is not None, "has_new": new is not None}
        d.update(_when(t, tz))
        changes.append(d)
    versions = [dict({"sha256": s, "first_ms": f, "last_ms": la, "bytes": b, "event_id": e}, **_when(f, tz))
                for s, f, la, b, e in conn.execute(
                    "SELECT sha256, first_ms, last_ms, length(CAST(body AS BLOB)), event_id FROM config_snapshot "
                    "WHERE file = ? ORDER BY first_ms DESC", (file,))]
    return {"file": file, "changes": changes, "versions": versions}


def config_version(conn, file, sha256):
    """One recorded content of a configuration file, for restoring by hand, or None.

    body is the same JSON values, pretty-printed: the sha256 names the file as it was read, and
    the original bytes (spacing, key order) are not kept."""
    row = conn.execute("SELECT body, first_ms, last_ms, event_id FROM config_snapshot WHERE file = ? AND sha256 = ?",
                       (file, sha256)).fetchone()
    if row is None:
        return None
    body = json.dumps(json.loads(row[0]), ensure_ascii=False, indent=2) + "\n"
    return {"file": file, "sha256": sha256, "first_ms": row[1], "last_ms": row[2], "event_id": row[3], "body": body}


def vcal_history(conn, kind=None, limit=200):
    """Every change of vision-cal/active.json, newest first, with the record it pointed to when
    the vision-cal index knows it: the history active.json alone cannot give."""
    where, args = [], []
    if kind:
        where.append("a.kind = ?")
        args.append(kind)
    n = _limit(limit, 200, EXPORT_MAX_ROWS + 1)
    tz = _tz(conn)
    out = []
    for eid, t, k, rid, prev, created, verdict, fsha, datum in conn.execute(
            "SELECT a.event_id, a.t_ms, a.kind, a.record_id, a.previous_id, r.created_utc, r.verdict, r.file_sha256, "
            "r.datum_id FROM vcal_activation a LEFT JOIN vcal_record r ON r.id = a.record_id"
            + (" WHERE " + " AND ".join(where) if where else "") + " ORDER BY a.t_ms DESC, a.event_id DESC LIMIT ?",
            args + [n]):
        d = {"event_id": eid, "t_ms": t, "kind": k, "record_id": rid, "previous_id": prev, "indexed": created is not None
             or verdict is not None or fsha is not None, "created_utc": created, "verdict": verdict,
             "file_sha256": fsha, "datum_id": datum}
        d.update(_when(t, tz))
        out.append(d)
    return out


# ==========================================================================================
# CSV export. UTF-8 with a BOM (Excel shows Persian only with it) and CRLF. The first line is
# the fixed note, unless raw. Numbers are written raw; a text cell that Excel would read as a
# formula gets a leading apostrophe.
# ==========================================================================================

CSV_VIEWS = ("events", "runs", "production", "usage", "measurements", "params")
COL_JALALI, COL_TIME, COL_UTC = "تاریخ شمسی", "ساعت (تهران)", "UTC"
_FORMULA_START = ("=", "+", "-", "@", "\t", "\r")


class TooManyRows(ValueError):
    """An export over EXPORT_MAX_ROWS: refused, so that no file is silently cut short."""


def _excel_cut(s):
    """s, cut to what Excel keeps in one cell, and says so. Excel counts a cell's characters in
    UTF-16 code units, where a character outside the Basic Multilingual Plane (an emoji, some CJK)
    is two, so the count here is in units, and a character is never split. A text within the limit
    is returned as it is."""
    if len(s) <= EXCEL_CELL_CHARS // 2:      # two units at most a character: within the limit already
        return s
    units = 0
    for i, ch in enumerate(s):
        units += 2 if ord(ch) > 0xFFFF else 1
        if units > EXCEL_CELL_CHARS:
            return s[:i] + "…"
    return s


def _text_cell(v):
    """(text, quoted) of a value written as text: a str as it is, anything else as compact JSON.
    The text is cut to what Excel keeps in a cell (_excel_cut), and says so. quoted says the text
    starts with = + - @ TAB or CR, which Excel would read as a formula: the CSV writes it with a
    leading apostrophe, the workbook flags it (quotePrefix). Shared by both outputs, so they cannot
    disagree about which texts are cut or quoted."""
    s = _excel_cut(v if isinstance(v, str) else json.dumps(v, ensure_ascii=False, separators=(",", ":")))
    return s, s.startswith(_FORMULA_START)


def csv_cell(v):
    """One cell as text. Numbers raw ('-1.5', never "'-1.5"); text starting with = + - @ TAB or
    CR gets a leading apostrophe; text is cut to what Excel keeps in a cell, and says so."""
    if v is None:
        return ""
    if isinstance(v, bool):
        return "1" if v else "0"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(v) if math.isfinite(v) else ""
    s, quoted = _text_cell(v)
    return "'" + s if quoted else s


def _three(t_ms, tz):
    w = _when(t_ms, tz)
    return [w["jalali"], w["time_local"], w["utc"]]


def _export_events(conn, f, tz):
    head = [COL_JALALI, COL_TIME, COL_UTC, "شناسه", "رویداد", "نوع", "دسته", "علت", "شرح علت", "شدت", "موضوع",
            "کد خطا", "نام کد خطا", "مسیر", "پیام سرور", "ARM", "درایو گانتری فعال", "مرجع ثبت‌شده", "X (mm)",
            "Y (mm)", "منبع", "جلسه", "شماره", "داده"]
    where, args = _event_where(f.get("from_ms"), f.get("to_ms"), f.get("cat"), f.get("kind"), f.get("severity"),
                               f.get("subject"), f.get("q"))
    rows = conn.execute("SELECT " + ", ".join(_EVENT_COLS) + _EVENT_FROM + (" WHERE " + " AND ".join(where) if where else "")
                        + " ORDER BY e.t_ms, e.id LIMIT ?", args + [EXPORT_MAX_ROWS + 1]).fetchall()
    out = []
    for r in rows:
        d = dict(zip(EVENT_FIELDS, r))
        out.append(_three(d["t_ms"], tz) + [d["id"], d["title_fa"], d["kind"], d["category"], d["cause"], d["cause_fa"],
                                            d["severity"], d["subject"], d["fault_code"], d["fault_name"], d["route"],
                                            d["msg"], d["armed"], d["gantry_enabled"], d["datum_set"], d["x_mm"],
                                            d["y_mm"], d["src"], d["boot"], d["seq"], d["data"]])
    return head, out, []


def _export_runs(conn, f, tz):
    head = [COL_JALALI, COL_TIME, COL_UTC, "پایان (UTC)", "وضعیت", "نوع اجرا", "برنامهٔ برد", "پنل", "برد", "جای قطعه",
            "زمان کار (ثانیه)", "زمان مارک‌خوانی (ثانیه)", "زمان حرکت (ثانیه)", "زمان مکث (ثانیه)",
            "طولانی‌ترین حرکت (ثانیه)", "تعداد حرکت", "مسافت (mm)", "مارک‌ها", "بی‌وقفه", "پروفایل سرعت", "شناسهٔ اجرا"]
    rs = runs(conn, f.get("from_ms"), f.get("to_ms"), f.get("kind"), limit=EXPORT_MAX_ROWS + 1)
    out = []
    for d in reversed(rs):
        t = d["started_ms"] if d["started_ms"] is not None else d["finished_ms"]
        out.append(_three(t, tz) + [utc_iso(d["finished_ms"]) if d["finished_ms"] is not None else None,
                                    RUN_STATUS_FA[d["status"]], RUN_KIND_FA.get(d["kind"], d["kind"]), d["job_name"],
                                    d["panel"], d["boards"], d["placements"], d["active_s"], d["fid_s"], d["motion_s"],
                                    d["dwell_s"], d["max_move_s"], d["moves"], d["dist_mm"], d["fiducials"], d["clean"],
                                    d["profile_key"], d["run_uid"]])
    return head, out, [PRODUCTION_NOTE_FA]


def _export_production(conn, f, tz):
    if not f.get("from") or not f.get("to"):
        raise ValueError("the production export needs from and to (days like 2026-10-19)")
    rep = production_report(conn, f["from"], f["to"], f.get("group") or "day", f.get("kind") or "production")
    head = [COL_JALALI, "تاریخ میلادی", COL_TIME, COL_UTC, "شیفت", "تعداد اجرا", "برد", "جای قطعه", "زمان کار (ثانیه)",
            "میانگین هر برد (ثانیه)", "اجرای بی‌وقفه", "لغوشده", "ناتمام"]
    out = []
    for r in rep["rows"]:
        out.append([r["jalali"], r["day"], local_time(r["start_ms"], tz), utc_iso(r["start_ms"]), r["shift"], r["runs"],
                    r["boards"], r["placements"], r["active_s"], r["avg_board_s"], r["clean_runs"], r["cancelled"],
                    r["open"]])
    t = rep["totals"]
    out.append(["جمع", None, None, None, None, t["runs"], t["boards"], t["placements"], t["active_s"], t["avg_board_s"],
                t["clean_runs"], t["cancelled"], t["open"]])
    note = ("%s روز تولید از ساعت %s (تهران) شروع می‌شود و هر اجرا در شیفت و روزی شمرده می‌شود که در آن شروع شد. "
            "اجراهای لغوشده و ناتمام در جمع اجراها، بردها و زمان کار نیستند."
            % (RUN_KIND_FA[rep["kind"]] + ":", rep["day_starts_at"]))
    return head, out, [PRODUCTION_NOTE_FA, note]


def _export_usage(conn, f, tz):
    head = ["مورد", "شمارنده", "کل عمر", "از ابتدای ساعتِ آخرین صفر کردن", "واحد", COL_JALALI, COL_TIME, COL_UTC]
    out = []
    for r in usage(conn)["rows"]:
        out.append([r["item_fa"], r["label_fa"], r["total"], r["since_reset"], r["unit_fa"]]
                   + (_three(r["last_reset_ms"], tz) if r["last_reset_ms"] is not None else [None, None, None]))
    return head, out, [USAGE_NOTE_FA + " تاریخ و ساعت هر ردیف، زمان آخرین صفر کردن آن است.", SINCE_RESET_NOTE_FA]


def _export_measurements(conn, f, tz):
    head = [COL_JALALI, COL_TIME, COL_UTC, "نوع", "برچسب", "موضوع", "نتیجه", "حکم", "بیشترین خطا (µm)",
            "میانگین خطا (µm)", "نویز (µm)", "µm بر پیکسل", "زمان چرخه (ثانیه)", "مسافت (mm)", "پروفایل سرعت", "شناسه",
            "داده"]
    ms_ = measurements(conn, f.get("kind"), EXPORT_MAX_ROWS + 1, f.get("from_ms"), f.get("to_ms"))
    out = []
    for d in reversed(ms_):
        out.append(_three(d["t_ms"], tz) + [MEASUREMENT_KIND_FA.get(d["kind"], d["kind"]), d["label"], d["subject"],
                                            MEASUREMENT_OUTCOME_FA.get(d["outcome"], d["outcome"]), d["verdict"],
                                            d["max_um"], d["mean_um"], d["noise_um"], d["um_per_px"], d["cycle_s"],
                                            d["distance_mm"], d["profile_key"], d["uid"], d["data"]])
    return head, out, []


def _export_params(conn, f, tz):
    head = [COL_JALALI, COL_TIME, COL_UTC, "فایل", "مسیر", "مقدار قبلی", "مقدار جدید", "شناسهٔ رویداد"]
    where, args = [], []
    if f.get("file"):
        where.append("file = ?")
        args.append(f["file"])
    if f.get("path"):
        where.append("path = ?")
        args.append(f["path"])
    out = []
    for t, file, path, old, new, eid in conn.execute(
            "SELECT t_ms, file, path, old, new, event_id FROM param_change" + (" WHERE " + " AND ".join(where) if where else "")
            + " ORDER BY t_ms, id LIMIT ?", args + [EXPORT_MAX_ROWS + 1]):
        out.append(_three(t, tz) + [file, path, _param_value(old), _param_value(new), eid])
    return head, out, []


def _param_value(text):
    """A param_change old/new (JSON text) as a CSV cell's value: a number as a number, so Excel
    sorts and sums it and a negative offset is never "'-0.05"; a text as its text; true, false
    and null as JSON writes them; an object or a list as compact JSON. NULL (the path was not
    there) is an empty cell."""
    if text is None:
        return None
    try:
        v = json.loads(text)
    except ValueError:
        return text
    if isinstance(v, bool) or v is None:
        return json.dumps(v)
    return v


_EXPORTS = {"events": _export_events, "runs": _export_runs, "production": _export_production, "usage": _export_usage,
            "measurements": _export_measurements, "params": _export_params}


def _export_rows(conn, view, filters=None):
    """(head, rows, notes) of one view: what the CSV and the workbook both write. A view over
    EXPORT_MAX_ROWS is refused here, for both, so neither can be cut short."""
    if view not in _EXPORTS:
        raise ValueError("view must be one of %s" % ", ".join(CSV_VIEWS))
    head, rows, notes = _EXPORTS[view](conn, dict(filters or {}), _tz(conn))
    if len(rows) > EXPORT_MAX_ROWS:
        raise TooManyRows("more than %d rows: choose a shorter range" % EXPORT_MAX_ROWS)
    return head, rows, notes


def export_csv(conn, view, filters=None, raw=False):
    """One view as CSV bytes, oldest row first: UTF-8 with a BOM, CRLF.

    The first line is NOTE_FA (the not-a-safety-function note) and, for production, runs and
    usage, the next lines are that view's own notes; raw=True leaves those lines out, for a
    program to read. Every row carries «تاریخ شمسی», «ساعت (تهران)» and «UTC». filters are
    the view's query: events take events_page's; runs from_ms, to_ms, kind; production from,
    to, group, kind; measurements kind, from_ms, to_ms; params file, path. More than
    EXPORT_MAX_ROWS rows raises TooManyRows: a shorter range is asked for, never a cut file."""
    head, rows, notes = _export_rows(conn, view, filters)
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\r\n")
    if not raw:
        for note in [NOTE_FA] + notes:
            w.writerow([csv_cell(note)])
    w.writerow([csv_cell(h) for h in head])
    for r in rows:
        w.writerow([csv_cell(v) for v in r])
    return b"\xef\xbb\xbf" + buf.getvalue().encode("utf-8")


# ==========================================================================================
# Excel (.xlsx) export: the same rows as the CSV, in one sheet, stdlib only. The workbook is a
# zip of XML parts written here, so the machine PC needs neither openpyxl nor Office.
# Row 1 is NOTE_FA, as the CSV's first line is; the view's own notes follow, one row each; then
# the column headers, bold and frozen with the rows above them; then the rows. The sheet is
# right to left, like the Persian in it. Every text cell is _text_cell's text and rule: a text
# starting with = + - @ TAB or CR is stored as text and flagged quotePrefix, which is what Excel
# writes when someone types an apostrophe. No cell is a formula: no part has an <f> element.
# read_export is the part that needs the database; xlsx_of writes the workbook from its rows, so
# the service can write a large workbook after its read has let go of the database.
# Excel is not run here; the tests read the parts back, and the cross-check with openpyxl and
# LibreOffice is recorded in docs/JOURNAL.md.
# This is a record, not a safety path, and row 1 says so (NOTE_FA). The standing residuals are
# restated for anyone who reads this block as one: a single-channel E-stop that needs a person;
# no external device monitoring (EDM); no guard interlock; no travel limit enforced by a controller
# or a drive; racking of Y1 against Y2 undetected; the vendor boards acknowledge nothing; the
# effect of 106r on a Z lift is unproven.
# ==========================================================================================

XLSX_MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
XLSX_VIEW_FA = {"events": "رویدادها", "runs": "اجراها", "production": "تولید", "usage": "نگهداری",
                "measurements": "اندازه‌گیری‌ها", "params": "تنظیمات"}
XLSX_SHEET_DEFAULT = "گزارش"
XLSX_EXACT_INT = 999_999_999_999_999   # Excel holds 15 significant digits: a longer integer is text
XLSX_MAX_ROWS = 1_048_576              # Excel's own sheet limits
XLSX_MAX_COLS = 16_384
XLSX_MAX_WIDTH = 60                    # in characters: a long text column stops widening here
_XML_ILLEGAL = re.compile("[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff￾￿]")   # not even escaped in XML 1.0
_SHEET_NAME_BAD = re.compile(r"[:\\/?*\[\]]")
_XLSX_TIME = (1980, 1, 1, 0, 0, 0)     # the time every part is given: the same rows give the same bytes
_XML_DECL = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
_MAIN_NS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
_R_NS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
_PKG_NS = "http://schemas.openxmlformats.org/package/2006/relationships"
_CT_NS = "http://schemas.openxmlformats.org/package/2006/content-types"
_CONTENT_TYPES = (_XML_DECL + '<Types xmlns="%s">'
                  '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                  '<Default Extension="xml" ContentType="application/xml"/>'
                  '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.'
                  'spreadsheetml.sheet.main+xml"/>'
                  '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-'
                  'officedocument.spreadsheetml.worksheet+xml"/>'
                  '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.'
                  'spreadsheetml.styles+xml"/>'
                  '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-'
                  'officedocument.spreadsheetml.sharedStrings+xml"/>'
                  '</Types>') % _CT_NS
_ROOT_RELS = (_XML_DECL + '<Relationships xmlns="%s">'
              '<Relationship Id="rId1" Type="%s/officeDocument" Target="xl/workbook.xml"/>'
              '</Relationships>') % (_PKG_NS, _R_NS)
_WORKBOOK_RELS = (_XML_DECL + '<Relationships xmlns="%s">'
                  '<Relationship Id="rId1" Type="%s/worksheet" Target="worksheets/sheet1.xml"/>'
                  '<Relationship Id="rId2" Type="%s/styles" Target="styles.xml"/>'
                  '<Relationship Id="rId3" Type="%s/sharedStrings" Target="sharedStrings.xml"/>'
                  '</Relationships>') % (_PKG_NS, _R_NS, _R_NS, _R_NS)
_WORKBOOK = (_XML_DECL + '<workbook xmlns="{ns}" xmlns:r="{rns}"><bookViews><workbookView activeTab="0"/></bookViews>'
             '<sheets><sheet name="{name}" sheetId="1" r:id="rId1"/></sheets></workbook>')
# cellXfs index, which a cell's s attribute names: 0 plain, 1 bold (the headers), 2 quotePrefix
# (a text that starts with a formula character), 3 both.
_STYLES = (_XML_DECL + '<styleSheet xmlns="%s">'
           '<fonts count="2">'
           '<font><sz val="11"/><name val="Arial"/><family val="2"/><charset val="178"/></font>'
           '<font><b/><sz val="11"/><name val="Arial"/><family val="2"/><charset val="178"/></font>'
           '</fonts>'
           '<fills count="2"><fill><patternFill patternType="none"/></fill>'
           '<fill><patternFill patternType="gray125"/></fill></fills>'
           '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
           '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
           '<cellXfs count="4">'
           '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
           '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
           '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" quotePrefix="1"/>'
           '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1" quotePrefix="1"/>'
           '</cellXfs>'
           '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
           '</styleSheet>') % _MAIN_NS
_SHEET = (_XML_DECL + '<worksheet xmlns="{ns}" xmlns:r="{rns}">'
          '<dimension ref="{dim}"/>'
          '<sheetViews><sheetView tabSelected="1" rightToLeft="1" workbookViewId="0">'
          '<pane ySplit="{split}" topLeftCell="A{top}" activePane="bottomLeft" state="frozen"/>'
          '<selection pane="bottomLeft" activeCell="A{top}" sqref="A{top}"/></sheetView></sheetViews>'
          '<sheetFormatPr defaultRowHeight="15"/>'
          '<cols>{cols}</cols><sheetData>{rows}</sheetData>'
          '<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>'
          '</worksheet>')


def _xlsx_cell(v):
    """What a value is in the sheet: None for no cell (a None, an empty text, a float that is not
    finite); ('n', text) for a number, written as export_csv writes it; or ('s', text, quoted)
    for a text, with _text_cell's text and rule, and XML's illegal characters replaced by U+FFFD.
    An integer Excel cannot hold exactly is text, so that it is never rounded; it is unquoted, as
    csv_cell writes it, whatever its sign, so the two outputs agree on it."""
    if v is None:
        return None
    if isinstance(v, bool):
        return ("n", "1" if v else "0")
    if isinstance(v, int):
        if abs(v) <= XLSX_EXACT_INT:
            return ("n", str(v))
        return ("s", str(v), False)
    if isinstance(v, float):
        return ("n", repr(v)) if math.isfinite(v) else None
    s, quoted = _text_cell(v)
    s = _XML_ILLEGAL.sub("�", s)
    return ("s", s, quoted) if s else None


def _col_letters(c):
    """0-based column index as a sheet column name: 0 is A, 25 is Z, 26 is AA."""
    s = ""
    c += 1
    while c:
        c, rem = divmod(c - 1, 26)
        s = chr(65 + rem) + s
    return s


def _sheet_name(name):
    """A sheet name Excel accepts: at most 31 characters, none of : \\ / ? * [ ], not starting or
    ending with an apostrophe. Anything else is replaced, and an empty name is the default."""
    s = _SHEET_NAME_BAD.sub("-", _XML_ILLEGAL.sub("-", str(name)))[:31].strip("'")
    return s or XLSX_SHEET_DEFAULT


def _xml_text(s):
    """Text for an element: & < > escaped, and a CR kept as a character reference (an XML parser
    would read a bare CR as a line end)."""
    return _xml_escape(s, {"\r": "&#13;"})


def write_xlsx(rows, columns, title_fa, notes=(), sheet_name=XLSX_SHEET_DEFAULT):
    """A workbook of one sheet, as bytes. Row 1 is title_fa, then one row for each of notes, then
    the column headers in bold, then one row for each of rows. Every value is written as
    _xlsx_cell says. The sheet is right to left, its header row and everything above it frozen,
    and each column as wide as its widest text, up to XLSX_MAX_WIDTH. A sheet Excel cannot hold
    is a ValueError, never a file Excel would have to mend."""
    lines = [title_fa] + list(notes)
    columns = list(columns)
    body = [list(r) for r in rows]
    ncols = max([1, len(columns)] + [len(r) for r in body])
    header_row = len(lines) + 1
    last_row = header_row + len(body)
    if last_row > XLSX_MAX_ROWS or ncols > XLSX_MAX_COLS:
        raise ValueError("a sheet holds at most %d rows and %d columns" % (XLSX_MAX_ROWS, XLSX_MAX_COLS))
    strings, index, refs = [], {}, [0]
    widths = [0] * ncols

    def row_xml(r, values, bold, widen):
        parts = []
        for c, v in enumerate(values):
            cell = _xlsx_cell(v)
            if cell is None:
                continue
            ref = "%s%d" % (_col_letters(c), r)
            if cell[0] == "n":
                text = cell[1]
                parts.append('<c r="%s"><v>%s</v></c>' % (ref, text))
            else:
                _, text, quoted = cell
                style = (1 if bold else 0) + (2 if quoted else 0)
                refs[0] += 1
                i = index.get(text)
                if i is None:
                    i = index[text] = len(strings)
                    strings.append(text)
                parts.append('<c r="%s" t="s"%s><v>%d</v></c>' % (ref, (' s="%d"' % style) if style else "", i))
            if widen and len(text) > widths[c]:
                widths[c] = len(text)
        return '<row r="%d">%s</row>' % (r, "".join(parts))

    sheet_rows = [row_xml(i, [line], False, False) for i, line in enumerate(lines, 1)]
    sheet_rows.append(row_xml(header_row, columns, True, True))
    sheet_rows.extend(row_xml(header_row + k, r, False, True) for k, r in enumerate(body, 1))
    cols = "".join('<col min="%d" max="%d" width="%.2f" customWidth="1"/>'
                   % (c, c, min(max(widths[c - 1] + 2, 8.43), XLSX_MAX_WIDTH)) for c in range(1, ncols + 1))
    name = _sheet_name(sheet_name)
    sheet = _SHEET.format(ns=_MAIN_NS, rns=_R_NS, dim="A1:%s%d" % (_col_letters(ncols - 1), last_row),
                          split=header_row, top=header_row + 1, cols=cols, rows="".join(sheet_rows))
    sst = (_XML_DECL + '<sst xmlns="%s" count="%d" uniqueCount="%d">' % (_MAIN_NS, refs[0], len(strings))
           + "".join('<si><t xml:space="preserve">%s</t></si>' % _xml_text(s) for s in strings) + "</sst>")
    parts = [
        ("[Content_Types].xml", _CONTENT_TYPES),
        ("_rels/.rels", _ROOT_RELS),
        ("xl/workbook.xml", _WORKBOOK.format(ns=_MAIN_NS, rns=_R_NS, name=_xml_escape(name, {'"': "&quot;"}))),
        ("xl/_rels/workbook.xml.rels", _WORKBOOK_RELS),
        ("xl/worksheets/sheet1.xml", sheet),
        ("xl/styles.xml", _STYLES),
        ("xl/sharedStrings.xml", sst),
    ]
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for part, text in parts:
            info = zipfile.ZipInfo(part, _XLSX_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            z.writestr(info, text.encode("utf-8"))
    return buf.getvalue()


def read_export(conn, view, filters=None):
    """The rows of one view as export_csv writes them: (head, rows, notes), with the same filters
    and the same TooManyRows limit. Only this reads the database, so a caller can hold the
    read-only connection for it alone and write the workbook afterwards with xlsx_of."""
    return _export_rows(conn, view, filters)


def xlsx_of(view, head, rows, notes):
    """The workbook of one view, as bytes, from read_export's result: NOTE_FA in row 1, then the
    view's own notes, one row each, then the headers in bold and the rows, in the view's sheet."""
    return write_xlsx(rows, head, NOTE_FA, notes=notes, sheet_name=XLSX_VIEW_FA[view])


def export_xlsx(conn, view, filters=None):
    """One view as an .xlsx workbook, as bytes: read_export's rows, written by xlsx_of. raw does
    not apply: a workbook keeps its notes."""
    return xlsx_of(view, *read_export(conn, view, filters))


# ==========================================================================================
# Backups, retention, corruption recovery (journal plan section 9)
# ==========================================================================================

# The configuration files archived beside every database backup, relative to the code folder.
# Evidence images (up to 2 GiB) are deliberately excluded: they are not configuration.
# Production-cycle plan step 15: the feeders and the cycle data (docs/CYCLE-DATA.md) are configuration, and their .bak copies
# are kept beside them, as nozzle-calibration.json's is.
CONFIG_FILES = ("machine-state.json", "nozzle-calibration.json", "nozzle-calibration.json.bak", "job.json",
                "job.json.bak", "production-log.jsonl", "production-counters.json", "vision-cal/active.json",
                "feeders.json", "feeders.json.bak", "cycle.json", "cycle.json.bak")
CONFIG_RECORDS_DIR = "vision-cal/records"     # every file in it

_DAILY_RE = re.compile(r"^smt-(\d{8})-(\d{6})\.db$")
_PREMIGRATION_RE = re.compile(r"^smt-premigration-v\d+-to-v\d+-(\d{8})-(\d{6})\.db$")
_CONFIG_RE = re.compile(r"^config-(\d{8})\.zip$")


class DataLock:
    """journal.lock: one writer of smt.db at a time. The journal service holds it for its whole
    life and the command line for one --rebuild or --backup-now; a second holder is refused
    (acquire() is False) instead of waiting. The OS releases it when its process dies, so a
    killed holder never leaves it stuck for long. On Windows (LockFile) that release comes when
    the OS gets to it, not at once, so a holder started right after a kill may find it still
    held: acquire(wait_s) tries again for that long. Not a safety function: it guards a file."""

    def __init__(self, data_root):
        self.path = os.path.join(data_root, LOCK_FILE)
        self._f = None

    def acquire(self, wait_s=0.0):
        """True once the lock is held. wait_s > 0 tries again every 0.1 s for that long; the
        command line passes 0 and says at once that the lock is held."""
        deadline = time.monotonic() + max(0.0, float(wait_s))
        while not self._try():
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.1)
        return True

    def _try(self):
        os.makedirs(os.path.dirname(os.path.abspath(self.path)), exist_ok=True)
        f = open(self.path, "a+b")
        try:
            if os.name == "nt":
                import msvcrt
                f.seek(0)
                msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            f.close()
            return False
        self._f = f
        return True

    def release(self):
        f, self._f = self._f, None
        if f is None:
            return
        try:
            if os.name == "nt":
                import msvcrt
                f.seek(0)
                msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
        except OSError:
            pass
        finally:
            f.close()


def _code_root():
    return os.path.dirname(os.path.abspath(__file__))


def _client():
    """journal_client, from beside this file: python -I (the tests, the command line) leaves
    this folder off sys.path."""
    mod = sys.modules.get("journal_client")
    if mod is not None:
        return mod
    try:
        import journal_client
        return journal_client
    except ImportError:
        spec = importlib.util.spec_from_file_location("journal_client", os.path.join(_code_root(), "journal_client.py"))
        mod = importlib.util.module_from_spec(spec)
        sys.modules["journal_client"] = mod
        spec.loader.exec_module(mod)
        return mod


def _emit(spool, data_root, events):
    """Write the journal's own events [(kind, msg, data)] through its spool: the writer given,
    else one of its own, closed at once (a file of its own, finished by its spool.close).

    Returns "" or the error. A backup or a recovery never fails because its record could not
    be written; the caller reports the error instead."""
    if not events:
        return ""
    try:
        if spool is not None:
            for kind, msg, data in events:
                spool.emit(kind, msg=msg, data=data)
            return ""
        w = _client().SpoolWriter(os.path.join(data_root, SPOOL_DIR), "journal")
        try:
            for kind, msg, data in events:
                w.emit(kind, msg=msg, data=data)
        finally:
            w.close()
        return ""
    except Exception as e:
        return "%s: %s" % (type(e).__name__, e)


def _stamp_ms(ymd, hms="000000"):
    return int(datetime.strptime(ymd + hms, "%Y%m%d%H%M%S").replace(tzinfo=timezone.utc).timestamp()) * 1000


def list_backups(directory):
    """Database backups in a folder, newest first: {name, path, kind ('daily' or
    'premigration'), t_ms, sha256 (from the sidecar, or None)}. File names carry UTC."""
    out = []
    try:
        names = os.listdir(directory)
    except OSError:
        return out
    for n in names:
        m = _DAILY_RE.match(n)
        kind = "daily"
        if not m:
            m, kind = _PREMIGRATION_RE.match(n), "premigration"
        if not m:
            continue
        p = os.path.join(directory, n)
        out.append({"name": n, "path": p, "kind": kind, "t_ms": _stamp_ms(m.group(1), m.group(2)),
                    "sha256": _read_sidecar(p)})
    out.sort(key=lambda b: (b["t_ms"], b["kind"] == "daily", b["name"]), reverse=True)
    return out


def _keep(stamped, daily, monthly):
    """stamped: [(name, 'YYYYMMDD', sort key)]. The newest of each of the `daily` most recent
    days that have one, and of each of the `monthly` most recent months (None: every month)."""
    by_day, by_month = {}, {}
    for name, ymd, key in stamped:
        if ymd not in by_day or key > by_day[ymd][0]:
            by_day[ymd] = (key, name)
        if ymd[:6] not in by_month or key > by_month[ymd[:6]][0]:
            by_month[ymd[:6]] = (key, name)
    keep = {by_day[d][1] for d in sorted(by_day, reverse=True)[:daily]}
    months = sorted(by_month, reverse=True)
    keep |= {by_month[m][1] for m in (months if monthly is None else months[:monthly])}
    return keep


def prune_backups(directory, keep=(), now_s=None, errors=None):
    """Retention in one folder: database backups smt-YYYYMMDD-HHMMSS.db beyond the newest of
    the 14 most recent days and of the 12 most recent months, and configuration archives
    config-YYYYMMDD.zip beyond the 30 most recent days and the newest of every month, go with
    their .sha256. Counted in days that HAVE a backup, so a machine left off for a month keeps
    its last 14 all the same.

    Never touched: names in keep (the backup just taken), pre-migration backups, any other
    file. An unfinished .part of those names or of their sidecars, and the rollback journal
    SQLite keeps beside a .part copy (.part-journal), is removed once it is STALE_PART_S old (a
    crash or a stop in the middle of a backup left it). Returns the names removed.

    A file that cannot be removed (on Windows: one another process holds open) is passed over
    and the rest are still pruned. Its error goes to errors when a list is given, else the
    first such error is raised once every other file was tried."""
    try:
        names = os.listdir(directory)
    except OSError:
        return []
    now_s = time.time() if now_s is None else now_s
    dbs = [(n, m.group(1), m.group(1) + m.group(2)) for n in names for m in [_DAILY_RE.match(n)] if m]
    zips = [(n, m.group(1), m.group(1)) for n in names for m in [_CONFIG_RE.match(n)] if m]
    keep = set(keep) | _keep(dbs, BACKUP_KEEP_DAILY, BACKUP_KEEP_MONTHLY) | _keep(zips, CONFIG_KEEP_DAILY, None)
    removed, failed = [], []
    for n, _, _ in dbs + zips:
        if n in keep:
            continue
        try:
            for p in (os.path.join(directory, n), os.path.join(directory, n + ".sha256")):
                if os.path.exists(p):
                    os.remove(p)
        except OSError as e:
            failed.append(e)
            continue
        removed.append(n)
    for n in names:
        base = n[:-5] if n.endswith(".part") else n[:-13] if n.endswith(".part-journal") else None
        if base is not None and base.endswith(".sha256"):
            base = base[:-7]
        if base is not None and (_DAILY_RE.match(base) or _CONFIG_RE.match(base)):
            p = os.path.join(directory, n)
            try:
                if now_s - os.path.getmtime(p) >= STALE_PART_S:
                    os.remove(p)
                    removed.append(n)
            except OSError:
                pass
    if errors is not None:
        errors.extend("%s: %s" % (type(e).__name__, e) for e in failed)
    elif failed:
        raise failed[0]
    return sorted(removed)


def _read_settled(path, tries=5):
    """(bytes, parses, error) for one file. bytes is None when it is absent or unreadable, and
    error then says why it was unreadable. A .json file that does not parse is read again a few
    times: the server rewrites machine-state.json in place, and a read can land mid-write. A
    read that is refused (on Windows a sharing or lock violation while another process writes,
    or an antivirus scan) is tried again the same way. parses is None for a file that is not
    .json."""
    data, error = None, None
    for i in range(tries):
        try:
            with open(path, "rb") as f:
                data = f.read()
        except FileNotFoundError:
            return None, None, None
        except OSError as e:
            data, error = None, "%s: %s" % (type(e).__name__, e)
            time.sleep(0.05 * (i + 1))
            continue
        if not path.endswith(".json"):
            return data, None, None
        try:
            json.loads(data.decode("utf-8-sig"))
            return data, True, None
        except ValueError:
            time.sleep(0.05 * (i + 1))
    if data is None:
        return None, None, error
    return data, False, None


def _config_zip(code_root, directory, t_ms):
    """config-YYYYMMDD.zip of CONFIG_FILES and vision-cal/records, with a MANIFEST of each
    member's sha256 (sha256sum -c reads it), checked after writing, fsynced, with a sidecar."""
    name = "config-%s.zip" % _utc_stamp(t_ms)[:8]
    dest = os.path.join(directory, name)
    part = dest + ".part"
    rels = list(CONFIG_FILES)
    rdir = os.path.join(code_root, *CONFIG_RECORDS_DIR.split("/"))
    try:
        rels += sorted(CONFIG_RECORDS_DIR + "/" + n for n in os.listdir(rdir) if os.path.isfile(os.path.join(rdir, n)))
    except OSError:
        pass
    members, absent, torn, unreadable = [], [], [], []
    for rel in rels:
        p = os.path.join(code_root, *rel.split("/"))
        data, parses, error = _read_settled(p)
        if error is not None:
            unreadable.append((rel, error))     # listed in the MANIFEST; the rest are still kept
            continue
        if data is None:
            absent.append(rel)
            continue
        if parses is False:
            torn.append(rel)
        try:
            mtime = time.gmtime(os.path.getmtime(p))
        except OSError:
            mtime = time.gmtime(t_ms / 1000.0)
        members.append((rel, data, tuple(mtime[:6]) if mtime.tm_year >= 1980 else (1980, 1, 1, 0, 0, 0)))
    manifest = ["# SMT configuration archive, %s. sha256 of each file as it was read; check with sha256sum -c MANIFEST."
                % utc_iso(t_ms)]
    manifest += ["%s  %s" % (hashlib.sha256(data).hexdigest(), rel) for rel, data, _ in members]
    manifest += ["# absent: %s" % rel for rel in absent]
    manifest += ["# not valid JSON when read (kept as read): %s" % rel for rel in torn]
    manifest += ["# unreadable, not archived (%s): %s" % (error, rel) for rel, error in unreadable]
    os.makedirs(directory, exist_ok=True)
    try:
        with zipfile.ZipFile(part, "w", zipfile.ZIP_DEFLATED) as z:
            for rel, data, dt in members:
                zi = zipfile.ZipInfo(rel, date_time=dt)
                zi.compress_type = zipfile.ZIP_DEFLATED
                z.writestr(zi, data)
            z.writestr("MANIFEST", ("\n".join(manifest) + "\n").encode("utf-8"))
        with zipfile.ZipFile(part) as z:
            bad = z.testzip()
            if bad is not None:
                raise ValueError("member %s of the archive does not read back" % bad)
            for rel, data, _ in members:
                if hashlib.sha256(z.read(rel)).hexdigest() != hashlib.sha256(data).hexdigest():
                    raise ValueError("member %s of the archive does not match its MANIFEST line" % rel)
        sha = _sha256_file(part, fsync=True)
        _install(part, dest, sha)
    except BaseException:
        _remove_quietly(part)
        raise
    return {"name": name, "path": dest, "sha256": sha, "files": [rel for rel, _, _ in members], "absent": absent,
            "not_json": torn, "unreadable": [rel for rel, _ in unreadable]}


def _copy_verified(src, directory, expect_sha):
    """Copy src (and its .sha256) into directory as a .part, read the copy back, and keep it
    only when its sha256 is expect_sha."""
    name = os.path.basename(src)
    dest = os.path.join(directory, name)
    part = dest + ".part"
    try:
        shutil.copyfile(src, part)
        got = _sha256_file(part, fsync=True)
        if got != expect_sha:
            raise ValueError("the copy of %s reads back as %s, not %s" % (name, got, expect_sha))
        _install(part, dest, expect_sha)
    except BaseException:
        _remove_quietly(part)
        raise
    return name


def _free_bytes(path):
    p = os.path.abspath(path)
    while not os.path.exists(p) and os.path.dirname(p) != p:
        p = os.path.dirname(p)
    try:
        return shutil.disk_usage(p).free
    except OSError:
        return None


def _drive(path):
    d = os.path.splitdrive(os.path.abspath(path))[0]
    return d or os.path.abspath(path)


def backup_now(conn_factory=None, data_root=None, code_root=None, mirror_dir=None, spool=None, t_ms=None,
               min_free_bytes=MIN_FREE_BYTES):
    """One backup, journal plan section 9 steps 1 to 8. Returns a report; never raises for a
    failed stage, which is recorded instead.

      0. Below min_free_bytes free on the data drive, nothing is written (disk_critical).
      1-5. smt.db is copied from a read-only connection (conn_factory(), default
         read_only_connection) to backup/smt-YYYYMMDD-HHMMSS.db.part; the copy must pass
         quick_check and carry application_id 'SMTJ' and the source's user_version; it is
         fsynced, renamed, and only then given its .sha256 (verified_backup, _install).
      6. config-YYYYMMDD.zip of the configuration files, with its MANIFEST, even when step 1-5
         failed: those files are worth keeping on their own. A file that stays unreadable
         (a sharing violation) is named in the MANIFEST and is a 'config' failure, and the
         others are still archived.
      7. Both are copied to mirror_dir when one is named, each read back and checked against
         its sha256. A named folder that is not there is a failure (mirror_missing); it is
         never created, because a missing USB stick is not a place to make one. No folder named
         is a warning (mirror_unset): the backups then live on one disk.
         Retention (prune_backups) runs in backup/ and, once the copies are there, in the
         mirror; a file it cannot remove is a 'retention' failure, never a missing mirror.
      8. backup.done when the database copy was verified, and backup.failed {stage, error} for
         each stage that failed, through the journal's spool (spool, or a writer of its own).

    File names carry the UTC time of t_ms (default now), so a test can inject a clock."""
    code_root = code_root or _code_root()
    data_root = data_root or _client().data_root(code_root)
    t = now_ms() if t_ms is None else int(t_ms)
    db_path = os.path.join(data_root, DB_FILE)
    bdir = os.path.join(data_root, BACKUP_DIR)
    report = {"ok": False, "t_ms": t, "file": None, "path": None, "sha256": None, "bytes": None, "user_version": None,
              "config_zip": None, "mirror": None, "pruned": [], "failures": [], "warnings": [], "free_bytes": None,
              "spool_error": ""}

    def fail(stage, error):
        report["failures"].append({"stage": stage, "error": error})

    free = _free_bytes(data_root)
    report["free_bytes"] = free
    if free is not None and free < min_free_bytes:
        fail("disk_space", "%d MB free on %s, below the %d MB a backup needs"
             % (free // 1048576, _drive(data_root), min_free_bytes // 1048576))
        report["warnings"].append(warning("disk_critical", d=_drive(data_root)))
    else:
        made = []
        if not os.path.isfile(db_path):
            fail("db", "there is no database at %s" % db_path)
        else:
            try:
                conn = (conn_factory or (lambda: read_only_connection(db_path)))()
            except sqlite3.Error as e:
                fail("open", "%s: %s" % (type(e).__name__, e))
            else:
                try:
                    uv = conn.execute("PRAGMA user_version").fetchone()[0]
                    if uv < 1:
                        raise BackupFailed("db", "the database has no schema yet (user_version 0)")
                    b = verified_backup(conn, os.path.join(bdir, "smt-%s.db" % _utc_stamp(t)), expect_user_version=uv)
                    report.update(ok=True, file=os.path.basename(b["path"]), path=b["path"], sha256=b["sha256"],
                                  bytes=b["bytes"], user_version=uv)
                    made.append((b["path"], b["sha256"]))
                except BackupFailed as e:
                    fail(e.stage, e.error)
                except sqlite3.Error as e:
                    fail("open", "%s: %s" % (type(e).__name__, e))
                finally:
                    conn.close()
        try:
            z = _config_zip(code_root, bdir, t)
            report["config_zip"] = {k: z[k] for k in ("name", "sha256", "files", "absent", "not_json", "unreadable")}
            made.append((z["path"], z["sha256"]))
            if z["unreadable"]:
                # The archive is kept, but it is missing a file: backup.failed says which.
                fail("config", "unreadable, not archived: %s" % ", ".join(z["unreadable"]))
        except (OSError, ValueError, zipfile.BadZipFile) as e:
            fail("config", "%s: %s" % (type(e).__name__, e))
        keep = [os.path.basename(p) for p, _ in made]
        if mirror_dir:
            m = {"dir": mirror_dir, "ok": False, "files": [], "error": ""}
            report["mirror"] = m
            if not os.path.isdir(mirror_dir):
                m["error"] = "the folder is not there"
                fail("mirror", "%s: %s" % (mirror_dir, m["error"]))
                report["warnings"].append(warning("mirror_missing", مسیر=mirror_dir))
            else:
                try:
                    for p, sha in made:
                        m["files"].append(_copy_verified(p, mirror_dir, sha))
                    m["ok"] = True
                except (OSError, ValueError) as e:
                    m["error"] = "%s: %s" % (type(e).__name__, e)
                    fail("mirror", m["error"])
                    report["warnings"].append(warning("mirror_missing", مسیر=mirror_dir))
                if m["ok"]:
                    # Retention in the mirror is its own stage: a file it cannot remove says
                    # nothing about whether the copies reached the mirror.
                    errs = []
                    report["pruned"] += [os.path.join("mirror", n) for n in prune_backups(mirror_dir, keep, errors=errs)]
                    for e in errs:
                        fail("retention", "mirror %s: %s" % (mirror_dir, e))
        else:
            report["warnings"].append(warning("mirror_unset"))
        errs = []
        report["pruned"] = prune_backups(bdir, keep, errors=errs) + report["pruned"]
        for e in errs:
            fail("retention", e)
    events = []
    if report["ok"]:
        events.append(("backup.done", "verified backup %s" % report["file"],
                       {"file": report["file"], "sha256": report["sha256"], "bytes": report["bytes"],
                        "user_version": report["user_version"],
                        "config_zip": report["config_zip"]["name"] if report["config_zip"] else None,
                        "config_files": len(report["config_zip"]["files"]) if report["config_zip"] else 0,
                        "mirror": {k: report["mirror"][k] for k in ("dir", "ok", "error")} if report["mirror"] else None,
                        "pruned": len(report["pruned"]), "free_mb": free // 1048576 if free is not None else None}))
    for f in report["failures"]:
        events.append(("backup.failed", "backup stage %s failed: %s" % (f["stage"], f["error"]),
                       {"stage": f["stage"], "error": f["error"], "file": report["file"]}))
    report["spool_error"] = _emit(spool, data_root, events)
    return report


def check_db(path):
    """PRAGMA quick_check on a database file, read-only: (True, 'ok'), (False, why) for a
    damaged file or one that is not a database, (None, why) when it could not be checked (no
    file, locked): not a verdict either way."""
    if not os.path.isfile(path):
        return None, "there is no file at %s" % path
    try:
        _header(path)
        c = _open_read_only(path)
        try:
            rows = [r[0] for r in c.execute("PRAGMA quick_check").fetchall()]
        finally:
            c.close()
    except sqlite3.OperationalError as e:
        if "malformed" in str(e) or "not a database" in str(e):
            return False, str(e)
        return None, str(e)
    except sqlite3.DatabaseError as e:
        return False, str(e)
    return rows == ["ok"], "; ".join(rows[:5])


def _restore(b, db_path):
    """Copy backup b over db_path when it still is what its sidecar says, and a database this
    software may write. None when restored, else why not."""
    if not b["sha256"]:
        return "it has no readable .sha256 sidecar"
    part = db_path + ".part"
    try:
        h = hashlib.sha256()
        with open(b["path"], "rb") as src, open(part, "wb") as dst:
            for block in iter(lambda: src.read(1 << 20), b""):
                h.update(block)
                dst.write(block)
            dst.flush()
            os.fsync(dst.fileno())
        if h.hexdigest() != b["sha256"]:
            raise ValueError("its sha256 is %s, not %s as its sidecar says" % (h.hexdigest(), b["sha256"]))
        c = _open_read_only(part)
        try:
            qc = [r[0] for r in c.execute("PRAGMA quick_check").fetchall()]
            app = c.execute("PRAGMA application_id").fetchone()[0]
            uv = c.execute("PRAGMA user_version").fetchone()[0]
        finally:
            c.close()
        if qc != ["ok"]:
            raise ValueError("quick_check: %s" % "; ".join(qc[:5]))
        if app != APPLICATION_ID:
            raise ValueError("application_id %d is not 'SMTJ'" % app)
        if not 1 <= uv <= SCHEMA_VERSION:
            raise ValueError("user_version %d: made by %s" % (uv, "a newer version" if uv > SCHEMA_VERSION else "nothing"))
        for ext in ("-wal", "-shm"):
            _remove_quietly(part + ext)          # the read-only check may have left them
        os.replace(part, db_path)
        _fsync_dir(os.path.dirname(os.path.abspath(db_path)))
    except (OSError, ValueError, sqlite3.Error) as e:
        for ext in ("", "-wal", "-shm"):
            _remove_quietly(part + ext)
        return "%s: %s" % (type(e).__name__, e) if not isinstance(e, ValueError) else str(e)
    return None


def recover(data_root, code_root=None, spool=None, faults_path=None, t_ms=None, use_backups=True, reason="corrupt",
            read_max=READ_MAX_BYTES):
    """Replace smt.db (journal plan section 9, Corruption), and say so. Returns a report.

    The caller has stopped ingesting and closed every connection to smt.db: journal_service
    does, and the command line holds journal.lock.

      1. smt.db and its -wal, -shm and -journal are renamed to smt.db.corrupt-<utc> (with the
         same endings), or smt.db.before-rebuild-<utc> for a rebuild asked for by hand, and
         kept. The side files go first, so a stale WAL can never be applied to the new file.
      2. The newest backup (daily or pre-migration) whose sha256 still matches its sidecar and
         that passes quick_check is copied in; one made by a newer version is passed over. With
         use_backups=False or no usable backup, a new database is made instead.
      3. The spools and production-log.jsonl are replayed from the restored backup's own
         cursors, which is exact; or from the start, for a new database.
      4. db.recovered goes into the journal's spool (spool, or a writer of its own). It reaches
         the database at the next ingest pass, so the rows replayed here are exactly the ones
         the spools hold.
    """
    code_root = code_root or _code_root()
    t = now_ms() if t_ms is None else int(t_ms)
    db = os.path.join(data_root, DB_FILE)
    label = "corrupt" if reason == "corrupt" else "before-rebuild"
    report = {"reason": reason, "kept": [], "backup": None, "rejected": [], "rebuilt": False, "events": 0,
              "derived": 0, "bad_lines": 0, "passes": 0, "warning": None, "spool_error": ""}
    stamp, n = _utc_stamp(t), 1
    while any(os.path.exists(db + ".%s-%s" % (label, stamp) + ext) for ext in ("", "-wal", "-shm", "-journal")):
        n += 1
        stamp = "%s-%d" % (_utc_stamp(t), n)
    for ext in ("-journal", "-wal", "-shm", ""):
        if os.path.exists(db + ext):
            dest = db + ".%s-%s" % (label, stamp) + ext
            os.rename(db + ext, dest)
            report["kept"].append(os.path.basename(dest))
    report["kept"].reverse()
    if use_backups:
        for b in list_backups(os.path.join(data_root, BACKUP_DIR)):
            why = _restore(b, db)
            if why is None:
                report["backup"] = {"name": b["name"], "sha256": b["sha256"], "t_ms": b["t_ms"]}
                break
            report["rejected"].append({"name": b["name"], "why": why})
    report["rebuilt"] = report["backup"] is None
    conn, info = open_db(db, faults_path, t_ms=t)
    if conn is None or info["state"] != "ok":
        if conn is not None:
            conn.close()
        raise sqlite3.DatabaseError("the new smt.db did not open for writing: %s" % info)
    try:
        while report["passes"] < REPLAY_MAX_PASSES:
            st = ingest_once(conn, data_root, code_root, t_ms=t, read_max=read_max)
            report["passes"] += 1
            for k in ("events", "derived", "bad_lines"):
                report[k] += st.get(k, 0)
            if not st.get("progress"):
                break
    finally:
        conn.close()
    kept = report["kept"][0] if report["kept"] else ""
    if reason == "corrupt":
        if report["backup"]:
            bt = report["backup"]["t_ms"]
            report["warning"] = warning("db_recovered", تاریخ="%s %s" % (jalali(local_day(bt)), local_time(bt)), نام=kept)
        else:
            report["warning"] = warning("db_rebuilt", نام=kept)
    if report["backup"]:
        msg = "smt.db was replaced by backup %s and the spools were replayed from its cursors" % report["backup"]["name"]
    else:
        msg = "smt.db was rebuilt from every spool file and production-log.jsonl"
    report["spool_error"] = _emit(spool, data_root, [("db.recovered", msg, {
        "reason": reason, "backup": report["backup"]["name"] if report["backup"] else None,
        "backup_sha256": report["backup"]["sha256"] if report["backup"] else None,
        "backup_t_ms": report["backup"]["t_ms"] if report["backup"] else None, "kept": report["kept"],
        "rejected": report["rejected"], "events_replayed": report["events"], "bad_lines": report["bad_lines"]})])
    return report


# ==========================================================================================
# Command line: --check-spool FILE (producers' tests), --dump-kinds (the page's test),
# --rebuild and --backup-now (by hand, with SMT Studio closed)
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


def _mirror_setting(db_path):
    """backup_mirror_dir from the journal's settings, read-only; None when unset or unreadable."""
    if not os.path.isfile(db_path):
        return None
    try:
        c = read_only_connection(db_path)
        try:
            value = get_setting(c, "backup_mirror_dir")
        finally:
            c.close()
    except sqlite3.Error:
        return None
    return value if isinstance(value, str) and value.strip() else None


def main(argv=None):
    p = argparse.ArgumentParser(description="SMT journal store. A record, not a safety function.")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--check-spool", metavar="FILE", help="validate one spool file; exit 0 when every line is good")
    g.add_argument("--dump-kinds", action="store_true", help="print the kinds, causes and warnings as JSON")
    g.add_argument("--rebuild", action="store_true",
                   help="rebuild smt.db from every spool file and production-log.jsonl; the old file is kept as "
                        "smt.db.before-rebuild-<utc>. Close SMT Studio first")
    g.add_argument("--backup-now", action="store_true",
                   help="take a verified backup of smt.db and the configuration files now. Close SMT Studio first; "
                        "while it runs, use the page's backup button")
    p.add_argument("--data-root", metavar="DIR", help="default: SMT_DATA_ROOT, else <code folder>/data")
    p.add_argument("--code-root", metavar="DIR", help="default: the folder this file is in")
    p.add_argument("--mirror", metavar="DIR", help="--backup-now: second folder (default: setting backup_mirror_dir)")
    a = p.parse_args(argv)
    if a.dump_kinds:
        _print_json(dump_kinds())
        return 0
    if a.check_spool:
        report = check_spool(a.check_spool)
        _print_json(report)
        return 0 if report["ok"] else 1
    code_root = os.path.abspath(a.code_root) if a.code_root else _code_root()
    data_root = os.path.abspath(a.data_root) if a.data_root else _client().data_root(code_root)
    lock = DataLock(data_root)
    if not lock.acquire():
        # Exit 3, the journal's "another instance holds the lock", and nothing written.
        _print_json({"ok": False, "error": "%s is held: the journal service (SMT Studio) or another command is "
                                           "using this data folder. Close SMT Studio first." % lock.path})
        return 3
    try:
        if a.rebuild:
            report = recover(data_root, code_root, use_backups=False, reason="rebuild")
            _print_json(report)
            return 0
        mirror = a.mirror if a.mirror is not None else _mirror_setting(os.path.join(data_root, DB_FILE))
        report = backup_now(None, data_root, code_root, mirror)
        _print_json(report)
        return 0 if report["ok"] and not report["failures"] else 1
    finally:
        lock.release()


if __name__ == "__main__":
    sys.exit(main())
