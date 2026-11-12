"""
The SMT journal service: the one process that writes smt.db while SMT Studio runs.

Standard library only (C:\\Python314 on the machine PC, python -I in the tests). It reads the
spool files, the server's production-log.jsonl, six configuration files and the vision-cal
records into the journal's SQLite database through journal_store.py, and answers the page on
127.0.0.1:8083. It never talks to the machine, the ZMC or the vendor boards. Nothing in it can
block or slow the PowerShell server, a separate process that only appends its own spool files,
which this service only reads. The one exception, on Windows, is a configuration file read at the
moment the server saves it (under "What is NOT claimed" below). It must never import vision_core
(cv2, numpy).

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
as what it is and is never relabelled. The previous_session_armed warning is a hint from the
record, not a measurement of drive state: nothing here sets WDOG=0 or disables a drive.

Processes and threads (journal plan sections 3, 7 and 9)
--------------------------------------------------------
  start      journal.lock in the data folder (journal_store.DataLock), or exit 3 having
             written nothing; a spool writer of its own (src 'journal') whose first line is
             journal.start {software sha256s, python, sqlite_version, data_root}.
  ingest     one thread owns the write connection: journal_store.ingest_once every 250 ms; the
             config watcher every 2 s; the vision-cal index every 10 s. A database found damaged
             (quick_check at start, SQLITE_CORRUPT or NOTADB at any time, a failed weekly
             integrity_check) goes to journal_store.recover(), which keeps the damaged file.
  maintenance every 60 s: free disk space, the daily verified backup, the weekly
             integrity_check (only after 5 min with nothing ingested) and a daily PRAGMA
             optimize.
  http       a ThreadingHTTPServer bound to 127.0.0.1 only, allow_reuse_address False. GETs read
             through a read-only connection per request; POSTs never write the database: they
             are checked, appended to the journal's spool with fsync, and answered. A port that
             cannot be bound is logged and tried again every second while ingesting goes on.
  end        SIGTERM, Ctrl+C or Ctrl+Break: a backup or a recovery that is running is waited for
             (at most 60 s), then the journal's spool is closed and read into the database.

Nothing is gated on the journal: every failure is a Persian warning in /api/health saying why
and what clears it, and no command anywhere is refused because the journal cannot write.

WARNING What is NOT claimed here:
  * A row is what a producer wrote, read back. A stop row says that software asked for a stop;
    it does not prove that anything stopped.
  * The config watcher sees a file every 2 s. A value that changed and changed back between two
    looks is never seen, and machine-state.json is compared on its configuration sections only.
  * The vision-cal index trusts a record's file name as its id: checking the id means hashing
    with vision_core, which imports cv2 and numpy.
  * Backups survive bugs and a corrupt database. Until the owner names a second folder
    (backup_mirror_dir) they live on the same disk, and health says so.
  * On Windows the config watcher, and the daily configuration archive, read
    nozzle-calibration.json with Python's open(), which does not share DELETE. A save by the
    server (File.Replace in Write-CalibFile) that lands while one of those reads is open meets
    "being used by another process". H2 (2026-11-11): Write-CalibFile now tries the swap four
    times, 50 ms apart, so a read open for less than about 150 ms no longer fails a save; a read
    held open longer still does, and the save is then refused with its Persian reason and the
    old file stays as it was. The reads here are of one small file at a time, the retry is the
    server's, and Python's open() still does not share DELETE.
  * The daily archive also carries jobs/ and data-history/ (journal_store.CONFIG_TREES), read
    file by file and not watched: a named job or a history copy that changes between two daily
    archives is in the next archive as it then is, and is never a config.file_changed row.
    Past CONFIG_TREE_MAX_BYTES the files that come last in the _tree_class order (every other
    version, then the jobs, then the versions of the three taught files) are left out and the
    archive's MANIFEST says so.
"""

import argparse
import hashlib
import importlib.util
import json
import math
import os
import re
import signal
import socket
import socketserver
import sqlite3
import sys
import threading
import time
import traceback
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

_HERE = os.path.dirname(os.path.abspath(__file__))


def _load(name):
    """journal_client or journal_store from beside this file: python -I (the tests) and some
    launchers leave this folder off sys.path."""
    mod = sys.modules.get(name)
    if mod is not None:
        return mod
    spec = importlib.util.spec_from_file_location(name, os.path.join(_HERE, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    try:
        spec.loader.exec_module(mod)
    except BaseException:
        del sys.modules[name]
        raise
    return mod


jc = _load("journal_client")
js = _load("journal_store")

HOST = "127.0.0.1"
DEFAULT_PORT = 8083
LOCK_WAIT_S = 5.0                    # Windows frees a killed holder's lock late (docs/JOURNAL.md)

H_MS = 3_600_000
MIB = 1024 * 1024
INGEST_PERIOD_S = 0.25
INGEST_BURST_S = 1.0                 # one tick reads on while there is more, for at most this long
CONFIG_PERIOD_S = 2.0
VCAL_PERIOD_S = 10.0
MAINT_PERIOD_S = 60.0
OPEN_RETRY_S = 5.0                   # a database that would not open (locked) is tried again
BACKUP_DUE_MS = 20 * H_MS            # a backup is taken when the newest verified one is older
BACKUP_RETRY_MS = 1 * H_MS           # a scheduled backup that failed is not tried again sooner
BACKUP_STALE_MS = 48 * H_MS          # backup_stale: «بیش از ۲ روز»
INTEGRITY_EVERY_MS = 7 * 24 * H_MS
INTEGRITY_QUIET_MS = 5 * 60_000      # ...and only after this long with nothing ingested
OPTIMIZE_EVERY_MS = 24 * H_MS
BACKUP_FUTURE_SLACK_MS = 5 * 60_000  # a backup named later than the clock by more is not "fresh"
RECOVERY_SHOWN_MS = 24 * H_MS        # db_recovered / db_rebuilt stay in health this long
RECOVERY_MIN_GAP_S = 600             # damaged again this soon after a recovery: stop, do not loop
RECOVERY_RETRY_S = (5.0, 30.0, 120.0)  # a recovery that failed (a rename refused) is tried again
BAD_LINES_WINDOW_MS = 24 * H_MS      # bad_lines warns about lines quarantined this recently
GATE_WAIT_S = 30.0                   # recovery waits this long for open reads, then tries again
STOP_WAIT_S = 60.0                   # a clean end waits this long for a running backup or recovery
BIND_RETRY_S = 1.0                   # a port that cannot be bound is tried again this often...
BIND_LOG_S = 60.0                    # ...and the failure is logged again this often
MIRROR_CHECK_S = 30.0                # the mirror folder is looked for this often, never in health
MAX_BODY = 64 * 1024
DRAIN_BODY_MAX = 1 * MIB             # a refused body up to this size is read and dropped
UID_MAX = 128                        # a page uid is a spool line's boot: at most 128 characters
NOTE_MAX_CHARS = 4000
MAX_CHANGES = 2000                   # more changed paths than this are counted, not listed
POST_DEPTH_MAX = 100                 # a POST's data nested deeper is refused (SQLite's JSON stops at 1000)
POST_INT_MAX = 2 ** 63 - 1           # a POST's whole number beyond SQLite's INTEGER is refused
Q_MAX_CHARS = 200                    # an events search phrase longer than this is refused

DISK_LOW_MB = 2048
DISK_CRITICAL_MB = js.MIN_FREE_BYTES // MIB
ENV_DISK_LOW = "SMT_JOURNAL_DISK_LOW_MB"
ENV_DISK_CRITICAL = "SMT_JOURNAL_DISK_CRITICAL_MB"

# The console's pages, the same list as camera_service's V2_ALLOWED_ORIGINS. Never '*'.
ALLOWED_ORIGINS = ("http://localhost:8080", "http://localhost:8085",
                   "http://127.0.0.1:8080", "http://127.0.0.1:8085")

# The configuration files the watcher looks at, relative to the code folder, and for
# machine-state.json its configuration sections only: current_position, status and
# switch_home_available change every second and are not configuration.
WATCHED = (
    ("machine-state.json", ("calibration", "gantry", "homing", "head", "motion")),
    ("nozzle-calibration.json", None),
    # Production-cycle plan step 15: the feeders and the cycle data are watched as whole files (config.file_changed).
    ("feeders.json", None),
    ("cycle.json", None),
    ("job.json", None),
    ("vision-cal/active.json", None),
)
VCAL_RECORDS = ("vision-cal", "records")
_VCAL_ID_RE = re.compile(r"^[a-z0-9_]+-[0-9a-f]{16}\Z")     # camera_service's _RECORD_ID
_CAM_KEY_RE = re.compile(r"^b?cam_")

PAGE_EVENT_KINDS = ("run.start", "run.end", "run.paused")
SETTING_KEYS = ("shifts", "backup_mirror_dir")
DB_READABLE = ("ok", "read_only")
# SQLite's messages for SQLITE_CORRUPT and SQLITE_NOTADB, for an error that carries no code
CORRUPT_WORDS = ("database disk image is malformed", "malformed database schema", "file is not a database")
EVENT_LIST_PARAMS = ("cat", "kind", "severity")    # the events filters that may be given more than once
# A POST without an Origin is a local program, which sends no Sec-Fetch-Site either. A browser
# that left Origin out still says where the request came from; only these are not another site.
FETCH_SITES_OK = ("same-origin", "none")

# ==========================================================================================
# Persian texts. Every refusal and every warning says why and what clears it; none of them
# disables anything on the machine.
# ==========================================================================================

REFUSAL_FA = {
    "origin_refused": ("این درخواست از صفحه‌ای جز SMT Studio آمده بود و در سوابق نوشته نشد. رفع: سوابق را از "
                       "صفحهٔ SMT Studio روی همین رایانه باز کنید."),
    "host_refused": ("این درخواست با نشانی‌ای جز localhost یا 127.0.0.1 آمده بود و پاسخ داده نشد. رفع: سوابق را از "
                     "صفحهٔ SMT Studio روی همین رایانه باز کنید."),
    "body_too_large": "درخواست بزرگ‌تر از ۶۴ کیلوبایت بود و در سوابق نوشته نشد. رفع: یادداشت یا داده را کوتاه‌تر کنید.",
    "length_required": "اندازهٔ درخواست معلوم نبود و در سوابق نوشته نشد. رفع: صفحه را دوباره بارگذاری کنید.",
    "bad_json": ("متن درخواست JSON معتبر نبود و در سوابق نوشته نشد. رفع: صفحه را دوباره بارگذاری کنید؛ اگر ماند، "
                 "این پیغام را به سازندهٔ نرم‌افزار بفرستید."),
    "bad_request": ("درخواست ناقص یا نامعتبر بود و در سوابق نوشته نشد؛ جزئیات به انگلیسی در error آمده است. رفع: این "
                    "پیغام را به سازندهٔ نرم‌افزار بفرستید."),
    "uid_conflict": ("این شناسه (uid) پیش‌تر با محتوای دیگری در سوابق ثبت شده است؛ این درخواست نوشته نشد و سابقهٔ "
                     "ثبت‌شده همان می‌ماند. رفع: صفحه را دوباره بارگذاری کنید؛ اگر ماند، این پیغام را به سازندهٔ "
                     "نرم‌افزار بفرستید."),
    "not_found": "چنین نشانی یا سابقه‌ای در سرویس سوابق نیست. رفع: صفحه را دوباره بارگذاری کنید.",
    "method_not_allowed": "این نشانی این نوع درخواست را نمی‌پذیرد. رفع: صفحه را دوباره بارگذاری کنید.",
    "spool_error": ("سرویس سوابق نتوانست این رویداد را روی دیسک (data\\spool) بنویسد و آن را نپذیرفت. دستگاه کار "
                    "می‌کند و صفحه رویداد را نگه می‌دارد و دوباره می‌فرستد. رفع: روی درایو جا باز کنید یا قفل "
                    "آنتی‌ویروس روی پوشهٔ data را بردارید."),
    "db_unavailable": ("بانک سوابق الان خوانده نمی‌شود (در حال باز شدن یا بازسازی است، یا این نسخه آن را نمی‌شناسد)؛ "
                       "رویدادها روی دیسک (data\\spool) نگه داشته می‌شوند. رفع: چند ثانیه بعد دوباره امتحان کنید؛ اگر "
                       "ماند، هشدارهای «💾 پشتیبان و سلامت سوابق» را ببینید."),
    "too_many_rows": ("خروجی بیش از ۱۰۰٬۰۰۰ ردیف می‌شد و ساخته نشد، چون فایل هیچ‌وقت نیمه‌کاره بریده نمی‌شود. رفع: "
                      "بازهٔ کوتاه‌تری انتخاب کنید."),
    "backup_busy": "پشتیبان‌گیری یا بازسازی دیگری در جریان است. رفع: چند ثانیه بعد دوباره «💾 پشتیبان‌گیری الان» را بزنید.",
    "backup_failed": ("پشتیبان سالم گرفته نشد؛ مرحله‌ها و علت‌ها در failures آمده است. رفع: فضای درایو را بررسی کنید "
                      "و دوباره «💾 پشتیبان‌گیری الان» را بزنید."),
    "internal_error": ("خطای داخلی در سرویس سوابق؛ دستگاه کار می‌کند و رویدادها روی دیسک نگه داشته می‌شوند. رفع: این "
                       "پیغام را به سازندهٔ نرم‌افزار بفرستید."),
}

# Warnings of the service itself, beyond journal_store.WARNINGS; the same rule: why, and what
# clears it.
SERVICE_WARNINGS = {
    "ingest_failed": ("سرویس سوابق نمی‌تواند رویدادها را وارد بانک کند ({علت})؛ رویدادها روی دیسک (data\\spool) نگه "
                      "داشته می‌شوند و بعد از رفع مشکل وارد بانک می‌شوند. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس "
                      "روی پوشهٔ data را بردارید؛ اگر ماند، SMT Studio را ببندید و دوباره باز کنید."),
    "journal_spool_error": ("سرویس سوابق نمی‌تواند در فایل صف خودش در data\\spool بنویسد ({علت}). یادداشت‌ها، "
                            "اندازه‌گیری‌ها و رویدادهای صفحه تا رفع مشکل در صف خود صفحه می‌مانند و دوباره فرستاده "
                            "می‌شوند. رفع: روی درایو جا باز کنید یا قفل آنتی‌ویروس روی پوشهٔ data را بردارید."),
    "db_open_failed": ("بانک سوابق (data\\smt.db) باز نشد ({علت})؛ رویدادها روی دیسک (data\\spool) نگه داشته می‌شوند و "
                       "سرویس هر چند ثانیه دوباره تلاش می‌کند. رفع: اگر برنامهٔ دیگری آن فایل را باز کرده، ببندید؛ اگر "
                       "ماند، SMT Studio را ببندید و دوباره باز کنید."),
    "recovery_failed": ("بانک سوابق آسیب دیده بود و بازسازی آن انجام نشد ({علت}). رویدادها روی دیسک (data\\spool) نگه "
                        "داشته می‌شوند و چیزی پاک نشده است. رفع: SMT Studio را ببندید و دوباره باز کنید؛ اگر ماند، پوشهٔ "
                        "data را برای بررسی بفرستید."),
}

NONE_FA = "هیچ"
UNKNOWN_FA = "نامعلوم"
DISK_FA_DEFAULT = "کمتر از ۲ گیگابایت"   # the threshold in the plan's disk_low and disk_critical texts
_FA_DIGITS = str.maketrans("0123456789.", "۰۱۲۳۴۵۶۷۸۹٫")


def _size_fa(n_bytes):
    """A threshold in Persian: '۵۰۰ مگابایت', '۱٫۵ گیگابایت'."""
    mb = n_bytes / MIB
    value, unit = (mb / 1024, "گیگابایت") if mb >= 1024 else (mb, "مگابایت")
    text = ("%.1f" % value).rstrip("0").rstrip(".")
    return "%s %s" % (text.translate(_FA_DIGITS), unit)


class _Keep(dict):
    def __missing__(self, key):
        return "{" + key + "}"


def warning(code, **values):
    """{code, fa}: journal_store's text for its codes, this module's for its own."""
    if code in js.WARNINGS:
        return js.warning(code, **values)
    return {"code": code, "fa": SERVICE_WARNINGS[code].format_map(_Keep(values))}


def refusal_fa(reason):
    return REFUSAL_FA.get(reason, REFUSAL_FA["internal_error"])


# ==========================================================================================
# Small helpers
# ==========================================================================================

def _log(msg):
    """One line on stderr, which the launcher sends to logs\\; pythonw has none."""
    try:
        err = sys.stderr
        if err is not None:
            err.write("%s journal_service: %s\n" % (jc.utc_iso(jc.now_ms()), msg))
            err.flush()
    except Exception:
        pass


def _say(obj):
    """One JSON line on stdout, ASCII so any console code page prints it; pythonw has none."""
    try:
        out = sys.stdout
        if out is not None:
            out.write(json.dumps(obj, ensure_ascii=True) + "\n")
            out.flush()
    except Exception:
        pass


def _err(e):
    return "%s: %s" % (type(e).__name__, e)


def _not_json(name):
    raise ValueError("%s is not JSON" % name)


def _is_corrupt(e):
    """SQLITE_CORRUPT or SQLITE_NOTADB: a damaged file, for recover(). A locked or full disk is
    not one, and neither is SQLITE_ERROR 'malformed JSON'. The text is looked at only for an
    error that carries no code (Python before 3.11, or one journal_store raised itself), and then
    only for SQLite's own words for those two codes, never a bare 'malformed'."""
    if not isinstance(e, sqlite3.DatabaseError):
        return False
    code = getattr(e, "sqlite_errorcode", None)
    if isinstance(code, int):
        return (code & 0xFF) in (11, 26)
    text = str(e).lower()
    return any(words in text for words in CORRUPT_WORDS)


def _env_mb(name, default_mb):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return float(default_mb)
    try:
        v = float(raw)
    except ValueError:
        return float(default_mb)
    return v if math.isfinite(v) and v >= 0 else float(default_mb)


def software_ids():
    """The sha256 of each journal module beside this file, for journal.start."""
    out = {}
    for name in ("journal_service.py", "journal_store.py", "journal_client.py"):
        try:
            with open(os.path.join(_HERE, name), "rb") as f:
                out[name] = hashlib.sha256(f.read()).hexdigest()
        except OSError:
            out[name] = None
    return out


def _file_bytes(path):
    try:
        return os.path.getsize(path)
    except OSError:
        return None


def _when_fa(t_ms):
    return "%s %s" % (js.jalali(js.local_day(t_ms)), js.local_time(t_ms))


# ------------------------------------------------------------------------------------------
# Configuration snapshots: canonical form, diff, values lost
# ------------------------------------------------------------------------------------------

def _normal(v):
    """A JSON value in the form its sha256 is taken of: integral floats as integers, so a file
    rewritten with 750 where it had 750.0 is not a change."""
    if isinstance(v, float) and v.is_integer() and abs(v) < 2 ** 53:
        return int(v)
    if isinstance(v, dict):
        return {str(k): _normal(x) for k, x in v.items()}
    if isinstance(v, list):
        return [_normal(x) for x in v]
    return v


def canonical_json(v):
    return json.dumps(v, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def canonical_sha256(v):
    return hashlib.sha256(canonical_json(v).encode("utf-8")).hexdigest()


def config_body(doc, sections=None):
    """What is recorded of one configuration file: all of it, or, for machine-state.json, its
    configuration sections. ValueError for a machine-state.json that is not an object."""
    if sections is None:
        return _normal(doc)
    if not isinstance(doc, dict):
        raise ValueError("not a JSON object")
    return _normal({k: doc[k] for k in sections if k in doc})


def _join(prefix, key):
    return "%s.%s" % (prefix, key) if prefix else str(key)


def _leaves(v, prefix=""):
    """(path, value) of every leaf; an empty object or list is a leaf."""
    if isinstance(v, dict) and v:
        for k in sorted(v):
            for leaf in _leaves(v[k], _join(prefix, k)):
                yield leaf
    elif isinstance(v, list) and v:
        for i, x in enumerate(v):
            for leaf in _leaves(x, _join(prefix, i)):
                yield leaf
    else:
        yield prefix, v


def diff_config(old, new, prefix=""):
    """[{path, old, new}] between two recorded bodies, path dot-joined ('nozzles.3.offset_x_mm').
    A path that is not there has no 'old' (it appeared) or no 'new' (it went). Lists of equal
    length are compared item by item; a list that changed length is one change."""
    if isinstance(old, dict) and isinstance(new, dict):
        out = []
        for k in sorted(set(old) | set(new)):
            p = _join(prefix, k)
            if k not in new:
                out += [{"path": lp, "old": lv} for lp, lv in _leaves(old[k], p)]
            elif k not in old:
                out += [{"path": lp, "new": lv} for lp, lv in _leaves(new[k], p)]
            else:
                out += diff_config(old[k], new[k], p)
        return out
    if isinstance(old, list) and isinstance(new, list) and len(old) == len(new):
        out = []
        for i, (a, b) in enumerate(zip(old, new)):
            out += diff_config(a, b, _join(prefix, i))
        return out
    if canonical_json(old) == canonical_json(new):
        return []
    return [{"path": prefix, "old": old, "new": new}]


def _get(d, *path):
    for k in path:
        if not isinstance(d, dict) or k not in d:
            return None
        d = d[k]
    return d


def _is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _is_none_method(v):
    return v is None or (isinstance(v, str) and v.strip().lower() == "none")


def lost_values(old, new):
    """machine-state.json values that went from known to unknown between two bodies: the Y2
    direction no longer verified, a homing method back to none, a camera calibration value
    (cam_*, bcam_*) from a number to null. The server restores defaults when it reads a torn
    file, and these are what that loses."""
    out = []
    v0, v1 = _get(old, "gantry", "y2_direction_verified"), _get(new, "gantry", "y2_direction_verified")
    if v0 is True and v1 is not True:
        out.append({"path": "gantry.y2_direction_verified", "old": v0, "new": v1})
    m0, m1 = _get(old, "homing", "method"), _get(new, "homing", "method")
    if not _is_none_method(m0) and _is_none_method(m1):
        out.append({"path": "homing.method", "old": m0, "new": m1})
    for section in sorted(k for k, v in (old or {}).items() if isinstance(v, dict)):
        for key in sorted(old[section]):
            if _CAM_KEY_RE.match(key) and _is_number(old[section][key]) and _get(new, section, key) is None:
                out.append({"path": _join(section, key), "old": old[section][key], "new": None})
    return out


def _line_bytes(data):
    return len(json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")) + 1024


# ------------------------------------------------------------------------------------------
# The data folder
# ------------------------------------------------------------------------------------------

_NETWORK_FS = frozenset({"nfs", "nfs4", "cifs", "smb3", "smbfs", "fuse.sshfs", "afs", "ncpfs"})


def data_root_risk(path):
    """Why a data folder is a risky place for SQLite's WAL ('unc', 'onedrive', 'network',
    'removable'), or None. SQLite needs a plain local disk."""
    p = os.path.abspath(path)
    norm = p.replace("\\", "/")
    if norm.startswith("//"):
        return "unc"
    low = norm.lower()
    for var in ("OneDrive", "OneDriveCommercial", "OneDriveConsumer"):
        base = os.environ.get(var, "").replace("\\", "/").rstrip("/").lower()
        if base and (low == base or low.startswith(base + "/")):
            return "onedrive"
    if any("onedrive" in part for part in low.split("/")):
        return "onedrive"
    if os.name == "nt":
        try:
            import ctypes
            kind = ctypes.windll.kernel32.GetDriveTypeW(ctypes.c_wchar_p(os.path.splitdrive(p)[0] + "\\"))
        except Exception:
            kind = 0
        return {2: "removable", 4: "network"}.get(kind)
    best, fstype = "", ""
    try:
        with open("/proc/mounts", encoding="utf-8", errors="replace") as f:
            for row in f:
                parts = row.split()
                if len(parts) < 3:
                    continue
                mnt = parts[1].replace("\\040", " ")
                if (norm == mnt or norm.startswith(mnt.rstrip("/") + "/")) and len(mnt) >= len(best):
                    best, fstype = mnt, parts[2]
    except OSError:
        return None
    return "network" if fstype in _NETWORK_FS else None


# ------------------------------------------------------------------------------------------
# Read from the record
# ------------------------------------------------------------------------------------------

def previous_session_armed(conn):
    """True when a server session (src ps) ended armed (session.ended_armed), at least one
    session started after it, and none of those has logged an arm, a safe state or a STOP yet.
    Only those clear it, never a restart: its Persian text promises that it goes at the first
    ARM or DISARM, and a session that did neither changed nothing about the drives. Sessions are
    ordered by their first record's time. A hint from the record, not a measurement of drive
    state."""
    ended = conn.execute(
        "SELECT b.rowid, b.started_ms FROM boot b WHERE b.src = 'ps' AND EXISTS (SELECT 1 FROM event e WHERE "
        "e.src = 'derived' AND e.boot = 'ended_armed:ps:' || b.boot AND e.kind = 'session.ended_armed') "
        "ORDER BY b.started_ms DESC, b.rowid DESC LIMIT 1").fetchone()
    if ended is None:
        return False
    rid, started = ended
    later = [r[0] for r in conn.execute(
        "SELECT boot FROM boot WHERE src = 'ps' AND (started_ms > ? OR (started_ms = ? AND rowid > ?))",
        (started, started, rid))]
    if not later:
        return False
    for boot in later:
        if conn.execute("SELECT 1 FROM event WHERE src = 'ps' AND boot = ? AND kind IN ('arm', 'safe_state', "
                        "'stop.software') LIMIT 1", (boot,)).fetchone():
            return False
    return True


class DbUnavailable(Exception):
    """The database cannot be read now (opening, recovering, refused): HTTP 503."""


class Refusal(Exception):
    """An answer {ok: false, reason, fa} with this HTTP status."""

    def __init__(self, status, reason, **detail):
        super().__init__(reason)
        self.status = status
        self.reason = reason
        self.detail = detail


class Download:
    """A GET answered with a file rather than JSON."""

    def __init__(self, body, content_type, filename):
        self.body, self.content_type, self.filename = body, content_type, filename


class ReadGate:
    """Counts the read-only connections in use, so that recovery can wait for them to close
    before it renames smt.db (Windows cannot rename a file another handle holds open)."""

    def __init__(self):
        self._cv = threading.Condition()
        self._readers = 0
        self._closed = True            # until the database has been opened

    def enter(self):
        with self._cv:
            if self._closed:
                return False
            self._readers += 1
            return True

    def leave(self):
        with self._cv:
            self._readers -= 1
            self._cv.notify_all()

    def close(self, timeout, stop=None):
        """Turn new readers away and wait for those in. False when some are still in after
        timeout, or when stop is set meanwhile; new readers stay turned away either way."""
        with self._cv:
            self._closed = True
            end = time.monotonic() + max(0.0, timeout)
            while self._readers:
                left = end - time.monotonic()
                if left <= 0 or (stop is not None and stop.is_set()):
                    return False
                self._cv.wait(min(left, 0.25))
            return True

    def readers(self):
        with self._cv:
            return self._readers

    def open(self):
        with self._cv:
            self._closed = False


# ==========================================================================================
# The service
# ==========================================================================================

class Service:
    """Everything one journal process does. run() is the service, run_once() is --once; the
    tests drive the pieces directly."""

    def __init__(self, data_root, code_root, port=DEFAULT_PORT, host=HOST):
        self.data_root = os.path.abspath(data_root)
        self.code_root = os.path.abspath(code_root)
        self.db_path = os.path.join(self.data_root, js.DB_FILE)
        self.spool_dir = os.path.join(self.data_root, js.SPOOL_DIR)
        self.backup_dir = os.path.join(self.data_root, js.BACKUP_DIR)
        self.host, self.port = host, int(port)
        self.started_ms = jc.now_ms()
        self.software = software_ids()
        self.stop = threading.Event()
        self.db_lock = threading.RLock()     # the write connection: one user at a time
        self.maint_lock = threading.Lock()   # a backup or a recovery, never both at once
        self.gate = ReadGate()
        self.conn = None
        self.db = {"state": "opening", "warnings": [], "schema_version": None, "error": ""}
        self.next_open = 0.0
        self.recover_request = None
        self.ingest = {"last_ms": None, "last_rows_ms": self.started_ms, "backlog_bytes": 0, "pending_files": 0,
                       "events": 0, "bad_lines": 0, "error": "", "skipped": ""}
        self.backup = {"running": False, "trigger": None, "last_attempt_ms": None, "last": None, "error": "",
                       "next_try_ms": 0}
        # last_mono: when the last recovery that SUCCEEDED ended (the loop guard); failed: attempts
        # that failed since (a rename refused), which set how long until the next one.
        self.recovery = {"t_ms": None, "warning": None, "error": "", "count": 0, "last_mono": None, "report": None,
                         "failed": 0}
        self.integrity = {"last_ms": None, "ok": None, "detail": ""}
        self.cfg_seen = {}       # file -> (mtime_ns, size) of the version last read whole
        self.cfg_last = {}       # file -> (sha256, body) last recorded
        self.cfg_absent = set()  # files this process has seen absent
        self.cfg_torn = {}       # file -> reads that did not parse (retried next tick)
        self.cfg_errors = {}
        self.vcal_seen = {}      # record file name -> (mtime_ns, size) once indexed
        self.vcal = {"last_ms": None, "indexed": 0, "conflicts": {}, "errors": {}}
        self.spool = None
        self.spool_error = ""
        self.bound = None
        self.http_error = ""
        # Whether the mirror folder is there, looked at aside: on Windows os.path.isdir of an
        # unreachable share blocks for the SMB timeout, and /api/health must answer at once.
        self.mirror_lock = threading.Lock()
        self.mirror_seen = {"dir": None, "there": None, "mono": None, "busy": False}
        self.threads = []
        self.low_bytes = int(_env_mb(ENV_DISK_LOW, DISK_LOW_MB) * MIB)
        self.critical_bytes = int(_env_mb(ENV_DISK_CRITICAL, DISK_CRITICAL_MB) * MIB)

    # --------------------------------------------------------------------------------------
    # The journal's own spool
    # --------------------------------------------------------------------------------------
    def open_spool(self):
        try:
            self.spool = jc.SpoolWriter(self.spool_dir, "journal")
        except Exception as e:
            self.spool_error = _err(e)
            _log("no spool writer: " + self.spool_error)
            return
        self._emit("journal.start", "journal service started", {
            "software": self.software, "python": sys.version.split()[0], "executable": sys.executable,
            "sqlite_version": sqlite3.sqlite_version, "data_root": self.data_root, "code_root": self.code_root,
            "pid": os.getpid(), "port": self.port, "platform": sys.platform})

    def _emit(self, kind, msg="", data=None):
        """One of the service's own events. False when the spool refused it; health says so."""
        if self.spool is None:
            self.spool_error = self.spool_error or "no spool writer"
            return False
        try:
            self.spool.emit(kind, msg=msg, data=data)
        except Exception as e:
            self.spool_error = _err(e)
            _log("spool write failed: " + self.spool_error)
            return False
        self.spool_error = ""
        return True

    # --------------------------------------------------------------------------------------
    # Opening and recovering the database (journal plan section 9, Corruption)
    # --------------------------------------------------------------------------------------
    def _open_db(self, allow_recover=True):
        """Open smt.db for writing. A damaged file goes to recover(); one this software may not
        write (sqlite_too_old, db_newer, db_foreign) is left exactly as it is."""
        damaged, conn, info = None, None, None
        try:
            if os.path.isfile(self.db_path):
                ok, why = js.check_db(self.db_path)
                if ok is False:
                    damaged = "quick_check at start: " + why
            if damaged is None:
                conn, info = js.open_db(self.db_path)
        except sqlite3.DatabaseError as e:
            if not _is_corrupt(e):
                return self._open_failed(e)
            damaged = _err(e)
        except Exception as e:
            return self._open_failed(e)
        if damaged is not None:
            if allow_recover:
                return self._recover(damaged)
            return self._open_failed(sqlite3.DatabaseError("still damaged after recovery: " + damaged))
        with self.db_lock:
            if info["state"] == "ok":
                self.conn = conn
            else:
                if conn is not None:
                    conn.close()
                self.conn = None
        self.db.update(state=info["state"], warnings=list(info["warnings"]), schema_version=info["schema_version"],
                       error="")
        if info.get("backup"):
            _log("migrated after a verified backup: %s" % info["backup"]["path"])
        if info["state"] != "ok":
            _log("database %s: %s" % (info["state"], ", ".join(w["code"] for w in info["warnings"])))
        elif self.recovery["failed"]:
            # A recovery failed part way (it moves the side files aside first) and the file there
            # now passes quick_check: nothing is left to recover. What was moved aside is kept.
            _log("smt.db passes quick_check after %d failed recovery attempt(s): writing again" % self.recovery["failed"])
            self.recovery.update(failed=0, error="")
        self.gate.open()

    def _open_failed(self, e):
        self.db.update(state="failed", error=_err(e))
        self.next_open = time.monotonic() + OPEN_RETRY_S
        _log("database did not open: " + self.db["error"])

    def _close_write(self):
        """Close the write connection (under db_lock): nothing more is written through it."""
        if self.conn is not None:
            try:
                self.conn.close()
            except sqlite3.Error:
                pass
            self.conn = None

    def _recover(self, reason):
        """journal_store.recover(): the damaged file is kept, the newest verified backup restored
        and the spools replayed from its cursors (or everything rebuilt).

        Nothing more is written into the damaged file from the moment its damage is known. Reads
        still open are waited for (Windows cannot rename a file another handle holds); while
        they last, new ones are turned away and the recovery is asked for again at the next
        tick, so it happens once the last of them ends. A recovery that fails (a rename refused
        while an antivirus or another program holds smt.db) is tried again after 5 s, 30 s, then
        every 2 minutes. Only damage found again within 10 minutes of a recovery that succeeded
        stops the writing until a restart."""
        now_mono = time.monotonic()
        last = self.recovery["last_mono"]
        if last is not None and now_mono - last < RECOVERY_MIN_GAP_S:
            # Damaged again minutes after a recovery: something keeps damaging it. Renaming
            # files in a loop helps nobody; stop writing and say so until a restart.
            with self.db_lock:
                self._close_write()
            self.recovery["error"] = "damaged again within %d minutes of a recovery: %s" % (RECOVERY_MIN_GAP_S // 60, reason)
            self.db.update(state="failed", error=self.recovery["error"])
            self.next_open = float("inf")
            _log(self.recovery["error"])
            return
        with self.db_lock:
            waiting = self.db["state"] == "recovering"
            self.db["state"] = "recovering"
            self._close_write()
        if not waiting:
            _log("database damaged (%s): recovering" % reason)
        # A backup that is running is let finish (it reads, never writes, the damaged file).
        while not self.maint_lock.acquire(timeout=0.25):
            if self.stop.is_set():
                self.recover_request = self.recover_request or reason
                return
        try:
            with self.db_lock:
                if not self.gate.close(GATE_WAIT_S, self.stop):
                    # A long export still reads. Ask again at the next tick; the gate stays
                    # closed, so no new read starts meanwhile and this ends with the last one.
                    self.db["error"] = "waiting for %d open read(s) to end before recovering: %s" % (
                        self.gate.readers(), reason)
                    if not waiting:
                        _log(self.db["error"])
                    self.recover_request = self.recover_request or reason
                    return
                try:
                    report = js.recover(self.data_root, self.code_root, spool=self.spool)
                except Exception as e:
                    n = self.recovery["failed"] = self.recovery["failed"] + 1
                    wait = RECOVERY_RETRY_S[min(n, len(RECOVERY_RETRY_S)) - 1]
                    self.recovery["error"] = "%s (attempt %d; tried again in %d s)" % (_err(e), n, wait)
                    self.db.update(state="failed", error="recovery failed: " + self.recovery["error"])
                    self.next_open = time.monotonic() + wait
                    self.gate.open()
                    _log(self.db["error"])
                    return
                self.recovery.update(t_ms=jc.now_ms(), warning=report["warning"], error="",
                                     count=self.recovery["count"] + 1, last_mono=time.monotonic(), failed=0,
                                     report={k: report[k] for k in ("kept", "backup", "rejected", "rebuilt", "events")})
                if report.get("spool_error"):
                    self.spool_error = report["spool_error"]
                # What this process remembers came from the old file; the new one is the truth.
                self.cfg_last.clear()
                self.vcal_seen.clear()
                _log("recovered: %s" % json.dumps(self.recovery["report"], ensure_ascii=True))
                self._open_db(allow_recover=False)
        finally:
            self.maint_lock.release()

    # --------------------------------------------------------------------------------------
    # Ingest (journal plan section 6)
    # --------------------------------------------------------------------------------------
    def _ingest_tick(self, burst_s=INGEST_BURST_S):
        """ingest_once until nothing is left or burst_s has passed. True when there may be more."""
        deadline = None if burst_s is None else time.monotonic() + burst_s
        try:
            with self.db_lock:
                if self.conn is None:
                    return False
                while True:
                    st = js.ingest_once(self.conn, self.data_root, self.code_root)
                    if "skipped" in st:
                        self.ingest["skipped"] = st["skipped"]
                        return False
                    now = jc.now_ms()
                    self.ingest.update(last_ms=now, backlog_bytes=st["backlog_bytes"], pending_files=st["pending_files"],
                                       error="", skipped="")
                    if st["events"] or st["derived"] or st["bad_lines"]:
                        self.ingest["last_rows_ms"] = now
                    self.ingest["events"] += st["events"]
                    self.ingest["bad_lines"] += st["bad_lines"]
                    if not st["progress"]:
                        return False
                    if deadline is not None and time.monotonic() >= deadline:
                        return True
        except sqlite3.DatabaseError as e:
            if _is_corrupt(e):
                self.recover_request = "ingest: " + _err(e)
            else:
                self._ingest_failed(e)
        except Exception as e:
            self._ingest_failed(e)
        return False

    def _ingest_failed(self, e):
        text = _err(e)
        if text != self.ingest["error"]:
            _log("ingest failed: " + text)
        self.ingest["error"] = text

    # --------------------------------------------------------------------------------------
    # The config watcher
    # --------------------------------------------------------------------------------------
    def _watch_config(self):
        """Look at each watched file once. Not while the database is opening or recovering: a
        change is recorded against the latest snapshot the database holds."""
        if self.db["state"] not in ("ok", "read_only", "refused"):
            return
        for rel, sections in WATCHED:
            try:
                self._watch_one(rel, sections)
            except sqlite3.DatabaseError as e:
                if _is_corrupt(e):
                    self.recover_request = "config watcher: " + _err(e)
                    return
                self.cfg_errors[rel] = _err(e)
            except Exception as e:
                self.cfg_errors[rel] = _err(e)

    def _latest_snapshot(self, rel):
        """(sha256, body) of the file's latest recorded version, or None. A database made by a
        newer version is read through a read-only connection, so a change made meanwhile is
        still recorded against what it changed."""
        sql = "SELECT sha256, body FROM config_snapshot WHERE file = ? ORDER BY last_ms DESC, first_ms DESC LIMIT 1"
        with self.db_lock:
            if self.conn is not None:
                row = self.conn.execute(sql, (rel,)).fetchone()
                return (row[0], json.loads(row[1])) if row else None
        if self.db["state"] != "read_only":
            return None
        try:
            row = self.read(lambda c: c.execute(sql, (rel,)).fetchone())
            return (row[0], json.loads(row[1])) if row else None
        except (DbUnavailable, sqlite3.Error, ValueError, TypeError):
            return None

    def _watch_one(self, rel, sections):
        path = os.path.join(self.code_root, *rel.split("/"))
        try:
            st = os.stat(path)
        except FileNotFoundError:
            self.cfg_absent.add(rel)
            self.cfg_seen.pop(rel, None)
            return
        key = (st.st_mtime_ns, st.st_size)
        if self.cfg_seen.get(rel) == key:
            return
        try:
            with open(path, "rb") as f:
                raw = f.read()
            body = config_body(json.loads(raw.decode("utf-8-sig"), parse_constant=_not_json), sections)
        except (OSError, ValueError, UnicodeDecodeError):
            # Torn or held: the server truncates and rewrites machine-state.json every second
            # while the ZMC answers. Nothing is recorded; it is read again next tick.
            self.cfg_torn[rel] = self.cfg_torn.get(rel, 0) + 1
            return
        sha = canonical_sha256(body)
        prev = self.cfg_last.get(rel) or self._latest_snapshot(rel)
        if prev is not None and prev[0] == sha:
            self.cfg_last[rel], self.cfg_seen[rel] = prev, key
            return
        data = {"file": rel, "sha256": sha, "prev_sha256": prev[0] if prev else None, "body": body}
        if prev is not None:
            changes = diff_config(prev[1], body)
        elif rel in self.cfg_absent:
            # It appeared while this process watched: every value in it is new.
            changes = [{"path": p, "new": v} for p, v in _leaves(body)]
            data["first_seen"] = "appeared"
        else:
            # First sight with nothing recorded before: a baseline, not a change anyone made.
            changes = []
            data["first_seen"] = "baseline"
        data["changes"] = changes
        if len(changes) > MAX_CHANGES or _line_bytes(data) > jc.MAX_LINE_BYTES:
            data["changes"], data["changes_omitted"] = [], len(changes)
            if _line_bytes(data) > jc.MAX_LINE_BYTES:
                self.cfg_errors[rel] = "%d bytes are too many for one spool line; this version is not recorded" % len(raw)
                self.cfg_seen[rel] = key
                return
        if prev is None:
            msg = "%s: first record of its content (%s)" % (rel, data["first_seen"])
        else:
            msg = "%s: %d value(s) changed" % (rel, len(changes))
        if not self._emit("config.file_changed", msg, data):
            return                                  # read again next tick
        lost = lost_values(prev[1], body) if prev is not None and rel == "machine-state.json" else []
        if lost:
            self._emit("config.values_lost", "%s: %s cleared" % (rel, ", ".join(c["path"] for c in lost)),
                       {"file": rel, "sha256": sha, "prev_sha256": prev[0], "lost": lost})
        self.cfg_last[rel], self.cfg_seen[rel] = (sha, body), key
        self.cfg_absent.discard(rel)
        self.cfg_errors.pop(rel, None)

    # --------------------------------------------------------------------------------------
    # The vision-cal index
    # --------------------------------------------------------------------------------------
    def _index_vcal(self):
        """Every vision-cal/records/<id>.json (not .samples.json) into vcal_record, once, keyed
        by its id; file_sha256 is the file as read. A file of an id already indexed that now
        reads differently is reported, and the indexed record stands: records are immutable.
        The id is not checked against the content (that needs vision_core: cv2, numpy)."""
        rdir = os.path.join(self.code_root, *VCAL_RECORDS)
        try:
            names = sorted(os.listdir(rdir))
        except OSError:
            return
        new = []
        for name in names:
            if not name.endswith(".json") or name.endswith(".samples.json"):
                continue
            p = os.path.join(rdir, name)
            try:
                st = os.stat(p)
            except OSError:
                continue
            key = (st.st_mtime_ns, st.st_size)
            if self.vcal_seen.get(name) == key:
                continue
            rid = name[:-5]
            if not _VCAL_ID_RE.match(rid):
                self.vcal["errors"][name] = "the name is not a record id (<kind>-<16 hex>)"
                self.vcal_seen[name] = key
                continue
            try:
                with open(p, "rb") as f:
                    raw = f.read()
                rec = json.loads(raw.decode("utf-8"), parse_constant=_not_json)
                if not isinstance(rec, dict):
                    raise ValueError("not a JSON object")
                body = json.dumps(rec, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
            except (OSError, ValueError, UnicodeDecodeError) as e:
                self.vcal["errors"][name] = _err(e)       # read again next time
                continue
            new.append((name, key, rid, rec, hashlib.sha256(raw).hexdigest(), body))
        if not new:
            self.vcal["last_ms"] = jc.now_ms()
            return
        t = jc.now_ms()
        added = 0
        with self.db_lock:
            if self.conn is None:
                return
            self.conn.execute("BEGIN IMMEDIATE")
            try:
                for name, _, rid, rec, sha, body in new:
                    row = self.conn.execute("SELECT file_sha256 FROM vcal_record WHERE id = ?", (rid,)).fetchone()
                    if row is None:
                        verdict = rec.get("verdict")
                        verdict = verdict.get("level") if isinstance(verdict, dict) else verdict
                        samples = rec.get("samples")
                        prov = rec.get("provenance")
                        datum = prov.get("datum_id") if isinstance(prov, dict) else rec.get("datum_id")
                        kind = rec.get("kind") if isinstance(rec.get("kind"), str) else rid.rsplit("-", 1)[0]
                        self.conn.execute(
                            "INSERT INTO vcal_record (id, kind, created_utc, verdict, file_sha256, samples_sha256, "
                            "datum_id, body, indexed_ms) VALUES (?,?,?,?,?,?,?,?,?)",
                            (rid, kind, js._text(rec.get("created_utc"), 64), js._text(verdict, 64), sha,
                             js._text(samples.get("sha256"), 128) if isinstance(samples, dict) else None,
                             js._text(datum, 128), body, t))
                        added += 1
                    elif row[0] != sha:
                        self.vcal["conflicts"][name] = ("indexed as sha256 %s, the file now reads %s; the indexed record "
                                                        "stands" % (row[0], sha))
                self.conn.execute("COMMIT")
            except BaseException:
                if self.conn.in_transaction:
                    self.conn.execute("ROLLBACK")
                raise
        for name, key, *_ in new:
            self.vcal_seen[name] = key
            self.vcal["errors"].pop(name, None)
        self.vcal["indexed"] += added
        self.vcal["last_ms"] = t

    def _index_vcal_safely(self):
        try:
            self._index_vcal()
        except sqlite3.DatabaseError as e:
            if _is_corrupt(e):
                self.recover_request = "vision-cal index: " + _err(e)
            else:
                self.vcal["errors"]["(database)"] = _err(e)
        except Exception as e:
            self.vcal["errors"]["(index)"] = _err(e)

    # --------------------------------------------------------------------------------------
    # Maintenance (journal plan section 9)
    # --------------------------------------------------------------------------------------
    def _meta_get(self, key):
        with self.db_lock:
            if self.conn is None:
                return None
            row = self.conn.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        try:
            return int(row[0]) if row else None
        except ValueError:
            return None

    def _meta_set(self, key, value):
        with self.db_lock:
            if self.conn is not None:
                self.conn.execute("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET "
                                  "value = excluded.value", (key, str(value)))

    def newest_backup(self, now_ms=None):
        """The newest database backup with a sidecar (the sidecar is written only after the copy
        was verified), or None. A name dated after the clock (a CMOS reset, a wrong date set
        once and corrected) is passed over: it says nothing about how long ago a backup was
        taken, and counting it as fresh would stop backups until the clock caught up."""
        now = jc.now_ms() if now_ms is None else now_ms
        for b in js.list_backups(self.backup_dir):
            if b["sha256"] and b["t_ms"] <= now + BACKUP_FUTURE_SLACK_MS:
                return b
        return None

    def _mirror_setting(self):
        return js._mirror_setting(self.db_path) if self.db["state"] in DB_READABLE else None

    def run_backup(self, trigger):
        """journal_store.backup_now, one at a time. None when a backup or a recovery is running."""
        if not self.maint_lock.acquire(blocking=False):
            return None
        try:
            self.backup.update(running=True, trigger=trigger, last_attempt_ms=jc.now_ms())
            report = js.backup_now(None, self.data_root, self.code_root, self._mirror_setting(), spool=self.spool,
                                   min_free_bytes=self.critical_bytes)
            self.backup["last"] = {k: report.get(k) for k in ("ok", "t_ms", "file", "sha256", "bytes", "mirror",
                                                              "failures", "pruned")}
            self.backup["error"] = "; ".join("%s: %s" % (f["stage"], f["error"]) for f in report["failures"])
            if not report["ok"] and trigger == "schedule":
                self.backup["next_try_ms"] = jc.now_ms() + BACKUP_RETRY_MS
            if report.get("spool_error"):
                self.spool_error = report["spool_error"]
        finally:
            self.backup["running"] = False
            self.maint_lock.release()
        if not report["ok"] and self.db["state"] == "ok" and any(f["stage"] in ("copy", "verify")
                                                                 for f in report["failures"]):
            # The copy is the live database page for page: a copy that fails its check may be
            # a damaged live file, which is then recovered like any other damage.
            ok, why = js.check_db(self.db_path)
            if ok is False:
                self.recover_request = self.recover_request or "backup found damage: " + why
                _log("the backup's copy failed its check and so does smt.db (%s): recovering" % why)
        return report

    def _maintain_once(self):
        now = jc.now_ms()
        state = self.db["state"]
        free = js._free_bytes(self.data_root)
        if state in DB_READABLE and os.path.isfile(self.db_path):
            newest = self.newest_backup(now)
            fresh = newest is not None and now - newest["t_ms"] < BACKUP_DUE_MS
            if not fresh and now >= self.backup["next_try_ms"] and (free is None or free >= self.critical_bytes):
                self.run_backup("schedule")
        if state != "ok":
            return
        last = self._meta_get("integrity_check_ms")
        if now - self.ingest["last_rows_ms"] >= INTEGRITY_QUIET_MS and (last is None or now - last >= INTEGRITY_EVERY_MS):
            self.integrity_check()
        last = self._meta_get("optimize_ms")
        if last is None or now - last >= OPTIMIZE_EVERY_MS:
            with self.db_lock:
                if self.conn is not None:
                    self.conn.execute("PRAGMA optimize").fetchall()
                    self._meta_set("optimize_ms", now)

    def integrity_check(self):
        """PRAGMA integrity_check through a read-only connection. A damaged file goes to
        recover(); a check that could not run (locked) is no verdict and is tried again."""
        if not self.gate.enter():
            return None
        damaged = None
        try:
            c = js.read_only_connection(self.db_path)
            try:
                rows = [r[0] for r in c.execute("PRAGMA integrity_check").fetchall()]
            finally:
                c.close()
        except sqlite3.DatabaseError as e:
            rows = [_err(e)]
            damaged = _is_corrupt(e)
        finally:
            self.gate.leave()
        now = jc.now_ms()
        ok = rows == ["ok"]
        self.integrity.update(last_ms=now, ok=ok if damaged is not False else None, detail="; ".join(rows[:5]))
        if ok:
            self._meta_set("integrity_check_ms", now)
        elif damaged is not False:
            self.recover_request = "integrity_check: " + self.integrity["detail"]
        return ok

    # --------------------------------------------------------------------------------------
    # Threads
    # --------------------------------------------------------------------------------------
    def _worker(self):
        self._open_db()
        next_cfg = next_vcal = 0.0
        while not self.stop.is_set():
            t0 = time.monotonic()
            try:
                req, self.recover_request = self.recover_request, None
                if req:
                    self._recover(req)
                elif self.conn is None and self.db["state"] == "failed" and t0 >= self.next_open:
                    self._open_db()
                if self.conn is not None:
                    self._ingest_tick()
                if t0 >= next_cfg:
                    next_cfg = t0 + CONFIG_PERIOD_S
                    self._watch_config()
                if t0 >= next_vcal and self.conn is not None:
                    next_vcal = t0 + VCAL_PERIOD_S
                    self._index_vcal_safely()
            except Exception:
                _log("ingest thread: " + traceback.format_exc())
            self.stop.wait(max(0.0, INGEST_PERIOD_S - (time.monotonic() - t0)))

    def _maintenance(self):
        while self.db["state"] in ("opening", "recovering") and not self.stop.wait(0.25):
            pass
        while not self.stop.is_set():
            try:
                self._maintain_once()
            except sqlite3.DatabaseError as e:
                if _is_corrupt(e):
                    self.recover_request = "maintenance: " + _err(e)
                else:
                    _log("maintenance: " + _err(e))
            except Exception:
                _log("maintenance: " + traceback.format_exc())
            self.stop.wait(MAINT_PERIOD_S)

    def _http(self):
        """Bind, then serve until stop. A port that cannot be bound is tried again every second
        (journal.lock, not the port, keeps a second service out, so trying often is safe): after
        a quick restart the old service's connections can hold the port for a while (TIME_WAIT),
        and the API is back the moment they let go. The failure is logged once a minute."""
        logged = None
        while not self.stop.is_set():
            try:
                srv = JournalHTTPServer((self.host, self.port), self)
            except OSError as e:
                self.http_error = _err(e)
                now = time.monotonic()
                if logged is None or now - logged >= BIND_LOG_S:
                    logged = now
                    _log("cannot listen on %s:%d (%s); ingesting goes on, trying again every %g s"
                         % (self.host, self.port, self.http_error, BIND_RETRY_S))
                self.stop.wait(BIND_RETRY_S)
                continue
            self.bound, self.http_error = srv.server_address[:2], ""
            _say({"listening": "%s:%d" % self.bound, "pid": os.getpid(), "data_root": self.data_root})
            _log("listening on %s:%d" % self.bound)
            try:
                while not self.stop.is_set():
                    srv.handle_request()
            finally:
                srv.server_close()
            return

    def run(self):
        """The service: until stop is set (SIGTERM, Ctrl+C), then a clean end."""
        self.open_spool()
        for target, name in ((self._http, "http"), (self._worker, "ingest"), (self._maintenance, "maintenance")):
            t = threading.Thread(target=target, name="journal-" + name, daemon=True)
            t.start()
            self.threads.append(t)
        try:
            while not self.stop.wait(0.5):
                pass
        except KeyboardInterrupt:
            pass
        self.shutdown()
        return 0

    def shutdown(self):
        """Threads stopped, the journal's spool closed with spool.close, one last ingest pass so
        that close is in the database, the connection closed.

        A backup or a recovery that is running (the button's runs in a request thread, which
        nothing joins) is waited for first, at most STOP_WAIT_S, so that it ends with backup.done
        or backup.failed in the spool and no half-written copy. The lock is then kept, so none
        starts after. A kill (Stop-Process) cannot wait: the .part it leaves is pruned an hour
        later."""
        self.stop.set()
        if not self.maint_lock.acquire(timeout=STOP_WAIT_S):
            _log("a backup or a recovery was still running after %d s; stopping anyway" % STOP_WAIT_S)
        for t in self.threads:
            t.join(timeout=30)
        if self.spool is not None:
            try:
                self.spool.close()
            except Exception as e:
                _log("spool.close: " + _err(e))
        self._ingest_tick(burst_s=10.0)
        with self.db_lock:
            if self.conn is not None:
                self.conn.close()
                self.conn = None
        _log("stopped")

    def run_once(self):
        """--once: open (recovering a damaged file), one look at the configuration files and
        the vision-cal records, then ingest until nothing is left, and exit."""
        self.open_spool()
        self._open_db()
        if self.conn is None:
            if self.spool is not None:
                try:
                    self.spool.close()
                except Exception:
                    pass
            _say({"ok": False, "db": self.db["state"], "error": self.db["error"],
                  "warnings": [w["code"] for w in self.db["warnings"]]})
            return 1
        self._watch_config()
        self._index_vcal_safely()
        for closing in (False, True):
            if closing and self.spool is not None:
                try:
                    self.spool.close()
                except Exception as e:
                    _log("spool.close: " + _err(e))
            while self._ingest_tick(burst_s=None):
                pass
            req, self.recover_request = self.recover_request, None
            if req:
                self._recover(req)
                while self._ingest_tick(burst_s=None):
                    pass
        with self.db_lock:
            if self.conn is not None:
                self.conn.close()
                self.conn = None
        ok = not self.ingest["error"] and self.db["state"] == "ok"
        _say({"ok": ok, "db": self.db["state"], "events": self.ingest["events"], "bad_lines": self.ingest["bad_lines"],
              "error": self.ingest["error"] or self.db["error"]})
        return 0 if ok else 1

    # --------------------------------------------------------------------------------------
    # Reading (GET)
    # --------------------------------------------------------------------------------------
    def read(self, fn):
        """fn(read-only connection) under the gate; DbUnavailable when there is none to give."""
        state = self.db["state"]
        if state not in DB_READABLE:
            raise DbUnavailable("the database is %s%s" % (state, ": " + self.db["error"] if self.db["error"] else ""))
        if not self.gate.enter():
            raise DbUnavailable("the database is being opened or recovered")
        try:
            c = js.read_only_connection(self.db_path)
            try:
                return fn(c)
            finally:
                c.close()
        except sqlite3.DatabaseError as e:
            if _is_corrupt(e) and self.db["state"] == "ok":
                # Damage a read found is damage all the same: the ingest thread recovers. A
                # database this software may not write (db_newer) is only reported.
                self.recover_request = self.recover_request or "read: " + _err(e)
            raise
        finally:
            self.gate.leave()

    def kinds(self):
        """The catalogue the page labels rows with: the database's (unregistered kinds included)
        or, when it cannot be read, this software's."""
        base = {"categories": [{"category": c, "chip_fa": t} for c, t in js.CATEGORIES], "severities": list(js.SEVERITIES),
                "note_fa": js.NOTE_FA, "warnings": dict(js.WARNINGS, **SERVICE_WARNINGS), "refusals": REFUSAL_FA}

        def from_db(c):
            return dict(base, source="db",
                        kinds=[dict(zip(("kind", "category", "severity", "title_fa", "registered"), r)) for r in c.execute(
                            "SELECT kind, category, severity, title_fa, registered FROM event_kind ORDER BY kind")],
                        causes=[dict(zip(("cause", "kind", "severity", "title_fa"), r)) for r in c.execute(
                            "SELECT cause, kind, severity, title_fa FROM cause ORDER BY cause")],
                        fault_codes=[dict(zip(("number", "name", "severity", "response", "latch", "isolation",
                                               "reset_authority"), r)) for r in c.execute(
                            "SELECT number, name, severity, response, latch, isolation, reset_authority FROM fault_code "
                            "ORDER BY number")])
        try:
            return self.read(from_db)
        except (DbUnavailable, sqlite3.Error):
            pass
        dump = js.dump_kinds()
        try:
            _, codes = js._load_faults(os.path.join(_HERE, js.FAULTS_FILE))
            faults = [{"number": int(c["number"]), "name": c["name"], "severity": c["severity"], "response": c["response"],
                       "latch": c["latch"], "isolation": c["isolation"], "reset_authority": c["reset"]} for c in codes]
        except (OSError, ValueError, KeyError):
            faults = []
        return dict(base, source="software", kinds=[dict(k, registered=1) for k in dump["kinds"]], causes=dump["causes"],
                    fault_codes=faults)

    def mirror_there(self, mirror_dir):
        """Whether the mirror folder is there, as last looked at: True, False, or None until it
        has been. The look runs in a thread of its own, at most one at a time and every
        MIRROR_CHECK_S, because on Windows os.path.isdir of an unreachable share (a NAS that is
        off) blocks for the SMB timeout, and health must not."""
        if not mirror_dir:
            return None
        with self.mirror_lock:
            seen = self.mirror_seen
            stale = (seen["dir"] != mirror_dir or seen["mono"] is None
                     or time.monotonic() - seen["mono"] >= MIRROR_CHECK_S)
            if stale and not seen["busy"]:
                seen["busy"] = True
                threading.Thread(target=self._look_for_mirror, args=(mirror_dir,), name="journal-mirror",
                                 daemon=True).start()
            return seen["there"] if seen["dir"] == mirror_dir else None

    def _look_for_mirror(self, mirror_dir):
        try:
            there = os.path.isdir(mirror_dir)
        except Exception:
            there = False
        with self.mirror_lock:
            self.mirror_seen.update(dir=mirror_dir, there=there, mono=time.monotonic(), busy=False)

    def _disk_warning(self, code, drive):
        """disk_low or disk_critical. The plan's text says «کمتر از ۲ گیگابایت», which is the
        default threshold; a threshold set through the environment is written in its place, so
        the text never states a figure that is not the one that was crossed."""
        w = warning(code, d=drive)
        limit, default = ((self.low_bytes, DISK_LOW_MB) if code == "disk_low" else (self.critical_bytes, DISK_CRITICAL_MB))
        if limit != default * MIB:
            w["fa"] = w["fa"].replace(DISK_FA_DEFAULT, "کمتر از " + _size_fa(limit), 1)
        return w

    def health(self):
        """/api/health: the database, the ingest, the backups, the disk, and the warnings."""
        now = jc.now_ms()
        free = js._free_bytes(self.data_root)
        tz_expected, off = js.TZ_OFFSET_MIN, jc.local_offset_min()
        db = {"state": self.db["state"], "path": self.db_path, "bytes": _file_bytes(self.db_path),
              "wal_bytes": _file_bytes(self.db_path + "-wal"), "schema_version": self.db["schema_version"],
              "sqlite_version": sqlite3.sqlite_version, "error": self.db["error"]}
        ingest = {"last_ms": self.ingest["last_ms"], "backlog_bytes": self.ingest["backlog_bytes"],
                  "pending_files": self.ingest["pending_files"], "bad_lines": None, "gaps": None,
                  "events_this_run": self.ingest["events"], "error": self.ingest["error"], "skipped": self.ingest["skipped"]}
        newest = self.newest_backup(now)
        rec = {"bad_recent": 0, "armed": False, "mirror": None, "created_ms": None, "vcal_records": None, "error": ""}
        if self.db["state"] in DB_READABLE:
            def look(c):
                rec["bad_total"] = c.execute("SELECT COUNT(*) FROM bad_line").fetchone()[0]
                rec["bad_recent"] = c.execute("SELECT COUNT(*) FROM bad_line WHERE seen_ms >= ?",
                                              (now - BAD_LINES_WINDOW_MS,)).fetchone()[0]
                rec["gaps"] = c.execute("SELECT COUNT(*) FROM event WHERE kind IN ('journal.gap', 'log.gap')").fetchone()[0]
                rec["armed"] = previous_session_armed(c)
                mirror = js.get_setting(c, "backup_mirror_dir")
                rec["mirror"] = mirror if isinstance(mirror, str) and mirror.strip() else None
                row = c.execute("SELECT value FROM meta WHERE key = 'created_ms'").fetchone()
                rec["created_ms"] = int(row[0]) if row and str(row[0]).isdigit() else None
                row = c.execute("SELECT value FROM meta WHERE key = 'tz_offset_min'").fetchone()
                rec["tz"] = int(row[0]) if row and str(row[0]).lstrip("-").isdigit() else None
                rec["vcal_records"] = c.execute("SELECT COUNT(*) FROM vcal_record").fetchone()[0]
            try:
                self.read(look)
            except (DbUnavailable, sqlite3.Error) as e:
                rec["error"] = _err(e)
            ingest["bad_lines"], ingest["gaps"] = rec.get("bad_total"), rec.get("gaps")
            if rec.get("tz") is not None:
                tz_expected = rec["tz"]
        last = self.backup["last"] or {}
        last_mirror = last.get("mirror") or None
        mirror_dir = rec["mirror"]
        mirror = {"dir": mirror_dir, "named": mirror_dir is not None, "there": self.mirror_there(mirror_dir),
                  "last_ok": last_mirror.get("ok") if isinstance(last_mirror, dict) else None,
                  "error": last_mirror.get("error", "") if isinstance(last_mirror, dict) else ""}
        backup = {"last_ok_ms": newest["t_ms"] if newest else None, "file": newest["name"] if newest else None,
                  "error": self.backup["error"], "mirror": mirror, "running": self.backup["running"],
                  "last_attempt_ms": self.backup["last_attempt_ms"], "last": self.backup["last"]}

        warnings = list(self.db["warnings"])
        if self.recovery["warning"] and now - (self.recovery["t_ms"] or 0) < RECOVERY_SHOWN_MS:
            warnings.append(self.recovery["warning"])
        if self.recovery["error"]:
            warnings.append(warning("recovery_failed", علت=self.recovery["error"]))
        elif self.db["state"] == "failed":
            warnings.append(warning("db_open_failed", علت=self.db["error"]))
        if self.ingest["error"]:
            warnings.append(warning("ingest_failed", علت=self.ingest["error"]))
        if self.spool_error:
            warnings.append(warning("journal_spool_error", علت=self.spool_error))
        drive = js._drive(self.data_root)
        if free is not None and free < self.critical_bytes:
            warnings.append(self._disk_warning("disk_critical", drive))
        elif free is not None and free < self.low_bytes:
            warnings.append(self._disk_warning("disk_low", drive))
        since = newest["t_ms"] if newest else (rec["created_ms"] or self.started_ms)
        if now - since > BACKUP_STALE_MS:
            warnings.append(warning("backup_stale", آخرین=_when_fa(newest["t_ms"]) if newest else NONE_FA,
                                    خطا=self.backup["error"] or UNKNOWN_FA))
        if mirror_dir is None:
            # No second folder named (the owner's call): the backups live on one disk. The
            # code is the plan's mirror_missing; the text is the one for a folder never named.
            warnings.append({"code": "mirror_missing", "fa": js.WARNINGS["mirror_unset"], "reason": "unset"})
        elif mirror["there"] is False:
            warnings.append(dict(warning("mirror_missing", مسیر=mirror_dir), reason="not_there"))
        elif mirror["last_ok"] is False:
            warnings.append(dict(warning("mirror_missing", مسیر=mirror_dir), reason="copy_failed"))
        risk = data_root_risk(self.data_root)
        if risk:
            warnings.append(dict(warning("data_root_risky"), reason=risk))
        if off != tz_expected:
            warnings.append(warning("tz_mismatch"))
        if rec["bad_recent"]:
            warnings.append(warning("bad_lines", n=rec["bad_recent"]))
        if rec["armed"]:
            warnings.append(warning("previous_session_armed"))
        return {
            "ok": True, "db": db, "ingest": ingest, "backup": backup,
            "disk_free_mb": free // MIB if free is not None else None, "data_root": self.data_root,
            "code_root": self.code_root, "warnings": warnings,
            "thresholds_mb": {"disk_low": self.low_bytes / MIB, "disk_critical": self.critical_bytes / MIB},
            "tz": {"local_offset_min": off, "expected_offset_min": tz_expected},
            "service": {"pid": os.getpid(), "started_ms": self.started_ms,
                        "listening": "%s:%d" % self.bound if self.bound else None, "http_error": self.http_error,
                        "software": self.software, "python": sys.version.split()[0]},
            "spool": {"file": self.spool.name if self.spool else None, "error": self.spool_error},
            "config": {"files": {rel: {"sha256": (self.cfg_last.get(rel) or (None,))[0], "absent": rel in self.cfg_absent,
                                       "torn_reads": self.cfg_torn.get(rel, 0), "error": self.cfg_errors.get(rel, "")}
                                 for rel, _ in WATCHED}},
            "vcal": {"records": rec["vcal_records"], "indexed_this_run": self.vcal["indexed"],
                     "last_ms": self.vcal["last_ms"], "conflicts": dict(self.vcal["conflicts"]),
                     "errors": dict(self.vcal["errors"])},
            "integrity": dict(self.integrity),
            "recovery": {"t_ms": self.recovery["t_ms"], "count": self.recovery["count"], "error": self.recovery["error"],
                         "report": self.recovery["report"]},
            "read_error": rec["error"],
            "note_fa": js.NOTE_FA,
        }

    # --------------------------------------------------------------------------------------
    # Writing (POST): checked, spooled with fsync, never the database
    # --------------------------------------------------------------------------------------
    def relay(self, kind, uid, msg="", data=None, subj="", t_ms=None):
        """One page event into the journal's spool as (page, uid, 0), so a retried POST is one
        row. Before it is spooled it is checked as the store will check it, so that what the
        store would quarantine is refused instead: journal_store.parse_line; data nested deeper
        than POST_DEPTH_MAX or holding a whole number beyond SQLite's INTEGER (400 bad_request);
        and a uid the database already holds with another kind, text, subject or data (409
        uid_conflict). The last is not knowable while the database cannot be read, nor for two
        different POSTs of one uid that arrive before the first is ingested: the store then
        keeps the first and quarantines the other, with its bytes."""
        env = {"v": 1, "src": "page", "boot": uid, "seq": 0, "t_ms": t_ms if t_ms is not None else jc.now_ms(),
               "kind": kind, "msg": msg, "subj": subj, "data": data or {}}
        problem = _data_problem(env["data"])
        if problem:
            raise Refusal(400, "bad_request", error=problem)
        try:
            parsed = js.parse_line(json.dumps(env, ensure_ascii=False, separators=(",", ":"),
                                              allow_nan=False).encode("utf-8"))
        except (js.BadLine, ValueError, RecursionError) as e:
            raise Refusal(400, "bad_request", error=str(e))
        if self._stored_differently(parsed):
            raise Refusal(409, "uid_conflict", uid=uid,
                          error="page/%s/0 is already recorded with another kind, text, subject or data" % uid)
        if self.spool is None:
            raise Refusal(503, "spool_error", error=self.spool_error or "no spool writer")
        try:
            self.spool.relay("page", uid, kind, msg=msg, data=data, subj=subj, t_ms=t_ms)
        except Exception as e:
            self.spool_error = _err(e)
            _log("spool write failed: " + self.spool_error)
            raise Refusal(503, "spool_error", error=self.spool_error)
        self.spool_error = ""
        return {"ok": True, "uid": uid}

    def _stored_differently(self, env):
        """True when (page, uid, 0) is already in the database with another kind, text, subject
        or data: the comparison journal_store._insert_event makes, without the time, which a
        retried POST may restamp. False when it is not there, is the same, or cannot be read."""
        if self.db["state"] not in DB_READABLE:
            return False
        try:
            row = self.read(lambda c: c.execute("SELECT kind, msg, subject, data FROM event WHERE src = 'page' AND "
                                                "boot = ? AND seq = 0", (env["boot"],)).fetchone())
        except (DbUnavailable, sqlite3.Error):
            return False
        if row is None:
            return False
        try:
            stored = json.loads(row[3]) if row[3] else None
        except ValueError:
            return True
        return not (row[0] == env["kind"] and row[1] == env["msg"] and row[2] == env["subj"]
                    and stored == (env["data"] or None))

    def post_measurement(self, body):
        uid = _uid(body)
        data = {k: v for k, v in body.items() if k != "t_ms"}
        t = _opt_time(body.get("t_ms"))
        if t is not None:
            data["t_ms"] = t
        msg = " ".join(str(body.get(k)) for k in ("kind", "outcome", "label") if isinstance(body.get(k), str))
        return self.relay("measurement", uid, msg=msg[:200], data=data, t_ms=t)

    def post_page_event(self, body):
        uid = _uid(body)
        kind = body.get("kind")
        if kind not in PAGE_EVENT_KINDS:
            raise Refusal(400, "bad_request", error="kind must be one of %s" % ", ".join(PAGE_EVENT_KINDS))
        data = body.get("data", {})
        if not isinstance(data, dict):
            raise Refusal(400, "bad_request", error="data must be an object")
        return self.relay(kind, uid, data=data, t_ms=_opt_time(body.get("t_ms")))

    def post_note(self, body):
        uid = _uid(body)
        text = body.get("text")
        if not isinstance(text, str) or not text.strip() or len(text) > NOTE_MAX_CHARS:
            raise Refusal(400, "bad_request", error="text must be 1..%d characters" % NOTE_MAX_CHARS)
        subject = body.get("subject") or ""
        if not isinstance(subject, str):
            raise Refusal(400, "bad_request", error="subject must be text like 'nozzle:3'")
        return self.relay("note", uid, msg=text.strip(), subj=subject, t_ms=_opt_time(body.get("t_ms")))

    def post_usage_reset(self, body):
        uid = _uid(body)
        note = body.get("note") or ""
        if not isinstance(note, str) or len(note) > 2000:
            raise Refusal(400, "bad_request", error="note must be text of at most 2000 characters")
        data = {"item": body.get("item"), "metric": body.get("metric"), "action": body.get("action") or "reset",
                "note": note}
        return self.relay("maintenance.action", uid, msg=note.strip()[:200], data=data,
                          t_ms=_opt_time(body.get("t_ms")))

    def post_setting(self, body):
        uid = _uid(body, required=False)
        key, value = body.get("key"), body.get("value")
        if key not in SETTING_KEYS:
            raise Refusal(400, "bad_request", error="key must be one of %s" % ", ".join(SETTING_KEYS))
        if key == "shifts":
            try:
                js.parse_shifts(value)
            except ValueError as e:
                raise Refusal(400, "bad_request", error=str(e))
        else:
            if value in (None, ""):
                value = None                            # no second folder: backups on one disk
            elif (not isinstance(value, str) or len(value) > 400 or any(ord(ch) < 32 for ch in value)
                  or not os.path.isabs(value)):
                raise Refusal(400, "bad_request", error="backup_mirror_dir must be an absolute folder path, or null")
        return self.relay("setting.changed", uid, data={"key": key, "value": value})

    def post_backup_now(self, body):
        report = self.run_backup("button")
        if report is None:
            raise Refusal(409, "backup_busy")
        out = {k: report.get(k) for k in ("file", "sha256", "bytes", "config_zip", "mirror", "failures", "warnings")}
        if not report["ok"]:
            raise Refusal(503, "backup_failed", **out)
        return dict(out, ok=True, uid=None)


def _data_problem(value):
    """Why a POST's data would not survive the store, or None: nested deeper than
    POST_DEPTH_MAX (SQLite's JSON refuses beyond 1000 levels, and Python's own recursion stops
    near there), or a whole number beyond SQLite's INTEGER (a measurement's figure would not
    become a float). Walked without recursion, so no body can exhaust the stack."""
    stack = [(value, 1)]
    while stack:
        v, depth = stack.pop()
        if isinstance(v, (dict, list)):
            if depth > POST_DEPTH_MAX:
                return "data is nested deeper than %d levels" % POST_DEPTH_MAX
            stack.extend((x, depth + 1) for x in (v.values() if isinstance(v, dict) else v))
        elif isinstance(v, int) and not isinstance(v, bool) and not -POST_INT_MAX - 1 <= v <= POST_INT_MAX:
            return "a whole number of %d digits is beyond what the database stores" % len(str(abs(v)))
    return None


def _uid(body, required=True):
    uid = body.get("uid")
    if uid is None and not required:
        return uuid.uuid4().hex
    if not isinstance(uid, str) or not uid.strip() or len(uid) > UID_MAX or any(ord(ch) < 32 for ch in uid):
        raise Refusal(400, "bad_request", error="uid must be text of 1..%d characters without control characters" % UID_MAX)
    return uid


def _opt_time(v):
    if v is None:
        return None
    t = js._time_ok(v)
    if t is None:
        raise Refusal(400, "bad_request", error="t_ms %r is not epoch milliseconds from 1980 up to 2100" % (v,))
    return t


# ==========================================================================================
# HTTP (journal plan section 7)
# ==========================================================================================

def _pick(q, names):
    return {k: q[k] for k in names if k in q}


def _today():
    return js.local_day(jc.now_ms())


def _get_events(svc, q):
    return svc.read(lambda c: js.events_page(c, **_pick(q, ("from_ms", "to_ms", "cat", "kind", "severity", "subject",
                                                              "q", "before_t", "before_id", "limit"))))


def _get_summary(svc, q):
    day = q.get("day") or _today()
    return svc.read(lambda c: js.events_summary(c, day))


def _get_runs(svc, q):
    return svc.read(lambda c: js.runs(c, **_pick(q, ("from_ms", "to_ms", "kind", "limit"))))


def _get_production(svc, q):
    day_from = q.get("from") or _today()
    day_to = q.get("to") or day_from
    return svc.read(lambda c: js.production_report(c, day_from, day_to, q.get("group") or "day",
                                                   q.get("kind") or "production"))


def _get_measurements(svc, q):
    return svc.read(lambda c: {"measurements": js.measurements(c, **_pick(q, ("kind", "limit", "from_ms", "to_ms")))})


def _get_config_history(svc, q):
    return svc.read(lambda c: js.config_history(c, q.get("file"), **_pick(q, ("path", "prefix", "limit"))))


def _get_config_version(svc, q):
    file, sha = q.get("file"), q.get("sha256")
    if not isinstance(file, str) or not file or not isinstance(sha, str) or not re.match(r"^[0-9a-f]{64}$", sha):
        raise ValueError("file and sha256 (64 hex digits) are needed")
    v = svc.read(lambda c: js.config_version(c, file, sha))
    if v is None:
        raise Refusal(404, "not_found", file=file, sha256=sha)
    stem = re.sub(r"[^A-Za-z0-9._-]", "_", file.split("/")[-1])
    stem = stem[:-5] if stem.endswith(".json") else stem
    return Download(v["body"].encode("utf-8"), "application/json; charset=utf-8", "%s-%s.json" % (stem, sha[:12]))


def _get_vcal(svc, q):
    return svc.read(lambda c: {"activations": js.vcal_history(c, **_pick(q, ("kind", "limit")))})


EXPORT_FORMATS = ("csv", "xlsx")


def _get_export(svc, q):
    """/api/export.csv: the CSV of a view, or with format=xlsx the same rows as an Excel workbook.
    format is csv when it is absent; any other value, an empty one included, is a 400. raw=1
    leaves the notes out of the CSV only: a workbook keeps its notes, so raw with xlsx is refused
    rather than quietly ignored. The workbook is written after the read, so the read-only
    connection is not held while it is built."""
    view = q.get("view")
    if view not in js.CSV_VIEWS:
        raise ValueError("view must be one of %s" % ", ".join(js.CSV_VIEWS))
    fmt = q.get("format", "csv")
    if fmt not in EXPORT_FORMATS:
        raise ValueError("format must be one of %s" % ", ".join(EXPORT_FORMATS))
    raw = str(q.get("raw", "")).lower() in ("1", "true", "yes")
    if raw and fmt == "xlsx":
        raise ValueError("raw applies to the CSV only: a workbook keeps its notes")
    filters = {k: v for k, v in q.items() if k not in ("view", "raw", "format")}
    stamp = js._utc_stamp(jc.now_ms())
    if fmt == "xlsx":
        rows_of_view = svc.read(lambda c: js.read_export(c, view, filters))
        return Download(js.xlsx_of(view, *rows_of_view), js.XLSX_MIME, "smt-%s-%sZ.xlsx" % (view, stamp))
    body = svc.read(lambda c: js.export_csv(c, view, filters, raw=raw))
    return Download(body, "text/csv; charset=utf-8", "smt-%s-%sZ.csv" % (view, stamp))


GET_ROUTES = {
    "/api/health": lambda svc, q: svc.health(),
    "/api/kinds": lambda svc, q: svc.kinds(),
    "/api/events": _get_events,
    "/api/events/summary": _get_summary,
    "/api/runs": lambda svc, q: {"runs": _get_runs(svc, q)},
    "/api/production/report": _get_production,
    "/api/usage": lambda svc, q: svc.read(js.usage),
    "/api/measurements": _get_measurements,
    "/api/config/history": _get_config_history,
    "/api/config/version": _get_config_version,
    "/api/vcal/history": _get_vcal,
    "/api/export.csv": _get_export,
}

POST_ROUTES = {
    "/api/measurements": Service.post_measurement,
    "/api/page-event": Service.post_page_event,
    "/api/note": Service.post_note,
    "/api/usage/reset": Service.post_usage_reset,
    "/api/settings": Service.post_setting,
    "/api/backup/now": Service.post_backup_now,
}


def _query(path, text):
    """The query string, one value per parameter: the last, when one is given more than once.
    Only the events filters cat, kind and severity (of /api/events, and of the events export)
    keep every value, since they may name several. ValueError (400) for more than 100 fields or
    a search phrase longer than Q_MAX_CHARS, which SQLite's LIKE would refuse as too complex."""
    pairs = parse_qs(text, keep_blank_values=True, max_num_fields=100)
    out = {k: vs[-1] for k, vs in pairs.items()}
    if path == "/api/events" or (path == "/api/export.csv" and out.get("view") == "events"):
        out.update({k: vs for k, vs in pairs.items() if k in EVENT_LIST_PARAMS and len(vs) > 1})
    if len(out.get("q") or "") > Q_MAX_CHARS:
        raise ValueError("q is a search phrase of at most %d characters" % Q_MAX_CHARS)
    return out


class JournalHTTPServer(ThreadingHTTPServer):
    """127.0.0.1 only. allow_reuse_address False: on Windows SO_REUSEADDR lets a second process
    bind the same port (journal.lock, not the port, is the single-instance guard)."""
    allow_reuse_address = False
    daemon_threads = True
    timeout = 0.25                     # handle_request() returns this often to see stop

    def __init__(self, address, service):
        self.service = service
        super().__init__(address, JournalHandler)

    def server_bind(self):
        # Windows: SO_EXCLUSIVEADDRUSE keeps any other process off this port while it is bound.
        excl = getattr(socket, "SO_EXCLUSIVEADDRUSE", None)
        if excl is not None:
            self.socket.setsockopt(socket.SOL_SOCKET, excl, 1)
        elif sys.platform.startswith("linux"):
            # Linux only, where SO_REUSEADDR means one thing: bind past the closed connections
            # of a service that just stopped (TIME_WAIT). It never lets a second socket listen
            # on a port another one listens on; that is SO_REUSEPORT, which is not set.
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[0], self.server_address[1]


class JournalHandler(BaseHTTPRequestHandler):
    server_version = "SMTJournal/1"
    sys_version = ""
    protocol_version = "HTTP/1.0"      # one request per connection: none is held open
    timeout = 15

    def log_message(self, fmt, *args):     # the page polls every few seconds: no access log
        pass

    def log_error(self, fmt, *args):
        _log("http: " + (fmt % args))

    # ---------------------------------------------------------------------------------------
    def _origin(self):
        headers = getattr(self, "headers", None)       # none yet for a request line that did not parse
        return headers.get("Origin") if headers is not None else None

    def _cross_site(self):
        """A request with no Origin that a browser marked as coming from another site
        (Sec-Fetch-Site). A local program sends neither header and is not refused."""
        site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
        return bool(site) and site not in FETCH_SITES_OK

    def _host_ok(self):
        """A Host other than this loopback port is a DNS-rebinding page, never the console."""
        host = self.headers.get("Host")
        if host is None:
            return True
        port = self.server.server_address[1]
        return host.strip().lower() in ("127.0.0.1:%d" % port, "localhost:%d" % port, "[::1]:%d" % port)

    def _headers(self, status, extra=()):
        self.send_response(status)
        o = self._origin()
        if o is not None and o in ALLOWED_ORIGINS:
            self.send_header("Access-Control-Allow-Origin", o)    # echoed, never '*'
        self.send_header("Vary", "Origin")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in extra:
            self.send_header(k, v)

    def _send(self, status, body, content_type, extra=()):
        self._headers(status, list(extra) + [("Content-Type", content_type), ("Content-Length", str(len(body)))])
        self.end_headers()
        if getattr(self, "command", None) != "HEAD":
            self.wfile.write(body)

    def _json(self, status, obj, extra=()):
        body = json.dumps(obj, ensure_ascii=False, separators=(",", ":"), allow_nan=False, default=str).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8", extra)

    def _refuse(self, status, reason, extra=(), **detail):
        obj = {"ok": False, "reason": reason, "fa": refusal_fa(reason)}
        obj.update(detail)
        self._json(status, obj, extra)

    def _answer(self, fn):
        try:
            result = fn()
        except Refusal as r:
            return self._refuse(r.status, r.reason, **r.detail)
        except DbUnavailable as e:
            return self._refuse(503, "db_unavailable", error=str(e))
        except js.TooManyRows as e:
            return self._refuse(400, "too_many_rows", error=str(e))
        except ValueError as e:
            return self._refuse(400, "bad_request", error=str(e))
        except (OverflowError, RecursionError) as e:
            # OverflowError: a number SQLite cannot hold (from_ms=9999999999999999999).
            return self._refuse(400, "bad_request", error=_err(e))
        except (sqlite3.ProgrammingError, sqlite3.InterfaceError, sqlite3.DataError) as e:
            # A parameter SQLite would not take: the request's fault, not the database's.
            return self._refuse(400, "bad_request", error=_err(e))
        except sqlite3.Error as e:
            return self._refuse(503, "db_unavailable", error=_err(e))
        except Exception as e:
            _log("http %s %s: %s" % (self.command, self.path, traceback.format_exc()))
            return self._refuse(500, "internal_error", error=_err(e))
        if isinstance(result, Download):
            # The page may read the file name from a fetch: a CORS response hides this header
            # unless it is exposed.
            return self._send(200, result.body, result.content_type,
                              [("Content-Disposition", 'attachment; filename="%s"' % result.filename),
                               ("Access-Control-Expose-Headers", "Content-Disposition")])
        return self._json(200, result)

    # ---------------------------------------------------------------------------------------
    def do_OPTIONS(self):
        if not self._host_ok():
            return self._refuse(403, "host_refused")
        o = self._origin()
        if o not in ALLOWED_ORIGINS:
            return self._refuse(403, "origin_refused", origin=o)
        extra = [("Access-Control-Allow-Methods", "GET, POST, OPTIONS"), ("Access-Control-Allow-Headers", "Content-Type"),
                 ("Access-Control-Max-Age", "600"), ("Content-Length", "0")]
        if (self.headers.get("Access-Control-Request-Private-Network") or "").lower() == "true":
            extra.append(("Access-Control-Allow-Private-Network", "true"))
        self._headers(204, extra)
        self.end_headers()

    def do_GET(self):
        if not self._host_ok():
            return self._refuse(403, "host_refused")
        parts = urlsplit(self.path)
        path = parts.path
        route = GET_ROUTES.get(path)
        if route is None:
            if path in POST_ROUTES:
                return self._refuse(405, "method_not_allowed", extra=[("Allow", "POST, OPTIONS")])
            return self._refuse(404, "not_found", path=path)
        self._answer(lambda: route(self.server.service, _query(path, parts.query)))

    def do_POST(self):
        if not self._host_ok():
            return self._refuse(403, "host_refused")
        o = self._origin()
        if (o is not None and o not in ALLOWED_ORIGINS) or (o is None and self._cross_site()):
            # A browser sends Origin with a POST; no Origin and no Sec-Fetch-Site is a local
            # program, which is accepted as camera_service accepts it.
            self._drain()
            detail = {"origin": o} if o is not None else {"origin": None,
                                                          "sec_fetch_site": self.headers.get("Sec-Fetch-Site")}
            return self._refuse(403, "origin_refused", **detail)
        path = urlsplit(self.path).path
        handler = POST_ROUTES.get(path)
        if handler is None:
            self._drain()
            if path in GET_ROUTES:
                return self._refuse(405, "method_not_allowed", extra=[("Allow", "GET, OPTIONS")])
            return self._refuse(404, "not_found", path=path)
        if self.headers.get("Transfer-Encoding"):
            self.close_connection = True
            return self._refuse(411, "length_required")
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            n = -1
        if n < 0:
            self.close_connection = True
            return self._refuse(411, "length_required")
        if n > MAX_BODY:
            self._drain(n)
            return self._refuse(413, "body_too_large", limit=MAX_BODY, size=n)
        raw = self.rfile.read(n) if n else b""
        if len(raw) < n:
            return self._refuse(400, "bad_request", error="the body ended before Content-Length")
        body = {}
        if raw.strip():
            try:
                body = json.loads(raw.decode("utf-8-sig"), parse_constant=_not_json)
            except (ValueError, UnicodeDecodeError, RecursionError) as e:
                return self._refuse(400, "bad_json", error=_err(e))
        if not isinstance(body, dict):
            return self._refuse(400, "bad_json", error="the body is not a JSON object")
        self._answer(lambda: handler(self.server.service, body))

    def _drain(self, n=None):
        """Read and drop a body that is refused, so the answer is not lost to a reset."""
        try:
            n = int(self.headers.get("Content-Length", "0")) if n is None else n
        except ValueError:
            n = 0
        if 0 < n <= DRAIN_BODY_MAX:
            try:
                self.rfile.read(n)
            except OSError:
                pass
        self.close_connection = True

    def _not_allowed(self):
        self._refuse(405, "method_not_allowed", extra=[("Allow", "GET, POST, OPTIONS")])

    do_PUT = do_DELETE = do_PATCH = do_HEAD = _not_allowed

    def send_error(self, code, message=None, explain=None):
        """The HTTP layer's own refusals (a request line that does not parse, an unknown method,
        a line or headers too long) as JSON too, never Python's HTML page."""
        self.close_connection = True
        reason = {404: "not_found", 405: "method_not_allowed", 501: "method_not_allowed"}.get(code, "bad_request")
        default = self.responses.get(code, ("",))[0]
        try:
            self._refuse(code, reason, error=message or default)
        except OSError:
            pass


# ==========================================================================================
# Command line
# ==========================================================================================

def _install_signals(stop):
    def handler(signum, frame):
        stop.set()
    for name in ("SIGTERM", "SIGINT", "SIGBREAK"):
        sig = getattr(signal, name, None)
        if sig is not None:
            try:
                signal.signal(sig, handler)
            except (ValueError, OSError):
                pass


def main(argv=None):
    p = argparse.ArgumentParser(description="SMT journal service: the one writer of smt.db, and its API on "
                                            "127.0.0.1. A record, not a safety function.")
    p.add_argument("--data-root", metavar="DIR", help="default: SMT_DATA_ROOT, else <code folder>/data")
    p.add_argument("--code-root", metavar="DIR", help="default: the folder this file is in")
    p.add_argument("--port", type=int, default=DEFAULT_PORT, help="default %d; 0 picks a free port" % DEFAULT_PORT)
    p.add_argument("--once", action="store_true", help="ingest everything there is, then exit")
    p.add_argument("--lock-wait", type=float, default=LOCK_WAIT_S, metavar="S",
                   help="how long to try for journal.lock before exiting 3 (default %g s)" % LOCK_WAIT_S)
    a = p.parse_args(argv)
    if not 0 <= a.port <= 65535:
        p.error("--port must be 0..65535")
    code_root = os.path.abspath(a.code_root) if a.code_root else _HERE
    data_root = os.path.abspath(a.data_root) if a.data_root else os.path.abspath(jc.data_root(code_root))
    lock = js.DataLock(data_root)
    try:
        held = lock.acquire(wait_s=max(0.0, a.lock_wait) if math.isfinite(a.lock_wait) else LOCK_WAIT_S)
    except OSError as e:
        _say({"ok": False, "error": "cannot use the data folder %s: %s" % (data_root, _err(e))})
        return 1
    if not held:
        # Exit 3, the journal's "another instance holds the lock", and nothing written.
        _say({"ok": False, "error": "%s is held: another journal service or a journal_store.py command is using "
                                    "this data folder; nothing was written" % lock.path})
        return 3
    try:
        svc = Service(data_root, code_root, a.port)
        if a.once:
            return svc.run_once()
        _install_signals(svc.stop)
        return svc.run()
    finally:
        lock.release()


if __name__ == "__main__":
    sys.exit(main())
