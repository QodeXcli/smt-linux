"""Exercise the journal service: its startup lock, its ingest and config watcher, the vision-cal
index, its maintenance, its health report and every endpoint of its API on 127.0.0.1.

    python3 -I scripts/test_journal_service.py

Standard library only, no network beyond 127.0.0.1, no machine. The service is started as a
subprocess on an ephemeral port (--port 0), never 8083, with a data folder and a code folder of
its own in a temporary folder; nothing under the repository's data/ is touched, and every
process a test starts is stopped, on failure too.

WARNING The journal is a RECORD, not a safety function. It stops nothing, prevents nothing and
detects nothing in time. The machine's protection is unchanged by it:
  * a single-channel E-stop that needs a person;
  * no external device monitoring (EDM);
  * no guard interlock;
  * no controller- or drive-enforced travel limit;
  * racking (Y1 against Y2) undetected;
  * no software stop reaches the head board's Z lifts or rotations.
These tests prove what the record keeps and what the API answers, never that anything was
stopped. The previous_session_armed warning they check is a hint from the record, not a
measurement of drive state.
"""
import atexit
import csv
import hashlib
import http.client
import io
import json
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import xml.etree.ElementTree as ET
import zipfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
sys.path.insert(0, ROOT)
import journal_client as jc  # noqa: E402
import journal_store as js  # noqa: E402
import journal_service as jsvc  # noqa: E402

SERVICE = os.path.join(ROOT, "journal_service.py")
ALLOWED = "http://localhost:8080"
FOREIGN = "http://evil.example"

fails = []


def check(name, cond, info=""):
    print(("PASS  " if cond else "FAIL  ") + name + ("" if cond or not info else "  [" + str(info)[:600] + "]"))
    if not cond:
        fails.append(name)


TMP = tempfile.mkdtemp(prefix="journal-svc-test-")
PROCS = []


def _cleanup():
    """Every process this test started is stopped, whatever happened."""
    for p in PROCS:
        if p.poll() is None:
            try:
                p.kill()
            except OSError:
                pass
            try:
                p.wait(timeout=10)
            except Exception:
                pass
    shutil.rmtree(TMP, ignore_errors=True)


atexit.register(_cleanup)
if hasattr(signal, "SIGTERM"):
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(1))     # atexit then runs


def readb(path):
    with open(path, "rb") as f:
        return f.read()


def readt(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def until(fn, timeout=5.0, step=0.05):
    """fn() until it is truthy or timeout has passed; its last value."""
    end = time.monotonic() + timeout
    while True:
        v = fn()
        if v or time.monotonic() >= end:
            return v
        time.sleep(step)


def write_json(path, obj, bom=False):
    """The whole file at once, through a rename, as an editor or the server would."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    raw = json.dumps(obj, ensure_ascii=False, indent=2).encode("utf-8")
    tmp = path + ".tmp-test"
    with open(tmp, "wb") as f:
        f.write((b"\xef\xbb\xbf" if bom else b"") + raw)
    os.replace(tmp, path)
    return raw


def stamp(t_ms):
    return time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(t_ms / 1000.0))


def line(src, boot, seq, kind, t_ms, msg="", data=None, subj="", st=None, mono=None):
    env = {"v": 1, "src": src, "boot": boot, "seq": seq, "t": jc.utc_iso(t_ms), "t_ms": t_ms, "off": 210,
           "kind": kind, "msg": msg, "subj": subj, "data": data or {}}
    if mono is not None:
        env["mono_ms"] = mono
    if st is not None:
        env["st"] = st
    return (json.dumps(env, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def spool_file(data, src, boot, t_ms, *lines_, mtime_ago_s=None):
    d = os.path.join(data, "spool")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "%s-%s-%s.jsonl" % (src, stamp(t_ms), boot))
    with open(path, "ab") as f:
        for b in lines_:
            f.write(b)
    if mtime_ago_s is not None:
        t = time.time() - mtime_ago_s
        os.utime(path, (t, t))
    return path


def q(data, sql, *args):
    """Rows from the service's database through a read-only connection, or None."""
    try:
        c = js.read_only_connection(os.path.join(data, "smt.db"))
    except sqlite3.Error:
        return None
    try:
        return c.execute(sql, args).fetchall()
    except sqlite3.Error:
        return None
    finally:
        c.close()


def q1(data, sql, *args):
    rows = q(data, sql, *args)
    return rows[0][0] if rows else None


NOW = jc.now_ms()
REC1 = "board_cam-0123456789abcdef"
REC2 = "board_cam-fedcba9876543210"

MACHINE_STATE = {
    "calibration": {"cam_offset_x_mm": 1.25, "cam_offset_y_mm": -0.5, "bcam_um_per_px": 7.5, "z_safe_mm": 0},
    "gantry": {"y2_direction_verified": True, "x_scale": 100},
    "homing": {"method": "switch", "speed": 20.0},
    "head": {"nozzles": 12},
    "motion": {"x_speed": 300, "x_accel": 2000},
    "current_position": {"x": 1.0, "y": 2.0},
    "status": {"armed": False},
    "switch_home_available": True,
}
NOZZLES = {"nozzles": [{"n": i + 1, "offset_x_mm": 0.0, "offset_y_mm": 0.0} for i in range(12)]}


def roots(name, machine_state=True, nozzles=True, job=False, vcal_records=False):
    """A data folder and a code folder of its own; the code folder holds the watched files."""
    base = os.path.join(TMP, name)
    data, code = os.path.join(base, "data"), os.path.join(base, "code")
    os.makedirs(code)
    if machine_state:
        write_json(os.path.join(code, "machine-state.json"), MACHINE_STATE, bom=True)
    if nozzles:
        write_json(os.path.join(code, "nozzle-calibration.json"), NOZZLES)
    if job:
        write_json(os.path.join(code, "job.json"), {"name": "J1", "panels": 2})
    if vcal_records:
        rdir = os.path.join(code, "vision-cal", "records")
        for i, rid in enumerate((REC1, REC2)):
            write_json(os.path.join(rdir, rid + ".json"), {
                "kind": "board_cam", "created_utc": "2026-10-1%dT05:00:00Z" % i, "verdict": {"level": "ok"},
                "provenance": {"datum_id": "datum-%d" % i},
                "samples": {"sha256": hashlib.sha256(rid.encode()).hexdigest(), "bytes": 100, "n": 4}})
            write_json(os.path.join(rdir, rid + ".samples.json"), {"samples": [1, 2, 3]})
        write_json(os.path.join(rdir, "not-an-id.json"), {"kind": "board_cam"})
    return data, code


class Svc:
    """One journal service process on 127.0.0.1 with an ephemeral port."""
    n = 0

    def __init__(self, data, code, env=None, args=("--port", "0")):
        Svc.n += 1
        self.data, self.code = data, code
        self.out_path = os.path.join(TMP, "svc-%d.out" % Svc.n)
        self.err_path = os.path.join(TMP, "svc-%d.err" % Svc.n)
        e = dict(os.environ)
        e.pop("SMT_DATA_ROOT", None)
        e.pop(jsvc.ENV_DISK_LOW, None)
        e.pop(jsvc.ENV_DISK_CRITICAL, None)
        e.update(env or {})
        cmd = ([sys.executable] + ["-W" + w for w in sys.warnoptions] + ["-I", SERVICE, "--data-root", data,
                                                                         "--code-root", code] + list(args))
        kw = {}
        if os.name == "nt":
            kw["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP     # for CTRL_BREAK_EVENT
        with open(self.out_path, "wb") as out, open(self.err_path, "wb") as err:
            self.p = subprocess.Popen(cmd, stdout=out, stderr=err, stdin=subprocess.DEVNULL, env=e, cwd=TMP, **kw)
        PROCS.append(self.p)
        self.port = None

    def stdout(self):
        with open(self.out_path, "rb") as f:
            return f.read().decode("utf-8", "replace")

    def stderr(self):
        with open(self.err_path, "rb") as f:
            return f.read().decode("utf-8", "replace")

    def listening(self, timeout=20):
        def port():
            for row in self.stdout().splitlines():
                try:
                    obj = json.loads(row)
                except ValueError:
                    continue
                if isinstance(obj, dict) and obj.get("listening"):
                    return int(obj["listening"].rsplit(":", 1)[1])
            return None if self.p.poll() is None else -1
        self.port = until(port, timeout)
        if self.port == -1:
            self.port = None
        return self.port

    def stop(self, timeout=30):
        """The service's clean end (SIGTERM; CTRL_BREAK on Windows). The return code, or None
        when it had to be killed."""
        if self.p.poll() is None:
            if os.name == "nt":
                os.kill(self.p.pid, signal.CTRL_BREAK_EVENT)
            else:
                self.p.send_signal(signal.SIGTERM)
        try:
            return self.p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait(timeout=10)
            return None


ACAO = []      # every Access-Control-Allow-Origin this test was sent


def req(port, method, path, body=None, origin=None, headers=None, raw=None):
    """(status, headers with lower-case names, body bytes, JSON or None)."""
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        h = dict(headers or {})
        if origin is not None:
            h["Origin"] = origin
        data = raw
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            h["Content-Type"] = "application/json"
        c.request(method, path, body=data, headers=h)
        r = c.getresponse()
        b = r.read()
        hd = {k.lower(): v for k, v in r.getheaders()}
        ACAO.append(hd.get("access-control-allow-origin"))
        try:
            j = json.loads(b.decode("utf-8")) if hd.get("content-type", "").startswith("application/json") else None
        except ValueError:
            j = None
        return r.status, hd, b, j
    finally:
        c.close()


def health(port):
    st, _, _, j = req(port, "GET", "/api/health")
    return j if st == 200 else None


def codes(h):
    return [w.get("code") for w in (h or {}).get("warnings", [])]


def boot_of(spool_name):
    return spool_name[:-len(".jsonl")].rsplit("-", 1)[1]


# ==========================================================================================
# 0. Pure pieces, in this process
# ==========================================================================================
old = {"nozzles": [{"offset_x_mm": 0.1}, {"offset_x_mm": 0.2}, {"offset_x_mm": 0.3}, {"offset_x_mm": 0.4}],
       "a": {"b": 1, "gone": 2}, "list": [1, 2]}
new = {"nozzles": [{"offset_x_mm": 0.1}, {"offset_x_mm": 0.2}, {"offset_x_mm": 0.3}, {"offset_x_mm": 0.45}],
       "a": {"b": 1, "added": {"x": 3}}, "list": [1, 2, 3]}
d = jsvc.diff_config(old, new)
check("diff_config names a changed leaf by its dotted path ('nozzles.3.offset_x_mm')",
      {"path": "nozzles.3.offset_x_mm", "old": 0.4, "new": 0.45} in d, d)
check("... an added path has no 'old', a removed one no 'new', a list that changed length is one change",
      {"path": "a.added.x", "new": 3} in d and {"path": "a.gone", "old": 2} in d
      and {"path": "list", "old": [1, 2], "new": [1, 2, 3]} in d and len(d) == 4, d)
check("an integral float is the same value as its integer: 750.0 rewritten as 750 is no change",
      jsvc.canonical_sha256(jsvc.config_body({"v": 750.0})) == jsvc.canonical_sha256(jsvc.config_body({"v": 750}))
      and jsvc.diff_config(jsvc.config_body({"v": 750.0}), jsvc.config_body({"v": 750})) == [])
body = jsvc.config_body(MACHINE_STATE, ("calibration", "gantry", "homing", "head", "motion"))
check("machine-state.json is recorded by its configuration sections only (no current_position, status)",
      sorted(body) == ["calibration", "gantry", "head", "homing", "motion"])
lost_ms = json.loads(json.dumps(body))
lost_ms["gantry"]["y2_direction_verified"] = False
lost_ms["homing"]["method"] = "none"
lost_ms["calibration"]["cam_offset_x_mm"] = None
lost_ms["calibration"]["z_safe_mm"] = None
del lost_ms["calibration"]["bcam_um_per_px"]
lost = jsvc.lost_values(body, lost_ms)
check("lost_values: y2_direction_verified true->false, homing.method ->none, a cam_*/bcam_* number ->null or gone",
      sorted(c["path"] for c in lost) == ["calibration.bcam_um_per_px", "calibration.cam_offset_x_mm",
                                          "gantry.y2_direction_verified", "homing.method"], lost)
check("... and nothing for an unchanged body, nor for a value that was not known before",
      jsvc.lost_values(body, body) == [] and jsvc.lost_values({"homing": {"method": "none"}}, {"homing": {}}) == [])
check("data_root_risk: UNC and OneDrive are risky, this test's local folder is not (here)",
      jsvc.data_root_risk("//server/share/data") == "unc"
      and jsvc.data_root_risk(os.path.join(TMP, "OneDrive", "data")) == "onedrive", jsvc.data_root_risk(TMP))
LOCAL_RISK = jsvc.data_root_risk(TMP)
check("_is_corrupt: SQLITE_CORRUPT and NOTADB are damage, a locked database is not",
      jsvc._is_corrupt(sqlite3.DatabaseError("database disk image is malformed"))
      and jsvc._is_corrupt(sqlite3.DatabaseError("file is not a database"))
      and not jsvc._is_corrupt(sqlite3.OperationalError("database is locked")))
# H2 (2026-11-11): jobs/ and data-history/ are in the daily configuration archive (journal_store.CONFIG_TREES) and are NOT watched: a named job
# saved between two archives is in the next archive as it then is, and is never a config.file_changed row. The service's own list of watched
# files is the one the page's settings view and the watcher read; adding a folder to it would make every history copy a journal row.
check("H2: the folders of the daily archive are not in the config watcher's list",
      js.CONFIG_TREES == ("jobs", "data-history") and not any(rel.split("/")[0] in js.CONFIG_TREES for rel, _ in jsvc.WATCHED)
      and "job.json" in [rel for rel, _ in jsvc.WATCHED], [rel for rel, _ in jsvc.WATCHED])
mem = sqlite3.connect(":memory:")
json_errors = []
for sql in ("SELECT json('[')", "SELECT json_extract('{', '$.a')"):
    try:
        mem.execute(sql).fetchall()
    except sqlite3.Error as e:
        json_errors.append(e)
mem.close()
check("... and SQLITE_ERROR 'malformed JSON' is not damage: a healthy smt.db is never recovered for it",
      len(json_errors) == 2 and not any(jsvc._is_corrupt(e) for e in json_errors), json_errors)
check("... nor on a Python before 3.11, whose errors carry no code: only SQLite's words for the two are",
      not jsvc._is_corrupt(sqlite3.OperationalError("malformed JSON"))
      and not jsvc._is_corrupt(sqlite3.OperationalError("malformed MATCH expression: [x]"))
      and jsvc._is_corrupt(sqlite3.DatabaseError("malformed database schema (event) - near \"x\": syntax error")))
deep = {"d": 1}
for _ in range(150):
    deep = {"d": deep}
check("_data_problem: data nested past %d levels, or a whole number beyond SQLite's INTEGER, is named"
      % jsvc.POST_DEPTH_MAX, jsvc._data_problem(deep) and jsvc._data_problem({"n": 2 ** 63})
      and jsvc._data_problem({"a": [{"n": -(2 ** 64)}]}) and jsvc._data_problem({"n": 2 ** 63 - 1, "f": 1e300}) is None
      and jsvc._data_problem({"b": True, "s": "x" * 100}) is None)
HEALTH_CODES = ("db_newer", "db_recovered", "sqlite_too_old", "disk_low", "disk_critical", "backup_stale", "mirror_missing",
                "data_root_risky", "tz_mismatch", "bad_lines", "previous_session_armed")
check("every health code of the plan has a Persian text", all(jsvc.warning(c)["fa"] for c in HEALTH_CODES))
check("every refusal and every service warning says why and what clears it (رفع)",
      all("رفع" in fa for fa in jsvc.REFUSAL_FA.values()) and all("رفع" in fa for fa in jsvc.SERVICE_WARNINGS.values()))
check("a service warning fills its cause and keeps the Persian text",
      "disk full" in jsvc.warning("ingest_failed", علت="disk full")["fa"])

# previous_session_armed over a database the store built: cleared by a safe_state too
pdata = os.path.join(TMP, "psa", "data")
A, B = uuid.uuid4().hex, uuid.uuid4().hex
spool_file(pdata, "ps", A, NOW - 900_000, line("ps", A, 1, "server.start", NOW - 900_000, st={"armed": False}),
           line("ps", A, 2, "arm", NOW - 890_000, st={"armed": True}),
           line("ps", A, 3, "refusal", NOW - 880_000, msg="Machine is DISARMED - arm first", st={"armed": True}),
           mtime_ago_s=600)
bpath = spool_file(pdata, "ps", B, NOW - 60_000, line("ps", B, 1, "server.start", NOW - 60_000, st={"armed": False}))
pconn = js.open_db(os.path.join(pdata, "smt.db"))[0]
while js.ingest_once(pconn, pdata, pdata)["progress"]:
    pass
check("previous_session_armed: the session before ended armed and the newest logged no arm, safe state or STOP",
      jsvc.previous_session_armed(pconn) is True
      and pconn.execute("SELECT COUNT(*) FROM event WHERE kind = 'session.ended_armed'").fetchone()[0] == 1)
with open(bpath, "ab") as f:
    f.write(line("ps", B, 2, "safe_state", NOW - 50_000, msg="Operator disarm", st={"armed": False}))
while js.ingest_once(pconn, pdata, pdata)["progress"]:
    pass
check("... and a safe_state in the newest session clears it", jsvc.previous_session_armed(pconn) is False)
pconn.close()

# ... and a restart alone never clears it: A ends armed, B starts and neither arms nor disarms,
# C starts. Its Persian text promises it goes at the first ARM or DISARM, not at a restart.
pdata = os.path.join(TMP, "psa3", "data")
A, B, C = uuid.uuid4().hex, uuid.uuid4().hex, uuid.uuid4().hex
spool_file(pdata, "ps", A, NOW - 3_600_000, line("ps", A, 1, "server.start", NOW - 3_600_000, st={"armed": False}),
           line("ps", A, 2, "arm", NOW - 3_590_000, st={"armed": True}), mtime_ago_s=3000)
spool_file(pdata, "ps", B, NOW - 1_800_000, line("ps", B, 1, "server.start", NOW - 1_800_000, st={"armed": False}),
           mtime_ago_s=1500)
cpath = spool_file(pdata, "ps", C, NOW - 10_000, line("ps", C, 1, "server.start", NOW - 10_000, st={"armed": False}))
pconn = js.open_db(os.path.join(pdata, "smt.db"))[0]
while js.ingest_once(pconn, pdata, pdata)["progress"]:
    pass
check("previous_session_armed survives a restart in which nobody armed or disarmed (A armed, B nothing, C new)",
      jsvc.previous_session_armed(pconn) is True
      and pconn.execute("SELECT COUNT(*) FROM boot WHERE src = 'ps'").fetchone()[0] == 3)
with open(cpath, "ab") as f:
    f.write(line("ps", C, 2, "stop.software", NOW - 5_000, msg="STOP", st={"armed": False}))
while js.ingest_once(pconn, pdata, pdata)["progress"]:
    pass
check("... and a STOP in any later session clears it", jsvc.previous_session_armed(pconn) is False)
pconn.close()

# The service object itself: a database damaged while ingesting is recovered, and a second
# damage minutes later stops writing instead of looping.
idata, icode = roots("inproc")
X = uuid.uuid4().hex
spool_file(idata, "ps", X, NOW - 5000, line("ps", X, 1, "note", NOW - 5000, msg="one"),
           line("ps", X, 2, "note", NOW - 4000, msg="two"), line("ps", X, 3, "spool.close", NOW - 3000))
s = jsvc.Service(idata, icode, port=0)
s.open_spool()
s._open_db()
while s._ingest_tick(burst_s=None):
    pass
n_events = q1(idata, "SELECT COUNT(*) FROM event")
s._watch_config()
check("in process: the database opens, the spools are ingested and the watched files give a baseline",
      s.db["state"] == "ok" and q1(idata, "SELECT COUNT(*) FROM event WHERE kind = 'note'") == 2
      and q1(idata, "SELECT COUNT(*) FROM param_change") == 0 and s.cfg_last.get("nozzle-calibration.json"))
check("integrity_check runs through a read-only connection and records when it did", s.integrity_check() is True
      and s._meta_get("integrity_check_ms"))
rep = s.run_backup("button")
check("run_backup takes a verified backup", rep and rep["ok"] and s.newest_backup()["sha256"] == rep["sha256"])
real_ingest = js.ingest_once


def damaged(*a, **k):
    raise sqlite3.DatabaseError("database disk image is malformed")


js.ingest_once = damaged
try:
    s._ingest_tick()
finally:
    js.ingest_once = real_ingest
asked = s.recover_request
check("SQLITE_CORRUPT while ingesting asks for recovery instead of failing the ingest",
      isinstance(asked, str) and asked.startswith("ingest:") and not s.ingest["error"], (asked, s.ingest["error"]))
s.recover_request = None
s._recover(asked)
while s._ingest_tick(burst_s=None):
    pass
h = s.health()
kept = [n for n in os.listdir(idata) if n.startswith("smt.db.corrupt-")]
check("... recover() keeps the damaged file, restores the verified backup, replays the spools: db_recovered",
      s.db["state"] == "ok" and s.recovery["count"] == 1 and kept and "db_recovered" in codes(h)
      and q1(idata, "SELECT COUNT(*) FROM event WHERE kind = 'note'") == 2
      and q1(idata, "SELECT COUNT(*) FROM event WHERE kind = 'db.recovered'") == 1, (codes(h), s.recovery, kept))
s._recover("damaged again")
h = s.health()
check("... damaged again within 10 minutes: no loop; writing stops and health says recovery_failed",
      s.db["state"] == "failed" and s.conn is None and "recovery_failed" in codes(h) and s.recovery["count"] == 1,
      (s.db, codes(h)))
kinds = s.kinds()
check("/api/kinds falls back to this software's catalogue while the database cannot be read",
      kinds["source"] == "software" and len(kinds["kinds"]) == len(js.EVENT_KINDS) and kinds["fault_codes"])
s.shutdown()
check("shutdown closes the journal's spool with spool.close",
      readb(s.spool.path).rstrip(b"\n").rsplit(b"\n", 1)[-1].find(b'"spool.close"') > 0)

# A database made by a newer version: read, never written, and a configuration change made
# meanwhile is still recorded (in the spool) against the version the database holds.
ndata, ncode = roots("newer")
s = jsvc.Service(ndata, ncode, port=0)
s.open_spool()
s._open_db()
s._watch_config()
s.shutdown()
base_sha = q1(ndata, "SELECT sha256 FROM config_snapshot WHERE file = 'nozzle-calibration.json'")
c = sqlite3.connect(os.path.join(ndata, "smt.db"))
c.execute("PRAGMA user_version = %d" % (js.SCHEMA_VERSION + 1))
c.close()
db_sha = hashlib.sha256(readb(os.path.join(ndata, "smt.db"))).hexdigest()
nz = json.loads(json.dumps(NOZZLES))
nz["nozzles"][0]["offset_y_mm"] = 0.02
write_json(os.path.join(ncode, "nozzle-calibration.json"), nz)
s = jsvc.Service(ndata, ncode, port=0)
s.open_spool()
s._open_db()
s._watch_config()
h = s.health()
mine = [json.loads(x) for x in readb(s.spool.path).splitlines()]
changed = [e["data"] for e in mine if e["kind"] == "config.file_changed" and e["data"]["file"] == "nozzle-calibration.json"]
check("a newer database: state read_only with db_newer, and nothing ingested into it",
      s.db["state"] == "read_only" and "db_newer" in codes(h) and s.conn is None and s._ingest_tick() is False)
check("... a configuration change is still spooled, against the version the database holds",
      len(changed) == 1 and changed[0]["prev_sha256"] == base_sha
      and changed[0]["changes"] == [{"path": "nozzles.0.offset_y_mm", "old": 0, "new": 0.02}], changed)
st = s.read(lambda c: c.execute("SELECT COUNT(*) FROM config_snapshot").fetchone()[0])
s.shutdown()
check("... it is read through a read-only connection and left byte for byte",
      st == 2 and hashlib.sha256(readb(os.path.join(ndata, "smt.db"))).hexdigest() == db_sha, st)

# The maintenance schedule, on a clock this test moves (journal_client's and journal_store's
# now_ms both, so backup names follow it too).
mdata, mcode = roots("schedule")
m = jsvc.Service(mdata, mcode, port=0)
m.open_spool()
m._open_db()
calls = {"backup": 0, "integrity": 0}
real_run_backup, real_integrity = m.run_backup, m.integrity_check


def counted_backup(trigger):
    calls["backup"] += 1
    return real_run_backup(trigger)


def counted_integrity():
    calls["integrity"] += 1
    return real_integrity()


m.run_backup, m.integrity_check = counted_backup, counted_integrity
real_jc_now, real_js_now, real_backup_now = jc.now_ms, js.now_ms, js.backup_now
shift = {"ms": 0}
jc.now_ms = js.now_ms = lambda: real_js_now() + shift["ms"]
H = 3_600_000
try:
    m._maintain_once()
    opt0 = m._meta_get("optimize_ms")
    check("maintenance: with no verified backup, one is taken at once; no integrity_check before 5 quiet "
          "minutes; PRAGMA optimize is run and recorded", calls == {"backup": 1, "integrity": 0} and opt0, calls)
    shift["ms"] = 19 * H
    m._maintain_once()
    check("... 19 h later no backup (the newest is not 20 h old), and the weekly integrity_check runs once quiet",
          calls == {"backup": 1, "integrity": 1} and m._meta_get("integrity_check_ms"), calls)
    shift["ms"] = 21 * H
    m._maintain_once()
    check("... 21 h after it, a backup; optimize is not run again within a day",
          calls["backup"] == 2 and m._meta_get("optimize_ms") == opt0, calls)
    shift["ms"] = 25 * H
    m._maintain_once()
    check("... 25 h: optimize again (daily), no backup (the newest is 4 h old), no integrity_check within a week",
          m._meta_get("optimize_ms") > opt0 and calls == {"backup": 2, "integrity": 1}, calls)
    shift["ms"] = 19 * H + 7 * 24 * H + 60_000
    m.ingest["last_rows_ms"] = jc.now_ms() - 60_000
    m.critical_bytes = 1 << 62
    m._maintain_once()
    check("... a week on, rows a minute ago: no integrity_check; below disk_critical the due backup is skipped",
          calls == {"backup": 2, "integrity": 1}, calls)
    m.critical_bytes = jsvc.DISK_CRITICAL_MB * jsvc.MIB
    m.ingest["last_rows_ms"] = jc.now_ms() - 6 * 60_000
    js.backup_now = lambda *a, **k: {"ok": False, "t_ms": jc.now_ms(), "failures": [{"stage": "disk_space",
                                                                                     "error": "simulated"}]}
    m._maintain_once()
    m._maintain_once()
    check("... 6 quiet minutes: integrity_check; a scheduled backup that failed is not tried again at the next tick",
          calls == {"backup": 3, "integrity": 2}, calls)
    shift["ms"] += H + 1000
    m._maintain_once()
    check("... but is an hour later", calls["backup"] == 4, calls)
finally:
    jc.now_ms, js.now_ms, js.backup_now = real_jc_now, real_js_now, real_backup_now
m.shutdown()

# A verified backup whose name is dated after the clock (a CMOS reset, a corrected date) is not
# "fresh": one backup is taken now, and then none at every tick.
fdata, fcode = roots("future")
f = jsvc.Service(fdata, fcode, port=0)
f.open_spool()
f._open_db()
first = f.run_backup("schedule")
ahead = jc.now_ms() + 30 * 24 * H
bdir = os.path.join(fdata, "backup")
ahead_name = "smt-%s.db" % js._utc_stamp(ahead)
os.replace(os.path.join(bdir, first["file"]), os.path.join(bdir, ahead_name))
os.replace(os.path.join(bdir, first["file"] + ".sha256"), os.path.join(bdir, ahead_name + ".sha256"))
taken = []
real_run_backup = f.run_backup
f.run_backup = lambda trigger: taken.append(trigger) or real_run_backup(trigger)
for _ in range(3):
    f._maintain_once()
fh = f.health()
check("a backup dated 30 days ahead of the clock: one scheduled backup now, then none at the next ticks",
      taken == ["schedule"] and fh["backup"]["file"] != ahead_name and fh["backup"]["last_ok_ms"] <= jc.now_ms(),
      (taken, fh["backup"]["file"]))
f.shutdown()

# Recovery while a long read holds the database: postponed, never given up, and nothing is
# written into the damaged file meanwhile.
gdata, gcode = roots("gate")
G = uuid.uuid4().hex
spool_file(gdata, "ps", G, NOW - 5000, line("ps", G, 1, "note", NOW - 5000, msg="before"))
g = jsvc.Service(gdata, gcode, port=0)
g.open_spool()
g._open_db()
while g._ingest_tick(burst_s=None):
    pass
g.run_backup("button")
real_gate_wait = jsvc.GATE_WAIT_S
jsvc.GATE_WAIT_S = 0.3
try:
    held = g.gate.enter()                         # a reader that stays in, as a long export does
    g._recover("test: damage found while a read is open")
    asked = g.recover_request
    try:
        g.read(lambda c: 1)
        turned_away = False
    except jsvc.DbUnavailable:
        turned_away = True
    with open(os.path.join(gdata, "spool", "ps-%s-%s.jsonl" % (stamp(NOW - 5000), G)), "ab") as fp:
        fp.write(line("ps", G, 2, "note", NOW - 4000, msg="while waiting"))
    g._ingest_tick()
    hg = g.health()
    check("recovery with a read still open: postponed, asked for again, new reads turned away, nothing written "
          "into the damaged file, and no warning that says it gave up",
          held and asked and g.db["state"] == "recovering" and g.conn is None and turned_away
          and g.recovery["count"] == 0 and "waiting for 1 open read" in g.db["error"]
          and not {"db_open_failed", "recovery_failed"} & set(codes(hg))
          and q1(gdata, "SELECT COUNT(*) FROM event WHERE msg = 'while waiting'") == 0, (g.db, codes(hg)))
    g.recover_request = None
    g._recover(asked)
    still = g.db["state"] == "recovering" and g.recover_request == asked
    g.gate.leave()
    req_ = g.recover_request
    g.recover_request = None
    g._recover(req_)
    while g._ingest_tick(burst_s=None):
        pass
    check("... asked again while the read lasts, and done at the first tick after it ends",
          still and g.db["state"] == "ok" and g.recovery["count"] == 1
          and q1(gdata, "SELECT COUNT(*) FROM event WHERE msg = 'while waiting'") == 1, (g.db, g.recovery))
finally:
    jsvc.GATE_WAIT_S = real_gate_wait
g.shutdown()

# A recovery that fails (on Windows a rename refused while an antivirus holds smt.db) is not a
# recovery: it is tried again, and the 10-minute loop guard is not armed by it.
tdata, tcode = roots("transient")
T1 = uuid.uuid4().hex
spool_file(tdata, "ps", T1, NOW - 5000, line("ps", T1, 1, "note", NOW - 5000, msg="kept"))
t = jsvc.Service(tdata, tcode, port=0)
t.open_spool()
t._open_db()
while t._ingest_tick(burst_s=None):
    pass
t.run_backup("button")
with t.db_lock:
    t._close_write()
with open(os.path.join(tdata, "smt.db"), "r+b") as fp:
    fp.write(b"\0" * 100)
real_recover = js.recover
attempts = []


def flaky_recover(*a, **k):
    attempts.append(1)
    if len(attempts) == 1:
        raise PermissionError(13, "The process cannot access the file because it is being used by another "
                                  "process (simulated WinError 32)")
    return real_recover(*a, **k)


js.recover = flaky_recover
try:
    t._open_db()
    wait_s = t.next_open - time.monotonic()
    ht = t.health()
    check("a recovery that fails is reported (recovery_failed, when it is tried again), and arms no loop guard",
          t.db["state"] == "failed" and t.recovery["failed"] == 1 and t.recovery["last_mono"] is None
          and "tried again in 5 s" in t.recovery["error"] and 3 < wait_s <= 5.5 and "recovery_failed" in codes(ht),
          (t.db, t.recovery, wait_s))
    t._open_db()                                  # what the ingest thread does once next_open is reached
    while t._ingest_tick(burst_s=None):
        pass
    ht = t.health()
    check("... the next try recovers: db_recovered, writing again, the loop guard armed only now",
          len(attempts) == 2 and t.db["state"] == "ok" and t.recovery["count"] == 1 and t.recovery["failed"] == 0
          and not t.recovery["error"] and t.recovery["last_mono"] is not None and "db_recovered" in codes(ht)
          and "recovery_failed" not in codes(ht) and q1(tdata, "SELECT COUNT(*) FROM event WHERE msg = 'kept'") == 1,
          (t.db, t.recovery, codes(ht)))
finally:
    js.recover = real_recover
t.shutdown()

# A backup whose copy fails its check: the copy is the live file page for page, so the live
# file is checked too, and recovered when it is damaged.
vdata, vcode = roots("verify")
V = uuid.uuid4().hex
spool_file(vdata, "ps", V, NOW - 60_000, *[line("ps", V, i, "note", NOW - 60_000 + i, msg="m%d" % i)
                                           for i in range(1, 301)])
v = jsvc.Service(vdata, vcode, port=0)
v.open_spool()
v._open_db()
while v._ingest_tick(burst_s=None):
    pass
v.run_backup("button")
with v.db_lock:
    v.conn.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
    root = v.conn.execute("SELECT rootpage FROM sqlite_master WHERE name = 'run'").fetchone()[0]
    psize = v.conn.execute("PRAGMA page_size").fetchone()[0]
with open(os.path.join(vdata, "smt.db"), "r+b") as fp:
    fp.seek((root - 1) * psize)
    fp.write(os.urandom(psize))
time.sleep(1.1)                                   # not the first backup's second
rep = v.run_backup("button")
asked = v.recover_request
check("a backup whose copy fails quick_check has the live file checked, and its damage recovered",
      rep and not rep["ok"] and [x["stage"] for x in rep["failures"]] == ["verify"]
      and isinstance(asked, str) and asked.startswith("backup found damage"), (rep and rep["failures"], asked))
v.recover_request = None
v._recover(asked)
check("... which restores the verified backup", v.db["state"] == "ok" and v.recovery["count"] == 1
      and js.check_db(os.path.join(vdata, "smt.db"))[0] is True, (v.db, v.recovery))
v.shutdown()

# A clean end waits for a backup that is running (the button's runs in a request thread nothing
# joins), so that it ends with backup.done and no half-written copy.
wdata, wcode = roots("stopwait")
w = jsvc.Service(wdata, wcode, port=0)
w.open_spool()
w._open_db()
real_backup_now = js.backup_now


def slow_backup(*a, **k):
    time.sleep(1.0)
    return real_backup_now(*a, **k)


js.backup_now = slow_backup
try:
    bt = threading.Thread(target=w.run_backup, args=("button",))
    bt.start()
    time.sleep(0.2)
    t0 = time.monotonic()
    w.shutdown()
    waited = time.monotonic() - t0
    bt.join(10)
finally:
    js.backup_now = real_backup_now
kinds_ = [json.loads(x)["kind"] for x in readb(w.spool.path).splitlines()]
leftover = [n for n in os.listdir(os.path.join(wdata, "backup")) if ".part" in n]
check("a clean end waits for a running backup: backup.done is in the spool before spool.close, no .part is "
      "left, and that backup.done reached the database",
      waited >= 0.6 and "backup.done" in kinds_ and kinds_.index("backup.done") < kinds_.index("spool.close")
      and not leftover and q1(wdata, "SELECT COUNT(*) FROM event WHERE kind = 'backup.done'") == 1,
      (waited, kinds_, leftover))

# The mirror folder is looked for aside: health never waits on an unreachable share.
slow_dir = os.path.join(TMP, "slow-share")
os.makedirs(slow_dir)
real_isdir = os.path.isdir


def slow_isdir(p):
    if p == slow_dir:
        time.sleep(1.5)
    return real_isdir(p)


os.path.isdir = slow_isdir
try:
    t0 = time.monotonic()
    first_look = w.mirror_there(slow_dir)
    quick = time.monotonic() - t0
    later = until(lambda: w.mirror_there(slow_dir), 5)
finally:
    os.path.isdir = real_isdir
gone_dir = os.path.join(TMP, "not-plugged-in")
check("the mirror folder is looked for in a thread of its own: no wait for a slow share, then the answer",
      first_look is None and quick < 0.5 and later is True
      and until(lambda: w.mirror_there(gone_dir) is False, 5), (first_look, quick, later))
check("disk_low and disk_critical name the threshold set through the environment, else the plan's 2 GB",
      w._disk_warning("disk_low", "C:")["fa"] == js.warning("disk_low", d="C:")["fa"]
      and jsvc.DISK_FA_DEFAULT in js.WARNINGS["disk_low"] and jsvc.DISK_FA_DEFAULT in js.WARNINGS["disk_critical"]
      and jsvc._size_fa(500 * jsvc.MIB) == "۵۰۰ مگابایت" and jsvc._size_fa(1536 * jsvc.MIB) == "۱٫۵ گیگابایت")

# ==========================================================================================
# 1. The service: health, origins, posts, paging, export, the lock, the watcher, vision-cal,
#    backups (one process for all of these)
# ==========================================================================================
data, code = roots("main", vcal_records=True)
env1 = {"TZ": "IRST-3:30"} if os.name != "nt" else {}
S1 = Svc(data, code, env=env1)
port = S1.listening()
if not port:
    print(S1.stderr()[-3000:])
    check("the service starts and says where it listens", False)
    print("\n%d FAILED" % len(fails))
    sys.exit(1)
check("the service starts on an ephemeral port of 127.0.0.1 and says so on stdout", port > 0 and port != 8083, port)
h = until(lambda: (lambda x: x if x and x["db"]["state"] == "ok" and x["ingest"]["last_ms"] else None)(health(port)), 10)
shape = (h and {"ok", "db", "ingest", "backup", "disk_free_mb", "data_root", "warnings"} <= set(h)
         and {"state", "path", "bytes", "schema_version", "sqlite_version"} <= set(h["db"])
         and {"last_ms", "backlog_bytes", "pending_files", "bad_lines", "gaps"} <= set(h["ingest"])
         and {"last_ok_ms", "file", "error", "mirror"} <= set(h["backup"])
         and all(isinstance(w.get("code"), str) and isinstance(w.get("fa"), str) and w["fa"] for w in h["warnings"]))
check("1. /api/health has the plan's shape: db, ingest, backup, disk_free_mb, data_root, warnings [{code, fa}]",
      shape and h["db"]["state"] == "ok" and h["db"]["schema_version"] == js.SCHEMA_VERSION
      and h["data_root"] == os.path.abspath(data) and isinstance(h["disk_free_mb"], int), h)
check("... with mirror_missing (no second folder named yet) and the not-a-safety-function note",
      h and "mirror_missing" in codes(h) and h["note_fa"] == js.NOTE_FA
      and [w for w in h["warnings"] if w["code"] == "mirror_missing"][0]["fa"] == js.WARNINGS["mirror_unset"])
check("... tz_mismatch exactly when this PC's offset is not Tehran's",
      h and (("tz_mismatch" in codes(h)) == (h["tz"]["local_offset_min"] != 210)), h and h["tz"])
if os.name != "nt":
    check("... and not under TZ +3:30", h and "tz_mismatch" not in codes(h) and h["tz"]["local_offset_min"] == 210)
check("... data_root_risky only when the folder is risky", h and (("data_root_risky" in codes(h)) == bool(LOCAL_RISK)))
start = until(lambda: q(data, "SELECT data FROM event WHERE kind = 'journal.start'"), 5)
sd = json.loads(start[0][0]) if start else {}
want = {n: hashlib.sha256(readb(os.path.join(ROOT, n))).hexdigest()
        for n in ("journal_service.py", "journal_store.py", "journal_client.py")}
check("journal.start carries the sha256 of the three journal files, python, sqlite_version and data_root",
      sd.get("software") == want and sd.get("python") and sd.get("sqlite_version") == sqlite3.sqlite_version
      and sd.get("data_root") == os.path.abspath(data), sd)
check("the scheduled backup is taken at start (no verified backup yet)",
      until(lambda: (health(port) or {}).get("backup", {}).get("last_ok_ms"), 10))

# 2-4. Origins
uid = "note-foreign-" + uuid.uuid4().hex
st, hd, _, j = req(port, "POST", "/api/note", {"uid": uid, "text": "از صفحهٔ دیگر"}, origin=FOREIGN)
check("2. a POST from a foreign Origin gets 403 origin_refused with the Persian text, and no ACAO",
      st == 403 and j and j["ok"] is False and j["reason"] == "origin_refused"
      and j["fa"] == jsvc.REFUSAL_FA["origin_refused"] and "access-control-allow-origin" not in hd, (st, j))
st, hd, _, j = req(port, "GET", "/api/health", origin=ALLOWED)
check("3. an allowed Origin is echoed, with Vary: Origin", st == 200 and hd.get("access-control-allow-origin") == ALLOWED
      and "Origin" in hd.get("vary", ""), hd)
st, hd, _, _ = req(port, "GET", "/api/health", origin="http://localhost:9999")
check("... another origin is not echoed", st == 200 and "access-control-allow-origin" not in hd, hd)
st, hd, _, _ = req(port, "OPTIONS", "/api/note", origin="http://127.0.0.1:8085",
                   headers={"Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "content-type"})
check("4. OPTIONS preflight for an allowed origin: 204 with the methods and Content-Type allowed",
      st == 204 and hd.get("access-control-allow-origin") == "http://127.0.0.1:8085"
      and "POST" in hd.get("access-control-allow-methods", "")
      and "content-type" in hd.get("access-control-allow-headers", "").lower(), (st, hd))
st, hd, _, j = req(port, "OPTIONS", "/api/note", origin=FOREIGN, headers={"Access-Control-Request-Method": "POST"})
check("... and 403 origin_refused for a foreign one", st == 403 and j["reason"] == "origin_refused"
      and "access-control-allow-origin" not in hd, (st, j))
st, _, _, j = req(port, "GET", "/api/health", headers={"Host": "evil.example:%d" % port})
check("a Host other than this loopback port (DNS rebinding) gets 403 host_refused",
      st == 403 and j["reason"] == "host_refused" and j["fa"] == jsvc.REFUSAL_FA["host_refused"], (st, j))

# 5. A measurement posted twice is one row
muid = "m-" + uuid.uuid4().hex
mbody = {"uid": muid, "kind": "repeat_test", "outcome": "done", "max_um": 12.5, "label": "تست دقت ۱"}
r1 = req(port, "POST", "/api/measurements", mbody, origin=ALLOWED)
r2 = req(port, "POST", "/api/measurements", mbody, origin=ALLOWED)
check("5. a measurement POSTed twice is answered {ok:true, uid} both times",
      r1[0] == 200 and r2[0] == 200 and r1[3] == {"ok": True, "uid": muid} and r2[3] == {"ok": True, "uid": muid},
      (r1[3], r2[3]))
until(lambda: q1(data, "SELECT COUNT(*) FROM measurement WHERE uid = ?", muid), 3)
time.sleep(0.8)
check("... and is one measurement row and one event, with nothing quarantined",
      q1(data, "SELECT COUNT(*) FROM measurement WHERE uid = ?", muid) == 1
      and q1(data, "SELECT COUNT(*) FROM event WHERE src = 'page' AND boot = ?", muid) == 1
      and q1(data, "SELECT COUNT(*) FROM bad_line") == 0)
st, _, _, j = req(port, "GET", "/api/measurements?kind=repeat_test", origin=ALLOWED)
check("/api/measurements returns it", st == 200 and [m["uid"] for m in j["measurements"]] == [muid]
      and j["measurements"][0]["max_um"] == 12.5, j)

# 6. A note and a usage reset reach the database within 1 s
nuid, ruid = "n-" + uuid.uuid4().hex, "r-" + uuid.uuid4().hex
st1, _, _, j1 = req(port, "POST", "/api/note", {"uid": nuid, "text": "نازل ۳ تمیز شد", "subject": "nozzle:3"},
                    origin=ALLOWED)
st2, _, _, j2 = req(port, "POST", "/api/usage/reset", {"uid": ruid, "item": "nozzle:3", "metric": "z_down_cmd",
                                                        "action": "reset", "note": "نازل عوض شد"}, origin=ALLOWED)
t0 = time.monotonic()
both = until(lambda: q1(data, "SELECT COUNT(*) FROM event WHERE src = 'page' AND boot IN (?, ?)", nuid, ruid) == 2
             and q1(data, "SELECT COUNT(*) FROM maintenance_action WHERE item = 'nozzle:3'") == 1, 3, 0.02)
took = time.monotonic() - t0
check("6. a note and a usage reset are answered 200 and reach the database within 1 s",
      st1 == 200 and st2 == 200 and j1["ok"] and j2["ok"] and both and took <= 1.0, (st1, st2, took))
row = q(data, "SELECT kind, subject, msg FROM event WHERE src = 'page' AND boot = ?", nuid)
check("... the note keeps its subject and text", row == [("note", "nozzle:3", "نازل ۳ تمیز شد")], row)
row = q(data, "SELECT item, metric, action, note FROM maintenance_action")
check("... the reset is a maintenance_action marker", row == [("nozzle:3", "z_down_cmd", "reset", "نازل عوض شد")], row)

# Page events and settings
run_uid = "run-" + uuid.uuid4().hex
st1 = req(port, "POST", "/api/page-event", {"uid": uuid.uuid4().hex, "kind": "run.start",
                                            "data": {"run_uid": run_uid, "kind": "route_test", "job_name": "J1"}},
          origin=ALLOWED)[0]
st2 = req(port, "POST", "/api/page-event", {"uid": uuid.uuid4().hex, "kind": "run.end",
                                            "data": {"run_uid": run_uid, "end_state": "cancelled"}}, origin=ALLOWED)[0]
until(lambda: q1(data, "SELECT end_state FROM run WHERE run_uid = ?", run_uid), 3)
st, _, _, j = req(port, "GET", "/api/runs")
check("/api/page-event run.start and run.end make one run, which /api/runs lists",
      st1 == 200 and st2 == 200 and st == 200 and [(r["run_uid"], r["status"]) for r in j["runs"]] == [(run_uid, "cancelled")],
      j)
st, _, _, j = req(port, "POST", "/api/page-event", {"uid": "x", "kind": "arm"}, origin=ALLOWED)
check("... a page event of another kind is refused (400 bad_request): the page cannot write an arm",
      st == 400 and j["reason"] == "bad_request", j)
st, _, _, j = req(port, "POST", "/api/settings", {"key": "shifts", "value": [{"name": "A", "start": "06:00"},
                                                                              {"name": "B", "start": "18:00"}]},
                  origin=ALLOWED)
until(lambda: q1(data, "SELECT value FROM setting WHERE key = 'shifts'"), 3)
st2, _, _, rep = req(port, "GET", "/api/production/report?group=shift&kind=route_test")
check("/api/settings shifts reaches the setting table and the production report uses it",
      st == 200 and j["ok"] and st2 == 200 and rep["shifts_source"] == "setting"
      and [s["start"] for s in rep["shifts"]] == ["06:00", "18:00"], (j, rep and rep.get("shifts_source")))
st, _, _, j = req(port, "POST", "/api/settings", {"key": "shifts", "value": [{"name": "A", "start": "25:00"}]},
                  origin=ALLOWED)
check("... shifts that do not parse are refused, never stored", st == 400 and j["reason"] == "bad_request", j)
st, _, _, j = req(port, "POST", "/api/settings", {"key": "backup_mirror_dir", "value": "relative/folder"}, origin=ALLOWED)
check("... a relative backup_mirror_dir is refused", st == 400 and j["reason"] == "bad_request", j)

# 7. Events keyset paging is stable
C = uuid.uuid4().hex
T = NOW - 3_600_000
spool_file(data, "cam", C, T, *[line("cam", C, i + 1, "note", T + (i // 3) * 1000, msg="paging %d" % i,
                                     subj="feeder:7") for i in range(30)])
until(lambda: q1(data, "SELECT COUNT(*) FROM event WHERE src = 'cam'") == 30, 5)
st, _, _, full = req(port, "GET", "/api/events?subject=feeder:7&limit=500")
want_ids = [e["id"] for e in full["events"]] if st == 200 else []
got, nxt, pages = [], None, 0
while True:
    path = "/api/events?subject=feeder:7&limit=7" + ("&before_t=%d&before_id=%d" % (nxt["before_t"], nxt["before_id"])
                                                    if nxt else "")
    st, _, _, pg = req(port, "GET", path)
    if st != 200:
        break
    got += [e["id"] for e in pg["events"]]
    pages += 1
    if pages == 1:
        # A newer event between two pages: it is above the first page and moves nothing below.
        L = uuid.uuid4().hex
        spool_file(data, "cam", L, NOW, line("cam", L, 1, "note", NOW, msg="late", subj="feeder:7"))
        time.sleep(0.6)
    nxt = pg["next"]
    if not nxt or pages > 20:
        break
check("7. events page on (t_ms, id) with ties: 7 at a time gives the same 30 rows in the same order, none twice, "
      "even with a newer event arriving between pages", len(want_ids) == 30 and got == want_ids and pages == 5,
      (len(want_ids), len(got), pages))
times = [e["t_ms"] for e in full["events"]]
check("... newest first", times == sorted(times, reverse=True))
st, _, _, j = req(port, "GET", "/api/events?before_id=5")
check("... a filter that makes no sense is 400 bad_request with the reason in English and the Persian text",
      st == 400 and j["reason"] == "bad_request" and "before_t" in j["error"] and j["fa"] == jsvc.REFUSAL_FA["bad_request"],
      j)

# 8. CSV export
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=events", origin=ALLOWED)
check("8. export.csv is text/csv; charset=utf-8, an attachment with a file name, UTF-8 with a BOM and the note first",
      st == 200 and hd.get("content-type") == "text/csv; charset=utf-8"
      and re.match(r'^attachment; filename="smt-events-\d{8}-\d{6}Z\.csv"$', hd.get("content-disposition", ""))
      and b.startswith(b"\xef\xbb\xbf") and js.NOTE_FA in b.decode("utf-8")[:2000]
      and hd.get("access-control-allow-origin") == ALLOWED
      and hd.get("access-control-expose-headers") == "Content-Disposition", (st, hd))
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=params&file=nozzle-calibration.json&raw=1")
check("... raw=1 leaves the note out and keeps the BOM", st == 200 and b.startswith(b"\xef\xbb\xbf")
      and js.NOTE_FA not in b.decode("utf-8"), b[:200])
st, _, _, j = req(port, "GET", "/api/export.csv?view=nothing")
check("... an unknown view is 400 bad_request", st == 400 and j["reason"] == "bad_request", j)

# 8b. The same export as an Excel workbook: format=xlsx (journal_store.export_xlsx)
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=events&format=xlsx", origin=ALLOWED)
check("8b. format=xlsx is the workbook: its MIME type, an .xlsx attachment, the CORS expose header, the note in row 1",
      st == 200 and hd.get("content-type") == js.XLSX_MIME
      and re.match(r'^attachment; filename="smt-events-\d{8}-\d{6}Z\.xlsx"$', hd.get("content-disposition", ""))
      and hd.get("access-control-allow-origin") == ALLOWED
      and hd.get("access-control-expose-headers") == "Content-Disposition", (st, hd))
MAIN = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
wb_err = ""
try:
    z = zipfile.ZipFile(io.BytesIO(b))
    sheet = ET.fromstring(z.read("xl/worksheets/sheet1.xml"))
    sst = ["".join(t.text or "" for t in si.iter(MAIN + "t"))
           for si in ET.fromstring(z.read("xl/sharedStrings.xml")).findall(MAIN + "si")]
    first = sheet.find(MAIN + "sheetData").find(MAIN + "row").find(MAIN + "c")
    wb_ok = (z.testzip() is None and sst[int(first.find(MAIN + "v").text)] == js.NOTE_FA
             and sheet.find(MAIN + "sheetViews").find(MAIN + "sheetView").get("rightToLeft") == "1")
except (zipfile.BadZipFile, ET.ParseError, KeyError, ValueError, IndexError, AttributeError) as e:
    wb_ok, wb_err = False, repr(e)
check("... the body is a zip Excel can open: the note is the first cell, and the sheet is right to left",
      st == 200 and wb_ok, wb_err)
st, _, _, j = req(port, "GET", "/api/export.csv?view=events&format=")
check("... an empty format is 400 bad_request: only csv and xlsx are formats, and only an absent one is the CSV",
      st == 400 and j["reason"] == "bad_request" and "csv, xlsx" in j["error"], j)
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=events")
check("... an absent format is the CSV, as before", st == 200 and hd.get("content-type") == "text/csv; charset=utf-8"
      and b.startswith(b"\xef\xbb\xbf"))
st, _, _, j = req(port, "GET", "/api/export.csv?view=events&format=pdf")
check("... an unknown format is 400 bad_request, and the reason names the formats", st == 400 and j["reason"] == "bad_request"
      and "csv, xlsx" in j["error"], j)
st, _, _, j = req(port, "GET", "/api/export.csv?view=events&format=xlsx&raw=1")
check("... raw=1 with format=xlsx is 400 bad_request: a workbook keeps its notes, so raw is refused, not ignored",
      st == 400 and j["reason"] == "bad_request" and "raw" in j["error"], j)
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=events&format=xlsx&cat=stop&cat=refusal")
st_c, _, bc, _ = req(port, "GET", "/api/export.csv?view=events&cat=stop&cat=refusal")
st_all, _, ball, _ = req(port, "GET", "/api/export.csv?view=events&format=xlsx")


def sheet_rows_of(body):
    """How many rows the first sheet of a workbook has."""
    sh = ET.fromstring(zipfile.ZipFile(io.BytesIO(body)).read("xl/worksheets/sheet1.xml"))
    return len(sh.find(MAIN + "sheetData").findall(MAIN + "row"))


csv_records = len(list(csv.reader(io.StringIO(bc.decode("utf-8-sig"), newline=""))))
check("... the workbook takes the events filters, several categories included: as many rows as the CSV of the same query,"
      " and fewer than the unfiltered workbook",
      st == 200 and st_c == 200 and st_all == 200 and b.startswith(b"PK\x03\x04")
      and sheet_rows_of(b) == csv_records and sheet_rows_of(b) < sheet_rows_of(ball),
      (st, st_c, sheet_rows_of(b), csv_records, sheet_rows_of(ball)))
st, _, _, j = req(port, "GET", "/api/export.csv?view=production&format=xlsx")
check("... a production workbook without its range is 400 bad_request, as the CSV is", st == 400 and j["reason"] == "bad_request", j)
st, hd, b, _ = req(port, "GET", "/api/export.csv?view=production&format=xlsx&from=2026-10-19&to=2026-10-20&group=shift")
check("... with its range it is a workbook named .xlsx", st == 200 and b.startswith(b"PK\x03\x04")
      and hd.get("content-disposition", "").endswith('.xlsx"'), (st, hd.get("content-disposition")))

# 9. A second instance exits 3 and writes nothing
def listing(root):
    out = set()
    for dp, dn, fn in os.walk(root):
        rel = os.path.relpath(dp, root)
        if rel.split(os.sep)[0] == "backup":
            continue
        out |= {os.path.join(rel, n) for n in fn}
    return out


before = listing(data)
t0 = time.monotonic()
r = subprocess.run([sys.executable, "-I", SERVICE, "--data-root", data, "--code-root", code, "--port", "0",
                    "--lock-wait", "0.5"], capture_output=True, timeout=60)
second = time.monotonic() - t0
check("9. a second instance on the same data folder exits 3 at once, says why, and writes nothing",
      r.returncode == 3 and b"journal.lock" in r.stdout and listing(data) == before and second < 20,
      (r.returncode, r.stdout[-300:], r.stderr[-300:], listing(data) ^ before))
r = subprocess.run([sys.executable, "-I", SERVICE, "--data-root", data, "--code-root", code, "--once",
                    "--lock-wait", "0"], capture_output=True, timeout=60)
check("... and so does --once", r.returncode == 3 and listing(data) == before, r.returncode)

# 10. A rewritten nozzle-calibration.json
nz = json.loads(json.dumps(NOZZLES))
nz["nozzles"][3]["offset_x_mm"] = -0.05
t0 = time.monotonic()
write_json(os.path.join(code, "nozzle-calibration.json"), nz)
pc = until(lambda: q(data, "SELECT path, old, new FROM param_change WHERE file = 'nozzle-calibration.json'"), 3, 0.05)
took = time.monotonic() - t0
check("10. a rewritten nozzle-calibration.json gives a config_snapshot and a param_change within 3 s",
      pc == [("nozzles.3.offset_x_mm", "0", "-0.05")] and took <= 3.0
      and q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = 'nozzle-calibration.json'") == 2, (pc, took))
new_sha = jsvc.canonical_sha256(jsvc.config_body(nz))
ev = q(data, "SELECT data FROM event WHERE kind = 'config.file_changed' AND json_extract(data, '$.file') = "
             "'nozzle-calibration.json' ORDER BY id")
evs = [json.loads(x[0]) for x in ev or []]
check("... the first sight was a baseline with no changes, the second names the previous sha256",
      len(evs) == 2 and evs[0]["first_seen"] == "baseline" and evs[0]["changes"] == []
      and evs[1]["sha256"] == new_sha and evs[1]["prev_sha256"] == evs[0]["sha256"], evs)
st, _, _, j = req(port, "GET", "/api/config/history?file=nozzle-calibration.json")
check("/api/config/history lists the change and both versions",
      st == 200 and [(c["path"], c["old"], c["new"]) for c in j["changes"]] == [("nozzles.3.offset_x_mm", 0, -0.05)]
      and len(j["versions"]) == 2, j)
st, hd, b, _ = req(port, "GET", "/api/config/version?file=nozzle-calibration.json&sha256=" + new_sha)
check("/api/config/version downloads the recorded content for restoring by hand",
      st == 200 and hd.get("content-type", "").startswith("application/json")
      and hd.get("content-disposition") == 'attachment; filename="nozzle-calibration-%s.json"' % new_sha[:12]
      and json.loads(b.decode("utf-8")) == jsvc.config_body(nz), (st, hd))
st, _, _, j = req(port, "GET", "/api/config/version?file=nozzle-calibration.json&sha256=" + "0" * 64)
st2, _, _, j2 = req(port, "GET", "/api/config/version?file=nozzle-calibration.json&sha256=xyz")
check("... 404 not_found for a version never recorded, 400 for a malformed sha256",
      st == 404 and j["reason"] == "not_found" and st2 == 400 and j2["reason"] == "bad_request", (j, j2))
write_json(os.path.join(code, "job.json"), {"name": "J2", "panels": 3})
pj = until(lambda: q(data, "SELECT path, old, new FROM param_change WHERE file = 'job.json' ORDER BY path"), 4)
check("a watched file that appears while the service runs: every value in it is new (no old)",
      pj == [("name", None, '"J2"'), ("panels", None, "3")], pj)

# 11. machine-state.json: configuration sections only, a torn file skipped then picked up
ms_path = os.path.join(code, "machine-state.json")
n_ms = q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = 'machine-state.json'")
moved = json.loads(json.dumps(MACHINE_STATE))
moved["current_position"] = {"x": 391.38, "y": 451.11}
moved["status"] = {"armed": True}
write_json(ms_path, moved, bom=True)
time.sleep(2.6)
check("machine-state.json: a change outside its configuration sections (position, status) is not a new version",
      n_ms == 1 and q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = 'machine-state.json'") == 1, n_ms)
torn0 = health(port)["config"]["files"]["machine-state.json"]["torn_reads"]
ms2 = json.loads(json.dumps(MACHINE_STATE))
ms2["gantry"]["y2_direction_verified"] = False
ms2["homing"]["method"] = "none"
ms2["calibration"]["cam_offset_x_mm"] = None
full_raw = b"\xef\xbb\xbf" + json.dumps(ms2, ensure_ascii=False, indent=2).encode("utf-8")
with open(ms_path, "wb") as f:                       # truncated and half rewritten, as the server leaves it
    f.write(full_raw[:len(full_raw) // 2])
time.sleep(2.6)
torn1 = health(port)["config"]["files"]["machine-state.json"]["torn_reads"]
check("11. a torn machine-state.json is skipped (nothing recorded) and counted",
      torn1 > torn0 and q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = 'machine-state.json'") == 1,
      (torn0, torn1))
with open(ms_path, "wb") as f:
    f.write(full_raw)
lost_ev = until(lambda: q(data, "SELECT data FROM event WHERE kind = 'config.values_lost'"), 4)
lost_paths = sorted(c["path"] for c in json.loads(lost_ev[0][0])["lost"]) if lost_ev else []
check("... then picked up once whole: a new version, and config.values_lost names what went unknown",
      q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = 'machine-state.json'") == 2
      and lost_paths == ["calibration.cam_offset_x_mm", "gantry.y2_direction_verified", "homing.method"], lost_paths)
check("... a UTF-8 BOM (PowerShell's) is read", q1(data, "SELECT COUNT(*) FROM config_snapshot WHERE file = "
                                                         "'machine-state.json' AND json_extract(body, '$.homing.method') = 'none'") == 1)

# 12. The vision-cal index and active.json
recs = until(lambda: q(data, "SELECT id, kind, verdict, datum_id, samples_sha256, file_sha256 FROM vcal_record ORDER BY id"), 5)
fsha = hashlib.sha256(readb(os.path.join(code, "vision-cal", "records", REC1 + ".json"))).hexdigest()
check("12. vision-cal/records/*.json (not .samples.json, not a name that is no id) are indexed by file sha256",
      recs and [r[0] for r in recs] == [REC1, REC2] and recs[0][1:5] == ("board_cam", "ok", "datum-0",
                                                                         hashlib.sha256(REC1.encode()).hexdigest())
      and recs[0][5] == fsha and set(health(port)["vcal"]["errors"]) == {"not-an-id.json"},
      (recs, health(port)["vcal"]["errors"]))
active = os.path.join(code, "vision-cal", "active.json")
write_json(active, {"board_cam": REC1})
until(lambda: q1(data, "SELECT COUNT(*) FROM vcal_activation"), 4)
write_json(active, {"board_cam": REC2})
act = until(lambda: (lambda r: r if r and len(r) == 2 else None)(
    q(data, "SELECT kind, record_id, previous_id FROM vcal_activation ORDER BY t_ms, event_id")), 4)
check("... active.json appearing and then changing gives vcal_activation rows, with the previous id",
      act == [("board_cam", REC1, None), ("board_cam", REC2, REC1)], act)
st, _, _, j = req(port, "GET", "/api/vcal/history")
check("/api/vcal/history joins each activation with its indexed record",
      st == 200 and j["activations"][0]["record_id"] == REC2 and j["activations"][0]["indexed"] is True
      and j["activations"][0]["verdict"] == "ok", j)

# 13. Backup now, then with a mirror
def backup_now(port):
    for _ in range(40):
        r = req(port, "POST", "/api/backup/now", {}, origin=ALLOWED)
        if r[0] != 409:
            return r
        time.sleep(0.5)
    return r


time.sleep(1.1)                    # backup names carry the second: not the start-up backup's
st, _, _, j = backup_now(port)
bfile = os.path.join(data, "backup", j.get("file") or "none") if j else ""
sidecar = readt(bfile + ".sha256").split()[0] if os.path.exists(bfile + ".sha256") else None
check("13. /api/backup/now takes a verified backup: the file, its sidecar and the answer agree, quick_check ok",
      st == 200 and j["ok"] and os.path.isfile(bfile)
      and hashlib.sha256(readb(bfile)).hexdigest() == j["sha256"] == sidecar
      and js.check_db(bfile) == (True, "ok"), (st, j))
check("... and backup.done reaches the database",
      until(lambda: q1(data, "SELECT COUNT(*) FROM event WHERE kind = 'backup.done' AND json_extract(data, '$.file') = ?",
                       j.get("file")), 3) == 1)
mirror = os.path.join(TMP, "mirror")
os.makedirs(mirror)
st, _, _, j = req(port, "POST", "/api/settings", {"key": "backup_mirror_dir", "value": mirror}, origin=ALLOWED)
until(lambda: "mirror_missing" not in codes(health(port)), 3)
time.sleep(1.1)
st, _, _, j = backup_now(port)
check("... with backup_mirror_dir named, both files are copied there and verified, and mirror_missing goes",
      st == 200 and j["mirror"]["ok"] and os.path.isfile(os.path.join(mirror, j["file"]))
      and "mirror_missing" not in codes(health(port)), (j, codes(health(port))))
req(port, "POST", "/api/settings", {"key": "backup_mirror_dir", "value": os.path.join(TMP, "unplugged")}, origin=ALLOWED)
mw = until(lambda: [w for w in health(port)["warnings"] if w["code"] == "mirror_missing"], 3)
check("... a named folder that is not there is mirror_missing, with its path in the Persian text",
      mw and mw[0]["reason"] == "not_there" and os.path.join(TMP, "unplugged") in mw[0]["fa"], mw)

# Other GET endpoints, and refusals
for path in ("/api/kinds", "/api/events/summary", "/api/usage", "/api/production/report", "/api/runs?kind=route_test"):
    st, hd, _, j = req(port, "GET", path)
    check("GET %s answers JSON" % path, st == 200 and hd.get("content-type") == "application/json; charset=utf-8"
          and isinstance(j, dict), (st, j))
st, _, _, j = req(port, "GET", "/api/kinds")
check("/api/kinds comes from the database, with the categories, the warnings and the refusal texts",
      j["source"] == "db" and {k["kind"] for k in j["kinds"]} >= {k for k, *_ in js.EVENT_KINDS}
      and set(HEALTH_CODES) <= set(j["warnings"]) and j["refusals"] == jsvc.REFUSAL_FA and j["fault_codes"])
st, _, _, j = req(port, "GET", "/api/nothing")
check("an unknown path is 404 not_found", st == 404 and j["reason"] == "not_found" and j["fa"])
st, hd, _, j = req(port, "GET", "/api/note")
st2, hd2, _, j2 = req(port, "POST", "/api/health", {}, origin=ALLOWED)
st3, _, _, j3 = req(port, "PUT", "/api/note", raw=b"{}")
check("a wrong method is 405 method_not_allowed with Allow", st == 405 and j["reason"] == "method_not_allowed"
      and "POST" in hd.get("allow", "") and st2 == 405 and "GET" in hd2.get("allow", "") and st3 == 405, (st, st2, st3))
st, _, _, j = req(port, "POST", "/api/note", raw=b"{not json", origin=ALLOWED, headers={"Content-Type": "application/json"})
check("a body that is not JSON is 400 bad_json", st == 400 and j["reason"] == "bad_json"
      and j["fa"] == jsvc.REFUSAL_FA["bad_json"], j)
st, _, _, j = req(port, "POST", "/api/note", {"text": "no uid"}, origin=ALLOWED)
check("a note without a uid is 400 bad_request", st == 400 and j["reason"] == "bad_request", j)
st, _, _, j = req(port, "POST", "/api/measurements", {"uid": "m-bad", "kind": "guess", "outcome": "done"}, origin=ALLOWED)
check("a measurement the store would quarantine is refused before it is spooled (400, the store's reason)",
      st == 400 and j["reason"] == "bad_request" and "measurement kind" in j["error"], j)
st, _, _, j = req(port, "POST", "/api/note", {"uid": "big", "text": "x" * (70 * 1024)}, origin=ALLOWED)
check("a body over 64 KiB is 413 body_too_large", st == 413 and j["reason"] == "body_too_large"
      and j["fa"] == jsvc.REFUSAL_FA["body_too_large"], (st, j))
sock = socket.create_connection(("127.0.0.1", port), timeout=15)
try:
    sock.sendall(b"POST /api/note HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" % port)
    resp = b""
    while True:
        try:
            chunk = sock.recv(65536)
        except ConnectionResetError:
            break
        if not chunk:
            break
        resp += chunk
finally:
    sock.close()
check("a chunked body is 411 length_required", resp.startswith(b"HTTP/1.0 411"), resp[:80])


def raw_http(port, data):
    """Send bytes as they are; the whole answer."""
    s_ = socket.create_connection(("127.0.0.1", port), timeout=15)
    try:
        s_.sendall(data)
        out = b""
        while True:
            try:
                chunk = s_.recv(65536)
            except ConnectionResetError:
                break
            if not chunk:
                break
            out += chunk
        return out
    finally:
        s_.close()


def json_tail(resp):
    try:
        return json.loads(resp[resp.find(b"{"):].decode("utf-8"))
    except ValueError:
        return None


# Odd requests: every answer is JSON with its reason
st, hd, b, _ = req(port, "HEAD", "/api/health")
check("HEAD is 405 method_not_allowed, as JSON headers with no body", st == 405
      and hd.get("content-type") == "application/json; charset=utf-8" and b == b"", (st, hd, b[:100]))
resp = raw_http(port, b"FOO /api/health HTTP/1.0\r\nHost: 127.0.0.1:%d\r\n\r\n" % port)
jr = json_tail(resp)
check("an unknown method is 501 as JSON (method_not_allowed), not Python's HTML page",
      resp.startswith(b"HTTP/1.0 501") and b"application/json" in resp and jr and jr["reason"] == "method_not_allowed"
      and jr["fa"] == jsvc.REFUSAL_FA["method_not_allowed"], resp[:300])
resp = raw_http(port, b"GET /api/health HTTP/9.x\r\n\r\n")
jr = json_tail(resp)
check("a request line that does not parse is answered JSON bad_request", jr and jr["reason"] == "bad_request"
      and b"<html" not in resp.lower(), resp[:300])

# A POST without Origin: a local program is accepted, a browser's cross-site request is not
xs_uid, local_uid = "xs-" + uuid.uuid4().hex, "local-" + uuid.uuid4().hex
st, hd, _, j = req(port, "POST", "/api/note", {"uid": xs_uid, "text": "از صفحهٔ دیگر"},
                   headers={"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "no-cors"})
st2, _, _, j2 = req(port, "POST", "/api/note", {"uid": local_uid, "text": "از برنامهٔ محلی"})
check("a POST with no Origin but Sec-Fetch-Site: cross-site is 403 origin_refused; one with neither (a local "
      "program) is accepted", st == 403 and j["reason"] == "origin_refused" and "access-control-allow-origin" not in hd
      and st2 == 200 and j2 == {"ok": True, "uid": local_uid}, (st, j, st2, j2))

# Query parameters given twice, numbers SQLite cannot hold, a search phrase too long
for path in ("/api/events?q=a&q=b", "/api/runs?kind=production&kind=route_test",
             "/api/production/report?kind=production&kind=route_test", "/api/config/history?file=job.json&path=a&path=b",
             "/api/vcal/history?kind=a&kind=b", "/api/measurements?kind=wobble&kind=homing",
             "/api/export.csv?view=params&file=a&file=b", "/api/export.csv?view=events&q=a&q=b"):
    st, _, _, j = req(port, "GET", path)
    check("GET %s (a parameter twice): 200, the last value" % path, st == 200, (st, j))
st, _, _, j = req(port, "GET", "/api/events?kind=note&kind=journal.start&limit=500")
check("... except the events filters, which keep every value",
      st == 200 and {e["kind"] for e in j["events"]} == {"note", "journal.start"}, st)
for path in ("/api/events?from_ms=9999999999999999999", "/api/events?before_t=9999999999999999999&before_id=1",
             "/api/runs?from_ms=9999999999999999999", "/api/events?q=" + "x" * 201,
             "/api/events?q=" + "x" * 50001):    # past SQLite's LIKE pattern limit (50000 bytes)
    st, _, _, j = req(port, "GET", path)
    check("GET %s is 400 bad_request, never 500 or db_unavailable" % path[:60],
          st == 400 and j["reason"] == "bad_request" and j["fa"] == jsvc.REFUSAL_FA["bad_request"], (st, j))

# POSTs the store would quarantine are refused before they are spooled
deep_uid, big_uid, deeper_uid = "deep-" + uuid.uuid4().hex, "big-" + uuid.uuid4().hex, "deeper-" + uuid.uuid4().hex
raw_deep = ('{"uid":"%s","kind":"repeat_test","outcome":"done","d":%s1%s}' % (deep_uid, "[" * 150, "]" * 150)).encode()
st, _, _, j = req(port, "POST", "/api/measurements", raw=raw_deep, origin=ALLOWED,
                  headers={"Content-Type": "application/json"})
check("data nested deeper than %d levels is 400 bad_request" % jsvc.POST_DEPTH_MAX,
      st == 400 and j["reason"] == "bad_request" and "nested" in j["error"], (st, j))
raw_deeper = ('{"uid":"%s","kind":"repeat_test","outcome":"done","d":%s1%s}'
              % (deeper_uid, "[" * 20000, "]" * 20000)).encode()
st, _, _, j = req(port, "POST", "/api/measurements", raw=raw_deeper, origin=ALLOWED,
                  headers={"Content-Type": "application/json"})
check("... and a body too deep for the JSON reader is answered 400 bad_json, not a dropped connection",
      st == 400 and j["reason"] == "bad_json", (st, j))
raw_big = ('{"uid":"%s","kind":"repeat_test","outcome":"done","max_um":1%s}' % (big_uid, "0" * 400)).encode()
st, _, _, j = req(port, "POST", "/api/measurements", raw=raw_big, origin=ALLOWED,
                  headers={"Content-Type": "application/json"})
check("a whole number beyond SQLite's INTEGER is 400 bad_request", st == 400 and j["reason"] == "bad_request", (st, j))
cuid = "m-" + uuid.uuid4().hex
st1 = req(port, "POST", "/api/measurements", {"uid": cuid, "kind": "wobble", "outcome": "done", "max_um": 3},
          origin=ALLOWED)[0]
until(lambda: q1(data, "SELECT COUNT(*) FROM measurement WHERE uid = ?", cuid), 3)
st2, _, _, j2 = req(port, "POST", "/api/measurements", {"uid": cuid, "kind": "wobble", "outcome": "failed", "max_um": 4},
                    origin=ALLOWED)
st3, _, _, j3 = req(port, "POST", "/api/note", {"uid": cuid, "text": "the same uid as a measurement"}, origin=ALLOWED)
st4, _, _, j4 = req(port, "POST", "/api/measurements", {"uid": cuid, "kind": "wobble", "outcome": "done", "max_um": 3},
                    origin=ALLOWED)
check("a uid already recorded with another body is 409 uid_conflict with its Persian text; the same body again "
      "is 200", st1 == 200 and st2 == 409 and j2["reason"] == "uid_conflict" and j2["fa"] == jsvc.REFUSAL_FA["uid_conflict"]
      and st3 == 409 and j3["reason"] == "uid_conflict" and st4 == 200, (st1, st2, j2, st3, st4))
time.sleep(0.8)
check("... none of them was spooled, and nothing was quarantined",
      q1(data, "SELECT COUNT(*) FROM bad_line") == 0
      and q1(data, "SELECT COUNT(*) FROM event WHERE boot IN (?, ?, ?, ?)", deep_uid, big_uid, deeper_uid, xs_uid) == 0
      and q1(data, "SELECT outcome FROM measurement WHERE uid = ?", cuid) == "done"
      and not any(x.encode() in readb(os.path.join(data, "spool", n)) for n in os.listdir(os.path.join(data, "spool"))
                  for x in (deep_uid, big_uid, deeper_uid, xs_uid)))
check("no answer ever carried Access-Control-Allow-Origin: *", "*" not in ACAO and ALLOWED in ACAO)
check("nothing refused was spooled: the foreign note and the refused measurement are nowhere",
      q1(data, "SELECT COUNT(*) FROM event WHERE boot IN (?, 'm-bad', 'big')", uid) == 0
      and not any(uid.encode() in readb(os.path.join(data, "spool", n))
                  for n in os.listdir(os.path.join(data, "spool"))))

# SIGTERM: a clean end
jname = health(port)["spool"]["file"]
rc = S1.stop()
jb = boot_of(jname)
tail = readb(os.path.join(data, "spool", jname)).rstrip(b"\n").rsplit(b"\n", 1)[-1]
check("SIGTERM ends the service with exit 0, its spool closed with spool.close and that close in the database",
      rc == 0 and b'"spool.close"' in tail
      and q(data, "SELECT closed, finished FROM boot WHERE src = 'journal' AND boot = ?", jb) == [(1, 1)], (rc, tail))
check("... with no traceback or ignored exception on stderr",
      "Traceback" not in S1.stderr() and "Exception ignored" not in S1.stderr(), S1.stderr()[-2000:])
free_lock = js.DataLock(data)
check("... and journal.lock is free again", free_lock.acquire() is True)
free_lock.release()
if sys.platform.startswith("linux"):
    # The connections the first service closed are in TIME_WAIT: a restart on the same port
    # (the launcher restarting SMT Studio on 8083) listens at once, not a minute later.
    S1b = Svc(data, code, args=("--port", str(port)))
    t0 = time.monotonic()
    again = S1b.listening(timeout=20)
    took = time.monotonic() - t0
    check("a restart on the same port right after a clean end listens at once", again == port and took < 10
          and health(port), (again, took, S1b.stderr()[-500:]))
    check("... and ends cleanly", S1b.stop() == 0)

# ==========================================================================================
# 2. Other instances: disk thresholds, the previous session, corruption at start, --once, a
#    port already taken
# ==========================================================================================
# 14. disk_low and disk_critical through the environment
d2, c2 = roots("disk")
S2 = Svc(d2, c2, env={jsvc.ENV_DISK_LOW: "100000000", jsvc.ENV_DISK_CRITICAL: "0", "TZ": "UTC0"})
p2 = S2.listening()
h2 = until(lambda: (lambda x: x if x and x["db"]["state"] == "ok" else None)(health(p2)), 10) if p2 else None
dl = [w for w in (h2 or {}).get("warnings", []) if w["code"] == "disk_low"]
want_fa = js.warning("disk_low", d=js._drive(d2))["fa"].replace(jsvc.DISK_FA_DEFAULT,
                                                                 "کمتر از " + jsvc._size_fa(100000000 * jsvc.MIB))
check("14. disk_low appears when its threshold is set through %s, with its Persian text naming that threshold"
      % jsvc.ENV_DISK_LOW, dl and dl[0]["fa"] == want_fa and jsvc.DISK_FA_DEFAULT not in want_fa
      and "disk_critical" not in codes(h2), (codes(h2), dl, want_fa))
if os.name != "nt":
    check("... and tz_mismatch under a UTC clock", "tz_mismatch" in codes(h2))
S2.stop()
d3, c3 = roots("critical")
S3 = Svc(d3, c3, env={jsvc.ENV_DISK_CRITICAL: "100000000"})
p3 = S3.listening()
h3 = until(lambda: (lambda x: x if x and x["db"]["state"] == "ok" else None)(health(p3)), 10) if p3 else None
st, _, _, j = backup_now(p3) if p3 else (None, None, None, None)
bdir3 = os.path.join(d3, "backup")
written = [n for n in os.listdir(bdir3) if n.endswith(".db")] if os.path.isdir(bdir3) else []
check("... disk_critical below its threshold: no scheduled backup, and backup-now is 503 backup_failed (disk_space)",
      "disk_critical" in codes(h3) and "disk_low" not in codes(h3) and st == 503 and j["reason"] == "backup_failed"
      and [f["stage"] for f in j["failures"]] == ["disk_space"] and not written, (codes(h3), st, j, written))
S3.stop()

# 15. An armed session, then a new one
d4, c4 = roots("armed")
A, B = uuid.uuid4().hex, uuid.uuid4().hex
spool_file(d4, "ps", A, NOW - 900_000, line("ps", A, 1, "server.start", NOW - 900_000, st={"armed": False}),
           line("ps", A, 2, "arm", NOW - 890_000, st={"armed": True}), mtime_ago_s=600)
bpath = spool_file(d4, "ps", B, NOW - 30_000, line("ps", B, 1, "server.start", NOW - 30_000, st={"armed": False}))
S4 = Svc(d4, c4)
p4 = S4.listening()
psa = until(lambda: [w for w in (health(p4) or {}).get("warnings", []) if w["code"] == "previous_session_armed"], 10)
check("15. an armed session followed by a new one gives previous_session_armed, with its Persian text",
      psa and psa[0]["fa"] == js.WARNINGS["previous_session_armed"], codes(health(p4)))
time.sleep(0.6)
check("... and keeps it while the new session logs neither arm nor safe state",
      "previous_session_armed" in codes(health(p4)))
with open(bpath, "ab") as f:
    f.write(line("ps", B, 2, "arm", jc.now_ms(), st={"armed": True}))
gone = until(lambda: "previous_session_armed" not in codes(health(p4)), 4)
check("... until the new session logs an arm", gone)
S4.stop()

# Corruption at start: a file that is not a database
d5, c5 = roots("junk")
os.makedirs(d5)
junk = b"this is not a database, it is a damaged file " * 40
with open(os.path.join(d5, "smt.db"), "wb") as f:
    f.write(junk)
Y = uuid.uuid4().hex
spool_file(d5, "ps", Y, NOW - 5000, line("ps", Y, 1, "note", NOW - 5000, msg="kept"), line("ps", Y, 2, "spool.close", NOW - 4000))
S5 = Svc(d5, c5)
p5 = S5.listening()
# db_rebuilt is shown from the moment recover() returns; the state turns ok a moment later, when
# the rebuilt file is opened again, so the wait is for both
h5 = until(lambda: (lambda x: x if x and "db_rebuilt" in codes(x) and x["db"]["state"] == "ok" else None)(health(p5)),
           10) if p5 else None
kept = [n for n in os.listdir(d5) if n.startswith("smt.db.corrupt-")]
check("a damaged smt.db at start is kept aside and rebuilt from the spools, with db_rebuilt in health",
      h5 and h5["db"]["state"] == "ok" and kept and readb(os.path.join(d5, kept[0])) == junk
      and until(lambda: q1(d5, "SELECT COUNT(*) FROM event WHERE kind = 'db.recovered'") == 1, 3)
      and q1(d5, "SELECT COUNT(*) FROM event WHERE src = 'ps' AND kind = 'note'") == 1, (codes(h5), kept))
S5.stop()

# --once
d6, c6 = roots("once", job=True)
Z = uuid.uuid4().hex
spool_file(d6, "ps", Z, NOW - 5000, line("ps", Z, 1, "note", NOW - 5000, msg="a"), line("ps", Z, 2, "spool.close", NOW - 4000))
r = subprocess.run([sys.executable] + ["-W" + w for w in sys.warnoptions] + ["-I", SERVICE, "--data-root", d6,
                                                                             "--code-root", c6, "--once"],
                   capture_output=True, timeout=120)
out = json.loads(r.stdout.decode("utf-8").strip().splitlines()[-1]) if r.stdout.strip() else {}
check("--once ingests everything there is, records the watched files, closes its spool and exits 0",
      r.returncode == 0 and out.get("ok") is True and q1(d6, "SELECT COUNT(*) FROM event WHERE kind = 'note'") == 1
      and q1(d6, "SELECT COUNT(*) FROM config_snapshot") == 3
      and q1(d6, "SELECT COUNT(*) FROM boot WHERE src = 'journal' AND closed = 1 AND finished = 1") == 1,
      (r.returncode, out, r.stderr[-500:]))
r = subprocess.run([sys.executable, "-I", SERVICE, "--data-root", d6, "--code-root", c6, "--once"],
                   capture_output=True, timeout=120)
check("... run again: the unchanged files give no new version, and the second run is its own closed session",
      r.returncode == 0 and q1(d6, "SELECT COUNT(*) FROM config_snapshot") == 3
      and q1(d6, "SELECT COUNT(*) FROM event WHERE kind = 'config.file_changed'") == 3
      and q1(d6, "SELECT COUNT(*) FROM boot WHERE src = 'journal' AND closed = 1 AND finished = 1") == 2, r.stderr[-500:])

# A port already taken: logged, and ingesting goes on
d7, c7 = roots("busy")
taken = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    taken.bind(("127.0.0.1", 0))
    taken.listen(1)
    busy_port = taken.getsockname()[1]
    S7 = Svc(d7, c7, args=("--port", str(busy_port)))
    logged = until(lambda: "cannot listen" in S7.stderr(), 10)
    W = uuid.uuid4().hex
    spool_file(d7, "ps", W, NOW - 1000, line("ps", W, 1, "note", NOW - 1000, msg="still ingested"))
    went_on = until(lambda: q1(d7, "SELECT COUNT(*) FROM event WHERE src = 'ps' AND kind = 'note'") == 1, 5)
    check("a port that cannot be bound is logged and ingesting goes on", logged and went_on and S7.p.poll() is None,
          S7.stderr()[-500:])
    taken.close()
    t0 = time.monotonic()
    freed = S7.listening(10)
    took = time.monotonic() - t0
    check("... and it listens within seconds of the port coming free (tried again every second)",
          freed == busy_port and took < 4 and health(busy_port) is not None, (freed, took, S7.stderr()[-500:]))
    t0 = time.monotonic()
    rc = S7.stop()
    check("... and SIGTERM still ends it at once", rc == 0 and time.monotonic() - t0 < 15, rc)
finally:
    taken.close()

# ==========================================================================================
# 3. The docs and the headers
# ==========================================================================================
doc = readt(os.path.join(ROOT, "docs", "JOURNAL.md"))
missing = [c for c in HEALTH_CODES + tuple(jsvc.SERVICE_WARNINGS) if "`%s`" % c not in doc]
missing += [c for c in HEALTH_CODES if (js.WARNINGS.get(c) or jsvc.SERVICE_WARNINGS[c]) not in doc]
missing += [c for c in tuple(jsvc.SERVICE_WARNINGS) if jsvc.SERVICE_WARNINGS[c] not in doc]
check("docs/JOURNAL.md names every health code with its Persian text", not missing, missing)
missing = [r for r, fa in jsvc.REFUSAL_FA.items() if "`%s`" % r not in doc or fa not in doc]
missing += [p for p in list(jsvc.GET_ROUTES) + list(jsvc.POST_ROUTES) if "`%s" % p not in doc]
check("docs/JOURNAL.md names every endpoint and every refusal with its Persian text", not missing, missing)
check("docs/JOURNAL.md says how to run the service and lists this test",
      "python journal_service.py" in doc and "scripts/test_journal_service.py" in doc)
RESIDUALS = ["single-channel E-stop that needs a person", "EDM", "guard interlock", "travel limit", "racking",
             "Z lifts or rotations"]
for rel in ("journal_service.py", "scripts/test_journal_service.py"):
    head = readt(os.path.join(ROOT, rel))[:4000]
    gone = [x for x in RESIDUALS if x not in head]
    check("%s states it is a record, not a safety function, with every residual" % rel,
          "RECORD, not a safety function" in head and not gone, gone)
src = readt(SERVICE)
check("journal_service imports no vision code (vision_core, cv2, numpy) and no subprocess",
      not re.search(r"^\s*(import|from)\s+(vision_core|cv2|numpy|subprocess)\b", src, re.M))
check("journal_service binds 127.0.0.1 only, and never sends '*' as an allowed origin",
      'HOST = "127.0.0.1"' in src and '"*"' not in src and "allow_reuse_address = False" in src)
check("there is still no E-stop event kind", not [k for k, *_ in js.EVENT_KINDS if "estop" in k.replace("-", "").replace("_", "")])

for p in PROCS:
    check("every service this test started has stopped (pid %d)" % p.pid, p.poll() is not None)
print()
print("%d FAILED" % len(fails) if fails else "all passed")
sys.exit(1 if fails else 0)
