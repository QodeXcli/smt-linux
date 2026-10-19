"""Exercise the journal's spool writer and store: schema, exactly-once ingest, projections.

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
import hashlib
import json
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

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
conn.close()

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
    check("... and then applies migration 2 with its bookkeeping",
          one(c, "PRAGMA user_version") == 2 and one(c, "SELECT COUNT(*) FROM schema_migration") == 2
          and one(c, "SELECT COUNT(*) FROM event") == 1 and not os.path.exists(bpath + ".part"))
    if b:
        b.close()
    c.close()
finally:
    js.MIGRATIONS, js.SCHEMA_VERSION = saved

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
          "Stopped by the operator during the head reset.": "head_reset_stopped"}
got = {t: js.classify_safe_state(t) for t, _ in expect.items()}
check("the safe-state causes are the ones meant", got == expect, {t: c for t, c in got.items() if expect[t] != c})
sample = {"Machine is DISARMED - arm first": "arm_gate", "ZMC not connected": "zmc_down",
          "No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.": "gantry_state",
          "X- soft limit (1 mm from datum)": "soft_limit", "Busy: homing in progress": "busy",
          "Nozzle down: 3 (5 mm) - raise it before moving the gantry more than 2 mm": "nozzle_down",
          "Calibration file unreadable - not replaced; there is no nozzle-calibration.json.bak to go back to": "calib_file",
          "Something nobody wrote yet": "refusal_other"}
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
# 14. The command line, the docs and the headers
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
RESIDUALS = ["single-channel E-stop that needs a person", "EDM", "guard interlock", "travel limit", "racking",
             "Z lifts or rotations"]
for rel in ("journal_client.py", "journal_store.py", "scripts/test_journal_store.py", "scripts/gen_jalali_fixture.js",
            "docs/JOURNAL.md"):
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

shutil.rmtree(TMP, ignore_errors=True)
print()
print("%d FAILED" % len(fails) if fails else "all passed")
sys.exit(1 if fails else 0)
