"""Exercise the journal's spool writer and store: schema, exactly-once ingest, projections,
queries, the production report, CSV export, backups and corruption recovery.

    python3 -I scripts/test_journal_store.py

Standard library only, no network, no machine. Every case builds its own data root in a
temporary folder; nothing under the repository's data/ is touched.

WARNING The journal is a RECORD, not a safety function. It stops nothing, prevents nothing and
detects nothing in time. The machine's protection is unchanged by it:
  * a single-channel E-stop that needs a person;
  * no external device monitoring (EDM);
  * no guard interlock;
  * no controller- or drive-enforced travel limit;
  * racking (Y1 against Y2) undetected;
  * no software stop reaches the head board's Z lifts or rotations.
These tests prove what the record keeps, never that anything was stopped.
"""
import csv
import hashlib
import io
import json
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
import zipfile
from datetime import datetime, timedelta, timezone

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
sys.path.insert(0, ROOT)
import journal_client as jc  # noqa: E402
import journal_store as js  # noqa: E402

# ------------------------------------------------------------------------------------------
# Child mode: an ingester the kill test SIGKILLs at random instants.
# ------------------------------------------------------------------------------------------
if len(sys.argv) == 4 and sys.argv[1] == "--child":
    conn, _ = js.open_db(os.path.join(sys.argv[2], "smt.db"))
    print("ready", flush=True)
    while js.ingest_once(conn, sys.argv[2], sys.argv[2], read_max=int(sys.argv[3]))["progress"]:
        pass
    print("done", flush=True)
    sys.exit(0)

fails = []


def check(name, cond, info=""):
    print(("PASS  " if cond else "FAIL  ") + name + ("" if cond or not info else "  [" + str(info) + "]"))
    if not cond:
        fails.append(name)


TMP = tempfile.mkdtemp(prefix="journal-test-")


def new_root(name):
    root = os.path.join(TMP, name)
    os.makedirs(os.path.join(root, "spool"))
    return root


def ms(iso):
    """'2026-10-19T05:00:00' (UTC) -> epoch ms."""
    return int(datetime.fromisoformat(iso).replace(tzinfo=timezone.utc).timestamp() * 1000)


T0 = ms("2026-10-19T05:00:00")
H = 3_600_000
NOW = int(time.time() * 1000)


def line(src, boot, seq, kind, t_ms, mono=None, msg="", data=None, subj="", st=None, **extra):
    t = jc.utc_iso(t_ms) if 0 <= t_ms < 253_402_300_800_000 else "a time Python cannot write"
    env = {"v": 1, "src": src, "boot": boot, "seq": seq, "t": t, "t_ms": t_ms, "off": 210,
           "kind": kind, "msg": msg, "subj": subj, "data": data or {}}
    if mono is not None:
        env["mono_ms"] = mono
    if st is not None:
        env["st"] = st
    env.update(extra)
    return (json.dumps(env, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def spool_file(root, name, *lines_, mtime_ago_s=None):
    path = os.path.join(root, "spool", name)
    with open(path, "ab") as f:
        for b in lines_:
            f.write(b)
    if mtime_ago_s is not None:
        t = time.time() - mtime_ago_s
        os.utime(path, (t, t))
    return path


def opened(root):
    conn, info = js.open_db(os.path.join(root, "smt.db"))
    assert conn is not None, info
    return conn


# The ingester's monotonic clock, as the tests move it: every pass is 1 ms after the one before,
# and a test that needs a file to have been idle advances it instead of sleeping.
MONO = [0]


def drain(conn, root, t_ms=None, read_max=js.READ_MAX_BYTES):
    total = {}
    for _ in range(10_000):
        MONO[0] += 1
        st = js.ingest_once(conn, root, root, t_ms=t_ms, read_max=read_max, mono_ms=MONO[0])
        for k, v in st.items():
            if isinstance(v, int) and not isinstance(v, bool):
                total[k] = total.get(k, 0) + v
        if not st.get("progress"):
            return total
    raise AssertionError("ingest never settled")


def one(conn, sql, *args):
    return conn.execute(sql, args).fetchone()[0]


def snapshot(conn):
    tables = [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type IN ('table','view') "
                                         "AND name NOT IN ('meta','schema_migration') ORDER BY name")]
    return {t: sorted(map(repr, conn.execute("SELECT * FROM " + t).fetchall())) for t in tables}


B = "b" * 32      # a boot id
FAULTS = os.path.join(ROOT, "journal_faults.json")


class _Quiet:
    """A spool that writes nothing, for the backups whose record a case does not look at."""

    def emit(self, kind, msg="", data=None, subj=""):
        return 0


QUIET = _Quiet()

# ==========================================================================================
# 1. Schema: loads, STRICT, application_id and user_version, refusals
# ==========================================================================================
root = new_root("schema")
conn, info = js.open_db(os.path.join(root, "smt.db"))
check("schema v1 loads into a new database", conn is not None and info["state"] == "ok", info)
check("application_id is 'SMTJ' and user_version is 1",
      one(conn, "PRAGMA application_id") == 0x534D544A and one(conn, "PRAGMA user_version") == 1)
check("WAL and synchronous=FULL", one(conn, "PRAGMA journal_mode") == "wal" and one(conn, "PRAGMA synchronous") == 2)
tables = {r[0]: r[1] for r in conn.execute("SELECT name, sql FROM sqlite_master WHERE type='table'")}
check("every table is STRICT", all(sql.rstrip().endswith("STRICT") for sql in tables.values()),
      [n for n, s in tables.items() if not s.rstrip().endswith("STRICT")])
try:
    conn.execute("INSERT INTO usage_hour (item, metric, hour_ms, value) VALUES ('a', 'b', 'not a number', 1)")
    strict = False
except sqlite3.IntegrityError:
    strict = True
check("STRICT rejects text in an INTEGER column", strict)
try:
    conn.execute("INSERT INTO event_kind (kind, category, severity, title_fa) VALUES ('x.y', 'system', 'fatal', 't')")
    sev = False
except sqlite3.IntegrityError:
    sev = True
check("severity is one of info, notice, warning, stop", sev)
row = conn.execute("SELECT version, sha256 FROM schema_migration").fetchall()
check("migration 1 is recorded with the sha256 of SCHEMA_V1",
      row == [(1, hashlib.sha256(js.SCHEMA_V1.encode("utf-8")).hexdigest())], row)
check("fault_code is seeded with the contract's 25 codes",
      one(conn, "SELECT COUNT(*) FROM fault_code") == 25
      and one(conn, "SELECT name FROM fault_code WHERE number=902") == "OperatorStopRequest"
      and one(conn, "SELECT name FROM fault_code WHERE number=203") == "AxisFollowingError")
check("meta holds the fault fingerprint, the +210 offset and the classifier version",
      one(conn, "SELECT value FROM meta WHERE key='fault_fingerprint'") == json.load(open(FAULTS, encoding="utf-8"))["fingerprint"]
      and one(conn, "SELECT value FROM meta WHERE key='tz_offset_min'") == "210"
      and one(conn, "SELECT value FROM meta WHERE key='classifier_version'") == str(js.CLASSIFIER_VERSION))
check("every kind and cause is seeded",
      one(conn, "SELECT COUNT(*) FROM event_kind WHERE registered=1") == len(js.EVENT_KINDS)
      and one(conn, "SELECT COUNT(*) FROM cause") == len(js.CAUSES))
check("there is no E-stop event kind",
      not [k for k, *_ in js.EVENT_KINDS if re.search(r"e_?stop|emergency", k, re.I)])
conn.close()
conn, info = js.open_db(os.path.join(root, "smt.db"))
check("reopening an existing database changes nothing and takes no backup",
      info["state"] == "ok" and info["backup"] is None and one(conn, "SELECT COUNT(*) FROM schema_migration") == 1)
conn.close()

old = os.path.join(new_root("old-sqlite"), "smt.db")
conn, info = js.open_db(old, sqlite_version_info=(3, 37, 2))
w = info["warnings"][0] if info["warnings"] else {}
check("SQLite older than 3.38 is refused with the Persian text, and no file is made",
      conn is None and info["state"] == "refused" and w.get("code") == "sqlite_too_old"
      and "3.37.2" in w.get("fa", "") and "حداقل 3.38" in w.get("fa", "") and not os.path.exists(old), info)

newer = os.path.join(new_root("newer"), "smt.db")
c, _ = js.open_db(newer)
c.execute("PRAGMA user_version=7")
c.close()
conn, info = js.open_db(newer)
check("a database from a newer version opens read-only with db_newer",
      conn is not None and info["state"] == "read_only" and info["warnings"][0]["code"] == "db_newer")
try:
    conn.execute("INSERT INTO meta (key, value) VALUES ('x', 'y')")
    ro = False
except sqlite3.Error:
    ro = True
check("... it cannot be written", ro)
check("... and ingest leaves it alone", js.ingest_once(conn, os.path.dirname(newer), ROOT).get("skipped") == "db_newer")
check("... while it still answers queries", js.events_page(conn)["events"] == [] and js.usage(conn)["rows"] == [])
conn.close()
empty_code = os.path.join(TMP, "empty-code")
os.makedirs(empty_code)
nbk = js.backup_now(None, os.path.dirname(newer), empty_code, None, t_ms=T0, spool=QUIET)
check("... and a backup of it is verified with its own user_version, never rewritten",
      nbk["ok"] and nbk["user_version"] == 7 and not nbk["failures"], nbk["failures"])

foreign = os.path.join(new_root("foreign"), "smt.db")
c = sqlite3.connect(foreign)
c.execute("CREATE TABLE notes (x)")
c.commit()
c.close()
before = open(foreign, "rb").read()
conn, info = js.open_db(foreign)
check("another application's database is refused and left byte for byte",
      conn is None and info["warnings"][0]["code"] == "db_foreign" and open(foreign, "rb").read() == before)
c = sqlite3.connect(foreign)
c.execute("PRAGMA application_id=42")
c.commit()
c.close()
conn, info = js.open_db(foreign)
check("... and so is one with a foreign application_id", conn is None and info["state"] == "refused")
junk = os.path.join(new_root("junk"), "smt.db")
open(junk, "wb").write(b"this is not a database" * 10)
try:
    js.open_db(junk)
    raised = False
except sqlite3.DatabaseError:
    raised = True
check("a file that is not a database raises (recovery, never a silent new file)", raised)

# A pre-migration backup, through a test-only migration 2.
mig_root = new_root("migrate")
c = opened(mig_root)
spool_file(mig_root, "ps-20261019T050000Z-" + B + ".jsonl", line("ps", B, 1, "note", T0, msg="before v2"))
drain(c, mig_root)
c.close()
saved = (js.MIGRATIONS, js.SCHEMA_VERSION)
try:
    js.MIGRATIONS = js.MIGRATIONS + [(2, "CREATE TABLE test_v2 (x INTEGER) STRICT;")]
    js.SCHEMA_VERSION = 2
    c, info = js.open_db(os.path.join(mig_root, "smt.db"))
    bk = info["backup"] or {}
    bpath = bk.get("path", "")
    side = open(bpath + ".sha256", encoding="ascii").read().split() if bpath else []
    b = sqlite3.connect(bpath) if bpath else None
    check("migrating a database with data takes a verified pre-migration backup first",
          bpath.endswith(".db") and "smt-premigration-v1-to-v2-" in bpath and os.path.dirname(bpath).endswith("backup")
          and side and side[0] == hashlib.sha256(open(bpath, "rb").read()).hexdigest()
          and b.execute("PRAGMA user_version").fetchone()[0] == 1
          and b.execute("PRAGMA application_id").fetchone()[0] == js.APPLICATION_ID
          and b.execute("SELECT COUNT(*) FROM event").fetchone()[0] == 1, info)
    check("... and then applies migration 2 with its bookkeeping, recording the sha256 of its text",
          one(c, "PRAGMA user_version") == 2 and one(c, "SELECT COUNT(*) FROM schema_migration") == 2
          and one(c, "SELECT sha256 FROM schema_migration WHERE version=2")
          == hashlib.sha256(b"CREATE TABLE test_v2 (x INTEGER) STRICT;").hexdigest()
          and one(c, "SELECT COUNT(*) FROM event") == 1 and not os.path.exists(bpath + ".part"))
    if b:
        b.close()
    c.close()
finally:
    js.MIGRATIONS, js.SCHEMA_VERSION = saved

# An applied migration whose text was edited afterwards is reported, and nothing is changed.
edit_root = new_root("edited-migration")
c = opened(edit_root)
c.close()
edit_db = os.path.join(edit_root, "smt.db")
before = open(edit_db, "rb").read()
saved = js.MIGRATIONS
try:
    js.MIGRATIONS = [(1, js.SCHEMA_V1 + "-- an edit made after the migration was applied\n")]
    c, info = js.open_db(edit_db)
    codes = [w["code"] for w in info["warnings"]]
    check("an edited migration's sha256 is reported (migration_edited), and the database still opens",
          info["state"] == "ok" and codes == ["migration_edited"] and info["migrations_edited"][0]["version"] == 1
          and info["migrations_edited"][0]["recorded"] == hashlib.sha256(js.SCHEMA_V1.encode("utf-8")).hexdigest()
          and "1" in info["warnings"][0]["fa"], info["warnings"])
    c.close()
finally:
    js.MIGRATIONS = saved
c, info = js.open_db(edit_db)
check("... and an unedited one is not", info["warnings"] == [] and info["migrations_edited"] == [])
c.close()

# ==========================================================================================
# 2. The spool writer
# ==========================================================================================
wroot = new_root("writer")
w = jc.SpoolWriter(os.path.join(wroot, "spool"), "journal")
check("the file is named <src>-<utc>-<boot>.jsonl",
      re.match(r"^journal-\d{8}T\d{6}Z-[0-9a-f]{32}\.jsonl$", w.name) is not None, w.name)
seqs = [w.emit("note", msg="one"), w.emit("note", msg="two", subj="nozzle:3"), w.emit("counters", data={"delta": {"feeder:12|strokes_cmd": 3}})]
check("seq is contiguous from 1", seqs == [1, 2, 3], seqs)
try:
    w.emit("note", data={"big": "x" * (jc.MAX_LINE_BYTES + 10)})
    big = False
except ValueError:
    big = True
check("a line over 1 MB is refused before it is written and uses no number", big and w.seq == 3)
with open(w.path, "ab") as f:
    f.write(b'{"v":1,"src":"journal","torn')      # what a failed write can leave behind
w._f.close()
w._f = None                                      # the writer reopens, as it does after an error
w.emit("note", msg="after the torn fragment")


class _Broken:
    def write(self, b):
        raise OSError(28, "No space left on device")

    def close(self):
        pass


w._f = _Broken()
try:
    w.emit("note", msg="this one is lost")
    lost = False
except OSError:
    lost = True
check("a failed write raises, records the error and spends its number", lost and w.seq == 5 and "No space" in w.error)
w.emit("note", msg="the disk came back")
check("... and the next write clears the error", w.error == "" and w.seq == 6)
w.relay("page", "0b6f3c1e-page-event", "note", msg="from the page", t_ms=T0)
w.relay("page", "0b6f3c1e-page-event", "note", msg="from the page", t_ms=T0)    # a retried POST
w.close()
raw = open(w.path, "rb").read()
check("the newline guard put the torn fragment on its own line",
      b'\n{"v":1,"src":"journal","torn\n{"v":1' in raw)
try:
    w.emit("note")
    after = False
except ValueError:
    after = True
check("a closed writer refuses to emit", after)
rep = js.check_spool(w.path)
check("--check-spool finds the torn fragment and the lost seq 5", not rep["ok"] and len(rep["bad"]) == 1
      and rep["seq_problems"] and rep["seq_problems"][0]["seq"] == 6, rep)
c = opened(wroot)
st = drain(c, wroot, t_ms=NOW + 60_000)
check("the writer's file ingests: 7 events, 2 page relays as 1, the fragment in bad_line",
      one(c, "SELECT COUNT(*) FROM event WHERE src<>'derived'") == 7
      and one(c, "SELECT COUNT(*) FROM event WHERE src='page'") == 1
      and one(c, "SELECT raw FROM bad_line") == b'{"v":1,"src":"journal","torn', st)
check("... the lost seq 5 is a journal.gap",
      one(c, "SELECT data FROM event WHERE kind='journal.gap'") is not None
      and json.loads(one(c, "SELECT data FROM event WHERE kind='journal.gap'"))["from_seq"] == 5)
check("... the relayed line is dated by its producer, not by the relay",
      json.loads(one(c, "SELECT data FROM event WHERE src='page'") or "{}") == {}
      and one(c, "SELECT t_ms FROM event WHERE src='page'") == T0)
check("... and spool.close finishes the file", one(c, "SELECT finished FROM source_cursor") == 1
      and one(c, "SELECT closed FROM boot WHERE src='journal'") == 1)
c.close()

# ==========================================================================================
# 3. Exactly once: a cursor reset and a rebuild give the same rows
# ==========================================================================================
root = new_root("exactly-once")
P = "p" * 32
spool_file(root, "ps-20261019T050000Z-" + P + ".jsonl",
           line("ps", P, 1, "server.start", T0, mono=1000, data={"pid": 4242, "version": "x"}),
           line("ps", P, 2, "arm", T0 + 1000, mono=2000, st={"armed": True, "en": True, "datum": False, "x": 1.5, "y": 2.5}),
           line("ps", P, 3, "refusal", T0 + 2000, mono=3000, msg="ZMC not connected", route="/api/jog", req=7),
           line("ps", P, 4, "counters", T0 + 3000, mono=4000, data={"delta": {"feeder:12|strokes_cmd": 3, "nozzle:1|vacuum_open_cmd": 2}}),
           line("ps", P, 5, "homing.done", T0 + 4000, mono=5000, data={"seconds": 41.5, "x_past_mm": 0.2}),
           line("ps", P, 6, "head.reset", T0 + 5000, mono=6000, data={"ok": True, "missing": [7]}),
           line("ps", P, 7, "safe_state", T0 + 6000, mono=7000, msg="Software STOP",
                st={"armed": False, "en": False, "datum": True}),
           line("ps", P, 8, "alive", T0 + 7000, mono=8000),
           line("ps", P, 9, "config.file_changed", T0 + 8000, mono=9000,
                data={"file": "vision-cal/active.json", "sha256": "ab" * 32, "body": {"top": "r2"},
                      "changes": [{"path": "top", "old": "r1", "new": "r2"}]}),
           line("ps", P, 10, "setting.changed", T0 + 9000, mono=10000, data={"key": "backup_mirror_dir", "value": "E:\\\\"}),
           line("ps", P, 11, "setting.changed", T0 + 8500, mono=9500, data={"key": "backup_mirror_dir", "value": "older"}))
J = "j" * 32
spool_file(root, "journal-20261019T050000Z-" + J + ".jsonl",
           line("page", "m-evt-1", 0, "measurement", T0 + 100,
                data={"uid": "rep-1", "kind": "repeat_test", "outcome": "done", "max_um": 12.5, "label": "X 100"}),
           line("page", "m-evt-2", 0, "measurement", T0 + 200,
                data={"uid": "rep-1", "kind": "repeat_test", "outcome": "done", "max_um": 99}),
           line("page", "n-evt-1", 0, "note", T0 + 300, msg="نازل ۳ گیر کرد؛ كيس عوض شد و دیگر نمی‌لرزد"))
conn = opened(root)
FIXED = NOW + 60_000
drain(conn, root, t_ms=FIXED)
first = snapshot(conn)
check("alive is tracked, not stored", one(conn, "SELECT COUNT(*) FROM event WHERE kind='alive'") == 0
      and one(conn, "SELECT last_seq FROM boot WHERE src='ps'") == 11)
check("server.start fills the boot's pid and info", one(conn, "SELECT pid FROM boot WHERE src='ps'") == 4242)
check("st fills armed, gantry_enabled, datum_set, x, y",
      conn.execute("SELECT armed, gantry_enabled, datum_set, x_mm, y_mm FROM event WHERE kind='arm'").fetchone()
      == (1, 1, 0, 1.5, 2.5))
check("route and req are kept", conn.execute("SELECT route, req FROM event WHERE kind='refusal'").fetchone() == ("/api/jog", 7))
check("homing.done writes a homing measurement and counts a homing",
      one(conn, "SELECT COUNT(*) FROM measurement WHERE kind='homing'") == 1
      and one(conn, "SELECT total FROM v_usage WHERE item='gantry' AND metric='homings'") == 1)
check("head.reset with a nozzle missing is a warning and counts a reset",
      one(conn, "SELECT severity FROM event WHERE kind='head.reset'") == "warning"
      and one(conn, "SELECT total FROM v_usage WHERE item='head' AND metric='resets'") == 1)
check("a safe state counts a stop", one(conn, "SELECT total FROM v_usage WHERE item='machine' AND metric='stops'") == 1)
check("config.file_changed fills config_snapshot, param_change and vcal_activation",
      one(conn, "SELECT COUNT(*) FROM config_snapshot") == 1 and one(conn, "SELECT new FROM param_change") == '"r2"'
      and conn.execute("SELECT kind, record_id, previous_id FROM vcal_activation").fetchone() == ("top", "r2", "r1"))
check("setting keeps the latest by time, not by arrival",
      json.loads(one(conn, "SELECT value FROM setting WHERE key='backup_mirror_dir'")) == "E:\\\\")
check("one measurement per uid, however many events carry it",
      one(conn, "SELECT COUNT(*) FROM measurement WHERE uid='rep-1'") == 1
      and one(conn, "SELECT max_um FROM measurement WHERE uid='rep-1'") == 12.5)
conn.execute("DELETE FROM source_cursor")
st = drain(conn, root, t_ms=FIXED)
check("re-ingest after a cursor reset inserts nothing", st.get("events", 0) == 0 and st.get("derived", 0) == 0, st)
check("... and every table is identical", snapshot(conn) == first,
      [t for t in first if snapshot(conn)[t] != first[t]])
conn.close()
os.remove(os.path.join(root, "smt.db"))
for ext in ("-wal", "-shm"):
    if os.path.exists(os.path.join(root, "smt.db" + ext)):
        os.remove(os.path.join(root, "smt.db" + ext))
conn = opened(root)
drain(conn, root, t_ms=FIXED)
rebuilt = snapshot(conn)
check("a database rebuilt from the spools has the same rows", rebuilt == first,
      [t for t in first if rebuilt.get(t) != first[t]])

# Search: Persian digits, Arabic yeh and kaf, ZWNJ
def found(q):
    return one(conn, "SELECT COUNT(*) FROM event WHERE search LIKE '%' || ? || '%'", js.normalize_search(q))


check("Persian search finds 'نازل 3' from 'نازل ۳'", found("نازل 3") == 1 and found("نازل ۳") == 1)
check("... Arabic kaf and yeh match Persian (كيس / کیس)", found("کیس") == 1 and found("كيس") == 1)
check("... ZWNJ does not matter (نمی‌لرزد / نمیلرزد)", found("نمیلرزد") == 1 and found("نمی\u200cلرزد") == 1)
check("... Arabic-Indic digits too (٣)", found("نازل ٣") == 1)
check("... and a refusal is found by its cause's Persian title", found("کنترلر ZMC وصل نیست") == 1)
check("normalize_search lower-cases and maps digits",
      js.normalize_search("ZMC ۱۲٣ يك\u200cي") == "zmc 123 یکی")
conn.close()

# ==========================================================================================
# 4. A subprocess ingester SIGKILLed 20 times while ingesting 20,000 lines
# ==========================================================================================
root = new_root("kill")
for name, boot in (("ps-20261019T050000Z-" + "1" * 32 + ".jsonl", "1" * 32), ("ps-20261019T060000Z-" + "2" * 32 + ".jsonl", "2" * 32)):
    with open(os.path.join(root, "spool", name), "wb") as f:
        f.write(b"".join(line("ps", boot, i, "counters", T0 + i * 10, mono=i * 10,
                              data={"delta": {"feeder:1|strokes_cmd": 1}}) for i in range(1, 10_001)))
rng = random.Random(20261019)
interrupted, kills = 0, 0
child = [sys.executable, "-I", os.path.abspath(__file__), "--child", root, "8192"]
for k in range(20):
    p = subprocess.Popen(child, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    ready = p.stdout.readline()
    time.sleep(rng.uniform(0.0, 0.03))
    p.kill()
    p.wait()
    p.stdout.close()
    kills += 1
    c = sqlite3.connect(os.path.join(root, "smt.db"))
    try:
        n = c.execute("SELECT COUNT(*) FROM event WHERE kind='counters'").fetchone()[0]
    except sqlite3.Error:
        n = -1
    c.close()
    if ready.startswith(b"ready") and 0 <= n < 20_000:
        interrupted += 1
done = subprocess.run(child, capture_output=True, timeout=300)
c = sqlite3.connect(os.path.join(root, "smt.db"))
n = c.execute("SELECT COUNT(*) FROM event WHERE kind='counters'").fetchone()[0]
distinct = c.execute("SELECT COUNT(*) FROM (SELECT DISTINCT src, boot, seq FROM event WHERE src<>'derived')").fetchone()[0]
usage = c.execute("SELECT total FROM v_usage WHERE item='feeder:1' AND metric='strokes_cmd'").fetchone()
gaps = c.execute("SELECT COUNT(*) FROM event WHERE kind IN ('journal.gap', 'journal.bad_line')").fetchone()[0]
c.close()
check("20 SIGKILLs, %d of them mid-ingest, then a clean run: exactly 20,000 events" % interrupted,
      done.returncode == 0 and n == 20_000 and interrupted >= 10, (done.returncode, n, interrupted, done.stderr[-300:]))
check("... 0 duplicates, and the usage projection counted each line once",
      distinct == 20_000 and usage is not None and usage[0] == 20_000 and gaps == 0, (distinct, usage, gaps))

# ==========================================================================================
# 5. A lost WAL: the main file alone re-ingests to the full count
# ==========================================================================================
root = new_root("lost-wal")
L = "4" * 32
with open(os.path.join(root, "spool", "ps-20261019T050000Z-" + L + ".jsonl"), "wb") as f:
    f.write(b"".join(line("ps", L, i, "counters", T0 + i, data={"delta": {"feeder:2|strokes_cmd": 1}})
                     for i in range(1, 3001)))
conn = opened(root)
conn.execute("PRAGMA wal_autocheckpoint=0")
js.ingest_once(conn, root, root, read_max=100_000)
conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
midway = one(conn, "SELECT COUNT(*) FROM event")
drain(conn, root)
check("the live database has every line", one(conn, "SELECT COUNT(*) FROM event") == 3000 and 0 < midway < 3000, midway)
copy_root = os.path.join(TMP, "lost-wal-copy")
os.makedirs(copy_root)
shutil.copyfile(os.path.join(root, "smt.db"), os.path.join(copy_root, "smt.db"))    # no -wal
conn.close()
c2 = opened(copy_root)
before = one(c2, "SELECT COUNT(*) FROM event")
drain(c2, root)
check("a copy without its WAL holds the checkpoint (%d) and re-ingests to 3000, once each" % before,
      before == midway and one(c2, "SELECT COUNT(*) FROM event") == 3000
      and one(c2, "SELECT total FROM v_usage WHERE item='feeder:2'") == 3000)
c2.close()

# ==========================================================================================
# 6. Torn tails, fused lines, finished files, unknown kinds, gaps, clock jumps
# ==========================================================================================
root = new_root("torn")
conn = opened(root)
A, N = "a" * 32, "n" * 32
newest = spool_file(root, "ps-20261019T070000Z-" + N + ".jsonl", line("ps", N, 1, "note", T0, msg="n1"))
half = line("ps", N, 2, "note", T0 + 1, msg="the second line")
with open(newest, "ab") as f:
    f.write(half[:25])
drain(conn, root)
check("a torn tail waits for its newline", one(conn, "SELECT COUNT(*) FROM event WHERE boot=?", N) == 1
      and one(conn, "SELECT COUNT(*) FROM bad_line") == 0
      and one(conn, "SELECT off FROM source_cursor WHERE source LIKE 'ps-20261019T07%'") == os.path.getsize(newest) - 25)
with open(newest, "ab") as f:
    f.write(half[25:])
drain(conn, root)
check("... and is read once it ends", one(conn, "SELECT COUNT(*) FROM event WHERE boot=?", N) == 2)

l3, l4 = line("ps", A, 3, "note", T0 + 3), line("ps", A, 4, "note", T0 + 4)
fused = l3[:-1] + l4[:-1]
torn = line("ps", A, 6, "note", T0 + 6)[:30]
old_name = "ps-20261019T060000Z-" + A + ".jsonl"
spool_file(root, old_name, line("ps", A, 1, "note", T0 + 1, st={"armed": False}), line("ps", A, 2, "note", T0 + 2),
           fused + b"\n", line("ps", A, 5, "note", T0 + 5), torn, mtime_ago_s=600)
drain(conn, root, t_ms=int(time.time() * 1000))
check("a crashed writer's file is not finished before another file of its producer grows after it is seen",
      one(conn, "SELECT finished FROM source_cursor WHERE source=?", old_name) == 0
      and one(conn, "SELECT COUNT(*) FROM bad_line WHERE source=?", old_name) == 1)
spool_file(root, os.path.basename(newest), line("ps", N, 3, "note", T0 + 3, msg="the live server writes on"))
drain(conn, root, t_ms=int(time.time() * 1000))
check("... nor before it has been idle 10 s by the ingester's monotonic clock",
      one(conn, "SELECT finished FROM source_cursor WHERE source=?", old_name) == 0)
MONO[0] += js.FINISH_IDLE_MS
drain(conn, root, t_ms=int(time.time() * 1000))
rows = conn.execute("SELECT raw, reason FROM bad_line WHERE source=? ORDER BY off", (old_name,)).fetchall()
check("a fused line goes to bad_line with its bytes", len(rows) == 2 and rows[0][0] == fused and "not JSON" in rows[0][1], rows)
check("a finished file's torn tail goes to bad_line with its bytes", len(rows) == 2 and rows[1][0] == torn
      and "torn" in rows[1][1])
check("... each with a journal.bad_line event",
      one(conn, "SELECT COUNT(*) FROM event WHERE kind='journal.bad_line' AND src='derived'") == 2)
check("... the lines the fusion lost show as a journal.gap 3..4",
      json.loads(one(conn, "SELECT data FROM event WHERE kind='journal.gap'"))
      == {"src": "ps", "boot": A, "from_seq": 3, "to_seq": 4, "missing": 2})
check("... and the superseded, idle file is finished",
      one(conn, "SELECT finished FROM source_cursor WHERE source=?", old_name) == 1
      and one(conn, "SELECT off FROM source_cursor WHERE source=?", old_name) == os.path.getsize(os.path.join(root, "spool", old_name)))
check("the newest file of a producer is never finished by age",
      one(conn, "SELECT finished FROM source_cursor WHERE source LIKE 'ps-20261019T07%'") == 0)
torn_off = os.path.getsize(os.path.join(root, "spool", old_name)) - len(torn)
spool_file(root, old_name, line("ps", A, 6, "note", T0 + 6)[30:],
           line("ps", A, 7, "note", T0 + 7, msg="its writer was alive after all"))
st = drain(conn, root, t_ms=int(time.time() * 1000))
check("a finished file that grows is read on, never skipped",
      st.get("reopened") == 1 and one(conn, "SELECT COUNT(*) FROM event WHERE boot=? AND seq=7", A) == 1
      and one(conn, "SELECT finished FROM source_cursor WHERE source=?", old_name) == 0
      and one(conn, "SELECT finished FROM boot WHERE boot=?", A) == 0, st)
check("... and the tail its finish called torn is read again whole once its line ended",
      one(conn, "SELECT COUNT(*) FROM event WHERE boot=? AND seq=6", A) == 1
      and one(conn, "SELECT COUNT(*) FROM bad_line WHERE source=? AND off=?", old_name, torn_off) == 0
      and one(conn, "SELECT COUNT(*) FROM event WHERE boot=? AND seq=?", "bad_line:" + old_name, torn_off) == 0
      and one(conn, "SELECT COUNT(*) FROM bad_line WHERE source=?", old_name) == 1)

U = "u" * 32
spool_file(root, "cam-20261019T050000Z-" + U + ".jsonl",
           line("cam", U, 1, "widget.spun", T0, mono=0, msg="something new"),
           line("cam", U, 2, "zmc.brand_new", T0 + 1000, mono=1000),
           line("cam", U, 3, "note", T0 + 12_000, mono=2000, msg="the wall clock ran ahead"),
           line("cam", U, 4, "note", T0 + 13_000, mono=3000),
           line("cam", U, 5, "note", T0 + 9_000, mono=4000, msg="and back"),
           line("cam", U, 6, "note", T0 + 9_000, mono=4000, subj="nozzle:13"),
           line("cam", U, 7, "counters", T0 + 9_000, mono=4000, data={"delta": {"feeder:81|strokes_cmd": 1}}))
drain(conn, root)
kinds = dict(conn.execute("SELECT kind, registered FROM event_kind WHERE kind IN ('widget.spun', 'zmc.brand_new')").fetchall())
check("an unknown kind is registered with registered=0 and its line is kept",
      kinds == {"widget.spun": 0, "zmc.brand_new": 0} and one(conn, "SELECT COUNT(*) FROM event WHERE kind='widget.spun'") == 1)
check("... in its prefix's category when that is one",
      one(conn, "SELECT category FROM event_kind WHERE kind='zmc.brand_new'") == "zmc"
      and one(conn, "SELECT category FROM event_kind WHERE kind='widget.spun'") == "system")
jumps = [json.loads(d)["jump_ms"] for (d,) in conn.execute("SELECT data FROM event WHERE kind='clock.jump' ORDER BY seq")]
check("a wall-vs-monotonic jump forward and back is a clock.jump each", jumps == [10_000, -5_000], jumps)
check("nozzle:13 and feeder:81 are bad lines, not new subjects",
      one(conn, "SELECT COUNT(*) FROM bad_line WHERE reason LIKE '%nozzle 1..12%' OR reason LIKE '%feeder 1..80%'") == 2)
before = snapshot(conn)
conn.execute("DELETE FROM source_cursor")
drain(conn, root, t_ms=int(time.time() * 1000))
after = snapshot(conn)
check("derived events and bad lines are found again, not twice, after a cursor reset",
      all(after[t] == before[t] for t in ("event", "bad_line", "usage_hour")),
      [t for t in before if after[t] != before[t]])
conn.close()

# A line longer than read_max, and one longer than the 1 MB limit
root = new_root("long")
conn = opened(root)
LG = "g" * 32
spool_file(root, "ps-20261019T050000Z-" + LG + ".jsonl",
           line("ps", LG, 1, "note", T0, data={"x": "y" * 20_000}),
           line("ps", LG, 2, "note", T0 + 1, data={"x": "z" * (js.MAX_LINE_BYTES + 5)}),
           line("ps", LG, 3, "note", T0 + 2))
drain(conn, root, read_max=4096)
check("a line longer than read_max is still read, and one over 1 MB is quarantined",
      one(conn, "SELECT COUNT(*) FROM event WHERE boot=?", LG) == 2
      and one(conn, "SELECT length(raw) FROM bad_line") == js.MAX_LINE_BYTES
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='journal.gap'") == 1)
conn.close()

# ==========================================================================================
# 7. PowerShell 5.1 lines
# ==========================================================================================
root = new_root("ps51")
conn = opened(root)
S = "5" * 32
ps51 = ("\ufeff" + '{"v":1,"src":"ps","boot":"' + S + '","seq":1,"t":"2026-10-19T05:00:00.000Z","t_ms":' + str(T0)
        + ',"mono_ms":81234,"off":210,"kind":"refusal","msg":"Target X=1 Y=2 is outside the soft limits \\u003c0..400\\u003e",'
        '"subj":"","route":"/api/move","req":12,"st":{"armed":true,"en":true,"datum":true,"x":391.38,"y":451.11},'
        '"data":{"when":"\\/Date(1760832451123)\\/","note":"it\\u0027s \\u0026 done"}}\r\n').encode("utf-8")
ps51b = ('{"v":1,"src":"ps","boot":"' + S + '","seq":2,"t":"x","t_ms":1.760832452123E12,"kind":"note","msg":"",'
         '"subj":"","data":{}}\r\n').encode("utf-8")
spool_file(root, "ps-20261019T050000Z-" + S + ".jsonl", ps51, ps51b)
drain(conn, root)
r = conn.execute("SELECT msg, data, cause, x_mm FROM event WHERE boot=? AND seq=1", (S,)).fetchone()
check("a PS 5.1 line (BOM, \\u003c escapes, \\/Date()\\/ in data, CRLF) is accepted",
      r is not None and r[0].endswith("<0..400>") and json.loads(r[1])["when"] == "/Date(1760832451123)/"
      and json.loads(r[1])["note"] == "it's & done" and r[2] == "soft_limit" and r[3] == 391.38, r)
check("... and a t_ms written as a float is a whole number", one(conn, "SELECT t_ms FROM event WHERE seq=2") == 1760832452123)
check("... with no bad line", one(conn, "SELECT COUNT(*) FROM bad_line") == 0)
conn.close()

# ==========================================================================================
# 8. Every message the server can refuse or stop with lands in a cause, not a fallback
# ==========================================================================================
SERVER = open(os.path.join(ROOT, "webui-server.ps1"), encoding="utf-8-sig").read()
SLINES = SERVER.split("\n")
STR = re.compile(r'"((?:[^"`]|`.)*)"')


def subst(s):
    """A PowerShell string's variables and subexpressions, replaced by '1'."""
    s = re.sub(r"\$\((?:[^()]|\([^()]*\))*\)", "1", s)
    s = re.sub(r"\$\{[^}]*\}", "1", s)
    s = re.sub(r"\$[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*(?:\[[^\]]*\])?", "1", s)
    return s.replace('`"', '"').replace("``", "`")


def arg_text(text):
    """The message an argument expression builds, its non-literal operands as '1'; None when
    the argument is a variable (its literals are collected where they are assigned)."""
    s = text.lstrip()
    if s.startswith('"'):
        m = STR.match(s)
        return subst(m.group(1)) if m else None
    if not s.startswith("("):
        return None
    depth, i, instr = 0, 0, False
    while i < len(s):
        ch = s[i]
        if instr:
            if ch == "`":
                i += 1
            elif ch == '"':
                instr = False
        elif ch == '"':
            instr = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                break
        i += 1
    expr, out, pos = s[1:i], [], 0
    for m in STR.finditer(expr):
        if expr[pos:m.start()].strip(" +"):
            out.append("1")
        out.append(subst(m.group(1)))
        pos = m.end()
    if not out:
        return None
    if expr[pos:].strip(" +)"):
        out.append("1")
    return "".join(out)


def calls(name):
    out = []
    for n, text in enumerate(SLINES, 1):
        if text.lstrip().startswith(("function ", "#")):
            continue
        for m in re.finditer(re.escape(name) + r"\s+", text):
            t = arg_text(text[m.end():])
            if t is not None:
                out.append((n, t))
    return out


def body(fname):
    i = next(k for k, t in enumerate(SLINES) if t.startswith("function " + fname))
    j = next(k for k in range(i + 1, len(SLINES)) if SLINES[k].startswith("}"))
    return [(k + 1, SLINES[k]) for k in range(i, j + 1)]


def assigned(pattern, lines_):
    rx, out = re.compile(pattern), []
    for n, text in lines_:
        for m in rx.finditer(text):
            t = arg_text(text[m.end():])
            if t:
                out.append((n, t))
    return out


ALL = list(enumerate(SLINES, 1))
refusals = calls("Send-Refusal")
safe = calls("Enter-SafeState")
# Plan step 12: the actuators' refusals are records made by New-ActuatorRefusal, and the route sends their text.
refusals += calls("New-ActuatorRefusal")
# The gantry move's stop reason is a variable, assigned where the stop is taken (Stop-GantryMoveLate).
safe += assigned(r"\$stopReason\s*=\s*", ALL)
# Messages that reach Send-Refusal through a variable, collected where they are assigned.
refusals += assigned(r"\breturn\s+", body("Get-NozzleTravelProblem")) + assigned(r"\breturn\s+", body("Move-NozzleZ"))
refusals += assigned(r"\$r\.problem\s*=\s*", body("Read-CalibFile"))
refusals += assigned(r"\$errorMsg\s*=\s*", ALL)
head_fail = assigned(r"ok = \$false;.*?\bmsg\s*=\s*", body("Invoke-HeadInit"))
refusals += head_fail
safe += [(n, t) for n, t in head_fail if t.startswith("Stopped by the operator")]
# The homing cycle's errors reach both Enter-SafeState and Send-Refusal.
homing = assigned(r"(?<![\w.])\$?err\s*=\s*", ALL)
refusals += homing
safe += homing
bad_r = [(n, t) for n, t in refusals if js.classify_refusal(t) == js.REFUSAL_FALLBACK]
bad_s = [(n, t) for n, t in safe if js.classify_safe_state(t) == js.SAFE_STATE_FALLBACK]
for n, t in bad_r:
    print("      unclassified refusal, webui-server.ps1:%d: %s" % (n, t))
for n, t in bad_s:
    print("      unclassified safe state, webui-server.ps1:%d: %s" % (n, t))
check("found the server's messages (%d refusals, %d safe states)" % (len(refusals), len(safe)),
      len(refusals) >= 100 and len(safe) >= 20 and len(homing) >= 10, (len(refusals), len(safe), len(homing)))
check("every refusal message classifies to a cause other than refusal_other", not bad_r, len(bad_r))
check("every safe-state message classifies to a cause other than other", not bad_s, len(bad_s))
expect = {"Software STOP": "software_stop", "Operator disarmed": "operator_disarm",
          "Axis 1 following error 1 mm (limit 1 mm)": "following_error", "RACKING: Y1 and Y2 disagree by 1 mm (limit 1 mm)": "racking",
          "Y2 is no longer linked to Y1 (LINK_AXIS(2)=1)": "y2_unlinked", "Axis 1 alarm (AXISSTATUS=1: 1)": "axis_alarm",
          "Park: X did not arrive within 30 s": "move_timeout", "Stopped by the operator during homing.": "homing_failed",
          "Stopped by the operator during the head reset.": "head_reset_stopped",
          "ZMC connection lost - machine disarmed, datum cleared. No stop reached the ZMC: use the E-stop if the gantry is still moving.": "zmc_lost",
          "ZMC stopped answering - machine disarmed, datum cleared. The stop was sent to the ZMC as well, but it may not have reached it: use the E-stop if the gantry is still moving.": "zmc_not_answering",
          "ZMC program restarted (controller reboot?) - machine disarmed, datum cleared. Arm again.": "zmc_restarted",
          "Cycle fault: 1": "cycle_fault", "Head board restarted": "board_restarted", "Gantry board restarted": "board_restarted",
          "Console lost": "console_lost", "Sentinel STOP": "sentinel_stop", "Server error: 1": "server_error"}
got = {t: js.classify_safe_state(t) for t, _ in expect.items()}
check("the safe-state causes are the ones meant", got == expect, {t: c for t, c in got.items() if expect[t] != c})
check("every safe-state cause but the fallback has a rule (production-cycle plan step 5)",
      sorted(js.SAFE_STATE_CAUSES) == sorted(c for c, _ in js.SAFE_STATE_RULES), sorted(js.SAFE_STATE_CAUSES))

# Production-cycle plan step 5: every Enter-SafeState call names its cause as a quoted constant,
# a safe-state cause the store knows (never the fallback), and a literal reason the rules read
# as that same cause, so a row stored with data.cause and one re-read from its text agree.


def first_arg_end(s):
    """Where the first argument of a call ends in s (the text after the name), or None."""
    s0 = len(s) - len(s.lstrip())
    t = s[s0:]
    if t.startswith('"'):
        m = STR.match(t)
        return s0 + m.end() if m else None
    if t.startswith("("):
        depth, instr, i = 0, False, 0
        while i < len(t):
            ch = t[i]
            if instr:
                if ch == "`":
                    i += 1
                elif ch == '"':
                    instr = False
            elif ch == '"':
                instr = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    return s0 + i + 1
            i += 1
        return None
    m = re.match(r"\$[A-Za-z_][\w.:]*", t)
    return s0 + m.end() if m else None


named, unnamed = [], []
for n, text in enumerate(SLINES, 1):
    if text.lstrip().startswith(("function ", "#")):
        continue
    for m in re.finditer(r"Enter-SafeState\s+", text):
        rest = text[m.end():]
        end = first_arg_end(rest)
        c = re.match(r'\s+"([a-z0-9_]+)"', rest[end:]) if end is not None else None
        if c is None:
            unnamed.append((n, text.strip()))
        else:
            named.append((n, c.group(1), arg_text(rest)))
for n, t in unnamed:
    print("      Enter-SafeState without a quoted cause, webui-server.ps1:%d: %s" % (n, t))
bad_c = [(n, c) for n, c, _ in named if c not in js.SAFE_STATE_CAUSES]
bad_t = [(n, c, t, js.classify_safe_state(t)) for n, c, t in named if t is not None and js.classify_safe_state(t) != c]
check("every Enter-SafeState call names its cause as a quoted constant", len(named) >= 17 and not unnamed,
      (len(named), unnamed))
check("... a safe-state cause the store knows, never 'other'", not bad_c, bad_c)
check("... and a literal reason the rules read as the same cause", not bad_t, bad_t)
check("... the three ZMC losses among them",
      {"zmc_lost", "zmc_not_answering", "zmc_restarted"} <= {c for _, c, _ in named}, sorted({c for _, c, _ in named}))
sample = {"Machine is DISARMED - arm first": "arm_gate", "ZMC not connected": "zmc_down",
          "No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.": "gantry_state",
          "X- soft limit (1 mm from datum)": "soft_limit", "Busy: homing in progress": "busy",
          "Nozzle down: 3 (5 mm) - raise it before moving the gantry more than 2 mm": "nozzle_down",
          "Calibration file unreadable - not replaced; there is no nozzle-calibration.json.bak to go back to": "calib_file",
          "The head reset cannot hear the boards' reports: UDP 1 is not bound on this PC (1). Nothing was sent to the head board.": "board_reports_unbound",
          "Head reset NOT done. The reset command 101w did not leave this PC (no reason was given), so the head board was not asked to reset. Nothing the head board reported in this wait is taken for that reset's answer.": "head_link",
          "The head board did not report its reset within 30 s (is 192.168.2.106 on Ethernet 2?). The reset command 101w did not leave this PC (no reason was given), so the head board was not asked to reset.": "head_link",          "A gantry move is still being checked - wait for it to finish": "gantry_state",
          "The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: Gantry move ended off target by 3 pulses (X 3, Y 0 pulses from the target).": "gantry_state",
          "The X profile was not written: ZMC refused SPEED=10 (rc 3). No MOVE was sent, and no target was recorded.": "zmc_refused",
          "The Y profile was not written: ZMC not answering: DECEL=5 got no return code. No MOVE was sent, and no target was recorded.": "zmc_down",
          "The Y MOVE was not sent: ZMC refused BASE(1) (rc 1). Both axes were cancelled, and CANCEL's answer is not read. The X axis may have moved before that CANCEL, so its position was not confirmed. The target was not recorded.": "zmc_refused",
          "Something nobody wrote yet": "refusal_other"}
# Production-cycle plan step 13 (CLASSIFIER_VERSION 11): every text the Z belief, the Z-down gate, the board gate and the Z timing
# measurement can send, grouped as the server's texts say. Each is a text the server builds, copied as it reads.
sample13 = {
          "Gantry moving - Z down waits for it to stop. Nothing was sent.": "gantry_state",
          "ZMC not connected - Z down waits until the gantry's state can be read. Nothing was sent.": "zmc_down",
          "Feeder stroke still running - Z down waits until it has finished. Nothing was sent.": "z_down_wait",
          "Nozzle down: 3 (33 mm) - the feeders, the conveyor, the clamp and the rail wait until every nozzle is raised. Nothing was sent.": "nozzle_down",
          "Nozzle down: 3 (raise not sent, last height 33 mm) - raise it before moving the gantry more than 2 mm": "nozzle_down",
          "Nozzle down: 3 (moving, 0 mm) - raise it before moving the gantry more than 2 mm in total (1.5 mm already moved since then)": "nozzle_down",
          "Z timing refused: nozzle 13 is not fitted. Nothing was sent.": "z_timing",
          "Z timing refused: nozzle 2 has no known height, because it has not been homed. Reset first. Nothing was sent.": "z_timing",
          "Z timing refused: the depth must be above 0 and no deeper than 42 mm. Nothing was sent.": "z_timing",
          "Z timing refused: this PC does not hear the boards' reports on UDP 6666, so the head board's answers would not be seen. Nothing was sent.": "z_timing",
          "Z timing refused: the gantry is moving, or its state cannot be read. Nothing was sent.": "z_timing",
          "Z timing stopped: the Z frame did not leave this PC, so nothing was timed. Nothing more was sent.": "z_timing",
          "Z timing stopped half-way: the nozzle was left at 3.3 mm, not raised. Head board command not delivered: x. Nothing was sent.": "z_timing",
          "A STOP is being carried out - nothing was sent.": "stop_pending",
          "A STOP halted the machine - arm again before anything is switched on or moved. Nothing was sent.": "stop_halted"}
got13 = {t: js.classify_refusal(t) for t in sample13}
check("the step-13 texts group as the server means them (the Z belief, the gates and the measurement)", got13 == sample13,
      {t: c for t, c in got13.items() if sample13[t] != c})
got = {t: js.classify_refusal(t) for t in sample}
check("the refusal groups are the ones meant, and an unknown text keeps refusal_other", got == sample,
      {t: c for t, c in got.items() if sample[t] != c})

# ==========================================================================================
# 9. Fault codes only where exact: 902 and 203, never 102
# ==========================================================================================
root = new_root("faults")
conn = opened(root)
F = "f" * 32
spool_file(root, "ps-20261019T050000Z-" + F + ".jsonl",
           line("ps", F, 1, "stop.software", T0, data={"via": "api/stop", "frames": ["RAPIDSTOP(2)"]}),
           line("ps", F, 2, "stop.software", T0 + 1, data={"via": "homing_watch_stop"}),
           line("ps", F, 3, "stop.software", T0 + 2, data={"via": "homing_watch_disarm"}),
           line("ps", F, 4, "stop.software", T0 + 3),
           line("ps", F, 5, "safe_state", T0 + 4, msg="Axis X following error 2.5 mm (limit 1 mm)"),
           line("ps", F, 6, "safe_state", T0 + 5, msg="Axis X alarm (AXISSTATUS=2: following error)"),
           line("ps", F, 7, "zmc.connection_lost", T0 + 6, data={"gantry_was_enabled": True}),
           line("ps", F, 8, "zmc.not_answering", T0 + 7, data={"gantry_was_enabled": False}),
           line("ps", F, 9, "refusal", T0 + 8, msg="ZMC not connected", data={"via": "api/stop"}),
           line("ps", F, 10, "safe_state", T0 + 9, msg="Operator disarmed"),
           line("ps", F, 11, "safe_state", T0 + 10, msg="A reason nobody anticipated"))
drain(conn, root)
codes = dict(conn.execute("SELECT seq, fault_code FROM event WHERE boot=?", (F,)).fetchall())
check("902 only for stop.software via api/stop or homing_watch_stop; 203 only for following_error",
      codes == {1: 902, 2: 902, 3: None, 4: None, 5: 203, 6: None, 7: None, 8: None, 9: None, 10: None, 11: None}, codes)
check("no ZMC event carries 102 or any code",
      one(conn, "SELECT COUNT(*) FROM event WHERE kind LIKE 'zmc.%' AND fault_code IS NOT NULL") == 0
      and one(conn, "SELECT COUNT(*) FROM event WHERE fault_code=102") == 0)
sev = dict(conn.execute("SELECT seq, severity FROM event WHERE boot=?", (F,)).fetchall())
check("a ZMC link loss is a warning, never a stop, whether or not the gantry was live",
      sev[7] == "warning" and sev[8] == "warning", sev)
check("a disarm is info in the ARM category and not a stop",
      conn.execute("SELECT category, cause, severity FROM event WHERE seq=10 AND boot=?", (F,)).fetchone()
      == ("arm", "operator_disarm", "info"))
check("an unanticipated safe state keeps cause 'other', still a stop",
      conn.execute("SELECT cause, severity FROM event WHERE seq=11 AND boot=?", (F,)).fetchone() == ("other", "stop"))
check("v_stop lists stops and leaves out the stop.software requests",
      one(conn, "SELECT COUNT(*) FROM v_stop WHERE kind='stop.software'") == 0
      and one(conn, "SELECT COUNT(*) FROM v_stop") == 3
      and one(conn, "SELECT COUNT(*) FROM v_stop WHERE kind LIKE 'zmc.%'") == 0)

# Reclassification when the classifier version changes
stops_before = one(conn, "SELECT total FROM v_usage WHERE item='machine' AND metric='stops'")
conn.execute("UPDATE event SET cause='refusal_other', search='' WHERE kind='refusal'")
conn.execute("UPDATE event SET cause='other' WHERE kind='safe_state' AND seq=5")
conn.execute("UPDATE meta SET value='0' WHERE key='classifier_version'")
changed = js.reclassify(conn)
check("a changed classifier_version re-applies the rules to stored rows",
      changed == 2 and one(conn, "SELECT cause FROM event WHERE kind='refusal'") == "zmc_down"
      and one(conn, "SELECT cause FROM event WHERE seq=5 AND boot=?", F) == "following_error"
      and one(conn, "SELECT value FROM meta WHERE key='classifier_version'") == str(js.CLASSIFIER_VERSION), changed)
check("... rebuilds machine|stops to the same total, and is a no-op the second time",
      one(conn, "SELECT total FROM v_usage WHERE item='machine' AND metric='stops'") == stops_before
      and js.reclassify(conn) == 0)
conn.close()

# The head reset's refusal when this PC cannot hear the boards' reports on UDP 6666
# (webui-server.ps1, Invoke-HeadInit; production-cycle plan step 8). A rule that names it is a
# classifier change: a row stored before it reads refusal_other until CLASSIFIER_VERSION goes up
# and reclassify() runs, which is what this checks.
# Merge of the journal and production-cycle tracks: this block was written for the journal track's own cause for the same
# condition, head_reports_unheard, a rule that covered the head reset's refusal alone. The one name kept is board_reports_unbound
# (the production-cycle track's, whose rule also covers Reset, /api/head/z-home and the armed variant, and whose texts are tested
# below under step 8), so the checks here moved to it: the same input, and the same expected classification, a refusal and a
# warning. Neither name had shipped, so no stored row carries the old one; the block ends with a check that it is gone.
HEAD_UNHEARD = ("The head reset cannot hear the boards' reports: UDP 6666 is not open on this PC "
                "(Only one usage of each socket address is normally permitted). "
                "Close the program that holds the port, then press Reset again.")
check("the head reset's refusal for a held report port is board_reports_unbound, a refusal and a warning",
      js.classify_refusal(HEAD_UNHEARD) == "board_reports_unbound"
      and js.CAUSE_INFO["board_reports_unbound"][:2] == ("refusal", "warning"), js.classify_refusal(HEAD_UNHEARD))
root = new_root("head-unheard")
conn = opened(root)
U = "e" * 32
spool_file(root, "ps-20261019T060000Z-" + U + ".jsonl",
           line("ps", U, 1, "server.start", T0, data={"pid": 9}),
           line("ps", U, 2, "refusal", T0 + 1000, msg=HEAD_UNHEARD, route="/api/head/z-home", req=3))
drain(conn, root)
check("... stored as a refusal with that cause and the warning severity",
      conn.execute("SELECT category, cause, severity FROM event WHERE kind='refusal' AND boot=?", (U,)).fetchone()
      == ("refusal", "board_reports_unbound", "warning"))
conn.execute("UPDATE event SET cause='refusal_other', severity='notice' WHERE kind='refusal' AND boot=?", (U,))
conn.execute("UPDATE meta SET value='5' WHERE key='classifier_version'")
check("... a row stored under version 5 reads refusal_other, and the version bump re-classifies it",
      js.reclassify(conn) == 1
      and conn.execute("SELECT cause, severity FROM event WHERE kind='refusal' AND boot=?", (U,)).fetchone()
      == ("board_reports_unbound", "warning"))
# The journal track's name is gone from the store: not a cause, not a rule, and no stored row carries it.
check("... and the journal track's head_reports_unheard is not a cause or a rule any more (one name, board_reports_unbound)",
      "head_reports_unheard" not in js.CAUSE_INFO and not [c for c in (r[0] for r in js.REFUSAL_RULES) if c == "head_reports_unheard"]
      and one(conn, "SELECT COUNT(*) FROM event WHERE cause='head_reports_unheard'") == 0
      and sum(1 for c, _, _, _ in js.CAUSES if c == "board_reports_unbound") == 1
      and sum(1 for c, _ in js.REFUSAL_RULES if c == "board_reports_unbound") == 1,
      [r for r in js.REFUSAL_RULES if "unheard" in r[0]])
# The 0201 track's name for the same condition is gone too (merge of the 0201 track): its commit had added the cause head_reports
# and a rule on "The head reset cannot hear the boards' reports", which is the text HEAD_UNHEARD above carries; that text is
# classified by board_reports_unbound's rule (checked above), so nothing it covered is lost, and no stored row carries the name.
check("... and the 0201 track's head_reports is not a cause or a rule any more either (still one name, board_reports_unbound)",
      "head_reports" not in js.CAUSE_INFO and not [c for c in (r[0] for r in js.REFUSAL_RULES) if c == "head_reports"]
      and one(conn, "SELECT COUNT(*) FROM event WHERE cause='head_reports'") == 0
      and js.classify_refusal("The head reset cannot hear the boards' reports") == "board_reports_unbound",
      [r for r in js.REFUSAL_RULES if "head_reports" == r[0]])
conn.close()

# One STOP pressed during a homing cycle: the homing watch's software stop, then the homing
# route's own safe state for the same press, which the server marks follows_stop. One stop.
root = new_root("follows-stop")
conn = opened(root)
G = "g" * 32
spool_file(root, "ps-20261019T050000Z-" + G + ".jsonl",
           line("ps", G, 1, "safe_state", T0, msg="Software STOP", data={"follows_stop": False}, route="/api/datum/home", req=7),
           line("ps", G, 2, "stop.software", T0 + 1, data={"via": "homing_watch_stop", "path": "/api/stop"},
                route="/api/datum/home", req=7),
           line("ps", G, 3, "safe_state", T0 + 2, msg="Stopped by the operator during the head reset.",
                data={"follows_stop": True}, route="/api/datum/home", req=7),
           line("ps", G, 4, "safe_state", T0 + 3, msg="Stopped by the operator during homing.",
                data={"follows_stop": True}, route="/api/datum/home", req=9),
           line("ps", G, 5, "safe_state", T0 + 4, msg="Stopped by the operator during homing.", route="/api/datum/home", req=11))
drain(conn, root)
rows = conn.execute("SELECT seq, cause, severity, fault_code FROM event WHERE boot=? ORDER BY seq", (G,)).fetchall()
check("a safe state that follows a stop already taken keeps its cause, as a warning and never a stop",
      rows == [(1, "software_stop", "stop", None), (2, None, "stop", 902), (3, "head_reset_stopped", "warning", None),
               (4, "homing_failed", "warning", None), (5, "homing_failed", "stop", None)], rows)
check("... so one press is one row in v_stop and one in machine|stops (the unmarked one is still a stop)",
      [s for (s,) in conn.execute("SELECT msg FROM v_stop ORDER BY t_ms")]
      == ["Software STOP", "Stopped by the operator during homing."]
      and one(conn, "SELECT total FROM v_usage WHERE item='machine' AND metric='stops'") == 2)
conn.execute("UPDATE meta SET value='0' WHERE key='classifier_version'")
js.reclassify(conn)
check("... and a reclassification gives the same severities and the same machine|stops",
      conn.execute("SELECT seq, cause, severity, fault_code FROM event WHERE boot=? ORDER BY seq", (G,)).fetchall() == rows
      and one(conn, "SELECT total FROM v_usage WHERE item='machine' AND metric='stops'") == 2)
conn.close()

# Merge of the journal track into the production-cycle track: what a STOP through the second stop door (cause sentinel_stop, route
# /stop, request 0) does to the stop count. It is pinned as the state of the record TODAY, for two cases the merge makes visible,
# and it is an open decision for the owner (docs/JOURNAL.md merge note "the stop count", docs/SAFETY-RESIDUALS.md 2026-10-21 merge
# entry). Whoever settles it changes these expectations together with the rule, in the same commit; until then they say what is true.
#   (1) The launcher's window close POSTs a STOP to the door and then disarms: the door's STOP is a stop row, the disarm
#       (operator_disarm, an info row) is none. So an ordinary close of the window counts one stop, armed or not; the journal
#       track's own close (the disarm alone) counted none. (2) A STOP the page sends while the door listens is the door's carry-out
#       and /api/stop's own: two stop rows for one press.
for name, rows_, want in (
        ("window-close", [("safe_state", "Software STOP", {"cause": "sentinel_stop", "follows_stop": False}, "/stop", 0),
                          ("stop.software", "Software STOP: stop frames sent, none acknowledged.", {"via": "sentinel", "path": "/stop"}, "/stop", 0),
                          ("safe_state", "Operator disarmed", {"cause": "operator_disarm", "follows_stop": False}, "/api/arm", 5)], 1),
        ("press-with-door", [("safe_state", "Software STOP", {"cause": "sentinel_stop", "follows_stop": False}, "/stop", 0),
                             ("stop.software", "Software STOP: stop frames sent, none acknowledged.", {"via": "sentinel", "path": "/stop"}, "/stop", 0),
                             ("safe_state", "Software STOP", {"cause": "software_stop", "follows_stop": False}, "/api/stop", 12),
                             ("stop.software", "Software STOP: stop frames sent, none acknowledged.", {"via": "api/stop", "path": "/api/stop"}, "/api/stop", 12)], 2),
        ("disarm-only", [("safe_state", "Operator disarmed", {"cause": "operator_disarm", "follows_stop": False}, "/api/arm", 5)], 0)):
    root = new_root("door-count-" + name)
    conn = opened(root)
    G = "g" * 32
    spool_file(root, "ps-20261019T050000Z-" + G + ".jsonl",
               *[line("ps", G, i, k_, T0 + i, msg=m_, data=d_, route=route_, req=req_) for i, (k_, m_, d_, route_, req_) in enumerate(rows_, 1)])
    drain(conn, root)
    got_v = one(conn, "SELECT COUNT(*) FROM v_stop")
    got_u = (conn.execute("SELECT total FROM v_usage WHERE item='machine' AND metric='stops'").fetchone() or [0])[0]
    check("the stop count, " + name + ": v_stop and machine|stops are both " + str(want) + " (open decision: docs/JOURNAL.md, the stop count)",
          got_v == want and got_u == want, (got_v, got_u))
    conn.close()

# data.cause (production-cycle plan step 5): the server names its safe state's cause, and the
# store prefers it to the rules; an absent, unknown, refusal or 'other' cause leaves the rules.
root = new_root("data-cause")
conn = opened(root)
K = "d" * 32
spool_file(root, "ps-20261019T050000Z-" + K + ".jsonl",
           line("ps", K, 1, "safe_state", T0, msg="A reason the rules do not know", data={"cause": "zmc_lost"}),
           line("ps", K, 2, "safe_state", T0 + 1, msg="Operator disarmed", data={"cause": "other"}),
           line("ps", K, 3, "safe_state", T0 + 2, msg="Park: X did not arrive within 30 s", data={"cause": "nonsense"}),
           line("ps", K, 4, "safe_state", T0 + 3, msg="RACKING: Y1 and Y2 disagree by 1 mm", data={"cause": "arm_gate"}),
           line("ps", K, 5, "safe_state", T0 + 4, msg="Something else", data={"cause": "following_error"}),
           line("ps", K, 6, "safe_state", T0 + 5, msg="Axis 0 following error 4 mm (limit 3 mm)", data={"cause": "axis_alarm"}),
           line("ps", K, 7, "safe_state", T0 + 6, msg="Software STOP", data={"cause": "software_stop", "frames": [
               {"f": "106r head", "ms": 0.05, "ok": True}, {"f": "RAPIDSTOP(2)", "ms": 1.3, "ok": None}]}),
           line("ps", K, 8, "safe_state", T0 + 7, msg="Operator disarmed", data={"cause": "operator_disarm"}),
           line("ps", K, 9, "zmc.not_answering", T0 + 8, data={"safe_state": True, "gantry_was_enabled": True}),
           line("ps", K, 10, "safe_state", T0 + 9, msg="ZMC stopped answering - machine disarmed", data={"cause": 7}))
drain(conn, root)
rows = conn.execute("SELECT seq, category, cause, severity, fault_code FROM event WHERE boot=? ORDER BY seq", (K,)).fetchall()
check("data.cause names a safe state's cause, and the rules read the reason when it is absent, unknown, a refusal's or 'other'",
      rows == [(1, "stop", "zmc_lost", "stop", None), (2, "arm", "operator_disarm", "info", None),
               (3, "stop", "move_timeout", "stop", None), (4, "stop", "racking", "stop", None),
               (5, "stop", "following_error", "stop", 203), (6, "stop", "axis_alarm", "stop", None),
               (7, "stop", "software_stop", "stop", None), (8, "arm", "operator_disarm", "info", None),
               (9, "zmc", None, "warning", None), (10, "stop", "zmc_not_answering", "stop", None)], rows)
check("... a zmc.* row after the stop it entered stays a warning, out of v_stop",
      one(conn, "SELECT COUNT(*) FROM v_stop WHERE kind LIKE 'zmc.%'") == 0
      and one(conn, "SELECT COUNT(*) FROM v_stop") == 7)
conn.execute("UPDATE event SET cause='other', fault_code=NULL WHERE boot=? AND kind='safe_state'", (K,))
conn.execute("UPDATE meta SET value='4' WHERE key='classifier_version'")
js.reclassify(conn)
# Version 5 was step 5's; step 8 (the board_reports_unbound rule) made it 6; step 8's review 2 (the head reset's
# "NOT done" text under head_link) made it 7; review 3 (the phrase under head_link wherever it stands) made it 8;
# step 9 (the two board-restart refusals, head_rebooted and gantry_board_restarted) made it 9; production-cycle step 12
# (zmc_refused, stop_pending and stop_halted, and the move_timeout text) made it 10; step 15 (the cycle_data rule, the
# first refusal rule, for the cycle-data routes) made it 12 (step 13 made it 11).
# Merging the journal track (whose head_reports_unheard rule had made it 6) into this one removed that rule and its cause, because
# the same condition is board_reports_unbound, and made it 13: above both sides' values, so a database stored under either
# re-classifies on its next start.
# Merging the 0201 track (version 5, whose head_reports rule was a third name for that same condition) into the merged app removed
# that rule and its cause too and made it 14: above both sides' values (13 and 5), so a database stored under either re-classifies
# on its next start. The pin below moved from 13 to 14 and is as exact as before.
# Production-cycle plan step 17 (the run_plan cause and its rule, for the four refusals of POST /api/run/check) made it 15: the pin
# moved from 14 to 15 and is as exact as before. Step 18 (the cycle executor's events: run.resumed, cycle.place, and a run.end that
# may say stopped or interrupted) made it 16: the pin moved from 15 to 16 and is as exact as before.
check("... and a reclassification from version 4 applies data.cause to rows already stored",
      conn.execute("SELECT seq, category, cause, severity, fault_code FROM event WHERE boot=? ORDER BY seq", (K,)).fetchall() == rows
      # 13, not 12: see the comment above. The merge of the journal and production-cycle tracks removed the journal track's
      # head_reports_unheard rule (its version 6), so the version had to end above both sides.
      # 14, not 13: the merge of the 0201 track then removed that track's head_reports rule (a third name for the same
      # condition, on its version 5) and the version had to end above both sides again (13 and 5).
      # 15, not 14: plan step 17 added the run_plan rule (a changed rule is a bump: old rows are re-classified).
      # 16, not 15: plan step 18 registered run.resumed and cycle.place and let a run.end say stopped or interrupted (no rule
      # changed: a stop the executor takes is cycle_fault, whose rule already existed; the version is bumped with the registry).
      # 17, not 16: plan step 19 added the run_busy and run_refused rules (the busy allowlist and the run routes).
      # 18, not 17: plan step 21 registered cycle.reject and gave run.resumed and cycle.place new titles (no rule changed; the version is
      # bumped with the registry, as at step 18, so a database stored under 17 is re-classified at its next start).
      and js.CLASSIFIER_VERSION == 18)
conn.close()

# Production-cycle plan step 8 (CLASSIFIER_VERSION 6): what the vendor boards said on UDP 6666.
# board.report and board.motion_token are registered kinds in the zmc category, info and warning,
# never a stop. The refusals for UDP 6666 not bound classify as board_reports_unbound, ahead of
# nozzle_down, and a reclassification from version 5 applies the rule to rows already stored as
# refusal_other. A record, not a safety function: a KK or a by is recorded and never acted on.
check("step 8: board.report and board.motion_token are registered, zmc, info and warning, with Persian titles",
      js.KIND_INFO.get("board.report", (None, None, ""))[:2] == ("zmc", "info")
      and js.KIND_INFO.get("board.motion_token", (None, None, ""))[:2] == ("zmc", "warning")
      and all(re.search(r"[\u0600-\u06FF]", js.KIND_INFO[k][2]) for k in ("board.report", "board.motion_token"))
      and "سرور هرگز به آن عمل نمی‌کند" in js.KIND_INFO["board.motion_token"][2],
      {k: js.KIND_INFO.get(k) for k in ("board.report", "board.motion_token")})
causes8 = {c: (of, sev, fa) for c, of, sev, fa in js.CAUSES}
check("step 8: board_reports_unbound is a refusal cause, a warning, whose title names port 6666",
      causes8.get("board_reports_unbound", (None, None, ""))[:2] == ("refusal", "warning")
      and "6666" in causes8["board_reports_unbound"][2], causes8.get("board_reports_unbound"))
unbound_texts = [
    "The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (Address already in use). "
    "Nothing was sent to the head board. Close the vendor's software, or any other program that holds UDP 6666; "
    "this server takes the port within a second of it being freed. Then press Reset again.",
    "Reset stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' "
    "reports, because UDP 6666 is not bound on this PC (Address already in use). Close the vendor's software, or "
    "any other program that holds that port; this server takes it within a second of it being freed. Then press Reset again.",
    "Reset stopped before anything moved, and the nozzles were not raised. The head reset cannot hear the boards' reports: 1",
    # Review of step 8: Reset that armed the machine before it found the port lost, and a listener that
    # holds the port but has stopped reading it. The same cause: the boards' reports cannot be heard.
    "Reset armed the machine, then stopped before anything moved, and the nozzles were not raised: the head reset cannot hear "
    "the boards' reports, because UDP 6666 is not bound on this PC (Address already in use). The machine stays armed with "
    "the gantry drives enabled; press Disarm if it is not to stay so.",
    "Reset armed the machine, then stopped before anything moved, and the nozzles were not raised. The machine stays armed "
    "with the gantry drives enabled; press Disarm if it is not to stay so. The gantry's datum was cleared; a completed Reset "
    "sets it again. The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (x).",
    "The head reset cannot hear the boards' reports: UDP 6666 is bound on this PC, but its listener has stopped reading it "
    "(the listener has not run for 3 s). Nothing was sent to the head board. If this does not clear within a few seconds, "
    "restart this server. Then try again."]
check("step 8: each refusal for UDP 6666 not heard classifies as board_reports_unbound",
      [js.classify_refusal(t) for t in unbound_texts] == ["board_reports_unbound"] * 6,
      [js.classify_refusal(t) for t in unbound_texts])
check("... and the armed one is not taken for an arm that did not take",
      js.classify_refusal("Reset armed the machine but the gantry is not live. x") == "arm_not_taken")
check("... and a nozzle left down still classifies as nozzle_down",
      js.classify_refusal("Reset stopped before the gantry moved. Nozzle 3 is not up: the head reset did not see it come up. 1") == "nozzle_down"
      and js.classify_refusal("Nozzle down: 3 (5 mm) - raise it before moving the gantry more than 2 mm") == "nozzle_down")
root = new_root("board-reports")
conn = opened(root)
R8 = "r" * 32
spool_file(root, "ps-20261020T050000Z-" + R8 + ".jsonl",
           line("ps", R8, 1, "board.report", T0, msg="The head board reported 'OK' (link_up).", subj="board:head",
                data={"board": "head", "kind": "link_up", "text": "OK", "ip": "192.168.2.116", "port": 2000, "seq": 1,
                      "at": "2026-10-20T05:00:00.000Z", "suppressed": 0}),
           line("ps", R8, 2, "board.motion_token", T0 + 1, msg="The gantry board sent 'KK' (start_request). Recorded only: this server never acts on it.",
                subj="board:gantry", data={"board": "gantry", "token": "KK", "kind": "start_request", "acted_on": False, "suppressed": 2}),
           line("ps", R8, 3, "board.report", T0 + 2, msg="The boards' reports cannot be heard: UDP 6666 is not bound (Address already in use).",
                subj="board:listener", data={"board": "listener", "kind": "listener_unbound", "port": 6666, "bind_error": "Address already in use"}),
           line("ps", R8, 4, "board.report", T0 + 3, msg="A sender that is neither board (192.168.1.50) sent 3 datagram(s) to UDP 6666; counted and ignored.",
                subj="board:foreign", data={"board": "foreign", "kind": "foreign", "n": 3, "ip": "192.168.1.50", "text": "x"}),
           line("ps", R8, 5, "refusal", T0 + 4, msg=unbound_texts[0]),
           line("ps", R8, 6, "refusal", T0 + 5, msg=unbound_texts[1]),
           line("ps", R8, 7, "refusal", T0 + 6, msg="Reset stopped before the gantry moved. Nozzle 3 is not up: 1"))
drain(conn, root)
rows8 = conn.execute("SELECT seq, kind, category, cause, severity, subject, fault_code FROM event WHERE boot=? ORDER BY seq", (R8,)).fetchall()
check("step 8: the board records are stored with their board as subject, in zmc, and none is a stop",
      rows8 == [(1, "board.report", "zmc", None, "info", "board:head", None),
                (2, "board.motion_token", "zmc", None, "warning", "board:gantry", None),
                (3, "board.report", "zmc", None, "info", "board:listener", None),
                (4, "board.report", "zmc", None, "info", "board:foreign", None),
                (5, "refusal", "refusal", "board_reports_unbound", "warning", None, None),
                (6, "refusal", "refusal", "board_reports_unbound", "warning", None, None),
                (7, "refusal", "refusal", "nozzle_down", "notice", None, None)], rows8)
check("... out of v_stop and machine|stops",
      one(conn, "SELECT COUNT(*) FROM v_stop") == 0
      and (conn.execute("SELECT total FROM v_usage WHERE item='machine' AND metric='stops'").fetchone() or (0,))[0] in (0, None))
conn.execute("UPDATE event SET cause='refusal_other', severity='notice', search='' WHERE boot=? AND kind='refusal'", (R8,))
conn.execute("UPDATE meta SET value='5' WHERE key='classifier_version'")
changed8 = js.reclassify(conn)
check("... and a reclassification from version 5 applies the new rule to rows stored as refusal_other",
      changed8 >= 3 and conn.execute("SELECT seq, kind, category, cause, severity, subject, fault_code FROM event WHERE boot=? ORDER BY seq",
                                     (R8,)).fetchall() == rows8
      # "13", not "12": the merge of the journal and production-cycle tracks made CLASSIFIER_VERSION 13 (see above)
      # "14", not "13": the merge of the 0201 track made it 14 (see above)
      # "15", not "14": production-cycle plan step 17 added the run_plan rule and made it 15 (see above)
      # "16", not "15": production-cycle plan step 18 registered the executor's kinds and made it 16 (see above)
      # "17", not "16": production-cycle plan step 19 added the run_busy and run_refused rules and made it 17 (see above)
      # "18", not "17": production-cycle plan step 21 registered cycle.reject and made it 18 (see above)
      and one(conn, "SELECT value FROM meta WHERE key='classifier_version'") == "18", changed8)
conn.close()

# ==========================================================================================
# 10. Usage: counters, reset markers, the gantry's enabled time
# ==========================================================================================
root = new_root("usage")
conn = opened(root)
C = "c" * 32
spool_file(root, "ps-20261019T050000Z-" + C + ".jsonl",
           line("ps", C, 1, "counters", T0 + 10 * 60_000, data={"delta": {"feeder:1|strokes_cmd": 5}}),
           line("ps", C, 2, "counters", T0 + H + 10 * 60_000, data={"delta": {"feeder:1|strokes_cmd": 7, "nozzle:4|z_down_cmd": 2}}),
           line("ps", C, 3, "counters", T0 + H + 40 * 60_000, data={"delta": {"feeder:1|strokes_cmd": 2}}),
           line("ps", C, 4, "counters", T0 + 2 * H + 5 * 60_000, data={"delta": {"feeder:1|strokes_cmd": 3}}))
spool_file(root, "journal-20261019T050000Z-" + C + ".jsonl",
           line("page", "maint-1", 0, "maintenance.action", T0 + H + 30 * 60_000,
                data={"item": "feeder:1", "metric": "strokes_cmd", "action": "reset", "note": "new feeder"}))
drain(conn, root)
row = conn.execute("SELECT total, since_reset, last_reset_ms FROM v_usage WHERE item='feeder:1' AND metric='strokes_cmd'").fetchone()
check("counters deltas reach v_usage", row is not None and row[0] == 17, row)
check("a reset marker counts since_reset from the reset's hour, and the lifetime total survives",
      row is not None and row[1] == 12 and row[2] == T0 + H + 30 * 60_000, row)
check("an item never reset has since_reset = total",
      conn.execute("SELECT total, since_reset, last_reset_ms FROM v_usage WHERE item='nozzle:4'").fetchone() == (2, 2, None))
check("the reset is kept as a maintenance action",
      conn.execute("SELECT item, metric, action, note FROM maintenance_action").fetchone()
      == ("feeder:1", "strokes_cmd", "reset", "new feeder"))

E, X, Z = "e" * 32, "x" * 32, "z" * 32
spool_file(root, "ps-20261019T051000Z-" + E + ".jsonl",
           line("ps", E, 1, "arm", T0 + 30 * 60_000, st={"armed": True, "en": True}),
           line("ps", E, 2, "safe_state", T0 + 2 * H + 15 * 60_000, msg="Operator disarmed", st={"armed": False, "en": False}),
           line("ps", E, 3, "spool.close", T0 + 2 * H + 16 * 60_000))
spool_file(root, "ps-20261019T080000Z-" + X + ".jsonl",
           line("ps", X, 1, "arm", T0 + 3 * H + 50 * 60_000, st={"armed": True, "en": True}),
           line("ps", X, 2, "alive", T0 + 4 * H + 10 * 60_000, st={"armed": True, "en": True}),
           mtime_ago_s=600)
spool_file(root, "ps-20261019T090000Z-" + Z + ".jsonl", line("ps", Z, 1, "server.start", T0 + 5 * H))
drain(conn, root, t_ms=int(time.time() * 1000))
hours = dict(conn.execute("SELECT (hour_ms - ?) / ?, value FROM usage_hour WHERE item='gantry' AND metric='enabled_s'", (T0, H)).fetchall())
check("an enabled interval is split across the hours it covers",
      hours.get(0) == 1800 and hours.get(1) == 3600 and hours.get(2) == 900, hours)
check("an unclean boot closes its interval at the last record (alive included)",
      hours.get(3) == 600 and hours.get(4) == 600, hours)
ended = conn.execute("SELECT t_ms, data FROM event WHERE kind='session.ended_armed'").fetchall()
check("... and emits session.ended_armed when it was last armed",
      len(ended) == 1 and json.loads(ended[0][1])["boot"] == X and ended[0][0] == T0 + 4 * H + 10 * 60_000, ended)
check("a clean boot that disarmed emits nothing of the kind",
      one(conn, "SELECT COUNT(*) FROM event WHERE kind='session.ended_armed' AND data LIKE ?", "%" + E + "%") == 0)
conn.close()

# ==========================================================================================
# 11. Runs: the page's run.start and the server's production-log.jsonl
# ==========================================================================================
root = new_root("runs")
conn = opened(root)
started, finished = T0 + 60_000, T0 + 600_000
spool_file(root, "journal-20261019T050000Z-" + "r" * 32 + ".jsonl",
           line("page", "evt-r1-start", 0, "run.start", started,
                data={"run_uid": "R1", "kind": "route_test", "job_name": "Board A", "started_ms": started}),
           line("page", "evt-r2-start", 0, "run.start", started + 1,
                data={"run_uid": "R2", "kind": "production", "job_name": "Board B"}),
           line("page", "evt-r2-end", 0, "run.end", started + 2, data={"run_uid": "R2", "end_state": "cancelled", "reached": 3}))
rec1 = {"kind": "route_test", "finished_ms": finished, "started_ms": started, "job": "Board A", "job_key": "k1", "boards": 2,
        "panel": "1x2", "placements": 40, "active_s": 300.5, "fid_s": 10, "motion_s": 200, "dwell_s": 50, "moves": 90,
        "dist_mm": 12000.5, "max_move_s": 1.5, "board_s": [150, 150], "fiducials": "2/2", "clean": True,
        "profile": {"level": 3}, "run_uid": "R1"}
rec2 = {"kind": "route_test", "finished_ms": finished + 1000, "started_ms": finished + 500, "job": "Board C", "boards": 1,
        "placements": 10, "clean": False, "profile": {"x_speed": 200, "x_accel": 2000, "y_speed": 150, "y_accel": 1500.0}}
L1 = json.dumps(rec1, separators=(",", ":")).encode() + b"\n"
L2 = json.dumps(rec2, separators=(",", ":")).encode() + b"\n"
L3 = json.dumps(dict(rec2, finished_ms=finished + 9000, job="Board D"), separators=(",", ":")).encode() + b"\n"
prodlog = os.path.join(root, "production-log.jsonl")
open(prodlog, "wb").write(L1 + L2 + L3)
drain(conn, root)
r1 = conn.execute("SELECT end_state, start_event_id IS NOT NULL, end_event_id IS NOT NULL, placements, boards, profile_key, "
                  "job_name, started_ms, finished_ms, clean, local_day FROM run WHERE run_uid='R1'").fetchone()
check("the page's run.start and the production line with the same run_uid are one completed run",
      r1 == ("completed", 1, 1, 40, 2, "L3", "Board A", started, finished, 1, "2026-10-19"), r1)
line_uid = "line:" + hashlib.sha256(L2[:-1]).hexdigest()
check("a production line without run_uid is keyed by its line's sha256",
      conn.execute("SELECT end_state, profile_key FROM run WHERE run_uid=?", (line_uid,)).fetchone()
      == ("completed", "C200/2000/150/1500/undefined"))
check("a cancelled run is kept, and left out of the completed totals",
      one(conn, "SELECT end_state FROM run WHERE run_uid='R2'") == "cancelled"
      and conn.execute("SELECT COUNT(*), SUM(placements) FROM run WHERE end_state='completed'").fetchone() == (3, 60))
spool_file(root, "journal-20261019T060000Z-" + "q" * 32 + ".jsonl",
           line("page", "evt-r1-end-late", 0, "run.end", finished + 5, data={"run_uid": "R1", "end_state": "cancelled"}))
drain(conn, root)
check("a late run.end never turns a completed run into a cancelled one", one(conn, "SELECT end_state FROM run WHERE run_uid='R1'") == "completed")
open(prodlog, "wb").write(L1 + L2)                       # the file shrank
st = drain(conn, root)
check("a shrunk production-log resets the cursor without duplicates",
      st.get("resets") == 1 and one(conn, "SELECT COUNT(*) FROM event WHERE kind='production.record'") == 3
      and one(conn, "SELECT COUNT(*) FROM run") == 4, st)
L4 = json.dumps(dict(rec2, finished_ms=finished + 20_000, job="Board E"), separators=(",", ":")).encode() + b"\n"
open(prodlog, "wb").write(L4 + L1 + L2 + L3)              # replaced: its first bytes changed
st = drain(conn, root)
check("a replaced production-log is read again: the one new line counts, the others are not doubled",
      st.get("resets") == 1 and one(conn, "SELECT COUNT(*) FROM event WHERE kind='production.record'") == 4
      and one(conn, "SELECT COUNT(*) FROM run WHERE end_state='completed'") == 4, st)
open(prodlog, "ab").write(b'{"job":"no time at all"}\n')
drain(conn, root)
check("a production line with no time goes to bad_line",
      one(conn, "SELECT COUNT(*) FROM bad_line WHERE source='code:production-log.jsonl'") == 1)
check("the profile key matches the page's profileKey()",
      js._profile_key({"level": 2}) == "L2" and js._profile_key({"level": 0, "x_speed": 1.5}) == "C1.5/undefined/undefined/undefined/undefined"
      and js._profile_key(None) == "-" and js._profile_key({}) == "C" + "/".join(["undefined"] * 5))
conn.close()

# ==========================================================================================
# 12. Bad clocks, files that come back, reused identities, titles
# ==========================================================================================
CONTENT = {"event": "SELECT src, boot, seq, t_ms, local_day, kind, cause, severity, subject, fault_code, msg, data FROM event",
           "usage_hour": "SELECT item, metric, hour_ms, value FROM usage_hour",
           "bad_line": "SELECT source, off, raw, reason FROM bad_line",
           "boot": "SELECT src, boot, last_seq, last_ms, last_armed, enabled_since_ms, closed, finished FROM boot",
           "run": "SELECT run_uid, kind, started_ms, finished_ms, local_day, end_state FROM run",
           "source_cursor": "SELECT source, off, finished FROM source_cursor"}


def content(conn):
    """The rows without the store's own ids and clocks, so a live database and a rebuild that
    read the same lines in other passes compare equal."""
    return {t: sorted(map(repr, conn.execute(q).fetchall())) for t, q in CONTENT.items()}


def rebuilt(root, t_ms=None):
    """The same spool files, read into a new database in one go."""
    r2 = root + "-rebuilt"
    shutil.copytree(os.path.join(root, "spool"), os.path.join(r2, "spool"))
    c = opened(r2)
    drain(c, r2, t_ms=t_ms)
    return c


def enabled_s(conn):
    return one(conn, "SELECT COALESCE(SUM(value), 0) FROM usage_hour WHERE item='gantry' AND metric='enabled_s'")


# A t_ms in the wrong unit is a bad line, never a pass that raises and stops every later source.
root = new_root("poison")
conn = opened(root)
PT = "t" * 32
ticks = T0 * 10_000 + 621_355_968_000_000_000            # .NET DateTime.Ticks
spool_file(root, "ps-20261019T050000Z-" + PT + ".jsonl",
           line("ps", PT, 1, "note", T0, msg="before"),
           line("ps", PT, 2, "note", ticks, msg=".NET ticks"),
           line("ps", PT, 3, "note", T0 * 1000, msg="microseconds"),
           line("ps", PT, 4, "note", T0 // 1000, msg="seconds"),
           line("ps", PT, 5, "alive", 250_000_000_000_000),
           line("ps", PT, 6, "run.start", T0 + 6, data={"run_uid": "RP", "kind": "production", "started_ms": T0 * 1000}),
           line("ps", PT, 7, "measurement", T0 + 7, data={"uid": "mp", "kind": "wobble", "outcome": "done", "t_ms": T0 * 1000}),
           line("ps", PT, 8, "note", T0 + 8, msg="after"))
spool_file(root, "ps-20261019T060000Z-" + B + ".jsonl", line("ps", B, 1, "note", T0 + H, msg="a later file"))
open(os.path.join(root, "production-log.jsonl"), "wb").write(
    json.dumps({"job": "good", "started_ms": T0, "finished_ms": T0 + 5000}).encode() + b"\n"
    + json.dumps({"job": "microseconds", "finished_ms": T0 * 1000}).encode() + b"\n"
    + json.dumps({"job": "good too", "finished_ms": T0 + 9000}).encode() + b"\n")
try:
    drain(conn, root, t_ms=NOW)
    raised = None
except Exception as e:
    raised = "%s: %s" % (type(e).__name__, e)
reasons = [r for (r,) in conn.execute("SELECT reason FROM bad_line WHERE source LIKE 'ps-%' ORDER BY off")]
check("a t_ms in ticks, microseconds or seconds, and a started_ms or measurement t_ms in microseconds, are bad lines",
      raised is None and len(reasons) == 6 and all("1980 up to 2100" in r for r in reasons), (raised, reasons))
check("... and every line after them, the later file and production-log.jsonl are still read",
      one(conn, "SELECT COUNT(*) FROM event WHERE msg IN ('before', 'after', 'a later file')") == 3
      and one(conn, "SELECT COUNT(*) FROM run") == 2
      and one(conn, "SELECT COUNT(*) FROM bad_line WHERE source='code:production-log.jsonl'") == 1)
check("... each dated by the last line stored before it, never by its own wrong time",
      [t for (t,) in conn.execute("SELECT DISTINCT t_ms FROM event WHERE kind='journal.bad_line' AND boot=?",
                                  ("bad_line:ps-20261019T050000Z-" + PT + ".jsonl",))] == [T0]
      and one(conn, "SELECT t_ms FROM event WHERE kind='journal.bad_line' AND boot='bad_line:code:production-log.jsonl'")
      == T0 + 5000)
check("the time window ends before the year 3000, which Windows cannot format",
      js._time_ok(js.T_MAX_MS - 1) and js._time_ok(js.T_MAX_MS) is None and js._time_ok(js.T_MIN_MS - 1) is None
      and js.local_day(js.T_MAX_MS - 1) == "2100-01-01")
conn.close()

# Enabled time is measured, not read off a wall clock that jumped.
root = new_root("clock-forward")
conn = opened(root)
t19, t26 = ms("2019-01-01T00:00:00"), ms("2026-10-19T05:00:00")
CF = "k" * 32
spool_file(root, "ps-20190101T000000Z-" + CF + ".jsonl",
           line("ps", CF, 1, "server.start", t19, mono=0, st={"armed": False, "en": False}),
           line("ps", CF, 2, "arm", t19 + 60_000, mono=60_000, st={"armed": True, "en": True}),
           line("ps", CF, 3, "alive", t26 + 60_000, mono=120_000, st={"armed": True, "en": True}),
           line("ps", CF, 4, "safe_state", t26 + 120_000, mono=180_000, msg="Operator disarmed", st={"armed": False, "en": False}),
           line("ps", CF, 5, "spool.close", t26 + 121_000, mono=181_000))
drain(conn, root, t_ms=NOW)
check("a clock set forward by years while the gantry is enabled adds only the 120 s the monotonic clock measured",
      enabled_s(conn) == 120 and one(conn, "SELECT COUNT(*) FROM usage_hour WHERE metric='enabled_s'") <= 3
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='clock.jump'") == 1, enabled_s(conn))
CB = "m" * 32
spool_file(root, "ps-20261019T050000Z-" + CB + ".jsonl",
           line("ps", CB, 1, "arm", T0, mono=0, st={"armed": True, "en": True}),
           line("ps", CB, 2, "alive", T0 - H, mono=60_000, st={"armed": True, "en": True}),
           line("ps", CB, 3, "safe_state", T0 - H + 60_000, mono=120_000, msg="Operator disarmed", st={"en": False}),
           line("ps", CB, 4, "spool.close", T0 - H + 61_000, mono=121_000))
drain(conn, root, t_ms=NOW)
check("... and one set back adds the 120 s measured, not nothing", enabled_s(conn) == 240, enabled_s(conn))
CN = "w" * 32
spool_file(root, "ps-20261020T050000Z-" + CN + ".jsonl",
           line("ps", CN, 1, "arm", T0, st={"armed": True, "en": True}),
           line("ps", CN, 2, "note", T0 + 2 * 24 * H, st={"en": True}),
           line("ps", CN, 3, "safe_state", T0 + 2 * 24 * H + 60_000, msg="Operator disarmed", st={"en": False}),
           line("ps", CN, 4, "spool.close", T0 + 2 * 24 * H + 61_000))
drain(conn, root, t_ms=NOW)
check("... and two lines a day apart with no monotonic clock add nothing for that step",
      enabled_s(conn) == 300, enabled_s(conn))
conn.close()

# A writer's own line put ahead of events that were still queued (what the server's worker did
# before its lines waited for an empty queue): each step is counted once, never twice.
root = new_root("out-of-order")
conn = opened(root)
OO = "o" * 32
spool_file(root, "ps-20261019T050000Z-" + OO + ".jsonl",
           line("ps", OO, 1, "arm", T0, mono=0, st={"armed": True, "en": True}),
           line("ps", OO, 2, "counters", T0 + 3000, mono=3000, data={"delta": {"feeder:1|strokes_cmd": 1}}),
           line("ps", OO, 3, "note", T0 + 1000, mono=1000, st={"armed": True, "en": True}),
           line("ps", OO, 4, "note", T0 + 2000, mono=2000, st={"armed": True, "en": True}),
           line("ps", OO, 5, "note", T0 + 4000, mono=4000, st={"armed": True, "en": True}),
           line("ps", OO, 6, "safe_state", T0 + 5000, mono=5000, msg="Operator disarmed", st={"armed": False, "en": False}),
           line("ps", OO, 7, "spool.close", T0 + 5001, mono=5001))
drain(conn, root, t_ms=NOW)
check("lines written out of order: the 5 s enabled are counted once (not 7), with no clock jump and no gap",
      enabled_s(conn) == 5 and one(conn, "SELECT COUNT(*) FROM event WHERE kind IN ('clock.jump', 'journal.gap')") == 0
      and one(conn, "SELECT last_seq FROM boot WHERE boot=?", OO) == 7, enabled_s(conn))
conn.close()

# A PC that booted with a stale clock names its files wrongly: supersession is not read from names.
root = new_root("cmos")
conn = opened(root)
Y, NL = "y" * 32, "l" * 32
yday = ms("2026-10-18T14:00:00")
spool_file(root, "ps-20261018T140000Z-" + Y + ".jsonl",
           line("ps", Y, 1, "server.start", yday, mono=0, st={"armed": False, "en": False}),
           line("ps", Y, 2, "arm", yday + 60_000, mono=60_000, st={"armed": True, "en": True}), mtime_ago_s=60_000)
live = spool_file(root, "ps-20190101T000010Z-" + NL + ".jsonl",
                  line("ps", NL, 1, "server.start", ms("2019-01-01T00:00:10"), mono=0, st={"armed": False, "en": False}),
                  line("ps", NL, 2, "arm", ms("2019-01-01T00:00:40"), mono=30_000, st={"armed": True, "en": True}),
                  mtime_ago_s=20)
drain(conn, root)
hinted = [json.loads(d)["boot"] for (d,) in conn.execute("SELECT data FROM event WHERE kind='session.ended_armed'")]
fin = dict(conn.execute("SELECT boot, finished FROM boot"))
check("a stale-clock file name: the crashed armed session gets the hint, the live one (named 2019) is left open",
      hinted == [Y] and fin == {Y: 1, NL: 0}, (hinted, fin))
spool_file(root, os.path.basename(live), line("ps", NL, 3, "alive", ms("2019-01-01T00:01:40"), mono=90_000, st={"en": True}))
drain(conn, root)
MONO[0] += js.FINISH_IDLE_MS
t = time.time() - 3600
os.utime(live, (t, t))                       # the clock jumps forward: by file times the live file looks idle
spool_file(root, "ps-20261019T000000Z-" + "o" * 32 + ".jsonl", line("ps", "o" * 32, 1, "note", T0))
drain(conn, root)
check("once a file of the producer was seen growing, file times finish nothing: only another file seen growing does",
      one(conn, "SELECT finished FROM boot WHERE boot=?", NL) == 0
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='session.ended_armed'") == 1)
conn.close()

# A finished file that grows after all ends as one read of the whole file would leave it.
root = new_root("finish-grow")
conn = opened(root)
P, Q = "p" * 32, "q" * 32
pf = spool_file(root, "ps-20261019T050000Z-" + P + ".jsonl",
                line("ps", P, 1, "server.start", T0, mono=0, st={"armed": True, "en": True}),
                line("ps", P, 2, "note", T0 + 60_000, mono=60_000, st={"armed": True, "en": True}), mtime_ago_s=600)
spool_file(root, "ps-20261019T060000Z-" + Q + ".jsonl", line("ps", Q, 1, "server.start", T0 + 70_000, mono=0))
drain(conn, root, t_ms=NOW)
check("a crashed armed session's file is finished with its hint",
      one(conn, "SELECT finished FROM boot WHERE boot=?", P) == 1
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='session.ended_armed'") == 1 and enabled_s(conn) == 60)
spool_file(root, os.path.basename(pf),
           line("ps", P, 3, "note", T0 + H, mono=H, st={"armed": True, "en": True}),
           line("ps", P, 4, "safe_state", T0 + H + 60_000, mono=H + 60_000, msg="Operator disarmed",
                st={"armed": False, "en": False}),
           line("ps", P, 5, "spool.close", T0 + H + 61_000, mono=H + 61_000))
drain(conn, root, t_ms=NOW)
c2 = rebuilt(root, t_ms=NOW)
live_rows, rebuild_rows = content(conn), content(c2)
check("... and when it grows with a disarm and spool.close, the hint is withdrawn and the enabled time is whole",
      one(conn, "SELECT COUNT(*) FROM event WHERE kind='session.ended_armed'") == 0 and enabled_s(conn) == 3660)
check("... so the live tables equal a rebuild's", live_rows == rebuild_rows,
      [t for t in live_rows if live_rows[t] != rebuild_rows[t]])
c2.close()
conn.close()

# One identity, two different lines: the second is quarantined, never dropped silently.
root = new_root("dup")
conn = opened(root)
D = "d" * 32
spool_file(root, "ps-20261019T050000Z-" + D + ".jsonl",
           line("ps", D, 1, "note", T0, msg="first"),
           line("ps", D, 2, "safe_state", T0 + 1, msg="Software STOP"),
           line("ps", D, 2, "note", T0 + 2, msg="a different line claiming seq 2"),
           line("ps", D, 3, "note", T0 + 3),
           line("page", "evt-1", 0, "note", T0 + 4, msg="from the page"),
           line("page", "evt-1", 0, "note", T0 + 5, msg="from the page"),
           line("page", "evt-1", 0, "note", T0 + 6, msg="something else under the same uuid"))
drain(conn, root, t_ms=NOW)
bad = [r for (r,) in conn.execute("SELECT reason FROM bad_line ORDER BY off")]
check("a writer's line whose identity is stored with other content goes to bad_line; the stored row stands",
      len(bad) == 2 and all("already stored" in r for r in bad)
      and conn.execute("SELECT kind, msg FROM event WHERE boot=? AND seq=2", (D,)).fetchall() == [("safe_state", "Software STOP")]
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='journal.bad_line'") == 2, bad)
check("... while a page event posted twice (restamped by the retry) is one row and no bad line",
      one(conn, "SELECT COUNT(*) FROM event WHERE boot='evt-1'") == 1)
conn.close()

# A bad line is dated alike however the passes fell, and by its file's name when nothing precedes it.
root = new_root("dating")
conn = opened(root)
df = spool_file(root, "ps-20261019T050000Z-" + D + ".jsonl", line("ps", D, 1, "note", T0 + 10_000), line("ps", D, 2, "note", T0))
drain(conn, root, t_ms=NOW)
spool_file(root, os.path.basename(df), b'{"v":1,"broken\n', line("ps", D, 4, "note", T0 + 1))
spool_file(root, "ps-20261019T051500Z-" + B + ".jsonl", b"not json\n", line("ps", B, 1, "note", T0 + 20))
drain(conn, root, t_ms=NOW)
c2 = rebuilt(root, t_ms=NOW)
q = "SELECT boot, t_ms FROM event WHERE kind='journal.bad_line' ORDER BY boot"
check("a bad line is dated by the line stored before it in file order, live and in a rebuild alike",
      conn.execute(q).fetchall() == c2.execute(q).fetchall()
      == [("bad_line:ps-20261019T050000Z-" + D + ".jsonl", T0), ("bad_line:ps-20261019T051500Z-" + B + ".jsonl",
                                                               ms("2026-10-19T05:15:00"))],
      (conn.execute(q).fetchall(), c2.execute(q).fetchall()))
c2.close()
conn.close()

# A run's kind and day do not depend on which of its events arrived first.
runs = []
for order in ("start first", "end first"):
    root = new_root("run-order-" + order.replace(" ", "-"))
    conn = opened(root)
    begin, end = ms("2026-10-19T20:00:00"), ms("2026-10-19T21:00:00")    # 23:30 and 00:30 in Tehran
    a = line("page", "o-start", 0, "run.start", begin, data={"run_uid": "RO", "kind": "production", "started_ms": begin})
    z = line("page", "o-end", 0, "run.end", end, data={"run_uid": "RO", "end_state": "cancelled"})
    spool_file(root, "journal-20261019T050000Z-" + J + ".jsonl", *((a, z) if order == "start first" else (z, a)))
    drain(conn, root)
    runs.append(conn.execute("SELECT kind, end_state, started_ms, finished_ms, local_day FROM run").fetchall())
    conn.close()
check("a run.end that arrives before its run.start leaves the same run: production, cancelled, the start's day",
      runs[0] == runs[1] == [("production", "cancelled", begin, end, "2026-10-19")], runs)

# Counters only go up, by whole commands; a duration may be fractional.
root = new_root("counters")
conn = opened(root)
spool_file(root, "ps-20261019T050000Z-" + D + ".jsonl",
           line("ps", D, 1, "counters", T0, data={"delta": {"feeder:2|strokes_cmd": -3}}),
           line("ps", D, 2, "counters", T0 + 1, data={"delta": {"feeder:2|strokes_cmd": 1.5}}),
           line("ps", D, 3, "counters", T0 + 2, data={"delta": {"feeder:2|strokes_cmd": 2, "nozzle:1|vacuum_open_s": 2.5}}))
drain(conn, root)
check("a negative or fractional count is a bad line; a fractional '_s' duration is kept",
      one(conn, "SELECT COUNT(*) FROM bad_line") == 2
      and one(conn, "SELECT SUM(value) FROM usage_hour WHERE metric='strokes_cmd'") == 2
      and one(conn, "SELECT SUM(value) FROM usage_hour WHERE metric='vacuum_open_s'") == 2.5)
conn.close()


# A refused or newer database is looked at read-only: its file and its WAL are left byte for byte.
def pending_wal(root, *sql):
    """A WAL database whose last transactions are still in its -wal, as a crash leaves it."""
    db = os.path.join(root, "smt.db")
    c = sqlite3.connect(db, isolation_level=None)
    c.execute("PRAGMA journal_mode=WAL")
    c.execute("PRAGMA wal_autocheckpoint=0")
    for s in sql:
        c.execute(s)
    snap = root + "-snap"
    os.makedirs(snap)
    for n in os.listdir(root):
        if n.startswith("smt.db"):
            shutil.copy2(os.path.join(root, n), os.path.join(snap, n))
    c.close()
    for n in os.listdir(root):
        if n.startswith("smt.db"):
            os.remove(os.path.join(root, n))
    for n in os.listdir(snap):
        shutil.copy2(os.path.join(snap, n), os.path.join(root, n))
    return db


def data_files(db):
    return {n: open(db + n, "rb").read() for n in ("", "-wal") if os.path.exists(db + n)}


fdb = pending_wal(new_root("foreign-wal"), "CREATE TABLE other_app (x)", "INSERT INTO other_app VALUES (42)")
before = data_files(fdb)
conn, info = js.open_db(fdb)
check("a foreign database with a pending WAL is refused, its file and its WAL left byte for byte",
      conn is None and info["state"] == "refused" and len(before) == 2 and data_files(fdb) == before)
root = new_root("newer-wal")
c = opened(root)
c.close()
ndb = pending_wal(root, "PRAGMA user_version=2", "CREATE TABLE v2_only (x INTEGER)")
before = data_files(ndb)
conn, info = js.open_db(ndb)
state = info["state"]
conn.close()
check("... and so is a newer version's, opened read-only", state == "read_only" and len(before) == 2
      and data_files(ndb) == before, state)

# A title says what the server asked for or saw, never what a drive or an axis did.
OUTCOME = re.compile(r"(خاموش|متوقف|غیرفعال|فرستاده|قطع) شد(ند)?\b|ایستاد\b|stopped|switched off|disabled", re.I)
claims = [(k, t) for k, _, _, t in js.EVENT_KINDS if OUTCOME.search(t) and not k.startswith("zmc.")]
claims += [(c, t) for c, _, _, t in js.CAUSES if OUTCOME.search(t)]
check("no kind or cause title claims a physical outcome (a drive off, an axis stopped, a frame sent)", not claims, claims)
check("... the ZMC link losses say they are not a stop",
      all("(توقف نیست)" in js.KIND_INFO[k][2] for k in ("zmc.connection_lost", "zmc.not_answering", "zmc.program_restarted")))

# ==========================================================================================
# 13. Days and dates
# ==========================================================================================
check("local_day of 2026-10-18T21:00Z is 2026-10-19 (+210)", js.local_day(ms("2026-10-18T21:00:00")) == "2026-10-19")
check("local_day of 2026-10-18T20:29:59.999Z is still 2026-10-18", js.local_day(ms("2026-10-18T20:30:00") - 1) == "2026-10-18")
check("g2j: 2026-10-19 is 1405/07/27", js.g2j(2026, 10, 19) == (1405, 7, 27) and js.jalali("2026-10-19") == "1405/07/27")
fixture = json.load(open(os.path.join(ROOT, "scripts", "fixtures", "jalali.json"), encoding="utf-8"))
miss = [(g, j, js.jalali(g)) for g, j in fixture["dates"] if js.jalali(g) != j]
check("g2j matches node Intl (%s, ICU %s) on all %d fixture dates" % (fixture["locale"], fixture["icu"], len(fixture["dates"])),
      len(fixture["dates"]) > 1000 and not miss, miss[:5])

# ==========================================================================================
# 14. Reading the record: events, the day's summary, runs, usage, measurements, history
# ==========================================================================================
TZ = 210 * 60_000


def tehran(iso):
    """'2026-10-19T08:00:00' on a Tehran clock -> epoch ms."""
    return ms(iso) - TZ


qroot = new_root("queries")
conn = opened(qroot)
Q, O, EN = "q" * 32, "o" * 32, "w" * 32
D1 = tehran("2026-10-19T08:30:00")          # 1405/07/27
D2 = D1 + 86_400_000                         # 1405/07/28
FORMULAS = ["=SUM(A1:A9)", "+98 912 000", "-5 mm", "@admin", "\tTAB first", "\rCR first", "plain text"]
PERSIAN = "نازل ۳ گیر کرد؛ كيس عوض شد"
spool_file(qroot, "ps-20261019T040000Z-" + O + ".jsonl",              # an older session that never closed
           line("ps", O, 1, "server.start", D1 - 3_600_000, data={"pid": 7}),
           line("ps", O, 2, "arm", D1 - 3_000_000, st={"armed": True, "en": True}), mtime_ago_s=600)
spool_file(qroot, "ps-20261019T050000Z-" + Q + ".jsonl",
           line("ps", Q, 1, "server.start", D1, data={"pid": 4242}),
           line("ps", Q, 2, "stop.software", D1 + 1000, data={"via": "api/stop", "frames": ["RAPIDSTOP(2)"]}),
           line("ps", Q, 3, "safe_state", D1 + 1000, msg="Software STOP", st={"armed": False, "en": False}),
           line("ps", Q, 4, "refusal", D1 + 2000, msg="ZMC not connected", route="/api/jog"),
           line("ps", Q, 5, "refusal", D1 + 3000, msg="ZMC not connected", route="/api/jog"),
           line("ps", Q, 6, "refusal", D1 + 4000, msg="Machine is DISARMED - arm first", route="/api/move"),
           line("ps", Q, 7, "note", D1 + 5000, msg=PERSIAN, subj="nozzle:3", st={"x": -1.5, "y": 451.25}),
           line("ps", Q, 8, "zmc.connection_lost", D1 + 6000, data={"gantry_was_enabled": True}),
           line("ps", Q, 9, "log.gap", D1 + 7000, data={"dropped": 5, "from_ms": D1, "to_ms": D1 + 7000}),
           line("ps", Q, 11, "counters", D1 + 8000, data={"delta": {"feeder:10|strokes_cmd": 1, "feeder:2|strokes_cmd": 3,
                                                                     "nozzle:3|vacuum_open_cmd": 4}}),
           line("ps", Q, 12, "homing.done", D1 + 9000, data={"seconds": 41.5}),
           line("ps", Q, 13, "config.file_changed", D1 + 10_000,
                data={"file": "nozzle-calibration.json", "sha256": "11" * 32,
                      "body": {"nozzles": {"3": {"offset_x_mm": 0.1}}}, "changes": [
                          {"path": "nozzles.3.offset_x_mm", "new": 0.1}]}),
           line("ps", Q, 14, "config.file_changed", D1 + 11_000,
                data={"file": "nozzle-calibration.json", "sha256": "22" * 32,
                      "body": {"nozzles": {"3": {"offset_x_mm": 0.12}, "4": {"offset_x_mm": 0.3}}}, "changes": [
                          {"path": "nozzles.3.offset_x_mm", "old": 0.1, "new": 0.12},
                          {"path": "nozzles.4.offset_x_mm", "new": 0.3}]}),
           line("ps", Q, 15, "config.file_changed", D1 + 12_000,
                data={"file": "vision-cal/active.json", "sha256": "33" * 32, "body": {"top": "r2"},
                      "changes": [{"path": "top", "old": "r1", "new": "r2"}]}),
           *[line("ps", Q, 15 + i, "note", D1 + 13_000 + i, msg=m) for i, m in enumerate(FORMULAS, 1)],
           line("ps", Q, 23, "safe_state", D2, msg="Operator disarmed"))
spool_file(qroot, "ps-20261019T060000Z-" + EN + ".jsonl",
           line("ps", EN, 1, "arm", D1, st={"armed": True, "en": True}),
           line("ps", EN, 2, "safe_state", D1 + 1_800_000, msg="Operator disarmed", st={"armed": False, "en": False}),
           line("ps", EN, 3, "spool.close", D1 + 1_800_001))
spool_file(qroot, "journal-20261019T050000Z-" + J + ".jsonl",
           line("page", "m-1", 0, "measurement", D1 + 100,
                data={"uid": "rep-1", "kind": "repeat_test", "outcome": "aborted", "max_um": 12.5, "label": "X 100"}),
           line("page", "run-open", 0, "run.start", D1 + 200, data={"run_uid": "OPEN-1", "job_name": "Board Z"}),
           line("page", "maint-q", 0, "maintenance.action", D1 + 300,
                data={"item": "feeder:2", "metric": "strokes_cmd", "action": "reset", "note": "new feeder"}))
drain(conn, qroot, t_ms=int(time.time() * 1000))
conn.execute("INSERT INTO vcal_record (id, kind, created_utc, verdict, file_sha256, body, indexed_ms) "
             "VALUES ('r2', 'top', '2026-10-19T05:00:00Z', 'pass', ?, '{}', 0)", ("44" * 32,))
qdb = os.path.join(qroot, "smt.db")
ro = js.read_only_connection(qdb)
order = [r[0] for r in ro.execute("SELECT id FROM event ORDER BY t_ms DESC, id DESC")]
same_t = one(ro, "SELECT COUNT(*) FROM event WHERE t_ms = ?", D1 + 1000)
pages_ok = True
for lim in (1, 2, 3, 7):
    got, cur = [], {}
    while True:
        page = js.events_page(ro, limit=lim, **cur)
        got += [e["id"] for e in page["events"]]
        if not page["next"]:
            break
        cur = page["next"]
    pages_ok = pages_ok and got == order
check("events_page pages newest first on (t_ms, id), ties included, with every limit", pages_ok and same_t >= 2, same_t)
first = js.events_page(ro, kind="stop.software")["events"][0]
check("... joining the kind's title and the fault code's name",
      first["title_fa"] == js.KIND_INFO["stop.software"][2] and first["fault_code"] == 902
      and first["fault_name"] == "OperatorStopRequest" and first["data"]["via"] == "api/stop")
ref = js.events_page(ro, kind="refusal", limit=1)["events"][0]
check("... and the cause's title, with the Jalali day, the Tehran clock and UTC",
      ref["cause"] == "arm_gate" and ref["cause_fa"] == js.CAUSE_INFO["arm_gate"][2] and ref["jalali"] == "1405/07/27"
      and ref["time_local"] == "08:30:04" and ref["utc"] == js.utc_iso(D1 + 4000), ref)


def ids(**f):
    return {(e["kind"], e["seq"]) for e in js.events_page(ro, limit=500, **f)["events"]}


check("filters: category, several kinds, severity, subject",
      ids(cat="stop") == {("stop.software", 2), ("safe_state", 3)}
      and {k for k, _ in ids(kind="refusal,note")} == {"refusal", "note"} and len(ids(kind=["refusal"])) == 3
      and ids(severity="stop") == {("stop.software", 2), ("safe_state", 3)}
      and ids(subject="nozzle:3") == {("note", 7)})
check("... a Persian search finds 'نازل ۳' from 'نازل 3', and a time window bounds the rows",
      ids(q="نازل 3") == {("note", 7)} and ids(q="  نازل   ٣ ") == {("note", 7)}
      and ids(from_ms=D2) == {("safe_state", 23)} and ("safe_state", 23) not in ids(to_ms=D2))
bad = 0
for kw in ({"from_ms": "yesterday"}, {"cat": "stops"}, {"severity": "fatal"}, {"before_id": 5}, {"subject": "nozzle 3"},
           {"kind": "DROP TABLE"}):
    try:
        js.events_page(ro, **kw)
    except ValueError:
        bad += 1
check("... a filter that makes no sense is a ValueError (400), never a guess", bad == 6, bad)
check("... at most 500 rows a page", js.events_page(ro, limit=10_000)["limit"] == 500
      and js.events_page(ro, limit="3")["limit"] == 3)
s1 = js.events_summary(ro, "2026-10-19")
check("events_summary counts the day's stops by cause, apart from the STOP requests; a ZMC link loss is not one",
      s1["stops"] == 1 and s1["stop_requests"] == 1 and s1["jalali"] == "1405/07/27"
      and {(s["kind"], s["cause"]) for s in s1["stops_by_cause"]} == {("safe_state", "software_stop")}
      and s1["stops"] == len(ids(cat="stop")) - s1["stop_requests"], s1["stops_by_cause"])
check("... the most frequent refusals first",
      s1["top_refusals"][0]["msg"] == "ZMC not connected" and s1["top_refusals"][0]["n"] == 2
      and s1["top_refusals"][0]["cause_fa"] == js.CAUSE_INFO["zmc_down"][2])
check("... counts by category, runs left open, sessions that ended uncleanly, gaps",
      s1["by_category"].get("refusal") == 3 and s1["by_category"].get("stop") == 2
      and [r["run_uid"] for r in s1["open_runs"]] == ["OPEN-1"]
      and [(b["boot"], b["last_armed"]) for b in s1["unclean_boots"]] == [(O, 1)]
      and s1["gaps"] == {"journal_gap": 1, "missing_lines": 1, "log_gap": 1, "dropped": 5, "bad_lines": 0,
                         "ended_armed": 1}, s1)
s2 = js.events_summary(ro, "2026-10-20")
check("... and the next day has the disarm, which is not a stop",
      s2["stops"] == 0 and s2["by_category"] == {"arm": 1} and s2["gaps"]["journal_gap"] == 0, s2)
u = {(r["item"], r["metric"]): r for r in js.usage(ro)["rows"]}
check("usage: Persian labels, counts as whole numbers, the gantry's enabled time in hours",
      u[("feeder:2", "strokes_cmd")]["label_fa"] == "فرمان ضربهٔ فیدر" and u[("feeder:2", "strokes_cmd")]["item_fa"] == "فیدر 2"
      and u[("nozzle:3", "vacuum_open_cmd")]["total"] == 4 and isinstance(u[("nozzle:3", "vacuum_open_cmd")]["total"], int)
      and u[("gantry", "enabled_s")]["total"] == 0.5 and u[("gantry", "enabled_s")]["unit_fa"] == "ساعت"
      and u[("machine", "stops")]["total"] == 1)
rows_u = js.usage(ro)["rows"]
feeders = [r["item"] for r in rows_u if r["metric"] == "strokes_cmd"]
check("... feeders in machine order (2 before 10), a reset kept as a marker, and the note",
      feeders == ["feeder:2", "feeder:10"] and u[("feeder:2", "strokes_cmd")]["since_reset"] == 3
      and u[("feeder:2", "strokes_cmd")]["last_reset_ms"] == D1 + 300 and "تأیید نمی‌کنند" in js.usage(ro)["note_fa"])
mm = js.measurements(ro)
check("measurements: newest first, aborted ones kept, homings included, filtered by kind",
      [m["kind"] for m in mm] == ["homing", "repeat_test"] and mm[1]["outcome"] == "aborted"
      and [m["uid"] for m in js.measurements(ro, kind="repeat_test")] == ["rep-1"])
try:
    js.measurements(ro, kind="vibes")
    mbad = False
except ValueError:
    mbad = True
check("... and an unknown kind is a ValueError", mbad)
rs = js.runs(ro)
check("runs: a run.start with no end is open", [(r["run_uid"], r["status"]) for r in rs] == [("OPEN-1", "open")])
ch = js.config_history(ro, "nozzle-calibration.json")
check("config_history: every change newest first, old and new decoded, a first value has no old",
      [(c["path"], c["old"], c["new"]) for c in ch["changes"]]
      == [("nozzles.4.offset_x_mm", None, 0.3), ("nozzles.3.offset_x_mm", 0.1, 0.12), ("nozzles.3.offset_x_mm", None, 0.1)]
      and ch["changes"][2]["had_old"] is False and [v["sha256"] for v in ch["versions"]] == ["22" * 32, "11" * 32])
check("... one path, or every path under a prefix",
      len(js.config_history(ro, "nozzle-calibration.json", path="nozzles.3.offset_x_mm")["changes"]) == 2
      and len(js.config_history(ro, "nozzle-calibration.json", prefix="nozzles.4.")["changes"]) == 1
      and len(js.config_history(ro, "nozzle-calibration.json", prefix="nozzles_")["changes"]) == 0)
v = js.config_version(ro, "nozzle-calibration.json", "11" * 32)
check("config_version gives a recorded content back for restoring by hand, None for one never seen",
      v is not None and json.loads(v["body"]) == {"nozzles": {"3": {"offset_x_mm": 0.1}}} and v["body"].endswith("\n")
      and js.config_version(ro, "nozzle-calibration.json", "ff" * 32) is None)
vh = js.vcal_history(ro)
check("vcal_history: each activation with the record it pointed to when that record is indexed",
      [(a["kind"], a["record_id"], a["previous_id"], a["verdict"], a["indexed"]) for a in vh] == [("top", "r2", "r1", "pass", True)])
try:
    ro.execute("INSERT INTO meta (key, value) VALUES ('x', 'y')")
    ro_writes = True
except sqlite3.Error:
    ro_writes = False
check("every query runs on a read-only connection, which cannot write", not ro_writes)

# ==========================================================================================
# 15. The production report: shifts, a night shift past midnight, completed vs the rest
# ==========================================================================================
proot = new_root("production")
pconn = opened(proot)
PR = []


def prod_line(uid, start_iso, boards, placements, active, clean, kind="production"):
    st = tehran(start_iso)
    rec = {"kind": kind, "run_uid": uid, "started_ms": st, "finished_ms": st + int(active * 1000) + 5000, "job": "Board " + uid,
           "boards": boards, "placements": placements, "active_s": active, "clean": clean, "profile": {"level": 2}}
    PR.append(json.dumps(rec, separators=(",", ":")).encode() + b"\n")


prod_line("A1", "2026-10-19T08:00:00", 2, 40, 300.5, True)
prod_line("B1", "2026-10-19T16:00:00", 1, 10, 100, False)
prod_line("C1", "2026-10-19T23:30:00", 1, 5, 50, True)
prod_line("C2", "2026-10-20T02:00:00", 3, 30, 90, True)          # shift C of the 19th, after midnight
prod_line("A2", "2026-10-20T07:00:00", 1, 1, 10, True)            # exactly when shift A starts
prod_line("X0", "2026-10-19T06:59:59", 1, 1, 10, True)            # still shift C of the 18th
prod_line("RT", "2026-10-19T09:00:00", 1, 4, 20, True, kind="route_test")
open(os.path.join(proot, "production-log.jsonl"), "wb").write(b"".join(PR))
spool_file(proot, "journal-20261019T050000Z-" + J + ".jsonl",
           line("page", "s-cx", 0, "run.start", tehran("2026-10-19T10:00:00"), data={"run_uid": "CX", "kind": "production"}),
           line("page", "e-cx", 0, "run.end", tehran("2026-10-19T10:05:00"), data={"run_uid": "CX", "end_state": "cancelled"}),
           line("page", "s-op", 0, "run.start", tehran("2026-10-19T17:00:00"), data={"run_uid": "OP", "kind": "production"}))
drain(pconn, proot)
rep = js.production_report(pconn, "2026-10-19", "2026-10-19", group="shift")
got = [(r["day"], r["shift"], r["runs"], r["boards"], r["placements"], r["active_s"], r["clean_runs"], r["cancelled"], r["open"])
       for r in rep["rows"]]
check("by shift: a night shift that runs past midnight is counted on the day it started",
      got == [("2026-10-19", "A", 1, 2, 40, 300.5, 1, 1, 0), ("2026-10-19", "B", 1, 1, 10, 100, 0, 0, 1),
              ("2026-10-19", "C", 2, 4, 35, 140, 2, 0, 0)], got)
check("... the run at 06:59:59 belongs to the day before and the one at 07:00:00 to the next, both out of range",
      js.shift_of(tehran("2026-10-19T06:59:59"), js.parse_shifts([{"name": "A", "start": "07:00"},
                                                                  {"name": "C", "start": "23:00"}]), 210) == ("2026-10-18", "C")
      and js.shift_of(tehran("2026-10-20T07:00:00"), js.shifts(pconn)[0]) == ("2026-10-20", "A")
      and js.shift_of(tehran("2026-10-19T23:00:00"), js.shifts(pconn)[0]) == ("2026-10-19", "C")
      and js.shift_of(tehran("2026-10-19T15:00:00"), js.shifts(pconn)[0]) == ("2026-10-19", "B"))
check("... only completed runs count; cancelled and open runs are listed apart, with their shift",
      rep["totals"]["runs"] == 4 and rep["totals"]["boards"] == 7 and rep["totals"]["placements"] == 85
      and rep["totals"]["active_s"] == 540.5 and rep["totals"]["avg_board_s"] == round(540.5 / 7, 3)
      and [(r["run_uid"], r["shift"]) for r in rep["cancelled_runs"]] == [("CX", "A")]
      and [(r["run_uid"], r["shift"]) for r in rep["open_runs"]] == [("OP", "B")], rep["totals"])
check("... the defaults are A 07:00, B 15:00, C 23:00 and say they are the defaults",
      rep["shifts"] == [{"name": "A", "start": "07:00"}, {"name": "B", "start": "15:00"}, {"name": "C", "start": "23:00"}]
      and rep["shifts_source"] == "default" and rep["day_starts_at"] == "07:00" and "تست مسیر" in rep["note_fa"])
day = js.production_report(pconn, "2026-10-19", "2026-10-20")
check("by day: the production day starts with shift A, so the 02:00 run is the 19th's",
      [(r["day"], r["runs"], r["placements"]) for r in day["rows"]] == [("2026-10-19", 4, 85), ("2026-10-20", 1, 1)]
      and day["rows"][0]["jalali"] == "1405/07/27")
check("route tests and production are never mixed",
      [(r["runs"], r["placements"]) for r in js.production_report(pconn, "2026-10-19", "2026-10-19", kind="route_test")["rows"]]
      == [(1, 4)])
spool_file(proot, "journal-20261019T060000Z-" + "s" * 32 + ".jsonl",
           line("page", "set-shifts", 0, "setting.changed", T0, data={"key": "shifts", "value": [{"name": "روز", "start": "00:00"}]}))
drain(pconn, proot)
cal = js.production_report(pconn, "2026-10-19", "2026-10-20")
check("setting 'shifts' replaces the default: one shift from 00:00 gives calendar days",
      cal["shifts_source"] == "setting" and [(r["day"], r["runs"]) for r in cal["rows"]] == [("2026-10-19", 4), ("2026-10-20", 2)])
spool_file(proot, "journal-20261019T070000Z-" + "t" * 32 + ".jsonl",
           line("page", "set-shifts-2", 0, "setting.changed", T0 + 1, data={"key": "shifts", "value": [{"name": "A"}]}))
drain(pconn, proot)
check("... an unusable setting falls back to the default and says so",
      js.production_report(pconn, "2026-10-19", "2026-10-19")["shifts_source"].startswith("default (setting 'shifts' not usable"))
bad = 0
for args in (("2026-10-20", "2026-10-19"), ("2026-02-30", "2026-03-01"), ("2026-10-19", "2026-10-19", "week"),
             ("2026-10-19", "2026-10-19", "day", "both")):
    try:
        js.production_report(pconn, *args)
    except ValueError:
        bad += 1
check("... and a report that makes no sense is a ValueError", bad == 4, bad)

# ==========================================================================================
# 16. CSV export: BOM, CRLF, the note first, the formula guard, raw numbers, Persian
# ==========================================================================================


BOM = b"\xef\xbb\xbf"


def csv_text(b):
    """The export's text after its BOM. Without one, the BOM check below fails rather than the decode."""
    return b[len(BOM):].decode("utf-8") if b.startswith(BOM) else b.decode("utf-8", "replace")


def csv_rows(b):
    return list(csv.reader(io.StringIO(csv_text(b), newline="")))


blob = js.export_csv(ro, "events")
text = csv_text(blob)
rows = csv_rows(blob)
head_i = next(i for i, r in enumerate(rows) if "UTC" in r)
head = rows[head_i]
by_msg = {r[head.index("پیام سرور")]: r for r in rows[head_i + 1:]}
check("the CSV starts with a UTF-8 BOM and every line ends in CRLF",
      blob.startswith(BOM) and text.endswith("\r\n") and "\n" not in text.replace("\r\n", ""))
check("... its first line is the Persian not-a-safety-function note", rows[0] == [js.NOTE_FA] and head_i == 1)
check("... with «تاریخ شمسی», «ساعت (تهران)» and «UTC» columns",
      head[:3] == ["تاریخ شمسی", "ساعت (تهران)", "UTC"] and by_msg[PERSIAN][:3] == ["1405/07/27", "08:30:05", js.utc_iso(D1 + 5000)])
guarded = {m: by_msg.get("'" + m) is not None for m in FORMULAS[:-1]}
check("... text starting with = + - @ TAB or CR gets a leading apostrophe", all(guarded.values()) and "plain text" in by_msg,
      guarded)
xr = by_msg[PERSIAN]
check("... numbers are written raw: -1.5 stays a number, and so do ids",
      xr[head.index("X (mm)")] == "-1.5" and xr[head.index("Y (mm)")] == "451.25" and xr[head.index("شناسه")].isdigit()
      and xr[head.index("شماره")] == "7")
check("... Persian text round-trips unchanged (no ی/ي or digit rewriting)", PERSIAN in by_msg and "كيس" in text)
rawrows = csv_rows(js.export_csv(ro, "events", {"kind": "note"}, raw=True))
check("raw=1 leaves the note out: the header is the first line, still after a BOM",
      rawrows[0][:3] == ["تاریخ شمسی", "ساعت (تهران)", "UTC"] and len(rawrows) == 1 + len(FORMULAS) + 1)
views_ok = {}
for view, flt in (("runs", {}), ("production", {"from": "2026-10-19", "to": "2026-10-20", "group": "shift"}), ("usage", {}),
                  ("measurements", {}), ("params", {"file": "nozzle-calibration.json"}), ("events", {"cat": "stop"})):
    c = pconn if view == "production" else ro
    rr = csv_rows(js.export_csv(c, view, flt))
    h = next((r for r in rr if "UTC" in r), [])
    views_ok[view] = rr[0] == [js.NOTE_FA] and all(col in h for col in ("تاریخ شمسی", "ساعت (تهران)", "UTC"))
check("every view (%s) exports with the note and the three time columns" % ", ".join(js.CSV_VIEWS), all(views_ok.values())
      and set(views_ok) == set(js.CSV_VIEWS), views_ok)
pr = csv_rows(js.export_csv(pconn, "production", {"from": "2026-10-19", "to": "2026-10-19", "group": "shift"}))
phead = next(i for i, r in enumerate(pr) if "UTC" in r)
check("the production export carries its own note, one row per shift and a total",
      js.PRODUCTION_NOTE_FA in pr[1][0] and pr[-1][0] == "جمع" and [r[4] for r in pr[phead + 1:-1]] == ["A", "B", "C"]
      and pr[-1][5] == "4" and pr[-1][8] == "540.5", pr[-1])
bad = 0
for view, flt in (("everything", {}), ("production", {}), ("events", {"from_ms": "x"})):
    try:
        js.export_csv(ro, view, flt)
    except ValueError:
        bad += 1
saved_max = js.EXPORT_MAX_ROWS
js.EXPORT_MAX_ROWS = 3
try:
    js.export_csv(ro, "events")
    too_many = False
except js.TooManyRows:
    too_many = True
finally:
    js.EXPORT_MAX_ROWS = saved_max
check("an unknown view or filter is a ValueError, and an export too large is refused, never cut short",
      bad == 3 and too_many)
check("a cell longer than Excel keeps is cut, and says so",
      len(js.csv_cell("x" * 40_000)) == js.EXCEL_CELL_CHARS + 1 and js.csv_cell("x" * 40_000).endswith("…")
      and js.csv_cell(-3) == "-3" and js.csv_cell(True) == "1" and js.csv_cell(None) == "" and js.csv_cell("-3") == "'-3")
ur = csv_rows(js.export_csv(ro, "usage"))
uh = next(i for i, r in enumerate(ur) if "UTC" in r)
f2 = next(r for r in ur[uh + 1:] if r[0] == "فیدر 2" and r[1] == "فرمان ضربهٔ فیدر")
uq = {(r["item"], r["metric"]): r for r in js.usage(ro)["rows"]}
check("the usage export labels the count since a reset as counted from the reset's hour, and its notes say why",
      ur[1] == [js.USAGE_NOTE_FA + " تاریخ و ساعت هر ردیف، زمان آخرین صفر کردن آن است."] and ur[2] == [js.SINCE_RESET_NOTE_FA]
      and uh == 3 and ur[uh][3] == "از ابتدای ساعتِ آخرین صفر کردن" and f2[3] == "3" and "UTC" in js.SINCE_RESET_NOTE_FA, ur[:4])
check("... and usage() gives the hour it counts from, and the same note",
      uq[("feeder:2", "strokes_cmd")].get("since_reset_from_ms") == (D1 + 300) // H * H
      and "since_reset_from_ms" in uq[("feeder:10", "strokes_cmd")] and uq[("feeder:10", "strokes_cmd")]["since_reset_from_ms"] is None
      and js.usage(ro).get("since_reset_note_fa") == js.SINCE_RESET_NOTE_FA)
# The params export decodes param_change's JSON: a negative nozzle offset is a number, as -1.5 is
prmroot = new_root("params-csv")
prmconn = opened(prmroot)
spool_file(prmroot, "ps-20261019T050000Z-" + Q + ".jsonl",
           line("ps", Q, 1, "config.file_changed", D1,
                data={"file": "nozzle-calibration.json", "sha256": "55" * 32, "body": {"nozzles": {}}, "changes": [
                    {"path": "nozzles.3.dx", "old": 0.12, "new": -0.05},
                    {"path": "nozzles.3.dy", "old": -0.3, "new": 7},
                    {"path": "nozzles.3.note", "old": "-tip", "new": "قدیمی"},
                    {"path": "nozzles.3.on", "old": True, "new": None},
                    {"path": "nozzles.3.extra", "new": {"a": [1, -2]}}]}))
drain(prmconn, prmroot)
prm = csv_rows(js.export_csv(prmconn, "params"))
prh = next(i for i, r in enumerate(prm) if "UTC" in r)
pcol = [prm[prh].index(c) for c in ("مسیر", "مقدار قبلی", "مقدار جدید")]
pv = {r[pcol[0]]: (r[pcol[1]], r[pcol[2]]) for r in prm[prh + 1:]}
check("the params export writes a negative offset raw (-0.05, never '-0.05); a text stays guarded text, true and null JSON",
      pv == {"nozzles.3.dx": ("0.12", "-0.05"), "nozzles.3.dy": ("-0.3", "7"), "nozzles.3.note": ("'-tip", "قدیمی"),
             "nozzles.3.on": ("true", "null"), "nozzles.3.extra": ("", '{"a":[1,-2]}')}, pv)
prmconn.close()
ro.close()
conn.close()
pconn.close()

# ==========================================================================================
# 16b. Excel (.xlsx) export: a package whose parts parse and whose relationships resolve; the
# CSV's rows, cell for cell; the note in row 1 and bold, frozen headers; right to left; numbers
# as number cells; text Excel would read as a formula kept as quoted text, with no formula in any
# part; the Persian round-trip; the limits; and the same bytes twice. Standard library only.
# openpyxl, where it is installed, reads the same bytes as an independent check.
# ==========================================================================================
XNS = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
XREL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
XPKG = "{http://schemas.openxmlformats.org/package/2006/relationships}"
XCT = "{http://schemas.openxmlformats.org/package/2006/content-types}"
XLSX_PARTS = {"[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels",
              "xl/worksheets/sheet1.xml", "xl/styles.xml", "xl/sharedStrings.xml"}
NUMBER_RX = re.compile(r"^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$")    # ASCII only; repr writes 1e-05 too


def csv_number(c):
    """Whether a CSV cell is a number cell: a number the CSV writes raw, except an integer Excel
    cannot hold exactly, which is text in the workbook, unquoted (see _xlsx_cell)."""
    if not NUMBER_RX.match(c):
        return False
    return "." in c or "e" in c.lower() or abs(int(c)) <= js.XLSX_EXACT_INT


def xcol(ref):
    """'AB12' is column 27, counted from 0."""
    n = 0
    for ch in re.match(r"[A-Z]+", ref).group(0):
        n = n * 26 + ord(ch) - 64
    return n - 1


def xparts(b):
    z = zipfile.ZipFile(io.BytesIO(b))
    return {n: z.read(n) for n in z.namelist()}


def xstrings(parts):
    return ["".join(t.text or "" for t in si.iter(XNS + "t"))
            for si in ET.fromstring(parts["xl/sharedStrings.xml"]).findall(XNS + "si")]


def xsheet(b):
    """(the row numbers as written, the rows) of the first sheet. A row maps a column index to
    (kind, text, style): kind 's' for a shared string, 'n' for a number, as the sheet writes it."""
    p = xparts(b)
    sst = xstrings(p)
    nums, rows = [], []
    for row in ET.fromstring(p["xl/worksheets/sheet1.xml"]).find(XNS + "sheetData").findall(XNS + "row"):
        nums.append(int(row.get("r")))
        cells = {}
        for c in row.findall(XNS + "c"):
            v = c.find(XNS + "v")
            style = int(c.get("s", "0"))
            if c.get("t") == "s":
                cells[xcol(c.get("r"))] = ("s", sst[int(v.text)], style)
            else:
                cells[xcol(c.get("r"))] = ("n", v.text, style)
        rows.append(cells)
    return nums, rows


def xpane(b):
    sv = ET.fromstring(xparts(b)["xl/worksheets/sheet1.xml"]).find(XNS + "sheetViews").find(XNS + "sheetView")
    return sv, sv.find(XNS + "pane")


def package_problems(b):
    """Why b is not a package Excel can take, as a list; empty when it is one."""
    try:
        z = zipfile.ZipFile(io.BytesIO(b))
        if z.testzip() is not None:
            return ["a zip entry fails its CRC"]
        names = z.namelist()
        if names[0] != "[Content_Types].xml" or set(names) != XLSX_PARTS or len(names) != len(XLSX_PARTS):
            return ["parts: %s" % names]
        p = {n: z.read(n) for n in names}
    except zipfile.BadZipFile as e:
        return ["not a zip: %s" % e]
    try:
        roots = {n: ET.fromstring(x) for n, x in p.items()}
    except ET.ParseError as e:
        return ["a part does not parse: %s" % e]
    problems = []
    overrides = {o.get("PartName") for o in roots["[Content_Types].xml"].findall(XCT + "Override")}
    if overrides != {"/" + n for n in XLSX_PARTS if n.startswith("xl/") and not n.startswith("xl/_rels/")}:
        problems.append("content type overrides: %s" % sorted(overrides))

    def rels(part):
        return {r.get("Id"): (r.get("Type").rsplit("/", 1)[1], r.get("Target"))
                for r in roots[part].findall(XPKG + "Relationship")}
    if rels("_rels/.rels") != {"rId1": ("officeDocument", "xl/workbook.xml")}:
        problems.append("package relationships: %s" % rels("_rels/.rels"))
    wb_rels = rels("xl/_rels/workbook.xml.rels")
    if wb_rels != {"rId1": ("worksheet", "worksheets/sheet1.xml"), "rId2": ("styles", "styles.xml"),
                   "rId3": ("sharedStrings", "sharedStrings.xml")}:
        problems.append("workbook relationships: %s" % wb_rels)
    sheet = roots["xl/workbook.xml"].find(XNS + "sheets").find(XNS + "sheet")
    if wb_rels.get(sheet.get(XREL + "id"), ("", ""))[0] != "worksheet":
        problems.append("the sheet's relationship is missing")
    return problems


def cells_against_csv(grid, crows):
    """The workbook against the CSV, cell for cell: a list of the differences, empty when there are
    none. A quoted cell is the CSV's cell less its apostrophe, any other cell is the CSV's text, a
    number cell is a CSV number and every CSV number is a number cell, and a text is quoted exactly
    when Excel would read it as a formula: a text the CSV writes raw as a number (an integer beyond
    15 digits) is text, not a formula, and is not quoted."""
    nums, xrows = grid
    bad = []
    if nums != list(range(1, len(crows) + 1)):
        bad.append(("row numbers", nums[:4], len(crows)))
    if len(xrows) != len(crows):
        bad.append(("row count", len(xrows), len(crows)))
    for i, (cr, xr) in enumerate(zip(crows, xrows), 1):
        for j in range(max([len(cr)] + [k + 1 for k in xr])):
            c = cr[j] if j < len(cr) else ""
            kind, text, style = xr.get(j, (None, "", 0))
            quoted = bool(style & 2)
            if ("'" + text if quoted else text) != c:
                bad.append(("text", i, j, c[:40], text[:40]))
            if (kind == "n") != csv_number(c):
                bad.append(("number", i, j, c[:40]))
            # the CSV writes a number raw, never with an apostrophe, so a text that it writes raw is not quoted
            if kind == "s" and (text.startswith(js._FORMULA_START) and not NUMBER_RX.match(c)) != quoted:
                bad.append(("quote", i, j, text[:40]))
    return bad


def grid_of_openpyxl(ws):
    """The same grid as xsheet, read by openpyxl."""
    nums, rows = [], []
    for r in ws.iter_rows():
        nums.append(r[0].row)
        cells = {}
        for c in r:
            v = c.value
            style = 2 if c.quotePrefix else 0
            if v is None:
                continue
            if isinstance(v, bool):
                cells[c.column - 1] = ("n", "1" if v else "0", style)
            elif isinstance(v, (int, float)):
                cells[c.column - 1] = ("n", str(v), style)
            else:
                cells[c.column - 1] = ("s", str(v), style)
        rows.append(cells)
    return nums, rows


ev_ro = js.read_only_connection(qdb)
pro_ro = js.read_only_connection(os.path.join(proot, "smt.db"))
prm_ro = js.read_only_connection(os.path.join(prmroot, "smt.db"))
ev_x = js.export_xlsx(ev_ro, "events")
ev_crows = csv_rows(js.export_csv(ev_ro, "events"))
ev_nums, ev_rows = xsheet(ev_x)
hdr = next(r for r in ev_crows if "UTC" in r)
check("the workbook is a well-formed package: a zip of seven parts, each parsing, whose relationships and content types resolve",
      package_problems(ev_x) == [], package_problems(ev_x))
sv, pane = xpane(ev_x)
check("the sheet is right to left, with the note and the headers frozen above the rows, and the headers in row 2",
      sv.get("rightToLeft") == "1" and pane is not None and pane.get("ySplit") == "2" and pane.get("topLeftCell") == "A3"
      and pane.get("state") == "frozen", (sv.attrib, None if pane is None else pane.attrib))
check("row 1 is the not-a-safety-function note, and row 2 is the CSV's header, in bold",
      ev_rows[0] == {0: ("s", js.NOTE_FA, 0)} and ev_nums[:2] == [1, 2]
      and [ev_rows[1][j][1] for j in range(len(hdr))] == hdr and all(ev_rows[1][j][2] & 1 for j in range(len(hdr))))
diffs = cells_against_csv((ev_nums, ev_rows), ev_crows)
check("the workbook has the CSV's rows and cells, one for one (%d rows, %d columns)" % (len(ev_crows), len(hdr)),
      not diffs, diffs[:5])
pr_row = ev_rows[next(i for i, r in enumerate(ev_rows) if r.get(hdr.index("پیام سرور")) == ("s", PERSIAN, 0))]
stop_row = ev_rows[next(i for i, r in enumerate(ev_rows) if r.get(hdr.index("نوع")) == ("s", "stop.software", 0))]
check("numbers are number cells: X -1.5, Y 451.25, the id and the sequence, and the fault code 902 of a stop",
      pr_row[hdr.index("X (mm)")] == ("n", "-1.5", 0) and pr_row[hdr.index("Y (mm)")] == ("n", "451.25", 0)
      and pr_row[hdr.index("شناسه")][0] == "n" and pr_row[hdr.index("شماره")] == ("n", "7", 0)
      and stop_row[hdr.index("کد خطا")] == ("n", "902", 0))
xstr = xstrings(xparts(ev_x))
check("Persian survives the workbook: the note and the note row's text are in sharedStrings unchanged, with their ZWNJ",
      js.NOTE_FA in xstr and PERSIAN in xstr and any("‌" in s for s in xstr))
texts = {txt: style for r in ev_rows for (kind, txt, style) in r.values() if kind == "s"}
no_f = not any(e.tag == XNS + "f" for e in ET.fromstring(xparts(ev_x)["xl/worksheets/sheet1.xml"]).iter())
check("text Excel would read as a formula is stored as text with quotePrefix, and no part holds a formula",
      all(texts.get(f, 0) & 2 for f in FORMULAS[:-1]) and not texts.get("plain text", 0) & 2 and no_f,
      {f: texts.get(f) for f in FORMULAS})
sx = ET.fromstring(xparts(ev_x)["xl/styles.xml"])
xfs, fonts = sx.find(XNS + "cellXfs").findall(XNS + "xf"), sx.find(XNS + "fonts").findall(XNS + "font")
check("the styles: four cell formats, quotePrefix on the two text formats, bold on the two header formats",
      len(xfs) == 4 and [x.get("quotePrefix") for x in xfs] == [None, None, "1", "1"]
      and [x.get("fontId") for x in xfs] == ["0", "1", "0", "1"]
      and fonts[1].find(XNS + "b") is not None and fonts[0].find(XNS + "b") is None)
check("the same rows give the same bytes, every time, and every part carries the one fixed time (1980-01-01 00:00)",
      js.export_xlsx(ev_ro, "events") == ev_x
      and all(i.date_time == (1980, 1, 1, 0, 0, 0) for i in zipfile.ZipFile(io.BytesIO(ev_x)).infolist()))
xr_split = js.read_export(ev_ro, "events")
try:
    js.read_export(ev_ro, "nothing")
    unknown_view_refused = False
except ValueError:
    unknown_view_refused = True
check("the workbook from read_export and xlsx_of is the one export_xlsx writes, and an unknown view is still a ValueError",
      js.xlsx_of("events", *xr_split) == ev_x and unknown_view_refused)

views = [("events", ev_ro, {}), ("events", ev_ro, {"cat": "stop"}), ("events", ev_ro, {"kind": "note"}),
         ("runs", ev_ro, {}), ("usage", ev_ro, {}), ("measurements", ev_ro, {}),
         ("params", prm_ro, {"file": "nozzle-calibration.json"}),
         ("production", pro_ro, {"from": "2026-10-19", "to": "2026-10-19", "group": "shift"}),
         ("production", pro_ro, {"from": "2026-10-19", "to": "2026-10-20", "group": "day", "kind": "route_test"})]
view_bad = {}
for view, c, flt in views:
    bx, bc = js.export_xlsx(c, view, flt), js.export_csv(c, view, flt)
    crows = csv_rows(bc)
    hi = next(i for i, r in enumerate(crows) if "UTC" in r)
    sheet_rows, pane_v = xsheet(bx), xpane(bx)[1]
    bad = cells_against_csv(sheet_rows, crows) + package_problems(bx)
    if not all(s & 1 for (_, _, s) in sheet_rows[1][hi].values()) or pane_v.get("ySplit") != str(hi + 1):
        bad.append(("header", hi))
    if bad:
        view_bad["%s %s" % (view, sorted(flt.items()))] = bad[:3]
check("every view's workbook has its CSV's rows, cell for cell, a bold header under its notes, and is a valid package (%s)"
      % ", ".join(js.CSV_VIEWS), not view_bad and set(v for v, _, _ in views) == set(js.CSV_VIEWS), view_bad)
try:
    import openpyxl
except ImportError:
    openpyxl = None
if openpyxl is None:
    print("SKIP openpyxl is not installed for this interpreter: the independent read is not run here")
else:
    bad_o = {}
    for view, c, flt in views:
        bx, bc = js.export_xlsx(c, view, flt), js.export_csv(c, view, flt)
        crows = csv_rows(bc)
        hi = next(i for i, r in enumerate(crows) if "UTC" in r)
        ws = openpyxl.load_workbook(io.BytesIO(bx)).worksheets[0]
        d = cells_against_csv(grid_of_openpyxl(ws), crows)
        if d or not ws.sheet_view.rightToLeft or ws.freeze_panes != "A%d" % (hi + 2):
            bad_o["%s %s" % (view, sorted(flt.items()))] = d[:3] or ws.freeze_panes
    check("openpyxl, an independent reader, reads every view cell for cell as the CSV, right to left, frozen under its header",
          not bad_o, bad_o)
bad = 0
for view, flt in (("everything", {}), ("events", {"from_ms": "x"})):
    try:
        js.export_xlsx(ev_ro, view, flt)
    except ValueError:
        bad += 1
saved_max = js.EXPORT_MAX_ROWS
js.EXPORT_MAX_ROWS = 3
try:
    js.export_xlsx(ev_ro, "events")
    too_many = False
except js.TooManyRows:
    too_many = True
finally:
    js.EXPORT_MAX_ROWS = saved_max
check("an unknown view or filter is a ValueError, and a workbook over EXPORT_MAX_ROWS is refused, never cut",
      bad == 2 and too_many)

wx_rows = [["=x", "x" * 40_000, "a\rb", "c\x0bd\ud800e", -3, True, None, float("nan"), 0.1, -0.05, 10 ** 20, 7]]
wx = js.write_xlsx(wx_rows, ["h"] * 12, "title", sheet_name="a:b/c?d\\e[f]")
wn, wr = xsheet(wx)
body_w = wr[2]
check("write_xlsx: a formula-like text is quoted, a long text is cut at the CSV's cut with the ellipsis, a CR survives, and"
      " XML's illegal characters become U+FFFD",
      wn == [1, 2, 3] and wr[0] == {0: ("s", "title", 0)} and body_w[0] == ("s", "=x", 2)
      and len(body_w[1][1]) == js.EXCEL_CELL_CHARS + 1 and body_w[1][1].endswith("…") and body_w[1][2] == 0
      and body_w[2] == ("s", "a\rb", 0) and body_w[3] == ("s", "c�d�e", 0)
      and body_w[4] == ("n", "-3", 0) and body_w[5] == ("n", "1", 0) and body_w[8] == ("n", "0.1", 0)
      and body_w[9] == ("n", "-0.05", 0) and body_w[10] == ("s", "100000000000000000000", 0)
      and body_w[11] == ("n", "7", 0) and 6 not in body_w and 7 not in body_w,
      {k: body_w.get(k) for k in range(12)})
check("write_xlsx: an empty or absent value is no cell, and a text that is empty is no cell either",
      6 not in body_w and js._xlsx_cell("") is None and js._xlsx_cell(None) is None and js._xlsx_cell(float("inf")) is None)
ASTRAL = "\U0001F600"


def units16(s):
    """A text's length in UTF-16 code units, which is how Excel counts the characters of a cell."""
    return len(s.encode("utf-16-le")) // 2


astral_sheet = xsheet(js.write_xlsx([[ASTRAL * 40_000, "x" * 31_999 + ASTRAL * 5]], ["h"], "t"))[1][2]
check("a text Excel counts in UTF-16 units is cut at 32,000 units, never inside a character, and ends in the ellipsis",
      astral_sheet[0] == ("s", ASTRAL * 16_000 + "…", 0) and units16(astral_sheet[0][1]) == js.EXCEL_CELL_CHARS + 1
      and astral_sheet[1] == ("s", "x" * 31_999 + "…", 0) and units16(astral_sheet[1][1]) <= js.EXCEL_CELL_CHARS,
      {k: (units16(v[1]), v[1][-1:]) for k, v in astral_sheet.items()})
check("... and the CSV cuts the same way; a text of exactly the limit in units is kept whole, one unit over is cut",
      js.csv_cell(ASTRAL * 40_000) == ASTRAL * 16_000 + "…" and js.csv_cell(ASTRAL * 16_000) == ASTRAL * 16_000
      and js._excel_cut("x" * 32_000) == "x" * 32_000 and js._excel_cut("x" * 32_001) == "x" * 32_000 + "…")
par_rows = [[1e-05, 1e+16, -10 ** 20, 10 ** 20, -0.05, True, "=x", "-y", 12]]
par_csv = [["t"], ["a"] * 9] + [[js.csv_cell(v) for v in row] for row in par_rows]
par_bad = cells_against_csv(xsheet(js.write_xlsx(par_rows, ["a"] * 9, "t")), par_csv)
check("the workbook and the CSV agree cell for cell on exponent floats, integers beyond 15 digits (text, unquoted, either"
      " sign), and formula-like text",
      not par_bad, par_bad)
wname = ET.fromstring(xparts(wx)["xl/workbook.xml"]).find(XNS + "sheets").find(XNS + "sheet").get("name")
check("sheet names: forbidden characters become '-', at most 31 characters, and an empty name gets the default",
      wname == "a-b-c-d-e-f-" and len(js._sheet_name("ص" * 50)) == 31 and js._sheet_name("'x'") == "x"
      and js._sheet_name("") == js.XLSX_SHEET_DEFAULT)
hw = js.write_xlsx([], ["=h1", "plain"], "t")
check("a header that starts with a formula character is quoted and bold, and an empty sheet is a valid package",
      xsheet(hw)[1][1] == {0: ("s", "=h1", 3), 1: ("s", "plain", 1)} and package_problems(hw) == []
      and xpane(hw)[1].get("ySplit") == "2" and xpane(hw)[1].get("topLeftCell") == "A3")
try:
    js.write_xlsx([], ["c"] * (js.XLSX_MAX_COLS + 1), "t")
    too_wide = False
except ValueError:
    too_wide = True
saved_rows = js.XLSX_MAX_ROWS
js.XLSX_MAX_ROWS = 3
try:
    js.write_xlsx([[1], [2], [3]], ["c"], "t")
    too_long = False
except ValueError:
    too_long = True
finally:
    js.XLSX_MAX_ROWS = saved_rows
check("a sheet Excel cannot hold (too many columns, too many rows) is a ValueError", too_wide and too_long)
big = [[i, "نازل %d" % i, -i / 4, "=x%d" % i] for i in range(5000)]
bw = js.write_xlsx(big, ["شماره", "نام", "میزان", "فرمول"], js.NOTE_FA, notes=["یادداشت"])
bn, brows = xsheet(bw)
check("a sheet of 5,000 rows is written whole and in order, and every formula-like text in it is quoted",
      bn == list(range(1, 5004)) and len(brows) == 5003 and package_problems(bw) == []
      and brows[-1] == {0: ("n", "4999", 0), 1: ("s", "نازل 4999", 0), 2: ("n", "-1249.75", 0), 3: ("s", "=x4999", 2)},
      brows[-1])
for c in (ev_ro, pro_ro, prm_ro):
    c.close()

# ==========================================================================================
# 17. Backups: verified, with the configuration archive, mirrored, recorded; retention
# ==========================================================================================
broot = new_root("backup")
code = os.path.join(TMP, "backup-code")
os.makedirs(os.path.join(code, "vision-cal", "records"))
CONFIG = {"machine-state.json": b'{"park": {"x": 10}}', "nozzle-calibration.json": b'{"nozzles": {}}',
          "job.json": "{\"name\": \"برد آزمایشی\"}".encode("utf-8"), "production-log.jsonl": L1,
          "vision-cal/active.json": b'{"top": "r2"}', "vision-cal/records/r2.json": b'{"id": "r2"}',
          # Production-cycle plan step 15: the feeders and the cycle data are archived as configuration (CONFIG_FILES).
          "feeders.json": b'{"version": 1, "feeders": {"3": {"x_mm": 300.0}}}', "cycle.json": b'{"version": 1, "ref_nozzle": 1}',
          # P1 fix round: the reference checks (the only full record of the measured homing repeatability) are archived too.
          "frame-checks.json": b'{"version": 1, "checks": []}'}
for rel, data in CONFIG.items():
    open(os.path.join(code, *rel.split("/")), "wb").write(data)
# H2 (2026-11-11): the named jobs and the version history are position data too, and are archived whole (CONFIG_TREES). A Persian job
# name, a job's .bak, jobs/.kept and jobs/.last.json, kept evidence that is NOT valid JSON, a copy in data-history/<file>/ and one in
# data-history/jobs/<name>.json/ (the folder is named after the job).
TREE = {"jobs/برد آزمایشی.json": "{\"name\": \"برد آزمایشی\", \"placements\": [{\"x\": 12.5}]}".encode("utf-8"),
        "jobs/برد آزمایشی.json.bak": b'{"name": "older"}',
        "jobs/plain.json": b'{"name": "plain"}',
        "jobs/.last.json": b'{"name": "plain", "how": "open"}',
        "jobs/.kept/plain.delete-20261018-120000-0123456789ab.json": b'{"name": "deleted, kept"}',
        "jobs/.kept/job.unreadable-20261018-120001-ba9876543210.json": b'{"this is not valid json',
        "data-history/feeders.json/20261018T120000000Z-api-feeders-save.json": b'{"version": 1, "feeders": {"3": {"x_mm": 299.5}}}',
        "data-history/jobs/برد آزمایشی.json/20261018T120000123Z-deleted.json": b'{"name": "history of a named job"}'}
# What the server leaves half-written beside them, and never data: the dotted temp of every atomic writer, and a job renamed by case.
TREE_TEMPS = {"jobs/.plain.json.0123456789abcdef0123456789abcdef.tmp": b'{"half',
              "jobs/Plain.json.0123456789abcdef0123456789abcdef.rename": b'{"half',
              "data-history/feeders.json/.20261018T120000999Z-write.json.0123456789abcdef0123456789abcdef.tmp": b'{"half'}
for rel, data in list(TREE.items()) + list(TREE_TEMPS.items()):
    os.makedirs(os.path.dirname(os.path.join(code, *rel.split("/"))), exist_ok=True)
    open(os.path.join(code, *rel.split("/")), "wb").write(data)
bconn = opened(broot)
spool_file(broot, "ps-20261019T050000Z-" + B + ".jsonl", line("ps", B, 1, "note", T0, msg="before the backup"))
drain(bconn, broot)
usb = os.path.join(TMP, "usb-stick")
os.makedirs(usb)
b1 = js.backup_now(None, broot, code, usb, t_ms=T0)
bpath = os.path.join(broot, "backup", "smt-20261019-050000.db")
bc = sqlite3.connect(bpath)
check("backup_now: a verified copy named by its UTC time, application_id and user_version kept",
      b1["ok"] and not b1["failures"] and b1["file"] == "smt-20261019-050000.db"
      and bc.execute("PRAGMA quick_check").fetchone()[0] == "ok"
      and bc.execute("PRAGMA application_id").fetchone()[0] == js.APPLICATION_ID
      and bc.execute("PRAGMA user_version").fetchone()[0] == 1 and bc.execute("SELECT COUNT(*) FROM event").fetchone()[0] == 1,
      b1["failures"])
bc.close()


def sha_of(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def sidecar(p):
    return open(p + ".sha256", encoding="ascii").read().split()


def z_read(zp, member):
    with zipfile.ZipFile(zp) as zz:
        return zz.read(member)


check("... its .sha256 sidecar reads '<sha256>  <name>' and matches", sidecar(bpath) == [sha_of(bpath), b1["file"]]
      and b1["sha256"] == sha_of(bpath) and not os.path.exists(bpath + ".part"))
zpath = os.path.join(broot, "backup", "config-20261019.zip")
with zipfile.ZipFile(zpath) as z:
    names = set(z.namelist())
    manifest = z.read("MANIFEST").decode("utf-8").splitlines()
    sums = dict((l.split("  ", 1)[1], l.split("  ", 1)[0]) for l in manifest if not l.startswith("#"))
    members_ok = all(hashlib.sha256(z.read(n)).hexdigest() == sums[n] and z.read(n) == CONFIG[n] for n in CONFIG)
    tree_ok = all(hashlib.sha256(z.read(n)).hexdigest() == sums[n] and z.read(n) == TREE[n] for n in TREE)
    tree_infos = {i.filename: i.flag_bits for i in z.infolist()}
check("the configuration archive holds every file there is, each with its sha256 in MANIFEST",
      names == set(CONFIG) | set(TREE) | {"MANIFEST"} and members_ok and sidecar(zpath)[0] == sha_of(zpath)
      and "# absent: job.json.bak" in manifest and "# absent: production-counters.json" in manifest, names)
# H2: the named jobs and the history, each with its own sha256 line, a Persian name stored as UTF-8, and the server's half-written files left out.
check("... the named jobs, jobs/.kept, jobs/.last.json and data-history, whole, each with its sha256 in MANIFEST and read back identical",
      tree_ok and set(TREE) <= set(sums) and sorted(TREE) == sorted(n for n in sums if n.split("/")[0] in ("jobs", "data-history")),
      sorted(sums))
check("... a Persian job name is a UTF-8 member name (the zip's language-encoding bit is set) and its MANIFEST line, and a copy of a file that was not valid JSON is kept as read",
      all(tree_infos[n] & 0x800 for n in TREE if not n.isascii()) and any(l.endswith("  jobs/برد آزمایشی.json") for l in manifest)
      and z_read(zpath, "jobs/.kept/job.unreadable-20261018-120001-ba9876543210.json") == b'{"this is not valid json'
      and not any("not valid JSON" in l and "unreadable-2026" in l for l in manifest), manifest)
check("... and the half-written temporary files of the server's writers are not in it, nor named as missing",
      not any(n in names for n in TREE_TEMPS) and not any(".tmp" in l or ".rename" in l for l in manifest), manifest)
check("... and says how much of the folders it took, and that nothing was cut",
      any(l == "# jobs/ and data-history/: %d files, %d bytes archived, at most %d bytes; %s." %
          (len(TREE), sum(len(v) for v in TREE.values()), js.CONFIG_TREE_MAX_BYTES, js.CONFIG_TREE_ORDER) for l in manifest)
      and not any("TRUNCATED" in l for l in manifest) and b1["config_zip"]["tree_files"] == len(TREE)
      and b1["config_zip"]["tree_bytes"] == sum(len(v) for v in TREE.values()) and b1["config_zip"]["tree_left_out"] == 0, manifest)
# Production-cycle plan step 15: the .bak copies of the two new files are archived when they exist, and named when they do not.
check("... and the feeders and cycle files, with their .bak copies named as absent when there are none",
      "# absent: feeders.json.bak" in manifest and "# absent: cycle.json.bak" in manifest
      and {"feeders.json", "cycle.json"} <= names
      and {"feeders.json", "feeders.json.bak", "cycle.json", "cycle.json.bak"} <= set(js.CONFIG_FILES), sorted(names))
check("... and frame-checks.json with its .bak named as absent when there is none (P1: the measured repeatability is archived)",
      "frame-checks.json" in names and "# absent: frame-checks.json.bak" in manifest
      and {"frame-checks.json", "frame-checks.json.bak"} <= set(js.CONFIG_FILES), sorted(names))
check("... and leaves evidence images out", not any(n.startswith("evidence") for n in names))
check("the mirror holds both, each read back and checked",
      b1["mirror"]["ok"] and sorted(os.listdir(usb)) == sorted([b1["file"], b1["file"] + ".sha256", "config-20261019.zip",
                                                                "config-20261019.zip.sha256"])
      and sha_of(os.path.join(usb, b1["file"])) == b1["sha256"] and sha_of(os.path.join(usb, "config-20261019.zip"))
      == sha_of(zpath) and not b1["warnings"], b1["mirror"])
stick = os.path.join(TMP, "no-such-stick")
b2 = js.backup_now(None, broot, code, stick, t_ms=T0 + 1000)
check("a mirror folder that is not there: the local backup stands, the mirror stage fails, and no folder is made",
      b2["ok"] and [f["stage"] for f in b2["failures"]] == ["mirror"] and not os.path.exists(stick)
      and [w["code"] for w in b2["warnings"]] == ["mirror_missing"] and stick in b2["warnings"][0]["fa"])
b3 = js.backup_now(None, broot, code, None, t_ms=T0 + 2000)
check("no mirror named: a warning that the backups live on one disk", b3["ok"] and not b3["failures"]
      and [w["code"] for w in b3["warnings"]] == ["mirror_unset"])
check("... and only the newest backup of a day is kept", sorted(n for n in os.listdir(os.path.join(broot, "backup"))
                                                              if n.endswith(".db")) == ["smt-20261019-050002.db"])
before_files = sorted(os.listdir(os.path.join(broot, "backup")))
b4 = js.backup_now(None, broot, code, None, t_ms=T0 + 3000, min_free_bytes=1 << 62)
check("too little free space: nothing is written, the stage is disk_space, the banner says backups wait",
      not b4["ok"] and [f["stage"] for f in b4["failures"]] == ["disk_space"]
      and sorted(os.listdir(os.path.join(broot, "backup"))) == before_files
      and b4["warnings"][0]["code"] == "disk_critical" and "پشتیبان‌گیری تا آزاد شدن فضا" in b4["warnings"][0]["fa"])
noroot = new_root("backup-no-db")
b5 = js.backup_now(None, noroot, code, None, t_ms=T0)
check("no database yet: the db stage fails and the configuration archive is still made",
      not b5["ok"] and [f["stage"] for f in b5["failures"]] == ["db"] and b5["config_zip"]["name"] == "config-20261019.zip")
drain(bconn, broot)
done = [json.loads(d) for (d,) in bconn.execute("SELECT data FROM event WHERE kind='backup.done' ORDER BY t_ms, id")]
failed = [json.loads(d)["stage"] for (d,) in bconn.execute("SELECT data FROM event WHERE kind='backup.failed' ORDER BY t_ms, id")]
check("every backup says what it did through the journal's spool: backup.done, backup.failed {stage}",
      [d["file"] for d in done] == ["smt-20261019-050000.db", "smt-20261019-050001.db", "smt-20261019-050002.db"]
      and done[0]["mirror"]["ok"] is True and done[1]["mirror"]["ok"] is False and failed == ["mirror", "disk_space"]
      and done[0]["config_zip"] == "config-20261019.zip", (done, failed))
bconn.close()

# ------------------------------------------------------------------------------------------
# H2 (2026-11-11): jobs/ and data-history/ in config-YYYYMMDD.zip. The positions the owner saved must still be in an archive when
# the disk that holds the live files is gone, so the named jobs and the version history are archived whole, newest first, within a cap
# whose cut is WRITTEN in the MANIFEST (an archive that is missing positions must not pass for a whole one).
# ------------------------------------------------------------------------------------------
def tree_code(name, files, mtimes=None):
    """A code folder holding just these files (rel -> bytes), with these modification times (rel -> epoch seconds)."""
    croot = os.path.join(TMP, name)
    os.makedirs(croot)
    for rel, data in files.items():
        p = os.path.join(croot, *rel.split("/"))
        os.makedirs(os.path.dirname(p), exist_ok=True)
        open(p, "wb").write(data)
        if mtimes and rel in mtimes:
            os.utime(p, (mtimes[rel], mtimes[rel]))
    return croot


def tree_backup(name, croot, spool=QUIET, **kw):
    """backup_now over a fresh data root with a database: (report, the archive's MANIFEST lines, its member names, its data root)."""
    droot = new_root(name)
    opened(droot).close()
    rep = js.backup_now(None, droot, croot, None, t_ms=T0, spool=spool, **kw)
    with zipfile.ZipFile(os.path.join(droot, "backup", "config-20261019.zip")) as zz:
        return rep, zz.read("MANIFEST").decode("utf-8").splitlines(), set(zz.namelist()) - {"MANIFEST"}, droot


EPOCH_OLD, EPOCH_NEW = ms("2026-01-01T00:00:00") / 1000, ms("2026-06-01T00:00:00") / 1000
CUT = {"jobs/a.json": b"a" * 100, "jobs/b.json": b"b" * 100,
       "data-history/feeders.json/20261010T100000000Z-api-x.json": b"1" * 50,
       "data-history/feeders.json/20261011T100000000Z-api-x.json": b"2" * 50,
       "data-history/feeders.json/20261012T100000000Z-api-x.json": b"3" * 50}
# The history's modification times run the OPPOSITE way to its stamps (a folder copied from another disk has them all set to the day it was copied),
# so a file that is ordered by its mtime and not by the stamp in its name is caught.
CUT_MTIMES = {"jobs/a.json": EPOCH_OLD, "jobs/b.json": EPOCH_NEW,
              "data-history/feeders.json/20261010T100000000Z-api-x.json": EPOCH_NEW + 3,
              "data-history/feeders.json/20261011T100000000Z-api-x.json": EPOCH_NEW + 2,
              "data-history/feeders.json/20261012T100000000Z-api-x.json": EPOCH_NEW + 1}
H10, H11, H12 = sorted(k for k in CUT if k.startswith("data-history/"))

cut_root = tree_code("tree-cut", CUT, CUT_MTIMES)
w1 = new_root("tree-cut-data")
w1c = opened(w1)
c1 = js.backup_now(None, w1, cut_root, None, t_ms=T0, tree_max_bytes=250)
with zipfile.ZipFile(os.path.join(w1, "backup", "config-20261019.zip")) as zz:
    c1_names, c1_man = set(zz.namelist()) - {"MANIFEST"}, zz.read("MANIFEST").decode("utf-8").splitlines()
drain(w1c, w1)
c1_failed = [json.loads(d) for (d,) in w1c.execute("SELECT data FROM event WHERE kind='backup.failed' ORDER BY t_ms, id")]
c1_done = [json.loads(d) for (d,) in w1c.execute("SELECT data FROM event WHERE kind='backup.done' ORDER BY t_ms, id")]
w1c.close()
check("the cap: the versions of a position file are taken first (newest by their STAMP, though their mtimes run the other way), then the named jobs newest first: "
      "with 250 bytes the three copies and the newest job fit, and the OLDER job is the one left out",
      c1_names == {H10, H11, H12, "jobs/b.json"} and c1["config_zip"]["tree_files"] == 4 and c1["config_zip"]["tree_bytes"] == 250, sorted(c1_names))
check("... the cut is WRITTEN in the MANIFEST: how many files and bytes, of which folders, the cap, the order the cap keeps things in, and the names",
      "# TRUNCATED: 1 files, 100 bytes of jobs/ and data-history/ are NOT in this archive, because more than 250 bytes of them exist; "
      "%s. Left out (in that order): jobs/a.json" % js.CONFIG_TREE_ORDER in c1_man
      and "# jobs/ and data-history/: 4 files, 250 bytes archived, at most 250 bytes; %s." % js.CONFIG_TREE_ORDER in c1_man
      and "the cap keeps the versions of feeders.json, cycle.json and nozzle-calibration.json first, then jobs/, then every other version, each newest first" in js.CONFIG_TREE_ORDER, c1_man)
check("... and the backup says it: the database copy is verified (ok), the config stage failed with the counts and the names, and the report carries them",
      c1["ok"] and [f["stage"] for f in c1["failures"]] == ["config"]
      and "the archive is cut: 1 files (100 bytes) of jobs/ and data-history/ are not in it" in c1["failures"][0]["error"]
      and js.CONFIG_TREE_ORDER in c1["failures"][0]["error"] and "Left out: jobs/a.json" in c1["failures"][0]["error"]
      and c1["config_zip"]["tree_left_out"] == 1 and c1["config_zip"]["tree_left_out_bytes"] == 100
      and [f["stage"] for f in c1_failed] == ["config"] and c1_done[0]["config_tree_left_out"] == 1
      and c1_done[0]["config_tree_files"] == 4 and c1_done[0]["config_tree_bytes"] == 250, (c1["failures"], c1_failed, c1_done))
c2, c2_man, c2_names, _ = tree_backup("tree-cut-150", cut_root, tree_max_bytes=150)
check("with 150 bytes only the three position-file copies fit: BOTH jobs go before any of them is given up (jobs are never taken ahead of a copy of the file the owner taught)",
      c2_names == {H10, H11, H12} and c2["config_zip"]["tree_left_out"] == 2 and c2["config_zip"]["tree_left_out_bytes"] == 200
      and any(l.startswith("# TRUNCATED: 2 files, 200 bytes ") and l.endswith("Left out (in that order): jobs/b.json, jobs/a.json") for l in c2_man), c2_man)

# The order itself, one file of each class and each class's two members: the cap keeps class 0 (the versions of feeders.json, cycle.json and
# nozzle-calibration.json) first, then the named jobs (class 1), then every other version (class 2: data-history/job.json/, data-history/jobs/<name>/),
# whatever the stamps and the modification times say between the classes.
check("_tree_class: the versions of the three position files are 0, anything under jobs/ is 1, every other version in data-history/ is 2",
      [js._tree_class(r) for r in ("data-history/feeders.json/20261012T100000000Z-x.json", "data-history/cycle.json/20261012T100000000Z-x.json",
                                   "data-history/nozzle-calibration.json/20261012T100000000Z-x.json", "jobs/a.json", "jobs/.kept/x.json", "jobs/.last.json",
                                   "data-history/job.json/20261012T100000000Z-x.json", "data-history/jobs/a.json/20261012T100000000Z-x.json",
                                   "data-history/feeders.json")] == [0, 0, 0, 1, 1, 1, 2, 2, 2]
      and js.CONFIG_TREE_POSITION_LEAVES == ("feeders.json", "cycle.json", "nozzle-calibration.json"))
def left_out_names(man):
    """The names the MANIFEST's TRUNCATED line spells out, in the order it gives them."""
    lines = [l for l in man if l.startswith("# TRUNCATED")]
    return lines[0].split("Left out (in that order): ", 1)[1].split(", ") if lines else []


ORDER = {"data-history/feeders.json/20260101T100000000Z-api-x.json": b"f" * 50,
         "data-history/cycle.json/20260102T100000000Z-api-x.json": b"c" * 50,
         "data-history/nozzle-calibration.json/20260103T100000000Z-api-x.json": b"n" * 50,
         "jobs/j1.json": b"j" * 50,
         "data-history/jobs/j1.json/20261201T100000000Z-deleted.json": b"h" * 50,
         "data-history/job.json/20261201T100000000Z-api-x.json": b"w" * 50}
ORDER_MTIMES = {"jobs/j1.json": EPOCH_OLD}          # the job is the OLDEST file by its mtime, and the class-2 copies are the newest by their stamp
o1, o1_man, o1_names, _ = tree_backup("tree-order-200", tree_code("tree-order", ORDER, ORDER_MTIMES), tree_max_bytes=200)
check("the cap keeps the position files' versions, then the job, and gives up the other versions first, whatever the stamps and mtimes say between classes (cap 200: four of six)",
      o1_names == {n for n in ORDER if js._tree_class(n) < 2} | {"jobs/j1.json"} and o1["config_zip"]["tree_left_out"] == 2
      and sorted(left_out_names(o1_man)) == sorted(n for n in ORDER if js._tree_class(n) == 2), (sorted(o1_names), o1_man))
o2, _o2m, o2_names, _ = tree_backup("tree-order-150", tree_code("tree-order-150-code", ORDER, ORDER_MTIMES), tree_max_bytes=150)
check("... and with room for three, it is the three position files' versions, and the job is given up before any of them",
      o2_names == {n for n in ORDER if js._tree_class(n) == 0} and o2["config_zip"]["tree_left_out"] == 3, sorted(o2_names))

# A file that does not fit never stops a smaller one behind it, in the same class or the next.
SKIP = {"data-history/feeders.json/20261012T100000000Z-api-big.json": b"B" * 200,
        "data-history/feeders.json/20261011T100000000Z-api-small.json": b"s" * 50,
        "jobs/j.json": b"j" * 40}
k1, k1_man, k1_names, _ = tree_backup("tree-skip", tree_code("tree-skip-code", SKIP), tree_max_bytes=120)
check("a file that does not fit does not stop a smaller one behind it: the newest copy (200 bytes) is left out and named, the older copy (50) and the job (40) still go in",
      k1_names == {"data-history/feeders.json/20261011T100000000Z-api-small.json", "jobs/j.json"} and k1["config_zip"]["tree_left_out"] == 1
      and left_out_names(k1_man) == ["data-history/feeders.json/20261012T100000000Z-api-big.json"]
      and any(l.startswith("# TRUNCATED: 1 files, 200 bytes ") and l.endswith("Left out (in that order): data-history/feeders.json/20261012T100000000Z-api-big.json") for l in k1_man), k1_man)
c3, c3_man, c3_names, _ = tree_backup("tree-cut-none", cut_root)
check("with the default cap (%d MiB) all of them are in and nothing is cut" % (js.CONFIG_TREE_MAX_BYTES >> 20),
      js.CONFIG_TREE_MAX_BYTES == 256 * 1024 * 1024 and c3_names == set(CUT) and not c3["failures"] and c3["config_zip"]["tree_left_out"] == 0
      and not any("TRUNCATED" in l for l in c3_man), c3["failures"])
many = {"data-history/cycle.json/2026101%dT10000000%dZ-api-x.json" % (d, i): b"x" for d in range(1, 3) for i in range(1, 6)}
c4, c4_man, _c4n, _ = tree_backup("tree-cut-many", tree_code("tree-many", many), tree_max_bytes=0)
check("a MANIFEST line never spells out more than %d names: the rest are counted ('and N more')" % js.CONFIG_TREE_LISTED,
      js.CONFIG_TREE_LISTED == 20 and js._listed(["n%d" % i for i in range(25)]) == ", ".join("n%d" % i for i in range(20)) + " and 5 more"
      and js._listed(["a", "b"]) == "a, b" and c4["config_zip"]["tree_left_out"] == 10 and any("TRUNCATED: 10 files, 10 bytes" in l for l in c4_man), c4_man)
many2 = {"data-history/cycle.json/20261001T10000000%dZ-api-x.json" % i: b"x" for i in range(10)}
many2.update({"data-history/feeders.json/20261002T1000000%02dZ-api-x.json" % i: b"x" for i in range(15)})
c5, c5_man, _c5n, _ = tree_backup("tree-cut-25", tree_code("tree-many-25", many2), tree_max_bytes=0)
check("... 25 files left out: the MANIFEST line and the failure message each name 20 and count the 5 more",
      c5["config_zip"]["tree_left_out"] == 25 and any(l.startswith("# TRUNCATED: 25 files, 25 bytes ") and l.endswith(" and 5 more") for l in c5_man)
      and [f["stage"] for f in c5["failures"]] == ["config"] and c5["failures"][0]["error"].endswith(" and 5 more"), (c5_man, c5["failures"]))

# A folder that is not there is no fault, and a folder with nothing in it is none either.
nf_root = tree_code("tree-none", {"job.json": b'{"x": 1}'})
n1, n1_man, n1_names, _ = tree_backup("tree-none-data", nf_root)
check("no jobs/ and no data-history/ (a machine that has saved no named job): the archive is made, the MANIFEST names both as absent, nothing fails",
      not n1["failures"] and n1["ok"] and n1_names == {"job.json"} and "# absent: jobs/" in n1_man and "# absent: data-history/" in n1_man
      and "# jobs/ and data-history/: 0 files, 0 bytes archived, at most %d bytes; %s." % (js.CONFIG_TREE_MAX_BYTES, js.CONFIG_TREE_ORDER) in n1_man
      and n1["config_zip"]["tree_files"] == 0, (n1["failures"], n1_man))
os.makedirs(os.path.join(nf_root, "jobs"))
os.makedirs(os.path.join(nf_root, "data-history", "feeders.json"))
n2, n2_man, n2_names, _ = tree_backup("tree-empty-data", nf_root)
check("... and the folders there but empty: the same, and neither is called absent", not n2["failures"] and n2_names == {"job.json"}
      and "# absent: jobs/" not in n2_man and "# absent: data-history/" not in n2_man, n2_man)
open(os.path.join(nf_root, "jobs", "only.json"), "wb").write(b"{}")
shutil.rmtree(os.path.join(nf_root, "data-history"))
n3, n3_man, n3_names, _ = tree_backup("tree-jobs-only-data", nf_root)
check("... and jobs/ alone: it is archived, and data-history/ is named absent", n3_names == {"job.json", "jobs/only.json"}
      and "# absent: data-history/" in n3_man and "# absent: jobs/" not in n3_man and not n3["failures"], n3_man)

# What cannot be read is named, never skipped without a word, and never costs the other files.
unr_root = tree_code("tree-unreadable", {"jobs/plain.json": b'{"name": "plain"}', "jobs/other.json": b'{"name": "other"}',
                                        "jobs/gone.json": b'{"name": "gone"}',
                                        "data-history/feeders.json/20261012T100000000Z-api-x.json": b"{}"})
refused_path = os.path.join(unr_root, "jobs", "plain.json")
gone_path = os.path.join(unr_root, "jobs", "gone.json")


def tree_open(path, *a, **k):
    if str(path) == refused_path:
        raise PermissionError(13, "The process cannot access the file because it is being used by another process", str(path))
    if str(path) == gone_path:
        raise FileNotFoundError(2, "No such file or directory", str(path))      # it was there when the folder was listed
    return open(path, *a, **k)


js.open = tree_open
try:
    u1, u1_man, u1_names, _ = tree_backup("tree-unreadable-data", unr_root)
finally:
    del js.open
check("a job another process holds open: it is read again, stays refused, is named in the MANIFEST and fails stage config, and the other files are archived",
      u1["ok"] and u1["config_zip"]["unreadable"] == ["jobs/plain.json"] and "jobs/plain.json" not in u1_names
      and {"jobs/other.json", "data-history/feeders.json/20261012T100000000Z-api-x.json"} <= u1_names
      and any(l.startswith("# unreadable, not archived (PermissionError") and l.endswith(": jobs/plain.json") for l in u1_man)
      and [(f["stage"], "jobs/plain.json" in f["error"]) for f in u1["failures"]] == [("config", True)], (u1["failures"], u1_man))
check("... a file that was deleted or moved between the listing and the read is said so ('vanished'), and that is no failure",
      u1["config_zip"]["vanished"] == ["jobs/gone.json"] and "jobs/gone.json" not in u1_names
      and "# vanished while the archive was written, not archived: jobs/gone.json" in u1_man
      and all("gone.json" not in f["error"] for f in u1["failures"]), u1_man)
real_scandir = os.scandir
locked_dir = os.path.join(unr_root, "jobs", "locked")
os.makedirs(locked_dir)


def tree_scandir(path="."):
    if str(path) == locked_dir:
        raise PermissionError(13, "Permission denied", str(path))
    return real_scandir(path)


os.scandir = tree_scandir
try:
    u2, u2_man, u2_names, _ = tree_backup("tree-locked-data", unr_root)
finally:
    os.scandir = real_scandir
check("a folder that cannot be listed is named in the MANIFEST (with a trailing /) and fails stage config, and the rest is archived",
      u2["ok"] and "jobs/locked/" in u2["config_zip"]["unreadable"] and {"jobs/plain.json", "jobs/other.json"} <= u2_names
      and any(l.startswith("# unreadable, not archived (PermissionError") and l.endswith(": jobs/locked/") for l in u2_man)
      and any(f["stage"] == "config" and "jobs/locked/" in f["error"] for f in u2["failures"]), (u2["failures"], u2_man))
if os.name != "nt" and hasattr(os, "symlink"):
    os.rmdir(locked_dir)
    try:
        os.symlink(unr_root, os.path.join(unr_root, "jobs", "loop"), target_is_directory=True)
    except OSError:
        pass
    open(os.path.join(unr_root, "jobs", "x\n" + "0" * 64 + "  forged.json"), "wb").write(b"{}")
    u3, u3_man, u3_names, _ = tree_backup("tree-odd-data", unr_root)
    check("a link to a folder is not followed (a link back to the code folder would never end), and a name with a line break is not archived: "
          "named with its break escaped, so it can never write a MANIFEST line of its own",
          not any(n.startswith("jobs/loop") for n in u3_names) and {"jobs/plain.json", "jobs/other.json"} <= u3_names
          and not any(l.startswith("0" * 64) for l in u3_man) and not any("forged.json" in n for n in u3_names)
          and any("\\n" + "0" * 64 in l and "line break" in l for l in u3_man), (sorted(u3_names), u3_man))
else:
    check("(links and a line break in a name: not made on this OS)", True)


def raw_manifest(droot):
    """The MANIFEST exactly as written (a str, never split by a reader that breaks lines at more than \\n)."""
    with zipfile.ZipFile(os.path.join(droot, "backup", "config-20261019.zip")) as zz:
        return zz.read("MANIFEST").decode("utf-8")


# Every character str.splitlines() breaks a line at is written out, not carried: a MANIFEST reader that splits on \r alone, on U+2028, on a vertical tab or
# on U+0085 is fooled by a name that holds one as surely as by \n, and what follows the break would read as a MANIFEST line of its own.
if os.name != "nt":
    lb_names = {"cr": "jobs/a\r" + "1" * 64 + "  forged-cr.json", "ls": "jobs/b\u2028" + "2" * 64 + "  forged-ls.json",
                "vt": "jobs/c\x0b" + "3" * 64 + "  forged-vt.json", "nel": "jobs/d\x85" + "4" * 64 + "  forged-nel.json"}
    lb_root = tree_code("tree-linebreak", dict({"jobs/ok.json": b"{}"}, **{n: b"{}" for n in lb_names.values()}))
    lb, lb_man, lb_names_in, lb_data = tree_backup("tree-linebreak-data", lb_root)
    lb_raw = raw_manifest(lb_data)
    check("a name with \\r, U+2028, a vertical tab or U+0085 in it (not only \\n) is named with the break written out, never archived, and never writes a MANIFEST line of its own",
          lb_names_in == {"jobs/ok.json"} and len(lb["config_zip"]["unreadable"]) == 4
          and not any(l.startswith(d * 64) for l in lb_raw.splitlines() for d in "1234")
          and len(lb_raw.splitlines()) == lb_raw.count("\n")                      # no character but \n breaks a line of the MANIFEST
          and all(e in lb_raw for e in ("\\r" + "1" * 64, "\\u2028" + "2" * 64, "\\x0b" + "3" * 64, "\\x85" + "4" * 64)), (sorted(lb_names_in), lb_man))
    check("... and each of the four is named with the reason, and stage config fails (an archive missing a file is not a whole one)",
          sum(1 for l in lb_man if l.startswith("# unreadable, not archived (its name has a line break") ) == 4
          and [f["stage"] for f in lb["failures"]] == ["config"], (lb["failures"], lb_man))
    # A folder that cannot be listed, whose NAME and whose error text hold line breaks: both are escaped (the folder's name is in the MANIFEST line, the text is in it too).
    lbd_root = tree_code("tree-linebreak-dir", {"jobs/ok.json": b"{}"})
    lbd_dir = os.path.join(lbd_root, "jobs", "lock\u2028" + "5" * 64 + "  ed")
    os.makedirs(lbd_dir)

    def lbd_scandir(path="."):
        if str(path) == lbd_dir:
            raise PermissionError(13, "Permission\ndenied\r" + "6" * 64 + "  forged-msg", str(path))
        return real_scandir(path)

    os.scandir = lbd_scandir
    try:
        lbd, lbd_man, lbd_names, lbd_data = tree_backup("tree-linebreak-dir-data", lbd_root)
    finally:
        os.scandir = real_scandir
    lbd_raw = raw_manifest(lbd_data)
    check("a folder that cannot be listed, with a line break in its NAME and in the error's text: both written out, the rest archived, no forged MANIFEST line",
          lbd_names == {"jobs/ok.json"} and any("/" in e and e.startswith("jobs/lock") for e in lbd["config_zip"]["unreadable"])
          and not any(l.startswith(d * 64) for l in lbd_raw.splitlines() for d in "56") and len(lbd_raw.splitlines()) == lbd_raw.count("\n")
          and "\\u2028" + "5" * 64 in lbd_raw and "\\ndenied\\r" + "6" * 64 in lbd_raw, (lbd["config_zip"]["unreadable"], lbd_man))
    # A file whose stat fails with a message that holds line breaks: the same.
    st_root = tree_code("tree-stat-error", {"jobs/ok.json": b"{}", "jobs/sick.json": b"{}"})
    sick_path = os.path.join(st_root, "jobs", "sick.json")
    real_stat = os.stat

    def sick_stat(path, *a, **k):
        if str(path) == sick_path:
            raise OSError(5, "Input/output\nerror\u2028" + "7" * 64 + "  forged-stat")
        return real_stat(path, *a, **k)

    os.stat = sick_stat
    try:
        st1, st1_man, st1_names, st1_data = tree_backup("tree-stat-error-data", st_root)
    finally:
        os.stat = real_stat
    st1_raw = raw_manifest(st1_data)
    check("a file that cannot be examined (stat fails, the error's text holds line breaks): named with the text on one line, the rest archived, stage config fails",
          st1_names == {"jobs/ok.json"} and st1["config_zip"]["unreadable"] == ["jobs/sick.json"] and [f["stage"] for f in st1["failures"]] == ["config"]
          and not any(l.startswith("7" * 64) for l in st1_raw.splitlines()) and len(st1_raw.splitlines()) == st1_raw.count("\n")
          and "\\nerror\\u2028" + "7" * 64 in st1_raw, (st1["failures"], st1_man))
else:
    check("(names with line breaks: not made on this OS)", True)

# The server's temporary names are left out; a name that only LOOKS like one is data and is archived.
nd_root = tree_code("tree-nodot-tmp", {"jobs/notes.tmp": b"keep me", "jobs/.last.json": b"{}", "jobs/job.rename.json": b"{}",
                                       "jobs/.half.json.0123456789abcdef0123456789abcdef.tmp": b"half",
                                       "jobs/Half.json.0123456789abcdef0123456789abcdef.rename": b"half"})
nd1, nd1_man, nd1_names, _ = tree_backup("tree-nodot-tmp-data", nd_root)
check("a file called x.tmp with NO leading dot is a job, not the server's half-written copy: it is archived (and .last.json, job.rename.json); the dotted .tmp and the .rename are not",
      nd1_names == {"jobs/notes.tmp", "jobs/.last.json", "jobs/job.rename.json"} and not nd1["failures"], (sorted(nd1_names), nd1_man))

# A file another process holds open for a moment (Windows: a sharing violation, an antivirus scan) is read again, as the fixed files are: it is archived,
# not named unreadable, and nothing fails.
tl_root = tree_code("tree-transient", {"jobs/busy.json": b'{"name": "busy"}', "jobs/free.json": b"{}"})
busy_path = os.path.join(tl_root, "jobs", "busy.json")
tl_calls, tl_naps = [], []


def tl_open(path, *a, **k):
    if str(path) == busy_path:
        tl_calls.append(1)
        if len(tl_calls) == 1:
            raise PermissionError(13, "The process cannot access the file because it is being used by another process", str(path))
    return open(path, *a, **k)


js.open = tl_open
real_sleep_tl = time.sleep
time.sleep = lambda secs: tl_naps.append(secs)
try:
    tl, tl_man, tl_names, _ = tree_backup("tree-transient-data", tl_root)
finally:
    del js.open
    time.sleep = real_sleep_tl
check("a job another process holds for an instant is read again and archived (the first open is refused, the second is read): not named unreadable, no failure, and the wait was a short one",
      tl_names == {"jobs/busy.json", "jobs/free.json"} and len(tl_calls) == 2 and tl["config_zip"]["unreadable"] == [] and not tl["failures"]
      and tl_naps and max(tl_naps) <= 0.5 and not any("unreadable" in l for l in tl_man), (tl_calls, tl_naps, tl_man))

# A file that stays unreadable is named with the OS's own message, and that message is written on ONE line too (a message may carry a line break, and
# what follows it must not read as a MANIFEST line of its own).
if os.name != "nt":
    ul_root = tree_code("tree-unreadable-text", {"jobs/ok.json": b"{}", "jobs/locked.json": b"{}"})
    locked_path = os.path.join(ul_root, "jobs", "locked.json")

    def ul_open(path, *a, **k):
        if str(path) == locked_path:
            raise PermissionError(13, "sharing\nviolation\r" + "8" * 64 + "  forged-read", str(path))
        return open(path, *a, **k)

    js.open = ul_open
    real_sleep_ul = time.sleep
    time.sleep = lambda secs: None
    try:
        ul, ul_man, ul_names, ul_data = tree_backup("tree-unreadable-text-data", ul_root)
    finally:
        del js.open
        time.sleep = real_sleep_ul
    ul_raw = raw_manifest(ul_data)
    check("a file that stays unreadable is named with the OS's message on ONE line (the message holds \\n and \\r): no forged MANIFEST line, the rest archived, stage config fails",
          ul_names == {"jobs/ok.json"} and ul["config_zip"]["unreadable"] == ["jobs/locked.json"] and [f["stage"] for f in ul["failures"]] == ["config"]
          and not any(l.startswith("8" * 64) for l in ul_raw.splitlines()) and len(ul_raw.splitlines()) == ul_raw.count("\n")
          and "sharing\\nviolation\\r" + "8" * 64 in ul_raw, (ul["failures"], ul_man))

# The zip format holds dates from 1980 to 2107. A file whose time is outside that (copied from a medium with no clock: epoch 0; a clock gone wrong:
# year 2200) must still be archived, with the nearest date the format can write, not stop the archive with a ValueError.
check("_zip_date: a normal time is itself, before 1980 is 1980-01-01, after 2107 is 2107-12-31 23:59:58, the edges are themselves, and a time that is not a date is the backup's own",
      js._zip_date(ms("2026-06-01T12:34:56") / 1000, T0) == (2026, 6, 1, 12, 34, 56)
      and js._zip_date(0, T0) == (1980, 1, 1, 0, 0, 0) and js._zip_date(ms("1979-12-31T23:59:59") / 1000, T0) == (1980, 1, 1, 0, 0, 0)
      and js._zip_date(ms("1980-01-01T00:00:00") / 1000, T0) == (1980, 1, 1, 0, 0, 0)
      and js._zip_date(ms("2200-06-01T00:00:00") / 1000, T0) == (2107, 12, 31, 23, 59, 58)
      and js._zip_date(ms("2107-12-31T23:59:58") / 1000, T0) == (2107, 12, 31, 23, 59, 58)
      and js._zip_date(1e30, T0) == (2026, 10, 19, 5, 0, 0) and js._zip_date(float("nan"), T0) == (2026, 10, 19, 5, 0, 0)
      and js._zip_date(-1e30, T0) == (2026, 10, 19, 5, 0, 0))
ZD = {"job.json": b'{"x": 1}', "jobs/zero.json": b"{}", "jobs/y1979.json": b"{}", "jobs/y2200.json": b"{}", "jobs/ok.json": b"{}"}
ZD_TIMES = {"job.json": 0, "jobs/zero.json": 0, "jobs/y1979.json": ms("1979-06-01T00:00:00") / 1000, "jobs/y2200.json": ms("2200-06-01T00:00:00") / 1000,
            "jobs/ok.json": ms("2026-06-01T12:34:56") / 1000}
zd, zd_man, zd_names, zd_data = tree_backup("tree-zipdate-data", tree_code("tree-zipdate", ZD, ZD_TIMES))
with zipfile.ZipFile(os.path.join(zd_data, "backup", "config-20261019.zip")) as zz:
    zd_dates = {i.filename: i.date_time for i in zz.infolist()}
check("a file with the time 0, a time before 1980 or a time in 2200 is archived (a fixed file and the jobs alike), with the nearest date the zip can write, and nothing fails",
      zd["ok"] and not zd["failures"] and zd_names == set(ZD)
      and zd_dates["job.json"] == (1980, 1, 1, 0, 0, 0) and zd_dates["jobs/zero.json"] == (1980, 1, 1, 0, 0, 0) and zd_dates["jobs/y1979.json"] == (1980, 1, 1, 0, 0, 0)
      and zd_dates["jobs/y2200.json"] == (2107, 12, 31, 23, 59, 58) and zd_dates["jobs/ok.json"] == (2026, 6, 1, 12, 34, 56), (zd["failures"], zd_dates))

# A file that is not a regular file is never opened (a named pipe in jobs/ would block the backup for ever), and a file that grew between the listing
# and the read is held to the cap by what was READ, not by what the listing said.
if os.name != "nt" and hasattr(os, "mkfifo"):
    fifo_root = tree_code("tree-fifo", {"jobs/real.json": b"{}"})
    os.mkfifo(os.path.join(fifo_root, "jobs", "pipe.json"))
    f1c, f1_man, f1_names, _ = tree_backup("tree-fifo-data", fifo_root)
    check("a named pipe in jobs/ is passed over (never opened: it would block for ever), the real job is archived, and nothing fails",
          f1_names == {"jobs/real.json"} and not f1c["failures"] and not any("pipe.json" in l for l in f1_man), f1_man)
else:
    check("(a named pipe: not made on this OS)", True)
grow_root = tree_code("tree-grow", {"jobs/small.json": b"s" * 100, "jobs/grows.json": b"g" * 10})
grow_path = os.path.join(grow_root, "jobs", "grows.json")


def grow_open(path, *a, **k):
    if str(path) == grow_path:
        return io.BytesIO(b"G" * 500)       # the listing said 10 bytes; 500 are read
    return open(path, *a, **k)


js.open = grow_open
try:
    g1, g1_man, g1_names, _ = tree_backup("tree-grow-data", grow_root, tree_max_bytes=300)
finally:
    del js.open
check("a file that grew between the listing and the read is held to the cap by what was READ: it is left out and named, not archived over the cap",
      "jobs/grows.json" not in g1_names and "jobs/small.json" in g1_names and g1["config_zip"]["tree_left_out"] == 1 and g1["config_zip"]["tree_bytes"] == 100
      and any(l.startswith("# TRUNCATED: 1 files, 500 bytes ") for l in g1_man), g1_man)
# A file that is over the cap by the size the LISTING gave is not opened at all: a runaway file in a watched folder is left out and named without being
# read into memory first (the check after the read is for a file that grew meanwhile, above).
big_root = tree_code("tree-big", {"jobs/small.json": b"s" * 100, "jobs/big.json": b"B" * 400})
big_path = os.path.join(big_root, "jobs", "big.json")
big_opened = []


def spy_open(path, *a, **k):
    big_opened.append(str(path))
    return open(path, *a, **k)


js.open = spy_open
try:
    b1, b1_man, b1_names, _ = tree_backup("tree-big-data", big_root, tree_max_bytes=300)
finally:
    del js.open
check("a file over the cap by its LISTED size is never opened: it is left out and named, and the file that fits is archived",
      big_path not in big_opened and "jobs/big.json" not in b1_names and "jobs/small.json" in b1_names and b1["config_zip"]["tree_left_out"] == 1
      and any(l.startswith("# TRUNCATED: 1 files, 400 bytes ") for l in b1_man), (big_opened, b1_man))
# Kept evidence of a file that did NOT parse is read once and kept as read: no waiting for it to become valid JSON (the fixed files wait, a half-written
# machine-state.json may be about to be whole; these are written whole and never changed in place).
nap = []
real_sleep = time.sleep
time.sleep = lambda secs: nap.append(secs)
try:
    e1, e1_man, e1_names, _ = tree_backup("tree-evidence-data", tree_code("tree-evidence", {"jobs/.kept/job.unreadable-20261018-120001-ba9876543210.json": b'{"not valid'}))
finally:
    time.sleep = real_sleep
check("kept evidence that is not valid JSON is archived as read with no wait for it to parse (the fixed files may wait for a half-written file; these never do)",
      e1_names == {"jobs/.kept/job.unreadable-20261018-120001-ba9876543210.json"} and nap == [] and not e1["failures"]
      and not any("not valid JSON" in l for l in e1_man), (nap, e1_man))
# The archive is read back before it is kept, member by member: a member that does not read back as its MANIFEST line says (here a jobs/ file and a fixed
# file, read back wrong) fails stage config and leaves NO archive behind, never one that says what it does not hold.
real_zip_open = zipfile.ZipFile.open
rb_root = tree_code("tree-readback", {"jobs/plain.json": b'{"name": "plain"}', "job.json": b'{"x": 1}'})


def bad_zip_open(self, name, mode="r", *a, **k):
    fh = real_zip_open(self, name, mode, *a, **k)
    if mode == "r" and getattr(name, "filename", name) == "jobs/plain.json":
        return io.BytesIO(fh.read()[:-1] + b"X")
    return fh


zipfile.ZipFile.open = bad_zip_open
try:
    rb_data = new_root("tree-readback-data")
    opened(rb_data).close()
    rb = js.backup_now(None, rb_data, rb_root, None, t_ms=T0, spool=QUIET)
finally:
    zipfile.ZipFile.open = real_zip_open
check("a member that does not read back as its MANIFEST line says: stage config fails with its name, and no archive is kept",
      [f["stage"] for f in rb["failures"]] == ["config"] and "jobs/plain.json" in rb["failures"][0]["error"] and "does not match its MANIFEST line" in rb["failures"][0]["error"]
      and rb["config_zip"] is None and not os.path.exists(os.path.join(rb_data, "backup", "config-20261019.zip"))
      and not any(n.endswith(".part") for n in os.listdir(os.path.join(rb_data, "backup"))), (rb["failures"], os.listdir(os.path.join(rb_data, "backup"))))

# The mirror's copy is the same archive, with the jobs and the history in it (the disk that died is the point).
with zipfile.ZipFile(os.path.join(usb, "config-20261019.zip")) as zz:
    usb_names = set(zz.namelist())
check("the mirror holds the archive with the named jobs and the history in it", set(TREE) <= usb_names
      and z_read(os.path.join(usb, "config-20261019.zip"), "jobs/برد آزمایشی.json") == TREE["jobs/برد آزمایشی.json"], sorted(usb_names))

# The file table of docs/CYCLE-DATA.md and the archive, both ways (scripts/test_config_archive_table.mjs reads the same two lists as text and is in the runner;
# this suite is run by hand). Read: the first column of the first table under «## Files», every `code span` in it; a path that ends in / is a folder (it
# must be a CONFIG_TREES entry), any other is a file (it must be in CONFIG_FILES). The other way: every position file the project writes is in the table, and
# every entry of CONFIG_FILES is in the table, is the .bak of one that is, or is on the short list of files archived on purpose and not in the table.
doc_text = open(os.path.join(ROOT, "docs", "CYCLE-DATA.md"), encoding="utf-8").read()
files_sec = doc_text.split("\n## Files\n", 1)[1].split("\n## ", 1)[0].split("\n### ", 1)[0]
doc_paths = [p for row in files_sec.splitlines() if row.startswith("| `") for p in re.findall(r"`([^`]+)`", row.split("|")[1])]
doc_missing = [p for p in doc_paths if (p.rstrip("/") not in js.CONFIG_TREES if p.endswith("/") else p not in js.CONFIG_FILES)]
check("every path in the file table of docs/CYCLE-DATA.md (%d found) is in CONFIG_FILES or is a folder in CONFIG_TREES" % len(doc_paths),
      len(doc_paths) >= 8 and {"machine-state.json", "nozzle-calibration.json", "feeders.json", "cycle.json", "job.json", "jobs/", "data-history/"} <= set(doc_paths)
      and not doc_missing, (doc_paths, doc_missing))
POSITION_PATHS = ["machine-state.json", "nozzle-calibration.json", "feeders.json", "cycle.json", "job.json", "frame-checks.json", "jobs/", "data-history/"]
ARCHIVED_NOT_IN_TABLE = {"production-log.jsonl", "production-counters.json", "vision-cal/active.json"}
not_in_table = [p for p in POSITION_PATHS if p not in doc_paths]
not_accounted = [f for f in js.CONFIG_FILES if f not in doc_paths and f not in ARCHIVED_NOT_IN_TABLE
                 and not (f.endswith(".bak") and (f[:-4] in doc_paths or f[:-4] in ARCHIVED_NOT_IN_TABLE))]
check("... and the other way: every position file the project writes is in the table, and every entry of CONFIG_FILES is in the table, the .bak of one that is, or on the short list of archived non-positions",
      not not_in_table and not not_accounted and ARCHIVED_NOT_IN_TABLE <= set(js.CONFIG_FILES)
      and ["%s/" % t for t in js.CONFIG_TREES] == ["jobs/", "data-history/"], (not_in_table, not_accounted))

# What Windows refuses (a file another process holds open, a sharing violation), simulated by
# making the call fail: the kept files must still match their sidecars, and one refused file
# or removal never loses the rest.
froot = new_root("backup-refused")
fconn = opened(froot)
fconn.close()
fmirror = os.path.join(TMP, "usb-refused")
os.makedirs(fmirror)
fdir = os.path.join(froot, "backup")
f1 = js.backup_now(None, froot, code, fmirror, t_ms=T0, spool=QUIET)
fz, fmz = os.path.join(fdir, "config-20261019.zip"), os.path.join(fmirror, "config-20261019.zip")
real_replace, real_remove = os.replace, os.remove


def refuse(names, call):
    def patched(*a):
        if any(str(a[-1] if call is real_replace else a[0]).endswith(n) for n in names):
            raise PermissionError(13, "The process cannot access the file because it is being used by another process")
        return call(*a)
    return patched


def matches(p):
    return os.path.exists(p) and sidecar(p) == [sha_of(p), os.path.basename(p)]


def leftovers(*dirs):
    return [n for d in dirs for n in os.listdir(d) if n.endswith(".part")]


z_before, mz_before = sha_of(fz), sha_of(fmz)
js.os.replace = refuse([os.path.join(fdir, "config-20261019.zip")], real_replace)
try:
    f2 = js.backup_now(None, froot, code, fmirror, t_ms=T0 + 60_000, spool=QUIET)
finally:
    js.os.replace = real_replace
check("a day's second archive that cannot replace the first: stage config fails, and the kept one still matches its sidecar",
      f1["ok"] and not f1["failures"] and f2["ok"] and [f["stage"] for f in f2["failures"]] == ["config"]
      and sha_of(fz) == z_before and matches(fz) and matches(os.path.join(fdir, f2["file"])) and not leftovers(fdir, fmirror),
      (f2["failures"], leftovers(fdir, fmirror)))
js.os.replace = refuse([fmz], real_replace)
try:
    f3 = js.backup_now(None, froot, code, fmirror, t_ms=T0 + 120_000, spool=QUIET)
finally:
    js.os.replace = real_replace
check("... the same in the mirror: the mirror stage fails, and the mirror's archive still matches its sidecar",
      f3["ok"] and [f["stage"] for f in f3["failures"]] == ["mirror"] and sha_of(fmz) == mz_before and matches(fmz)
      and matches(fz) and sha_of(fz) != z_before and not leftovers(fdir, fmirror), (f3["failures"], leftovers(fdir, fmirror)))
js.os.replace = refuse([fz + ".sha256"], real_replace)
try:
    f4 = js.backup_now(None, froot, code, None, t_ms=T0 + 180_000, spool=QUIET)
finally:
    js.os.replace = real_replace
check("... and a sidecar that cannot be put in place leaves none, never one that describes another file",
      [f["stage"] for f in f4["failures"]] == ["config"] and os.path.exists(fz) and not os.path.exists(fz + ".sha256")
      and not leftovers(fdir), (f4["failures"], leftovers(fdir)))
f5 = js.backup_now(None, froot, code, None, t_ms=T0 + 240_000, spool=QUIET)
check("... which the next backup of the day puts right", not f5["failures"] and matches(fz), f5["failures"])

state_file = os.path.join(code, "machine-state.json")
hits = []


def refused_open(times):
    def patched(path, *a, **k):
        if str(path) == state_file and len(hits) < times:
            hits.append(path)
            raise PermissionError(13, "The process cannot access the file because it is being used by another process",
                                  str(path))
        return open(path, *a, **k)
    return patched


js.open = refused_open(1)
try:
    s1b = js.backup_now(None, froot, code, None, t_ms=T0 + 300_000, spool=QUIET)
finally:
    del js.open
check("a sharing violation while machine-state.json is read: it is read again and archived, and nothing fails",
      len(hits) == 1 and not s1b["failures"] and "machine-state.json" in (s1b["config_zip"] or {}).get("files", [])
      and not (s1b["config_zip"] or {}).get("unreadable"), s1b["failures"])
hits.clear()
js.open = refused_open(10 ** 6)
try:
    s2b = js.backup_now(None, froot, code, None, t_ms=T0 + 360_000, spool=QUIET)
finally:
    del js.open
with zipfile.ZipFile(fz) as z:
    znames = set(z.namelist())
    zman = z.read("MANIFEST").decode("utf-8").splitlines()
check("... one that stays refused is named in the MANIFEST, the other files are archived, and stage config says so",
      s2b["ok"] and (s2b["config_zip"] or {}).get("unreadable") == ["machine-state.json"] and "machine-state.json" not in znames
      and znames == set(CONFIG) - {"machine-state.json"} | set(TREE) | {"MANIFEST"} and matches(fz)
      and any(l.startswith("# unreadable, not archived (PermissionError") and l.endswith(": machine-state.json")
              for l in zman)
      and [(f["stage"], "machine-state.json" in f["error"]) for f in s2b["failures"]] == [("config", True)],
      (s2b["failures"], sorted(znames)))

# Retention past a file it cannot remove, here and in the mirror
old_days = ["202609%02d" % d for d in range(1, 21)]
for d_ in (fdir, fmirror):
    for day in old_days:
        n = "smt-%s-050000.db" % day
        open(os.path.join(d_, n), "wb").write(b"x")
        open(os.path.join(d_, n + ".sha256"), "w").write("0" * 64 + "  " + n + "\n")
stuck = ["smt-202609%02d-050000.db" % d for d in (1, 4, 7)]
js.os.remove = refuse(stuck, real_remove)
try:
    rp = js.backup_now(None, froot, code, fmirror, t_ms=T0 + 420_000, spool=QUIET)
finally:
    js.os.remove = real_remove
gone = ["smt-202609%02d-050000.db" % d for d in (2, 3, 5, 6)]
check("retention that cannot remove a file goes on with the rest, here and in the mirror",
      all(all(n in os.listdir(d_) and n + ".sha256" in os.listdir(d_) for n in stuck)
          and not any(g in os.listdir(d_) for g in gone) and "smt-%s-050000.db" % old_days[7] in os.listdir(d_)
          for d_ in (fdir, fmirror)), rp["pruned"])
check("... and says so as stage retention, never as a missing mirror, while the mirror holds both files verified",
      rp["ok"] and [f["stage"] for f in rp["failures"]] == ["retention"] * 6
      and sum(fmirror in f["error"] for f in rp["failures"]) == 3 and rp["mirror"]["ok"] and not rp["mirror"]["error"]
      and not any(w["code"] == "mirror_missing" for w in rp["warnings"])
      and matches(os.path.join(fmirror, rp["file"])) and matches(fmz), (rp["failures"], rp["warnings"]))

# A backup taken while another thread ingests
croot = new_root("backup-concurrent")
CC = "k" * 32
with open(os.path.join(croot, "spool", "ps-20261019T050000Z-" + CC + ".jsonl"), "wb") as f:
    f.write(b"".join(line("ps", CC, i, "counters", T0 + i, data={"delta": {"feeder:5|strokes_cmd": 1}})
                     for i in range(1, 20_001)))
cconn = opened(croot)
worker = threading.Thread(target=lambda: drain(cconn, croot, read_max=8192))
worker.start()
verified = []
for k in range(3):
    time.sleep(0.15)
    if not worker.is_alive():
        break
    r = js.backup_now(None, croot, code, None, t_ms=T0 + k * 1000)
    p = r["path"] or ""
    ok = r["ok"] and os.path.exists(p) and sidecar(p)[0] == sha_of(p)
    if ok:
        c = sqlite3.connect(p)
        ok = (c.execute("PRAGMA quick_check").fetchone()[0] == "ok" and c.execute("PRAGMA application_id").fetchone()[0]
              == js.APPLICATION_ID and c.execute("PRAGMA user_version").fetchone()[0] == 1)
        n = c.execute("SELECT COUNT(*) FROM event WHERE kind='counters'").fetchone()[0]
        u = c.execute("SELECT COALESCE(SUM(value), 0) FROM usage_hour WHERE item='feeder:5'").fetchone()[0]
        c.close()
        verified.append((ok, n, u))
worker.join()
check("backups taken while another thread ingests pass quick_check, keep application_id, user_version and sidecar",
      len(verified) >= 2 and all(v[0] for v in verified), verified)
check("... and each is one consistent moment: its events and its usage totals agree (%s)" % [v[1] for v in verified],
      all(v[1] == v[2] for v in verified) and any(0 < v[1] < 20_000 for v in verified), verified)
check("... while the ingest itself finished every line", one(cconn, "SELECT COUNT(*) FROM event WHERE kind='counters'") == 20_000)
cconn.close()

# Retention, on names alone: 450 days with two backups each, configuration archives for 100 days
rdir = os.path.join(TMP, "retention")
os.makedirs(rdir)
start = datetime(2025, 7, 1, tzinfo=timezone.utc)
db_names, zip_names = [], []
for d in range(450):
    day = (start + timedelta(days=d)).strftime("%Y%m%d")
    for hms in ("020000", "140000"):
        n = "smt-%s-%s.db" % (day, hms)
        db_names.append(n)
        open(os.path.join(rdir, n), "wb").write(b"x")
        open(os.path.join(rdir, n + ".sha256"), "w").write("0" * 64 + "  " + n + "\n")
    if d >= 350:
        zip_names.append("config-%s.zip" % day)
        open(os.path.join(rdir, zip_names[-1]), "wb").write(b"z")
others = ["smt-premigration-v1-to-v2-20250701-000000.db", "notes.txt", "smt-20250701-000000.db.part",
          "smt-20250701-000000.db.part-journal"]
for n in others:
    open(os.path.join(rdir, n), "wb").write(b"keep")
old_part = "smt-20250702-000000.db.part"
old_part_journal = "smt-20250702-000000.db.part-journal"     # SQLite's rollback journal beside a .part copy
for n in (old_part, old_part_journal):
    open(os.path.join(rdir, n), "wb").write(b"crash")
    os.utime(os.path.join(rdir, n), (time.time() - 7200, time.time() - 7200))
removed = js.prune_backups(os.path.join(rdir))
left = set(os.listdir(rdir))
days = sorted({n[4:12] for n in db_names}, reverse=True)
months = sorted({n[4:10] for n in db_names}, reverse=True)
want_db = {"smt-%s-140000.db" % d for d in days[:14]} | {max(n for n in db_names if n[4:10] == m) for m in months[:12]}
zdays = sorted({n[7:15] for n in zip_names}, reverse=True)
want_zip = {"config-%s.zip" % d for d in zdays[:30]} | {max(n for n in zip_names if n[7:13] == m) for m in {z[7:13] for z in zip_names}}
check("retention keeps the newest backup of each of the 14 most recent days and of the 12 most recent months",
      {n for n in left if n.endswith(".db")} == want_db | {others[0]} and len(want_db) == 14 + 12 - 1, len(want_db))
check("... removes a pruned backup's sidecar with it and keeps each kept one's",
      {n for n in left if n.endswith(".sha256")} == {n + ".sha256" for n in want_db})
check("... keeps configuration archives for 30 days plus the newest of every month",
      {n for n in left if n.endswith(".zip")} == want_zip and len(want_zip) == 30 + 2, sorted(want_zip))
check("... never touches a pre-migration backup or any other file, and clears a crash's stale .part only",
      all(n in left for n in others) and old_part not in left and old_part in removed)
check("... and a stale .part-journal with it (a backup stopped half way), never a fresh one",
      old_part_journal not in left and old_part_journal in removed and others[3] in left)

# Retention through backup_now itself, with an injected clock: 20 days, across a month's end
iroot = new_root("retention-clock")
iconn = opened(iroot)
iconn.close()
t_first = ms("2026-09-25T05:00:00")
for d in range(20):
    rr = js.backup_now(None, iroot, code, None, t_ms=t_first + d * 86_400_000, spool=QUIET)
    if not rr["ok"] or rr["failures"]:
        break
kept_db = sorted(n for n in os.listdir(os.path.join(iroot, "backup")) if n.endswith(".db"))
want = sorted({"smt-%s-050000.db" % (datetime(2026, 9, 25) + timedelta(days=d)).strftime("%Y%m%d") for d in range(6, 20)}
              | {"smt-20260930-050000.db"})
check("backup_now with an injected clock applies the same retention: 14 daily, and September's newest",
      kept_db == want and len(want) == 15, kept_db)
check("... and keeps all 20 days of configuration archives",
      len([n for n in os.listdir(os.path.join(iroot, "backup")) if n.endswith(".zip")]) == 20)

# ==========================================================================================
# 18. Recovery: a corrupt page is restored from the newest verified backup and replayed
# ==========================================================================================


def mixed(boot, n, t0, seq0=1):
    out = []
    for i in range(n):
        s, t = seq0 + i, t0 + i * 1000
        k = i % 5
        if k == 0:
            out.append(line("ps", boot, s, "counters", t, mono=t - t0, data={"delta": {"feeder:3|strokes_cmd": 1}}))
        elif k == 1:
            out.append(line("ps", boot, s, "refusal", t, mono=t - t0, msg="ZMC not connected", route="/api/jog"))
        elif k == 2:
            out.append(line("ps", boot, s, "note", t, mono=t - t0, msg="یادداشت %d" % i, subj="nozzle:%d" % (1 + i % 12)))
        elif k == 3:
            out.append(line("ps", boot, s, "arm", t, mono=t - t0, st={"armed": True, "en": True}))
        else:
            out.append(line("ps", boot, s, "safe_state", t, mono=t - t0, msg="Operator disarmed", st={"armed": False, "en": False}))
    return out


def identities(c):
    return set(c.execute("SELECT src, boot, seq FROM event").fetchall())


EVENT_ID_COLS = {"run": ("start_event_id", "end_event_id"), "measurement": ("event_id",), "maintenance_action": ("event_id",),
                 "config_snapshot": ("event_id",), "param_change": ("event_id",), "vcal_activation": ("event_id",),
                 "setting": ("event_id",)}


def canonical(c):
    """Every table's rows with event ids replaced by the event's (src, boot, seq): what a
    rebuild must reproduce even when it numbers the rows in another order."""
    ident = {i: (s, b, q) for i, s, b, q in c.execute("SELECT id, src, boot, seq FROM event")}
    out = {}
    for t in [r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT IN "
                                      "('meta', 'schema_migration')")]:
        cols = [r[1] for r in c.execute("PRAGMA table_info(%s)" % t)]
        rows = []
        for r in c.execute("SELECT * FROM " + t):
            d = dict(zip(cols, r))
            if t in ("event", "bad_line", "param_change"):
                d.pop("id")
            for col in EVENT_ID_COLS.get(t, ()):
                d[col] = ident.get(d[col], d[col])
            rows.append(repr(sorted(d.items())))
        out[t] = sorted(rows)
    return out


rroot = new_root("recover")
RA, RB = "1" * 32, "2" * 32
spool_file(rroot, "ps-20261019T050000Z-" + RA + ".jsonl", *mixed(RA, 1500, T0))
open(os.path.join(rroot, "production-log.jsonl"), "wb").write(PR[0])
rconn = opened(rroot)
drain(rconn, rroot, t_ms=FIXED)
bk = js.backup_now(None, rroot, rroot, None, t_ms=T0)
spool_file(rroot, "ps-20261019T060000Z-" + RB + ".jsonl", *mixed(RB, 1500, T0 + H))
open(os.path.join(rroot, "production-log.jsonl"), "ab").write(PR[1])
drain(rconn, rroot, t_ms=FIXED)
before_ids, before_snap = identities(rconn), snapshot(rconn)
rconn.close()
db = os.path.join(rroot, "smt.db")


def corrupt(path):
    size = os.path.getsize(path)
    with open(path, "r+b") as f:
        for pg in range(3, min(size // 4096, 40), 3):
            f.seek((pg - 1) * 4096)
            f.write(b"\xff" * 48)


# A stale, non-empty WAL beside the damaged file, holding a row smt.db never had: recover() must
# keep it with the damaged file and never let SQLite apply it to the restored one.
stale = os.path.join(TMP, "stale.db")
shutil.copyfile(db, stale)
c = sqlite3.connect(stale)
c.execute("PRAGMA wal_autocheckpoint=0")
c.execute("INSERT INTO setting(key, value) VALUES ('stale_wal', '\"applied\"')")
c.commit()
stale_wal = open(stale + "-wal", "rb").read()
c.close()
corrupt(db)
damaged = sha_of(db)
verdict = js.check_db(db)
check("corrupting bytes in pages of smt.db is found by check_db", verdict[0] is False, verdict)
open(db + "-wal", "wb").write(stale_wal)
rec = js.recover(rroot, rroot, t_ms=FIXED)
kept_main = os.path.join(rroot, rec["kept"][0])
check("recover() keeps the damaged file under smt.db.corrupt-<utc>, byte for byte",
      rec["kept"][0].startswith("smt.db.corrupt-") and sha_of(kept_main) == damaged
      and all(k.startswith("smt.db.corrupt-") for k in rec["kept"]), rec["kept"])
kept_wal = [k for k in rec["kept"] if k.endswith("-wal")]
c = js.read_only_connection(db)
stale_rows = one(c, "SELECT COUNT(*) FROM setting WHERE key='stale_wal'")
c.close()
check("... and the stale WAL beside it too, byte for byte, never applied to the restored file",
      len(stale_wal) > 32 and kept_wal == [rec["kept"][0] + "-wal"]
      and open(os.path.join(rroot, kept_wal[0]), "rb").read() == stale_wal
      and js.check_db(db)[0] is True and stale_rows == 0, (rec["kept"], stale_rows))
check("... restores the newest backup whose sha256 verifies", rec["backup"] and rec["backup"]["name"] == bk["file"]
      and not rec["rebuilt"] and rec["events"] > 1500, rec)
rconn = opened(rroot)
check("... and replays from its cursors to the identical (src, boot, seq) set", identities(rconn) == before_ids,
      len(identities(rconn) ^ before_ids))
after_snap = snapshot(rconn)
check("... indeed to identical tables, row for row", after_snap == before_snap,
      [t for t in before_snap if after_snap.get(t) != before_snap[t]])
check("... with the Persian banner naming the backup's date and the kept file",
      rec["warning"]["code"] == "db_recovered" and "1405/07/27" in rec["warning"]["fa"] and rec["kept"][0] in rec["warning"]["fa"])
drain(rconn, rroot, t_ms=FIXED)
dr = [json.loads(d) for (d,) in rconn.execute("SELECT data FROM event WHERE kind='db.recovered'")]
check("db.recovered reaches the database at the next ingest, through the journal's spool",
      len(dr) == 1 and dr[0]["backup"] == bk["file"] and dr[0]["events_replayed"] == rec["events"]
      and dr[0]["kept"] == rec["kept"], dr)

# A newer backup that no longer matches its sidecar, and one made by a newer version, are passed over.
nb = js.backup_now(None, rroot, rroot, None, t_ms=T0 + 86_400_000)
drain(rconn, rroot, t_ms=FIXED)
reference = identities(rconn)
with open(nb["path"], "r+b") as f:
    f.seek(nb["bytes"] // 2)
    f.write(b"\x00garbage\x00")
newer_name = "smt-20261021-050000.db"
newer = os.path.join(rroot, "backup", newer_name)
shutil.copyfile(os.path.join(rroot, "backup", bk["file"]), newer)
c = sqlite3.connect(newer)
c.execute("PRAGMA user_version=7")
c.commit()
c.close()
open(newer + ".sha256", "w").write(sha_of(newer) + "  " + newer_name + "\n")
rconn.close()
corrupt(db)
try:
    rec2 = js.recover(rroot, rroot, t_ms=FIXED)
except sqlite3.DatabaseError as e:            # it restored one it may not write to
    rec2 = {"backup": None, "rejected": [], "error": str(e)}
why = {r["name"]: r["why"] for r in rec2["rejected"]}
check("recover() passes over a backup made by a newer version and one that no longer matches its sidecar",
      rec2["backup"] and rec2["backup"]["name"] == bk["file"] and "newer version" in why.get(newer_name, "")
      and "sidecar" in why.get(nb["file"], ""), rec2["rejected"])
rconn = opened(rroot)
check("... and still replays to the identical set", identities(rconn) == reference)
drain(rconn, rroot, t_ms=FIXED)
reference = canonical(rconn)
rconn.close()

# No usable backup: the database is rebuilt from every source.
shutil.rmtree(os.path.join(rroot, "backup"))
corrupt(db)
rec3 = js.recover(rroot, rroot, t_ms=FIXED)
rconn = opened(rroot)
check("with no backup, recover() rebuilds from every spool and production-log.jsonl",
      rec3["rebuilt"] and rec3["backup"] is None and rec3["warning"]["code"] == "db_rebuilt" and len(rec3["kept"]) >= 1)
check("... and the rebuild is identical, row for row, up to the order rows were numbered in",
      canonical(rconn) == reference, [t for t in reference if canonical(rconn).get(t) != reference[t]])
drain(rconn, rroot, t_ms=FIXED)
reference_ids = identities(rconn)
rconn.close()

# The command line: --rebuild and --backup-now, and the lock that keeps them from the service
STORE = [sys.executable, "-I", os.path.join(ROOT, "journal_store.py")]
lock = js.DataLock(rroot)
check("journal.lock: a second holder is refused at once", lock.acquire() and not js.DataLock(rroot).acquire())
t_wait = time.monotonic()
late = js.DataLock(rroot).acquire(wait_s=0.3)
t_wait = time.monotonic() - t_wait
check("... and one that waits (acquire(wait_s), for Windows' late release after a kill) gives up after wait_s",
      not late and 0.25 <= t_wait < 2.0, t_wait)
held_sha = sha_of(db)
r = subprocess.run(STORE + ["--rebuild", "--data-root", rroot, "--code-root", rroot], capture_output=True)
check("--rebuild exits 3 and changes nothing while journal.lock is held",
      r.returncode == 3 and sha_of(db) == held_sha and not any("before-rebuild" in n for n in os.listdir(rroot)), r.stdout[-300:])
lock.release()
holder, waiter = js.DataLock(rroot), js.DataLock(rroot)
held = holder.acquire()
threading.Timer(0.2, holder.release).start()
t_wait = time.monotonic()
got = waiter.acquire(wait_s=5)
t_wait = time.monotonic() - t_wait
waiter.release()
check("... while a waiter gets the lock once its holder lets go", held and got and 0.15 <= t_wait < 4.0, t_wait)
r = subprocess.run(STORE + ["--rebuild", "--data-root", rroot, "--code-root", rroot], capture_output=True)
out = json.loads(r.stdout.decode("utf-8")) if r.returncode == 0 else {}
rconn = opened(rroot)
check("--rebuild rebuilds from every source and keeps the old file as smt.db.before-rebuild-<utc>",
      out.get("rebuilt") and out.get("reason") == "rebuild" and out["kept"][0].startswith("smt.db.before-rebuild-")
      and identities(rconn) == reference_ids, (r.returncode, r.stderr[-300:]))
rconn.close()
r = subprocess.run(STORE + ["--backup-now", "--data-root", rroot, "--code-root", code], capture_output=True)
out = json.loads(r.stdout.decode("utf-8")) if r.stdout else {}
check("--backup-now takes a verified backup and prints what it did",
      r.returncode == 0 and out.get("ok") and os.path.exists(os.path.join(rroot, "backup", out["file"]))
      and out["config_zip"]["files"], (r.returncode, r.stderr[-300:]))
check("check_db: ok for a sound file, not a verdict for a missing one, damaged for one that is not a database",
      js.check_db(db) == (True, "ok") and js.check_db(os.path.join(rroot, "nothing.db"))[0] is None
      and js.check_db(junk)[0] is False)

# ==========================================================================================
# 19. The command line, the docs and the headers
# ==========================================================================================
good = spool_file(new_root("cli"), "ps-20261019T050000Z-" + B + ".jsonl", line("ps", B, 1, "note", T0), line("ps", B, 2, "spool.close", T0 + 1))
r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "journal_store.py"), "--check-spool", good], capture_output=True)
check("--check-spool exits 0 on a good file", r.returncode == 0 and json.loads(r.stdout.decode("utf-8"))["valid"] == 2, r.stderr[-300:])
r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "journal_store.py"), "--check-spool", w.path], capture_output=True)
check("--check-spool exits 1 on a file with a bad line or a seq gap", r.returncode == 1)
r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "journal_store.py"), "--dump-kinds"], capture_output=True)
dump = json.loads(r.stdout.decode("utf-8")) if r.returncode == 0 else {}
check("--dump-kinds prints every kind, cause, warning and the note as UTF-8 JSON",
      len(dump.get("kinds", [])) == len(js.EVENT_KINDS) and len(dump.get("causes", [])) == len(js.CAUSES)
      and dump.get("note_fa") == js.NOTE_FA and {w["code"] for w in dump.get("warnings", [])} == set(js.WARNINGS))
check("every warning says what clears it (رفع) or where to look",
      all("رفع" in fa or code in ("dropped", "db_recovered", "tz_mismatch", "previous_session_armed")
          for code, fa in js.WARNINGS.items()))
check("warning() fills what it is given and leaves the rest visible",
      js.warning("dropped", n=3)["fa"].startswith("3 رویداد") and "{از}" in js.warning("dropped", n=3)["fa"])
doc = open(os.path.join(ROOT, "docs", "JOURNAL.md"), encoding="utf-8").read()
missing = [k for k, *_ in js.EVENT_KINDS if "`" + k + "`" not in doc] + [c for c, *_ in js.CAUSES if "`" + c + "`" not in doc]
check("docs/JOURNAL.md names every kind and cause", not missing, missing)
# The check above passes when a cause's name appears in prose alone (a renamed table row still
# has the name in a paragraph). This one needs each cause's own row of the cause table, with its
# kind, severity and title exactly as CAUSES has them, so a row that drifts from the code fails.
doc_rows = set(line.strip() for line in doc.split("\n") if line.startswith("| `"))
rows_wrong = [c for c, k, s, t in js.CAUSES if "| `%s` | `%s` | %s | %s |" % (c, k, s, t) not in doc_rows]
check("docs/JOURNAL.md's cause table has each cause's row exactly as CAUSES states it", not rows_wrong, rows_wrong)
# The checks above go from the code to the docs. These go the other way (merge of the 0201 track): every row of the cause table
# (a bare name in the first column and one of the cause kinds in the second; the settings and routes tables have a route or a
# settings name in the first column instead) must be a cause CAUSES has, so a row left behind for a cause that was removed
# fails. The held-port condition was named three ways before the merges (head_reports_unheard, head_reports and
# board_reports_unbound) and one is kept, board_reports_unbound, so the other two are also named here as absent: the
# decision is pinned in the docs on its own, not only by the rows that happen to match.
CAUSE_KINDS = sorted({k for _, k, _, _ in js.CAUSES})
CAUSE_ROW = re.compile(r"\| `([a-z0-9_]+)` \| `(?:%s)` \|" % "|".join(re.escape(k) for k in CAUSE_KINDS))
doc_cause_names = [m.group(1) for m in (CAUSE_ROW.match(line.strip()) for line in doc.split("\n")) if m]
doc_rows_extra = sorted(set(doc_cause_names) - set(c for c, _, _, _ in js.CAUSES))
check("docs/JOURNAL.md's cause table has no row for a cause that CAUSES does not have",
      not doc_rows_extra and len(doc_cause_names) == len(js.CAUSES), [doc_rows_extra, len(doc_cause_names), len(js.CAUSES)])
check("... and no cause has two rows in it", len(doc_cause_names) == len(set(doc_cause_names)),
      sorted(n for n in set(doc_cause_names) if doc_cause_names.count(n) > 1))
check("... and the held-port condition has one row there, board_reports_unbound (head_reports_unheard and head_reports have none)",
      doc_cause_names.count("board_reports_unbound") == 1
      and not [n for n in doc_cause_names if n in ("head_reports", "head_reports_unheard")]
      and not [r for r in doc_rows if r.startswith(("| `head_reports` |", "| `head_reports_unheard` |"))],
      [r for r in doc_rows if r.startswith("| `head_reports")])
RESIDUALS =["single-channel E-stop that needs a person", "EDM", "guard interlock", "travel limit", "racking",
             "Z lifts or rotations"]
for rel in ("journal_client.py", "journal_store.py", "scripts/test_journal_store.py", "scripts/gen_jalali_fixture.js",
            "scripts/test_event_log.ps1", "docs/JOURNAL.md"):
    text = open(os.path.join(ROOT, rel), encoding="utf-8").read()
    head = text[:4000] if rel != "docs/JOURNAL.md" else text
    gone = [r for r in RESIDUALS if r not in head]
    check("%s states it is a record, not a safety function, with every residual" % rel,
          ("RECORD, not a safety function" in head or "A record, not a safety function" in head) and not gone, gone)
check("the schema's first line carries the statement", js.SCHEMA_V1.startswith("-- ⚠ A RECORD, NOT A SAFETY FUNCTION"))
note = " ".join(fixture["note"])
check("the fixture carries the statement word for word, with every residual",
      "The journal is a RECORD, not a safety function: it stops nothing, prevents nothing and detects nothing in time." in note
      and "The machine's protection is unchanged: a single-channel E-stop that needs a person;" in note
      and not [r for r in RESIDUALS if r not in note], note)
check("journal_store imports no sockets and no vision code",
      not re.search(r"^\s*(import|from)\s+(socket|http|urllib|vision_core|cv2|numpy)\b",
                    open(os.path.join(ROOT, "journal_store.py"), encoding="utf-8").read(), re.M))

# ==========================================================================================
# 20. What webui-server.ps1 writes (journal plan step 5): registered kinds only, no E-stop
# ==========================================================================================
# Every call, in either quote style; one whose kind is not a quoted constant fails here, since
# no check could then see which kind it writes.
written, not_constant = [], []
for n, text in enumerate(SERVER.splitlines(), 1):
    if text.lstrip().startswith("#"):
        continue
    for m in re.finditer(r"Write-Journal(?![\w-])", text):
        if text[:m.start()].rstrip().endswith("function"):
            continue
        lit = re.match(r"""\s+(["'])([^"'`$]+)\1""", text[m.end():])
        if lit:
            written.append(lit.group(2))
        else:
            not_constant.append("webui-server.ps1:%d: %s" % (n, text.strip()[:120]))
own = [k for _, k in re.findall(r"""New-SpoolEvent \$w \$s (["'])([^"']+)\1""", SERVER)]
check("found the server's Write-Journal calls and its worker's own lines",
      len(written) >= 18 and set(own) == {"log.gap", "counters", "alive", "spool.close"}, (len(written), sorted(set(own))))
check("every Write-Journal call names its kind as a quoted constant", not not_constant, not_constant)
unknown = sorted({k for k in written + own if k not in js.KIND_INFO or not js.KIND_INFO[k][2].strip()})
check("every kind webui-server.ps1 writes is in EVENT_KINDS with a Persian title", not unknown, unknown)
check("... and none of them is an E-stop kind", not [k for k in written + own if re.search(r"(^|\.)e_?stop", k)])
busy = re.findall(r'Write-Journal "refusal" "((?:[^"`]|`.)*)"', SERVER)
check("the busy answer recorded during homing classifies as busy",
      busy and all(js.classify_refusal(subst(t)) == "busy" for t in busy), busy)
check("the homing watch's stops are named so that only STOP carries 902, never a disarm",
      set(re.findall(r'"(homing_watch_[a-z]+)"', SERVER)) == {"homing_watch_stop", "homing_watch_disarm"}
      and "homing_watch_stop" in js.VIA_902 and "homing_watch_disarm" not in js.VIA_902 and "api/stop" in js.VIA_902)
i, j = SERVER.find("# The journal: what this server did"), SERVER.find("$journalDataRoot = ")
block = re.sub(r"\s*\n#\s*", " ", SERVER[i:j]) if 0 <= i < j else ""
gone = [r for r in RESIDUALS if r not in block]
check("webui-server.ps1's journal block states it is a record, not a safety function, with every residual",
      "RECORD, not a safety function" in block and "no E-stop event kind" in block and not gone, gone)
# Production-cycle plan step 18: what cycle.ps1's executor writes. Its Write-Journal calls name registered kinds as quoted constants
# (the executor is below the RUN EXECUTOR BEGIN marker), none of them is an E-stop kind, and the only cause it gives the stop core is
# one the store knows, whose rule the stop's reason ("Cycle fault <code>: ...") matches.
CYCLE_PS1 = open(os.path.join(ROOT, "cycle.ps1"), encoding="utf-8-sig").read()
EXEC_AT = CYCLE_PS1.find("# === RUN EXECUTOR BEGIN")
EXEC = CYCLE_PS1[EXEC_AT:] if EXEC_AT >= 0 else ""
cyc_written, cyc_not_constant, cyc_stops = [], [], []
for n, text in enumerate(EXEC.splitlines(), 1):
    if text.lstrip().startswith("#"):
        continue
    for m in re.finditer(r"Write-Journal(?![\w-])", text):
        lit = re.match(r"""\s+(["'])([^"'`$]+)\1""", text[m.end():])
        if lit:
            cyc_written.append(lit.group(2))
        else:
            cyc_not_constant.append("cycle.ps1 (executor) line %d: %s" % (n, text.strip()[:120]))
    for m in re.finditer(r"Invoke-Stop\s+\(\"([^\"]*)\"[^)]*\)\s+'([a-z_]+)'", text):
        cyc_stops.append((m.group(1), m.group(2)))
check("found the executor and its Write-Journal calls", EXEC_AT >= 0 and len(cyc_written) >= 6,
      (EXEC_AT, sorted(set(cyc_written))))
check("... each names its kind as a quoted constant", not cyc_not_constant, cyc_not_constant)
check("... the executor writes run.start, run.paused, run.resumed, run.end, cycle.place and (plan step 21) cycle.reject (and state.write_failed, config.file_unreadable, and config.changed for the first-run record of plan step 19), and nothing else",
      set(cyc_written) == {"run.start", "run.paused", "run.resumed", "run.end", "cycle.place", "cycle.reject", "state.write_failed", "config.file_unreadable", "config.changed"}, sorted(set(cyc_written)))
unknown = sorted({k for k in cyc_written if k not in js.KIND_INFO or not js.KIND_INFO[k][2].strip()})
check("every kind the executor writes is in EVENT_KINDS with a Persian title", not unknown, unknown)
check("... all of them in the category run (state.write_failed is the system's, config.file_unreadable and config.changed the config's), and none is an E-stop kind",
      all(js.KIND_INFO[k][0] == "run" for k in cyc_written if k not in ("state.write_failed", "config.file_unreadable", "config.changed"))
      and not [k for k in cyc_written if re.search(r"(^|\.)e_?stop", k)])
check("the executor gives the stop core exactly one cause, cycle_fault, which the store knows as a safe-state cause",
      cyc_stops and {c for _, c in cyc_stops} == {"cycle_fault"} and "cycle_fault" in js.SAFE_STATE_CAUSES, cyc_stops)
check("... and the reason it gives begins 'Cycle fault ', which the store's own rule reads as cycle_fault as well",
      js.classify_safe_state("Cycle fault zmc_move_refused: ZMC refused the move") == "cycle_fault"
      and js.classify_safe_state("Cycle fault step_exception: x", {"cause": "cycle_fault"}) == "cycle_fault")
# Step 6: every metric the server counts has a row title, and send_errors says the frames were
# NOT sent, so it cannot be read as a count of strokes.
counted = set(re.findall(r'Add-JournalCount \([^)]*\) "([a-z_]+)"', SERVER)) | set(re.findall(r'"\|([a-z_]+)"', SERVER))
check("every metric webui-server.ps1 counts has a Persian title in USAGE_METRICS",
      counted >= {"strokes_cmd", "vacuum_open_cmd", "z_down_cmd", "send_errors"}
      and not [m for m in counted if m not in js.USAGE_METRICS], sorted(counted))
check("... and send_errors is labelled as frames this PC did not send",
      "فرستاده نشد" in js.USAGE_METRICS["send_errors"][0] and js.USAGE_METRICS["send_errors"][1] == "count")

# Production-cycle plan step 15 (CLASSIFIER_VERSION 12): every refusal of the cycle-data routes is cycle_data, the rule is the first
# one, and the texts of the gates the cycle routes share with the motion routes keep their own causes.
check("the cycle_data rule is the first refusal rule", js.REFUSAL_RULES[0][0] == "cycle_data" and js.REFUSAL_RULES[0][1].startswith("^Cycle data refused"))
cyc_texts = [
    "Cycle data refused: packages.0402.thickness_mm is missing. Nothing was written.",
    "Cycle data refused: nozzle 2 is 2 mm from feeder 3's pocket (the tolerance is 1 mm) - jog it onto the pocket first. Nothing was written.",
    "Cycle data refused: the change would leave feeders.json unreadable (feeder 3: pick_depth_mm is not a number from -50 to 50). Nothing was written.",
    "Cycle data refused: the board holds 200 touch points - clear it first. Nothing was written.",
    "Cycle data refused: nozzle 2 is still moving (its Z move is believed to take 800 ms more) - wait for it to arrive, then record. Nothing was written.",
    "Cycle data refused: the tip source must be bottom_focus or touch, not 'Touch'. Nothing was written.",
]
check("every cycle-data refusal text classifies as cycle_data",
      [js.classify_refusal(t) for t in cyc_texts] == ["cycle_data"] * len(cyc_texts), [js.classify_refusal(t) for t in cyc_texts])
# Production-cycle plan step 17 (CLASSIFIER_VERSION 15): the four refusals of POST /api/run/check are run_plan. The rule stands second (after
# cycle_data, before every rule that matches a word anywhere in a text), so a check that failed with an exception's own words, which can
# hold any word at all, is still run_plan.
check("the run_plan rule is the second refusal rule, right after cycle_data",
      js.REFUSAL_RULES[1][0] == "run_plan" and js.REFUSAL_RULES[1][1].startswith("^Run plan "), js.REFUSAL_RULES[1])
check("run_plan is a registered cause: a refusal, a notice, with a Persian title",
      js.CAUSE_INFO.get("run_plan", (None, None, ""))[:2] == ("refusal", "notice") and any("؀" <= ch <= "ۿ" for ch in js.CAUSE_INFO["run_plan"][2]))
rp_texts = [
    "Run plan refused: the body is empty: POST the run plan as JSON. Nothing was checked.",
    "Run plan refused: the body is larger than 4194304 bytes. Nothing was checked.",
    "Run plan refused: the body is not JSON. Nothing was checked.",
    "Run plan check unavailable: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was checked.",
    "Run plan check failed: Cannot index into a null array. Nothing was started.",
    "Run plan check stopped: a STOP was carried out while the plan was being checked. Nothing was checked, and nothing was started.",
    # an exception's own words can hold any other rule's words: the rule is anchored, so none of them takes the text
    "Run plan check failed: the soft limit of the Busy: Axes still moving home sensor was not read. Nothing was started.",
    "Run plan check failed: Calibration file unreadable: Gantry drives are not enabled. Nothing was started.",
]
check("every run-plan refusal text classifies as run_plan",
      [js.classify_refusal(t) for t in rp_texts] == ["run_plan"] * len(rp_texts), [js.classify_refusal(t) for t in rp_texts])
rp_lits = re.findall(r'Send-Refusal \("(Run plan [a-z ]+:)', SERVER) + re.findall(r'Send-Refusal "(Run plan [a-z ]+:)', SERVER)
check("... and the words the server's route refuses with are those: each of its four opening phrases matches the rule",
      sorted(set(rp_lits)) == ["Run plan check failed:", "Run plan check stopped:", "Run plan check unavailable:", "Run plan refused:"]
      and all(any(re.match(r, lit) for _c, r in js.REFUSAL_RULES if _c == "run_plan") for lit in rp_lits),
      sorted(set(rp_lits)))
# Production-cycle plan step 19 (CLASSIFIER_VERSION 17): the busy allowlist and the run routes. The allowlist's text begins "Busy:" like the
# homing watch's, so its rule stands BEFORE busy and the homing watch's text keeps busy; the run routes' own prefix is "Run refused:".
_names = [c for c, _r in js.REFUSAL_RULES]
check("the run_busy rule stands before the busy rule (both texts begin 'Busy:'), and run_refused before it too",
      _names.index("run_busy") < _names.index("busy") and _names.index("run_refused") < _names.index("busy"), _names[:8])
check("run_busy and run_refused are registered causes: refusals, notices, with Persian titles",
      all(js.CAUSE_INFO.get(c, (None, None, ""))[:2] == ("refusal", "notice") and any("؀" <= ch <= "ۿ" for ch in js.CAUSE_INFO[c][2])
          for c in ("run_busy", "run_refused")))
check("the allowlist's text is run_busy and the homing watch's text is still busy",
      js.classify_refusal("Busy: a run is in progress - pause or stop it first") == "run_busy"
      and js.classify_refusal("Busy: the gantry is homing. Only STOP is served until it finishes.") == "busy"
      and js.classify_refusal("Busy: the gantry is a run is in progress. Only STOP is served until it finishes.") == "busy")
rr_texts = [
    "Run refused: There is no run to pause",
    "Run refused: The plan has problems: it was not started",
    "Run refused: Mode production is not built yet: this build runs air mode only",
    "Run refused: The machine is not armed",
    "Run refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was changed.",
    # the executor's own words can hold any other rule's words: the rule is anchored, so none of them takes the text
    "Run refused: Nozzle 3 is believed down or still moving. Busy: a run is in progress. Calibration file unreadable",
]
check("every text a run route refuses with classifies as run_refused",
      [js.classify_refusal(t) for t in rr_texts] == ["run_refused"] * len(rr_texts), [js.classify_refusal(t) for t in rr_texts])
check("a start refused for its body keeps run_plan (Run plan refused: ...), not run_refused",
      js.classify_refusal("Run plan refused: the body is not JSON. Nothing was started.") == "run_plan"
      and js.classify_refusal("Run plan refused: cycle.ps1 is not loaded (it belongs beside webui-server.ps1). Nothing was started.") == "run_plan")
_busy_lits = re.findall(r'text = "(Busy: a run is in progress[^"]*)"', SERVER)
_rr_lits = re.findall(r'Send-Refusal \("(Run refused:) " \+', SERVER) + re.findall(r'Send-Refusal "(Run refused:[^"]*)"', SERVER)
check("the words the server refuses with are the ones the rules take: the allowlist's text, and 'Run refused:' in the start, pause, resume and abandon routes",
      len(_busy_lits) == 1 and js.classify_refusal(_busy_lits[0]) == "run_busy" and len(_rr_lits) >= 7
      and all(js.classify_refusal(t if t.endswith(".") or len(t) > 12 else t + " x") == "run_refused" for t in _rr_lits), (_busy_lits, _rr_lits))
check("the head's restart and the gantry's off-target text keep their own causes when the cycle routes return them",
      js.classify_refusal("The head board restarted (it announced itself on UDP 6666 at 2026-10-21T10:00:00Z, after this session's head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.") == "head_rebooted"
      and js.classify_refusal("The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: X 300.0, Y 50.0 (test)") != js.REFUSAL_FALLBACK,
      [js.classify_refusal("The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: X 300.0, Y 50.0 (test)")])

# ==========================================================================================
# 21. What Launch-SMT-Studio.ps1 writes (journal plan step 8): registered kinds only, the
#     disarm's result, a clean close, and the statement over its journal block
# ==========================================================================================
LAUNCHER = open(os.path.join(ROOT, "Launch-SMT-Studio.ps1"), encoding="utf-8-sig").read()
launched, launched_not_constant = [], []
for n, text in enumerate(LAUNCHER.splitlines(), 1):
    if text.lstrip().startswith("#"):
        continue
    for m in re.finditer(r"Write-LauncherEvent(?![\w-])", text):
        if text[:m.start()].rstrip().endswith("function"):
            continue
        lit = re.match(r"""\s+(["'])([^"'`$]+)\1""", text[m.end():])
        if lit:
            launched.append(lit.group(2))
        else:
            launched_not_constant.append("Launch-SMT-Studio.ps1:%d: %s" % (n, text.strip()[:120]))
check("found the launcher's Write-LauncherEvent calls: launcher.start, launcher.session_end and spool.close",
      len(launched) >= 5 and set(launched) == {"launcher.start", "launcher.session_end", "spool.close"},
      (len(launched), sorted(set(launched))))
check("every Write-LauncherEvent call names its kind as a quoted constant", not launched_not_constant,
      launched_not_constant)
unknown = sorted({k for k in launched if k not in js.KIND_INFO or not js.KIND_INFO[k][2].strip()})
check("every kind the launcher writes is in EVENT_KINDS with a Persian title, and none is an E-stop kind",
      not unknown and not [k for k in launched if re.search(r"(^|\.)e_?stop", k)], unknown)
LAUNCH_RESIDUALS = RESIDUALS + ["no external device monitoring (EDM)", "the vendor boards acknowledge nothing",
                                "the effect of 106r on a Z lift is unproven"]
i, j = LAUNCHER.find("# The launcher's journal:"), LAUNCHER.find("function Get-DataRoot")
block = re.sub(r"\s*\n#\s*", " ", LAUNCHER[i:j]) if 0 <= i < j else ""
gone = [r for r in LAUNCH_RESIDUALS if r not in block]
check("Launch-SMT-Studio.ps1's journal block states it is a record, not a safety function, with every residual",
      "RECORD, not a safety function" in block and "no E-stop event kind" in block and not gone, gone)
i, j = LAUNCHER.find("# The window is gone"), LAUNCHER.find("$serverRunning = $false")
block = re.sub(r"\s*\n\s*#\s*", " ", LAUNCHER[i:j]) if 0 <= i < j else ""
gone = [r for r in LAUNCH_RESIDUALS[:5] + LAUNCH_RESIDUALS[-3:] if r not in block]
check("the comment over the launcher's window-close disarm says 'ok' is no confirmation, with every residual",
      "never that a drive switched off" in block and not gone, gone)
# The other safety-relevant comments: Stop-Started's and Stop-Ours's (each a kill without a
# disarm), the failed start's, and the default-browser branch's (no disarm at all).
for start, end, must in (
        ("# Stop exactly the processes this launch started", "function Stop-Started",
         ["A kill is not a disarm", "another launch started", "BEFORE the message box"]),
        ("# Every process started from this folder", "function Stop-Ours",
         ["A kill is not a disarm", "whichever launch started them"]),
        ("# A start that fails (the server gone", "$sw = [Diagnostics.Stopwatch]::StartNew()",
         ["gets no disarm", "only then show the message box", "never a command-line match"]),
        ("# No app window to wait for", 'Write-LauncherEvent "spool.close" @{ ui = "default_browser"',
         ["Nothing disarms the machine when that tab closes", "stays armed", "WDOG=1", "STOP or Disarm", "the E-stop"])):
    i = LAUNCHER.find(start)
    j = LAUNCHER.find(end, i) if i >= 0 else -1
    block = re.sub(r"\s*\n\s*#\s*", " ", LAUNCHER[i:j]) if 0 <= i < j else ""
    gone = [r for r in LAUNCH_RESIDUALS[:5] + LAUNCH_RESIDUALS[-3:] + must if r not in block]
    check("Launch-SMT-Studio.ps1's comment from %r is a warning note with every residual" % start,
          block and "\u26a0" in block and not gone, gone)
# A failed start stops only what this launch started (Stop-Started on $started, never Stop-Ours's
# command-line match) and closes its spool before its message box, the last thing before exit.
fails_ = {}
for m in re.finditer(r'Write-LauncherEvent "launcher\.session_end" @\{ ended = "(port_busy|server_exited|server_timeout)";'
                     r'[^\n]*\} "start failed: \1"\r?\n(.*?)\r?\n\s*exit 1\r?\n', LAUNCHER, re.S):
    fails_[m.group(1)] = m.group(2)
check("each failed start says 'start failed: <how>' in msg (port_busy, server_exited, server_timeout)",
      sorted(fails_) == ["port_busy", "server_exited", "server_timeout"], sorted(fails_))
order_ok = []
for how, rest in sorted(fails_.items()):
    lines_ = [x.strip() for x in rest.strip().splitlines()]
    want = (['Write-LauncherEvent "spool.close" @{ stopped = @() }'] if how == "port_busy" else
            ["$stopped = @(Stop-Started $started)", 'Write-LauncherEvent "spool.close" @{ stopped = $stopped }'])
    order_ok.append(how if lines_[:-1] == want and lines_[-1].startswith("Show-Error ") and "Stop-Ours" not in rest else
                    "%s: %r" % (how, lines_))
check("a failed start: then Stop-Started $started (none for a busy port), spool.close, and the message box last",
      order_ok == ["port_busy", "server_exited", "server_timeout"], order_ok)
TEST_PS = open(os.path.join(ROOT, "scripts", "test_launcher_journal.ps1"), encoding="utf-8-sig").read()
block = re.sub(r"\s*\n#\s*", " ", TEST_PS[:TEST_PS.find("\nparam(")])
gone = [r for r in LAUNCH_RESIDUALS if r not in block]
check("scripts/test_launcher_journal.ps1's header states it is a record, not a safety function, with every residual",
      "RECORD, not a safety function" in block and not gone, gone)

# The launcher's lines as Write-LauncherEvent writes them (scripts/test_launcher_journal.ps1
# writes them through the real function and checks the same in its section 5).
root = new_root("launcher")
LB = ["%032x" % (0x1A0 + n) for n in range(7)]


def launch(n, *events, ago=None):
    """One launcher session: (kind, minutes after T0, data[, msg]) lines, numbered from 1."""
    lines_ = [line("launcher", LB[n], k + 1, e[0], T0 + n * H + e[1] * 60_000, mono=1000 + e[1] * 60_000, data=e[2],
                   msg=e[3] if len(e) > 3 else "")
              for k, e in enumerate(events)]
    return spool_file(root, "launcher-20261019T%02d0000Z-%s.jsonl" % (5 + n, LB[n]), *lines_, mtime_ago_s=ago)


START = {"python_found": True, "pythonw": "C:\\Python314\\pythonw.exe", "data_root": "C:\\SMT-Data", "code_root": "C:\\SMT",
         "pids": {"server": 4242, "journal": 4243, "camera": None}, "pid": 900, "journal_error": "", "camera_error": "",
         "rotation": {"moved": ["server-20261019-040000.log"], "pruned": [], "errors": [], "keep": 30},
         "stopped_at_start": [{"pid": 77, "what": "server"}], "port": 8080, "ui": "C:\\msedge.exe",
         "ps_version": "5.1.19041.1", "is64": False, "spool_error": ""}
CLOSE = ("spool.close", 61, {"stopped": [{"pid": 4242, "what": "server"}, {"pid": 4243, "what": "journal"}]})
launch(0, ("launcher.start", 0, START), ("launcher.session_end", 60, {"ended": "window_closed", "disarm_post": "ok",
                                                                       "ps_pid": 4242, "server_running": True}), CLOSE)
launch(1, ("launcher.start", 0, START), ("launcher.session_end", 60, {"ended": "window_closed", "disarm_post": "timeout",
                                                                       "ps_pid": 4242, "server_running": True}), CLOSE)
launch(2, ("launcher.start", 0, START), ("launcher.session_end", 60, {
    "ended": "window_closed", "disarm_post": "error: Connection refused (localhost:8080)", "ps_pid": 4242,
    "server_running": False}), CLOSE)
launch(3, ("launcher.start", 0, START), ("launcher.session_end", 1, {"ended": "server_exited", "ps_pid": 4242,
                                                                      "exit_code": 1}, "start failed: server_exited"),
       ("spool.close", 2, {"stopped": [{"pid": 4243, "what": "journal"}]}))
launch(4, ("launcher.session_end", 0, {"ended": "port_busy", "port": 8080, "port_owner_pid": 5, "stopped_at_start": []},
           "start failed: port_busy"), ("spool.close", 0, {"stopped": []}))
# A launcher killed before the window closed: no session_end, no spool.close. A later launch
# (the file after it) finishes it once it has been idle (the file times stand in before any
# growth is seen).
launch(5, ("launcher.start", 0, START), ago=600)
launch(6, ("launcher.start", 0, START), ("spool.close", 0, {"ui": "default_browser", "services_left_running": True}))
conn = opened(root)
drain(conn, root)
sev = dict(conn.execute("SELECT boot, severity FROM event WHERE kind='launcher.session_end'").fetchall())
check("launcher.session_end: disarm 'ok' is info; 'timeout' and 'error: ...' are warnings; an end with no disarm "
      "posted (a failed start, a busy port) is info",
      [sev.get(LB[n]) for n in range(5)] == ["info", "warning", "warning", "info", "info"], sev)
boots = {b: (c, f, p) for b, c, f, p in conn.execute("SELECT boot, closed, finished, pid FROM boot WHERE src='launcher'")}
check("spool.close closes a launcher session at once, and boot.pid is the launcher's own pid",
      all(boots.get(LB[n]) == (1, 1, 900) for n in (0, 1, 2, 3, 6)) and boots.get(LB[4]) == (1, 1, None), boots)
msgs = dict(conn.execute("SELECT boot, msg FROM event WHERE kind='launcher.session_end'").fetchall())
check("a failed start keeps 'start failed: <how>' as its msg and in its search text; a window that closed has none",
      [msgs.get(LB[n]) for n in range(5)] == ["", "", "", "start failed: server_exited", "start failed: port_busy"]
      and one(conn, "SELECT COUNT(*) FROM event WHERE kind='launcher.session_end' AND search LIKE '%start failed%'") == 2,
      msgs)
unclean = [u["boot"] for u in js.events_summary(conn, "2026-10-19")["unclean_boots"]]
check("a launcher killed before its close is finished by the next launch and counted unclean, the closed ones never",
      boots.get(LB[5]) == (0, 1, 900) and unclean == [LB[5]], (boots.get(LB[5]), unclean))
check("... and no launcher session gets a session.ended_armed hint, a gap or a bad line",
      one(conn, "SELECT COUNT(*) FROM event WHERE src='derived'") == 0 and one(conn, "SELECT COUNT(*) FROM bad_line") == 0)
check("the launcher's lines are system events with the registered Persian titles",
      conn.execute("SELECT DISTINCT e.category, k.title_fa FROM event e JOIN event_kind k ON k.kind = e.kind "
                   "WHERE e.kind = 'launcher.start'").fetchall() == [("system", js.KIND_INFO["launcher.start"][2])]
      and one(conn, "SELECT registered FROM event_kind WHERE kind='launcher.session_end'") == 1)
conn.execute("UPDATE event SET severity='info' WHERE kind='launcher.session_end'")
js.reclassify(conn, force=True)
check("... and a reclassification gives the disarm's warnings back",
      dict(conn.execute("SELECT boot, severity FROM event WHERE kind='launcher.session_end'").fetchall()) == sev)
conn.close()

# ==========================================================================================
# 22. Step 10's records as the page sends them: measurements, run events, the report totals
# ==========================================================================================
# The page posts each record to journal_service, which relays it as (page, uid, 0) with the body
# as data: a measurement's data is the body minus t_ms, plus t_ms when the page gave one. The
# lines below are written the same way, so the store's reading of the page's own shapes is tested.
root = new_root("step10")
conn = opened(root)
M0 = T0 + 1_200_000          # 2026-10-19 08:50 local: the page's clock for the records below


def page_line(uid, kind, t_ms, data=None, msg="", subj=""):
    return line("page", uid, 0, kind, t_ms, msg=msg, data=data, subj=subj)


def meas_line(body, event_t):
    data = {k: v for k, v in body.items() if k != "t_ms"}
    if body.get("t_ms") is not None:
        data["t_ms"] = body["t_ms"]
    msg = " ".join(str(body[k]) for k in ("kind", "outcome", "label") if isinstance(body.get(k), str))
    return page_line(body["uid"], "measurement", event_t, data=data, msg=msg)


TRIPS = {"errs": [10, 12, 11, 8, 10.3], "times": [1.2, 1.2, 1.2, 1.2, 1.2], "far": {"x": 290, "y": 10},
         "home": {"x": 0, "y": 0}, "profile": {"level": 3, "x_speed": 200, "x_accel": 2000, "y_speed": 150,
                                               "y_accel": 1500, "sramp_ms": 50}, "reason": "", "trips": 5}
rep_done = {"uid": "rep-done", "kind": "repeat_test", "outcome": "done", "label": "سطح ۳", "t_ms": M0,
            "verdict": "✅ خوب", "profile_key": "L3", "distance_mm": 210.2, "um_per_px": 1, "noise_um": 0,
            "cycle_s": 1.2, "max_um": 12, "mean_um": 10.25, "data": TRIPS}
rep_abort = {"uid": "rep-abort", "kind": "repeat_test", "outcome": "aborted", "label": "سطح ۳", "t_ms": M0 + 1000,
             "verdict": "بعد از برگشت ۲ نشانگر دیده نشد", "profile_key": "L3", "distance_mm": 210.2, "um_per_px": 1,
             "noise_um": 0, "data": dict(TRIPS, errs=[10, 12], times=[1.2, 1.2], home=None, reason="marker_lost_after_trip",
                                         trips=2)}
wob_done = {"uid": "wb1", "kind": "wobble", "outcome": "done", "label": "نازل ۳", "subject": "nozzle:3", "t_ms": M0 + 2000,
            "verdict": "لنگی شفت: 14.1 µm (مقیاس دوربین تأیید نشده)", "wobble_um": 14.1,
            "data": {"points": [{"deg": 0, "dx": 10, "dy": 0}, {"deg": 90, "dx": 0, "dy": 10},
                                {"deg": 180, "dx": -10, "dy": 0}, {"deg": 270, "dx": 0, "dy": -10}],
                     "seen": 4, "nozzle": 3, "certified_0201": False, "reason": ""}}
wob_failed = {"uid": "wb2", "kind": "wobble", "outcome": "failed", "label": "نازل ۴", "subject": "nozzle:4", "t_ms": M0 + 3000,
              "verdict": "تست ناموفق: فقط ۱ از ۴ نقطه دیده شد",
              "data": {"points": [{"deg": 0, "dx": 10, "dy": 0}], "seen": 1, "nozzle": 4, "certified_0201": False,
                       "reason": "points_missing"}}
MIG_WHEN = "2026-10-18T07:30:00.000Z"
mig_dated = {"uid": "repeathist:" + MIG_WHEN + ":مهاجرت", "kind": "repeat_test", "outcome": "done", "label": "مهاجرت",
             "t_ms": ms("2026-10-18T07:30:00"), "verdict": "خوب", "max_um": 11, "mean_um": 8, "noise_um": 1,
             "imported_from": "smtRepeatHist", "data": dict(TRIPS, errs=[9.5], times=[1.5], trips=1)}
mig_undated = {"uid": "repeathist:h1f0c", "kind": "repeat_test", "outcome": "done", "label": "بی‌تاریخ", "max_um": 9,
               "mean_um": 7, "noise_um": 0, "imported_from": "smtRepeatHist", "data": dict(TRIPS, errs=[9], trips=1)}
spool_file(root, "journal-20261019T050000Z-" + "s" * 32 + ".jsonl",
           meas_line(rep_done, M0), meas_line(rep_abort, M0 + 1000), meas_line(wob_done, M0 + 2000),
           meas_line(wob_failed, M0 + 3000), meas_line(mig_dated, M0 + 4000), meas_line(mig_undated, M0 + 4000),
           meas_line(rep_done, M0),                                        # a retry of the same post
           page_line("RS", "run.start", M0 + 5000, data={"run_uid": "RS", "kind": "route_test", "job_name": "Board S",
                                                        "started_ms": M0 + 5000}),
           page_line("RP", "run.paused", M0 + 5500, data={"run_uid": "RP", "reached": 3}),
           page_line("RE", "run.end", M0 + 7000, data={"run_uid": "RE", "end_state": "cancelled", "reached": 2,
                                                      "why": "stop"}))
rc_rec = {"kind": "route_test", "finished_ms": M0 + 6000, "started_ms": M0 + 5000, "job": "Board R", "job_key": "kr",
          "boards": 1, "panel": "1x2", "placements": 2, "active_s": 1.5, "fid_s": 0, "motion_s": 1, "dwell_s": 0.5,
          "moves": 2, "dist_mm": 10.0, "max_move_s": 0.9, "board_s": [1.5], "fiducials": "none", "clean": True,
          "profile": {"level": 3}, "run_uid": "RC"}
open(os.path.join(root, "production-log.jsonl"), "wb").write(json.dumps(rc_rec, separators=(",", ":")).encode() + b"\n")
spool_file(root, "journal-20261019T050000Z-" + "t" * 32 + ".jsonl",
           page_line("RC", "run.start", M0 + 5000, data={"run_uid": "RC", "kind": "route_test", "job_name": "Board R",
                                                        "started_ms": M0 + 5000}))
drain(conn, root)

rows = {r["uid"]: r for r in js.measurements(conn, limit=50)}
check("the measurements the page sends are stored once each: six rows, the retried post is not a second row",
      sorted(rows) == sorted(["rep-done", "rep-abort", "wb1", "wb2", mig_dated["uid"], mig_undated["uid"]])
      and one(conn, "SELECT COUNT(*) FROM measurement") == 6, sorted(rows))
d = rows.get("rep-done", {})
check("a repeat test that ran to the end keeps its columns and its trips, read back from data",
      d.get("kind") == "repeat_test" and d.get("outcome") == "done" and d.get("label") == "سطح ۳" and d.get("t_ms") == M0
      and d.get("verdict") == "✅ خوب" and d.get("profile_key") == "L3" and d.get("max_um") == 12 and d.get("mean_um") == 10.25
      and d.get("noise_um") == 0 and d.get("um_per_px") == 1 and d.get("cycle_s") == 1.2 and d.get("distance_mm") == 210.2
      and d["data"]["data"]["errs"] == [10, 12, 11, 8, 10.3] and d["data"]["data"]["trips"] == 5
      and d["data"]["data"]["far"] == {"x": 290, "y": 10} and d["data"]["data"]["reason"] == "", d)
a = rows.get("rep-abort", {})
check("an aborted repeat test has no maximum and no cycle, and keeps its reason and trips",
      a.get("outcome") == "aborted" and a.get("max_um") is None and a.get("cycle_s") is None
      and a["data"]["data"]["reason"] == "marker_lost_after_trip" and a["data"]["data"]["trips"] == 2
      and a["data"]["data"]["home"] is None and a.get("verdict") == "بعد از برگشت ۲ نشانگر دیده نشد", a)
w = rows.get("wb1", {})
check("a wobble test keeps its subject, its wobble and its four points, and says the camera scale is not verified",
      w.get("kind") == "wobble" and w.get("subject") == "nozzle:3" and w["data"]["wobble_um"] == 14.1
      and len(w["data"]["data"]["points"]) == 4 and w["data"]["data"]["certified_0201"] is False and w.get("max_um") is None, w)
wf = rows.get("wb2", {})
check("a failed wobble test is stored with the points it saw, and no wobble",
      wf.get("outcome") == "failed" and "wobble_um" not in wf["data"] and wf["data"]["data"]["seen"] == 1
      and wf["data"]["data"]["reason"] == "points_missing", wf)
m1 = rows.get(mig_dated["uid"], {})
m2 = rows.get(mig_undated["uid"], {})
check("a migrated history row is dated by its when, and one without a when by the time it reached the journal",
      m1.get("t_ms") == ms("2026-10-18T07:30:00") and m1.get("imported_from") == "smtRepeatHist"
      and m2.get("t_ms") == M0 + 4000 and m2.get("imported_from") == "smtRepeatHist" and m2.get("outcome") == "done", (m1, m2))
check("the kind filter: wobble tests newest first, four repeat tests, no homing, and an unknown kind is refused",
      [r["uid"] for r in js.measurements(conn, kind="wobble")] == ["wb2", "wb1"]
      and len(js.measurements(conn, kind="repeat_test")) == 4 and js.measurements(conn, kind="homing") == [])
try:
    js.measurements(conn, kind="calibration")
    refused = False
except ValueError:
    refused = True
check("an unknown measurement kind is refused by the store, not read as 'all'", refused)
check("a run.paused writes no run row: the run is still open, and only its run.start made one",
      one(conn, "SELECT COUNT(*) FROM run WHERE run_uid = 'RP'") == 0 and one(conn, "SELECT COUNT(*) FROM run WHERE run_uid = 'RS'") == 1)
check("a run.end cancelled with no run.start is a route test, cancelled, finished at the end's own time, never started",
      conn.execute("SELECT kind, end_state, finished_ms, started_ms FROM run WHERE run_uid = 'RE'").fetchone()
      == ("route_test", "cancelled", M0 + 7000, None))
rep = js.production_report(conn, "2026-10-19", "2026-10-19", group="day", kind="route_test")
check("the route-test report counts the completed run once, and lists the cancelled and the open runs apart",
      rep["totals"]["runs"] == 1 and rep["totals"]["placements"] == 2 and rep["totals"]["cancelled"] == 1
      and rep["totals"]["open"] == 1 and [c["run_uid"] for c in rep["cancelled_runs"]] == ["RE"]
      and [o["run_uid"] for o in rep["open_runs"]] == ["RS"], rep["totals"])
conn.close()

# ==========================================================================================
# 23. The cycle executor's events (production-cycle plan step 18, CLASSIFIER_VERSION 16)
# ==========================================================================================
# The executor writes run.start, run.paused, run.resumed, run.end and cycle.place. A run.end says completed, cancelled, stopped or
# interrupted; the run table has no value for the last two, so those are events only and the run stays open (a stop is not an end the
# table can hold). cycle.place says the commands of a placement were SENT; it carries a nozzle subject.
root = new_root("step18")
conn = opened(root)
E0 = T0 + 2_400_000
UID = "b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c"
spool_file(root, "journal-20261019T060000Z-" + "u" * 32 + ".jsonl",
           page_line(UID, "run.start", E0, data={"run_uid": UID, "kind": "route_test", "job_name": "panel.csv", "started_ms": E0}),
           line("ps", "e" * 32, 1, "cycle.place", E0 + 1000, msg="Placement R1-1 finished", subj="nozzle:3",
                data={"run_uid": UID, "idx": 0, "ref": "R1-1", "nozzle": 3, "feeder": 3, "mode": "air", "done": 1, "total": 2,
                      "ms": 900, "picked": False}),
           line("ps", "e" * 32, 2, "run.paused", E0 + 2000, msg="Run paused", subj="machine",
                data={"run_uid": UID, "done": 1, "total": 2, "reason": "operator", "mode": "air"}),
           line("ps", "e" * 32, 3, "run.resumed", E0 + 3000, msg="Run resumed", subj="machine",
                data={"run_uid": UID, "done": 1, "total": 2, "mode": "air"}),
           line("ps", "e" * 32, 4, "run.end", E0 + 4000, msg="Run stopped", subj="machine",
                data={"run_uid": UID, "end_state": "stopped", "why_code": "zmc_not_answering", "done": 1, "total": 2,
                      "started_ms": E0, "ms_per_part": 1500, "r_open": []}),
           line("ps", "e" * 32, 5, "run.end", E0 + 5000, msg="Run interrupted", subj="machine",
                data={"run_uid": "other-run", "end_state": "interrupted", "why_code": "server_restarted", "done": 0, "total": 2,
                      "started_ms": E0}))
st = drain(conn, root)
kinds18 = {r[0]: (r[1], r[2]) for r in conn.execute("SELECT kind, category, severity FROM event WHERE kind IN "
                                                    "('cycle.place','run.paused','run.resumed','run.end')").fetchall()}
check("the executor's events are stored whole: no bad line, the run.start and five events of the executor",
      st.get("bad_lines", 0) == 0 and one(conn, "SELECT COUNT(*) FROM event WHERE kind IN ('run.start','run.paused','run.resumed','run.end','cycle.place')") == 6,
      (st, kinds18))
check("... run.resumed and cycle.place are registered as run, info; a nozzle subject is kept on cycle.place",
      kinds18.get("run.resumed") == ("run", "info") and kinds18.get("cycle.place") == ("run", "info")
      and one(conn, "SELECT subject FROM event WHERE kind='cycle.place'") == "nozzle:3")
check("... a run.end 'stopped' or 'interrupted' is an event and projects no run row: the stopped run stays open, the other has none",
      one(conn, "SELECT COUNT(*) FROM event WHERE kind='run.end'") == 2
      and conn.execute("SELECT run_uid, end_state FROM run ORDER BY run_uid").fetchall() == [(UID, None)])
spool_file(root, "journal-20261019T060000Z-" + "v" * 32 + ".jsonl",
           line("ps", "f" * 32, 1, "run.end", E0 + 6000, msg="Run cancelled", subj="machine",
                data={"run_uid": UID, "end_state": "cancelled", "why_code": "abandoned", "done": 1, "total": 2, "started_ms": E0}))
drain(conn, root)
check("... and the abandon that follows (a run.end 'cancelled') closes the same run",
      conn.execute("SELECT run_uid, end_state FROM run").fetchall() == [(UID, "cancelled")])
# An unreadable run-state.json is journalled at the server's start as config.file_unreadable, with the name of the copy of its bytes the
# server kept beside it; the run of unknown identity loaded in its place writes no run.end (the store refuses one without a run_uid).
spool_file(root, "journal-20261019T060000Z-" + "w" * 32 + ".jsonl",
           line("ps", "h" * 32, 1, "config.file_unreadable", E0 + 7000, msg="run-state.json: unreadable", subj="",
                data={"file": "run-state.json", "load": "unreadable", "copy": "run-state.json.unreadable-0123456789ab"}))
st = drain(conn, root)
fu = conn.execute("SELECT category, severity, data FROM event WHERE kind='config.file_unreadable'").fetchall()
check("a config.file_unreadable for run-state.json is stored whole, with the name of the kept copy",
      st.get("bad_lines", 0) == 0 and len(fu) == 1 and fu[0][0] == "config" and json.loads(fu[0][2]).get("copy") == "run-state.json.unreadable-0123456789ab", (st, fu))
for what, kind, data in (("a run.end with an end_state of its own", "run.end", {"run_uid": UID, "end_state": "vanished"}),
                         ("a run.end with no run_uid", "run.end", {"end_state": "stopped"}),
                         ("a run.resumed with no run_uid", "run.resumed", {"done": 1}),
                         ("a cycle.place with no run_uid", "cycle.place", {"idx": 0})):
    try:
        js.parse_line(line("ps", "g" * 32, 1, kind, E0, data=data).rstrip(b"\n"))
        refused = False
    except js.BadLine:
        refused = True
    check("%s is a bad line, not an event" % what, refused)
conn.close()

shutil.rmtree(TMP, ignore_errors=True)
print()
print("%d FAILED" % len(fails) if fails else "all passed")
sys.exit(1 if fails else 0)
