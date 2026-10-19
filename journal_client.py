"""
The SMT journal's spool writer: one append-only file of JSON lines per producer process.

Standard library only. journal_service.py (a later step) will write its own events and the
page's through it, and camera_service.py after that. The PowerShell server and the launcher write
the same format with their own code (journal plan section 4); journal_store.py reads all of them
into smt.db. Nothing writes a spool yet.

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

The format (spool v1)
---------------------
One JSON object per line, UTF-8 without a BOM, LF. A line is durable once it is flushed and
fsynced; that is what "recorded" means here, not "in the database".

    {"v":1,"src":"journal","boot":"<32 hex>","seq":12,"t":"2026-10-19T00:07:31.123Z",
     "t_ms":1760832451123,"mono_ms":81234,"off":210,"kind":"config.file_changed",
     "msg":"","subj":"","data":{...}}

  src      who wrote it: ps | launcher | journal | page | cam.
  boot     minted once per process; with seq it is the line's identity in the database.
  seq      contiguous from 1 per (src, boot), assigned HERE at write time, so a gap in the
           database is a line that never reached the disk. A line that failed to write still
           used its number: the gap then shows the loss instead of hiding it.
  t_ms     UTC epoch milliseconds, the clock of record. t is the same instant for a human.
  mono_ms  this process's monotonic clock, so a wall-clock jump can be told from elapsed time.
  off      the local UTC offset in minutes when the line was written.

A file is opened per process start (<src>-<yyyymmddThhmmssZ>-<boot>.jsonl), so a crashed
writer's torn last line is never appended to. If a write fails, the file is closed and reopened
on the next emit, and a newline is written first when the last byte is not one, so a torn
fragment stays on its own line (journal_store quarantines it) instead of fusing with the next
event and losing both.

Lines relayed for another producer (relay()) carry that producer's identity with seq 0: the
page mints a uuid per event, so a retried POST is the same row in the database, never a second.

WARNING What is NOT claimed here:
  * fsync is only as good as the disk under it. A disk that ignores FlushFileBuffers (Windows
    write-cache policy, consumer SSDs) can lose a flushed line at a power cut; a UPS is the
    real mitigation.
  * emit() raises when the disk refuses the write. Whoever calls it decides what that means;
    the journal's own rule is to WARN and never refuse a command (docs/JOURNAL.md).
"""

import json
import os
import re
import threading
import time
import uuid
from datetime import datetime, timezone

SPOOL_VERSION = 1

# The longest line journal_store ingests. A longer one would be quarantined, so it is refused
# here before it is written, and the caller hears about it.
MAX_LINE_BYTES = 1024 * 1024

# Producer names are part of every file name and every row's identity.
_SRC_RE = re.compile(r"^[a-z]{1,16}$")


def data_root(code_root=None):
    """Where the journal's data lives: SMT_DATA_ROOT, else <code folder>/data.

    A default the owner may change (docs/JOURNAL.md, Decisions and defaults). The launcher reads
    the same variable and passes the result explicitly to every process."""
    env = os.environ.get("SMT_DATA_ROOT", "").strip()
    if env:
        return env
    if code_root is None:
        code_root = os.path.dirname(os.path.abspath(__file__))
    return os.path.join(code_root, "data")


def now_ms():
    return time.time_ns() // 1_000_000


def utc_iso(t_ms):
    """2026-10-19T00:07:31.123Z for epoch milliseconds. Never depends on the locale."""
    t_ms = int(t_ms)
    d = datetime.fromtimestamp(t_ms // 1000, tz=timezone.utc)
    return d.strftime("%Y-%m-%dT%H:%M:%S") + ".%03dZ" % (t_ms % 1000)


def local_offset_min(t_s=None):
    """This PC's UTC offset in minutes at t_s (210 in Tehran)."""
    lt = time.localtime(time.time() if t_s is None else t_s)
    return int(lt.tm_gmtoff // 60) if lt.tm_gmtoff is not None else 0


class SpoolWriter:
    """Append-only writer for one producer process. Thread-safe; every emit is fsynced.

    w = SpoolWriter("<data root>/spool", "journal")
    w.emit("journal.start", data={...})
    w.relay("page", uid, "note", msg="...")      # another producer's line, identity (page, uid, 0)
    w.close()                                     # writes spool.close: a clean end
    """

    def __init__(self, directory, src):
        if not isinstance(src, str) or not _SRC_RE.match(src):
            raise ValueError("src must be 1..16 lower-case letters, got %r" % (src,))
        self.dir = directory
        self.src = src
        self.boot = uuid.uuid4().hex
        stamp = datetime.now(tz=timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        self.name = "%s-%s-%s.jsonl" % (src, stamp, self.boot)
        self.path = os.path.join(directory, self.name)
        self.seq = 0               # the last number handed out
        self.written = 0           # lines that reached the disk
        self.error = ""            # the last write error, "" once a write succeeds again
        self._f = None
        self._lock = threading.Lock()
        self._closed = False
        os.makedirs(directory, exist_ok=True)

    # ---------------------------------------------------------------------------------------
    def _open(self):
        f = open(self.path, "ab")
        try:
            # The newline guard: a fragment left by a failed write ends here, on its own line.
            size = f.seek(0, os.SEEK_END)
            if size > 0:
                with open(self.path, "rb") as r:
                    r.seek(size - 1)
                    last = r.read(1)
                if last != b"\n":
                    f.write(b"\n")
                    f.flush()
                    os.fsync(f.fileno())
        except BaseException:
            f.close()
            raise
        return f

    def _write_line(self, line):
        """Write one complete line and fsync it. Caller holds the lock."""
        try:
            if self._f is None:
                self._f = self._open()
            self._f.write(line)
            self._f.flush()
            os.fsync(self._f.fileno())
        except BaseException as e:
            # Reopen next time: the guard then puts whatever reached the disk on its own line.
            try:
                if self._f is not None:
                    self._f.close()
            except Exception:
                pass
            self._f = None
            self.error = "%s: %s" % (type(e).__name__, e)
            raise
        self.written += 1
        self.error = ""

    @staticmethod
    def _encode(env):
        # allow_nan=False: NaN and Infinity are not JSON, and the store would quarantine them.
        line = (json.dumps(env, ensure_ascii=False, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")
        if len(line) > MAX_LINE_BYTES:
            raise ValueError("spool line of %d bytes is over the %d byte limit" % (len(line), MAX_LINE_BYTES))
        return line

    # ---------------------------------------------------------------------------------------
    def emit(self, kind, msg="", data=None, subj=""):
        """Write one event of this process and return its seq. Raises when it was not written."""
        if data is not None and not isinstance(data, dict):
            raise TypeError("data must be a dict")
        with self._lock:
            if self._closed:
                raise ValueError("spool writer is closed")
            t = now_ms()
            env = {"v": SPOOL_VERSION, "src": self.src, "boot": self.boot, "seq": self.seq + 1,
                   "t": utc_iso(t), "t_ms": t, "mono_ms": int(time.monotonic() * 1000),
                   "off": local_offset_min(t / 1000.0), "kind": str(kind), "msg": str(msg or ""),
                   "subj": str(subj or ""), "data": data if data is not None else {}}
            line = self._encode(env)          # a line that cannot be encoded uses no number
            self.seq += 1                     # from here on the number is spent, written or not
            self._write_line(line)
            return env["seq"]

    def relay(self, src, boot, kind, msg="", data=None, subj="", t_ms=None):
        """Write a line on behalf of another producer, identity (src, boot, 0).

        For the page: boot is the uuid the page minted for this one event, so the same event
        posted twice is one row. t_ms is the producer's own time when it sent one."""
        if not isinstance(src, str) or not _SRC_RE.match(src) or src == self.src:
            raise ValueError("relay src must be another producer's name, got %r" % (src,))
        if not isinstance(boot, str) or not boot or len(boot) > 128:
            raise ValueError("relay boot must be a non-empty id of at most 128 characters")
        if data is not None and not isinstance(data, dict):
            raise TypeError("data must be a dict")
        with self._lock:
            if self._closed:
                raise ValueError("spool writer is closed")
            now = now_ms()
            t = int(t_ms) if isinstance(t_ms, int) and not isinstance(t_ms, bool) and t_ms > 0 else now
            env = {"v": SPOOL_VERSION, "src": src, "boot": boot, "seq": 0, "t": utc_iso(t), "t_ms": t,
                   "off": local_offset_min(t / 1000.0), "kind": str(kind), "msg": str(msg or ""),
                   "subj": str(subj or ""), "data": data if data is not None else {},
                   "via": {"src": self.src, "boot": self.boot, "t_ms": now}}
            self._write_line(self._encode(env))
            return 0

    def close(self):
        """A clean end: spool.close, then the file is closed. A crash never writes it."""
        try:
            self.emit("spool.close")
        finally:
            with self._lock:
                self._closed = True
                if self._f is not None:
                    try:
                        self._f.close()
                    finally:
                        self._f = None
