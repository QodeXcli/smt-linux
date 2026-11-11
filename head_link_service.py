#!/usr/bin/env python3
"""head_link_service.py: the head PLC sidecar, the step S7 skeleton (docs/HEAD-BACKEND.md sections 2.1 to 2.3, 2.6, 7.1 and 7.3).

WHAT IT IS. A process the server starts under plc-sim and plc-bench only, as
    python3 -I "<root>/head_link_service.py" --parent-pid <pid> --host <ip> --port <p> --mode <mode>
Step S8b gives it its two PLC connections: #1 `main` (the STATUS poll, ST and LINK, the contract check, CFG) and #2 `hb` (the beat,
and the parent-death STOP_REQ). #3 `stop` belongs to the server and is not here.
What this step gives it: the HL1 line protocol with the server (one loopback TCP connection), the HELLO token from stdin,
the lease and its Reset window cap, the beat conditions (computed, never acted on: nothing beats in this step), the parent
watch and the stdin EOF, the orphan exit, BYE, a non-blocking writer whose ST slot coalesces, and the stop generation that
the UDP nudge, the HL1 STOPPED line and an observed STOP_EPOCH advance each move.

STANDING RESIDUALS, RESTATED (docs/SAFETY-RESIDUALS.md, 2026-11-03, step S7). This file closes none of them and is not a
safety function.
- The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may itself
  have failed. An E-stop press is recorded nowhere, and STOP_CAUSE has no E-stop value.
- There is no external device monitoring (EDM) and no guard interlock.
- No controller or drive enforces a travel limit. Y1 and Y2 racking is undetected.
- The vendor boards acknowledge nothing. "Sent" means "left this PC".
- A stop must reach three controllers over three links. Only the E-stop is known to reach all three. Nothing here models
  a stop accepted by two of the three.
- The lease, the Reset window and the orphan exit are host-side rules the PLC does not see. A watchdog trip on the PLC is
  the designed stop when the beat stops, and that is unproven until G6 (residual 11 of docs/HEAD-BACKEND.md).
- The head PLC is an uncertified device with opaque firmware. Its Ethernet writes are unauthenticated.

PENDING DECISION 16. The parent-death STOP_REQ (section 7.3) and the nudge's place in the stop arrangement belong to
decision 16, which is not decided. Step S8b writes the parent-death STOP_REQ on #2 while the sidecar's cached armed flag is set, as the recommended
option of decision 16, and it is labelled "pending decision 16" where it is written (`HeadLink.parent_death_stop`).

Standard library only. It binds 127.0.0.1 only. Its PLC address is the one the server passes on its command line, which the server takes
from the backend configuration: under plc-sim that is a loopback address, and the sidecar refuses any other under plc-sim.
"""
from __future__ import annotations

import argparse
import collections
import hmac
import importlib.util
import ipaddress
import logging
import logging.handlers
import os
import queue as _queue
import re
import select
import socket
import sys
import threading
import time

ROOT = os.path.dirname(os.path.abspath(__file__))
PLC_LINK_PATH = os.path.join(ROOT, "head-plc", "host", "plc_link.py")
DEFAULT_LOG_DIR = os.path.join(ROOT, "logs")
LOG_NAME = "head_link_service.log"

MODES = ("plc-sim", "plc-bench", "plc-t13")
HELLO_DEADLINE_S = 5.0          # no HELLO within this many seconds of start: orphan (section 7.3)
ORPHAN_LEASE_S = 5.0            # no lease for this long while not armed: orphan (section 7.3)
LEASE_TIMEOUT_S = 1.5           # a LEASE is fresh for this long (section 7.1, decision 4)
RESET_WINDOW_CAP_S = 60.0       # the Reset window is honoured for this long (section 2.5)
BYE_FLUSH_S = 0.5               # BYE flushes the outbox for at most this long (section 7.3)
PARENT_POLL_S = 0.5             # the parent is polled this often
ORDERED_MAX = 256               # the ordered outbound queue's bound
MAX_LINE = 1024                 # the longest HL1 line accepted
SEND_TIMEOUT_S = 5.0            # the writer thread gives up a send after this long, and that is HL1 loss
POLL_S = 0.1                    # the link worker reads STATUS this often (section 2.1, step S8b)
LINK_BACKOFF_S = (0.5, 1.0, 2.0, 4.0)   # the reconnect backoff of section 2.6; the last value repeats
LOOP_STALE_S = 0.5              # beat condition loop_stale: the link worker's last pass is older than this (section 7.1)
MISSED_POLLS_DOWN = 3           # link_lost_after_missed_polls, when the regmap timing does not give it (section 2.3)
BEAT_FAIL_DOWN = 3              # consecutive failed HOST_HB writes that take the link down and reconnect it (step S8b)
STATUS_FRESH_S = 0.3            # a STATUS read is fresh for this long; the server's stale rule is 300 ms (headplc.ps1)
LINK_LOCK_WAIT_S = 0.05         # the link worker waits this long for the link lock; a command that holds it longer is "in flight" (review item 12)
PARENT_GRACE_S = 0.5            # after HL1 is lost, the parent's death is looked for this long before it is called a plain HL1 loss (item 2)
BYE_BUDGET_S = 0.8              # the whole BYE path (DISARM wait, writer flush, thread joins) ends within this; the server kills at 1.0 s (completion-pass item 22)
KEPT_RESTART_MAX = 8            # RESTART events kept for a server that has not connected yet (item 13)
LOG_ROLLOVER_RETRY_S = 60.0     # after a failed log rotation, the next one is tried this much later (item 25)
# plc.abort_hold_ms (step S9b, docs/HEAD-BACKEND.md section 3.4): the server passes it as --abort-hold-ms. Without the argument the
# sidecar holds the default. The range is the one the server's config reader accepts (headplc.ps1, Read-HeadLinkConfig).
ABORT_HOLD_DEFAULT_MS = 5000
ABORT_HOLD_MIN_MS = 1
ABORT_HOLD_MAX_MS = 60000

EXIT_BYE = 0
EXIT_PARENT_GONE = 10
EXIT_NO_HELLO = 11
EXIT_NO_LEASE = 12
EXIT_BAD_TOKEN = 13
EXIT_BAD_ARGS = 14
EXIT_NO_PLC_LINK = 15
EXIT_BIND = 16
EXIT_HL1_LOST = 17

_VERB = re.compile(r"^[A-Z][A-Z0-9_]{0,31}$")
_KEY = re.compile(r"^[a-z_][a-z0-9_]{0,31}$")     # digits after the first character: step S10's r8ok (section 5.1)
_VALUE = re.compile(r"^[A-Za-z0-9_.:+\-]{1,256}$")
_DIGITS = re.compile(r"^[0-9]{1,18}$")
_TOKEN = re.compile(r"^[0-9a-fA-F]{32}$")
_INT = re.compile(r"^-?[0-9]{1,12}$")
_SAFE = re.compile(r"[^A-Za-z0-9_.:+\-]")
# The CFG line's required words (section 2.3) and the ArmConfig field each one sets.
CFG_KEYS = (("wdog", "wdog_ms"), ("vpol", "valve_policy"), ("zlo", "z_limit_lo"), ("zspd", "z_max_speed"),
            ("zacc", "z_max_accel"), ("rspd", "r_max_speed"), ("racc", "r_max_accel"))

log = logging.getLogger("head_link_service")


def parse_hl1(line):
    """One HL1 line, `VERB k=v k=v ...`, as (verb, fields), or None when it is malformed.

    Strict on purpose (section 2.3): keys are lower-case, values carry no spaces, every field is `key=value` with a key and
    a value, no key repeats, and the line is at most MAX_LINE bytes. Only ASCII is accepted. A line that fails is dropped by
    the caller, and counted.
    """
    if not isinstance(line, str):
        return None
    text = line.rstrip("\r\n")
    if len(text) > MAX_LINE or not text.isascii():
        return None
    parts = text.split(" ")
    verb = parts[0]
    if not _VERB.match(verb):
        return None
    fields = {}
    for item in parts[1:]:
        if item == "" or item.count("=") != 1:
            return None
        key, value = item.split("=", 1)
        if not _KEY.match(key) or not _VALUE.match(value) or key in fields:
            return None
        fields[key] = value
    return verb, fields


def _digits(value):
    """The integer of a field that must be decimal digits, or None."""
    if value is None or not _DIGITS.match(value):
        return None
    return int(value)


def parent_alive(pid):
    """Whether the process `pid` is still running. POSIX: a signal-0 probe. Windows: a SYNCHRONIZE handle, which is
    signalled when the process has ended. Neither sends the process anything.
    """
    if pid <= 0:
        return False
    if os.name == "nt":
        return _parent_alive_windows(pid)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return True
    return True


def _parent_alive_windows(pid):
    # Checked by reading only where this was written: the tests run the POSIX branch. An ACCESS_DENIED open means the process
    # exists and is not ours to open, so it counts as alive. Any other failure to open means the process is gone.
    import ctypes
    from ctypes import wintypes

    synchronize = 0x00100000
    wait_timeout = 0x102
    error_access_denied = 5
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel32.WaitForSingleObject.restype = wintypes.DWORD
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    handle = kernel32.OpenProcess(synchronize, False, pid)
    if not handle:
        return ctypes.get_last_error() == error_access_denied
    try:
        return kernel32.WaitForSingleObject(handle, 0) == wait_timeout
    finally:
        kernel32.CloseHandle(handle)


class StopGeneration:
    """The sidecar's stop generation (section 6.3). Each bump adds one, under a lock, and then calls the listeners. Step S8b
    attaches HeadLink's mirror as a listener: it sets the link's stop generation first, and then the link's stop listeners
    (the queued writer among them) drop their queued jobs.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self._value = 0
        self._listeners = []
        self.bumps = collections.Counter()

    @property
    def value(self):
        with self._lock:
            return self._value

    def add_listener(self, fn):
        with self._lock:
            self._listeners.append(fn)

    def bump(self, source):
        with self._lock:
            self._value += 1
            self.bumps[source] += 1
            value = self._value
            listeners = list(self._listeners)
        log.info("stop generation %d (%s)", value, source)
        for fn in listeners:
            fn(value)
        return value


class Outbox:
    """The sidecar's outbound queue to the server. Nothing here blocks: `put_ordered` and `put_st` only take a lock.

    Replies (RES, GRANT, DENY, LINK and the rest) go in order, up to ORDERED_MAX. An ST line takes one slot, and a newer ST
    replaces an unsent one (section 2.3), so a server that stops reading cannot fill the queue with stale status.
    """

    def __init__(self, ordered_max=ORDERED_MAX):
        self._cv = threading.Condition()
        self._ordered = collections.deque()
        self._st = None
        self._ordered_max = ordered_max
        self._closed = False
        self.st_coalesced = 0
        self.ordered_refused = 0

    def put_ordered(self, line):
        """True when the line is queued. False when the queue is full, or closed: the caller then treats the link as lost."""
        with self._cv:
            if self._closed:
                return False
            if len(self._ordered) >= self._ordered_max:
                self.ordered_refused += 1
                return False
            self._ordered.append(line)
            self._cv.notify()
            return True

    def put_st(self, line):
        with self._cv:
            if self._closed:
                return False
            if self._st is not None:
                self.st_coalesced += 1
            self._st = line
            self._cv.notify()
            return True

    def pending(self):
        with self._cv:
            return len(self._ordered) + (0 if self._st is None else 1)

    def close(self):
        with self._cv:
            self._closed = True
            self._cv.notify_all()

    def closed(self):
        with self._cv:
            return self._closed

    def get(self, timeout):
        """The next line, ordered lines first, or None after `timeout` seconds with nothing to send.

        Ordered lines first is the order on the wire, and it is not the order in which the sidecar emitted them (narrow check of fix
        chain 3, hold_relaxat-N1; docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc"). `_on_status`
        calls `emit_st` before `_run_verb_jobs`, but the ST takes the single coalesced slot and a verb's RES goes to `put_ordered`, so the
        RES that answers an ACKRESTART can precede the same pass's ST on the wire (when the writer has not yet taken the ST slot, the
        ordered line goes first). A RES that is queued later (a request that settled on another thread) can follow an ST that was sent
        while the ordered queue was empty. Neither order is guaranteed: a reader must not rely on the ST of a new boot arriving before an
        older RES, or the other way round.
        """
        with self._cv:
            if not self._ordered and self._st is None and not self._closed:
                self._cv.wait(timeout)
            if self._ordered:
                return self._ordered.popleft()
            if self._st is not None:
                line = self._st
                self._st = None
                return line
            return None


class Writer(threading.Thread):
    """Owns the sending side of the connection. Only this thread sends. A send that fails or times out reports HL1 loss
    through `on_lost`, and the thread ends.
    """

    def __init__(self, sock, outbox, on_lost):
        super().__init__(name="hl1-writer", daemon=True)
        self._sock = sock
        self._outbox = outbox
        self._on_lost = on_lost

    def run(self):
        while True:
            line = self._outbox.get(0.2)
            if line is None:
                if self._outbox.closed() and self._outbox.pending() == 0:
                    return
                continue
            try:
                self._sock.sendall((line + "\n").encode("ascii"))
            except OSError as exc:
                self._on_lost("send failed: %s" % exc)
                return


class Sidecar:
    """The sidecar's state and its HL1 rules. Every method takes the lock, so the stdin thread, the writer and the main loop
    can all call it. The clock is injected, so the tests run on a fake one.
    """

    def __init__(self, mode, parent_pid, clock=time.monotonic, abort_hold_ms=ABORT_HOLD_DEFAULT_MS):
        if mode not in MODES:
            raise ValueError("mode %r is not one of %s" % (mode, ", ".join(MODES)))
        if not (ABORT_HOLD_MIN_MS <= int(abort_hold_ms) <= ABORT_HOLD_MAX_MS):
            raise ValueError("abort_hold_ms %r is outside %d..%d" % (abort_hold_ms, ABORT_HOLD_MIN_MS, ABORT_HOLD_MAX_MS))
        self.mode = mode
        self.parent_pid = parent_pid
        self._clock = clock
        self._lock = threading.RLock()
        self.started_at = clock()
        self.token = None
        self.hello_ok = False
        self.hello_at = None
        self.server_pid = None
        self.main_tid = None
        self.lease_at = None
        self.lease_n = None
        self.stopgen_lease = None
        self.armgen_lease = None
        self.armed = False          # set only by the link worker's passes (set_link), from the STATUS each has read, and false while the link is down.
        self.link_up = False        # set by the link worker once #1 and #2 are up (the contract check passed first).
        self.parent_dead = False
        self.bye = False
        self.link_lost = None
        self.server_epoch_seen = None
        self.last_epoch = None
        self.window_open_since = None
        self.window_spent = False
        self.generation = StopGeneration()
        self.outbox = None
        self._kept = []             # [(verb, line)]: LINK, RESTART and UNRESOLVED lines written while no client was attached (review item 13)
        self.counts = collections.Counter()
        self.malformed_logged = 0
        self.link = None            # the HeadLink, set when the sidecar is built under main(); None in the S7 tests
        self.epoch_moved_at = None  # when the last STOP_EPOCH advance was observed: the abort hold of section 3.4 (step S9)
        self.abort_hold_s = int(abort_hold_ms) / 1000.0     # the abort hold of section 3.4, from plc.abort_hold_ms (step S9b)
        self.loop_at = None         # when the link worker last completed a pass (beat condition loop_stale)
        self.last_status = None     # the newest STATUS the link worker read: epoch, stop_latched and the time
        self.stopack = None         # the newest STOPACK: fire, epoch, its receipt order and whether it was used
        self.stopack_count = 0
        self.arbiter = GantryArbiter()      # the gantry token G and the Z ledger (section 5.1, 5.3; step S10)
        self.generation.add_listener(self._on_generation)

    # --- the token and HELLO -----------------------------------------------------------------------------------------------

    def set_token(self, text):
        """The token from stdin. Returns False, and keeps no token, when it is not 128 bits of hex."""
        with self._lock:
            if not isinstance(text, str) or not _TOKEN.match(text):
                self.token = None
                return False
            self.token = text.lower()
            return True

    def _accept_hello(self, fields, now):
        if self.token is None:
            return False
        token = fields.get("token")
        pid = _digits(fields.get("pid"))
        tid = _digits(fields.get("main_tid"))
        if token is None or pid is None or tid is None or not _TOKEN.match(token):
            return False
        if not hmac.compare_digest(token.lower(), self.token):
            return False
        if pid != self.parent_pid:
            return False
        self.server_pid = pid
        self.main_tid = tid
        self.hello_ok = True
        self.hello_at = now
        self.lease_at = None
        return True

    # --- the line dispatch ---------------------------------------------------------------------------------------------

    def handle_line(self, line):
        """Handles one line from the server. Returns (status, replies): status is 'hello', 'bad_hello', 'ok', 'malformed'
        or 'unhandled', and replies are the lines to send back, in order.
        """
        with self._lock:
            now = self._clock()
            parsed = parse_hl1(line)
            if parsed is None:
                self._malformed(line)
                return "malformed", []
            verb, fields = parsed
            if not self.hello_ok:
                if verb == "HELLO" and self._accept_hello(fields, now):
                    log.info("HELLO accepted: server pid %s, main thread %s", self.server_pid, self.main_tid)
                    return "hello", []
                self.counts["bad_hello"] += 1
                log.warning("first line refused: not a valid HELLO")
                return "bad_hello", []
            if verb == "LEASE":
                self._on_lease(fields, now)
                return "ok", []
            if verb == "STOPPED":
                return self._on_stopped(fields)
            if verb == "BYE":
                self.bye = True
                log.info("BYE received")
                return "ok", []
            if verb == "CFG":
                return self._on_cfg(fields)
            if verb == "STOPACK":
                return self._on_stopack(fields)
            if verb == "REQ":
                return self._on_req(fields)
            if verb == "TOK":
                return self._on_tok(fields, now)
            if verb == "REL":
                return self._on_rel(fields)
            if verb == "SUSPECT":
                return self._on_suspect(fields)
            if verb == "RESOLVE":
                return self._on_resolve(fields)
            if verb == "ACKRESTART":
                return self._on_ackrestart(fields)
            if verb == "HELLO":
                self.counts["extra_hello"] += 1
                return "unhandled", []
            self.counts["unhandled"] += 1
            return "unhandled", []

    def _malformed(self, line):
        self.counts["malformed"] += 1
        if self.malformed_logged < 10:
            self.malformed_logged += 1
            shown = repr(line)[:80] if isinstance(line, str) else "<not text>"
            log.warning("malformed HL1 line dropped: %s", shown)

    def _on_lease(self, fields, now):
        tid = _digits(fields.get("tid"))
        n = _digits(fields.get("n"))
        stopgen = _digits(fields.get("stopgen"))
        armgen = _digits(fields.get("armgen"))
        resetwin = fields.get("resetwin")
        # Step S10 (section 5.1): fit= is the Z axes of the fitted nozzles on this PLC, and r8ok= the parked nozzles' declaration. An absent
        # fit reads as all eight axes and an absent r8ok as no declaration, so an old lease line refuses the grant for a parked axis.
        fit = 255 if "fit" not in fields else _digits(fields.get("fit"))
        r8ok = fields.get("r8ok", "0")
        if None in (tid, n, stopgen, armgen) or resetwin not in ("0", "1") or fit is None or fit > 255 or r8ok not in ("0", "1"):
            self.counts["bad_lease"] += 1
            return
        if tid != self.main_tid:
            # Section 7.1, condition 1: only the main thread renews the lease. A lease from another thread is not one.
            self.counts["bad_lease_tid"] += 1
            return
        self.lease_at = now
        self.lease_n = n
        self.stopgen_lease = stopgen
        self.armgen_lease = armgen
        self.arbiter.note_lease(now, fit, r8ok == "1")
        self.counts["lease"] += 1
        self._track_window(resetwin == "1", now)

    def _track_window(self, requested, now):
        """The Reset window cap (section 2.5). A run of resetwin=1 leases opens the window at its first lease; the window is
        honoured for RESET_WINDOW_CAP_S, and then it stays closed until a resetwin=0 lease has been seen.
        """
        if not requested:
            if self.window_open_since is not None:
                log.info("Reset window closed by the server")
            self.window_open_since = None
            self.window_spent = False
            return
        if self.window_spent or self.window_open_since is not None:
            return
        self.window_open_since = now
        log.info("Reset window opened")

    def reset_window_open(self, now=None):
        with self._lock:
            now = self._clock() if now is None else now
            if self.window_open_since is None:
                return False
            if now - self.window_open_since >= RESET_WINDOW_CAP_S:
                self.window_open_since = None
                self.window_spent = True
                self.counts["reset_window_capped"] += 1
                log.info("Reset window capped at %d s; resetwin=1 is ignored until a resetwin=0 lease", int(RESET_WINDOW_CAP_S))
                return False
            return True

    def _on_stopped(self, fields):
        gen = _digits(fields.get("gen"))
        epoch = _digits(fields.get("epoch_seen"))
        if gen is None or epoch is None:
            self._malformed("STOPPED")
            return "malformed", []
        self.server_epoch_seen = epoch
        self.counts["stopped_line"] += 1
        self.generation.bump("hl1")
        return "ok", []

    def _on_req(self, fields):
        """A REQ (section 2.3, step S9). The reply lines are written here, in order: SUBMITTED, then QUEUED or the first
        refusal. Whatever the worker settles afterwards is written by the link, after QUEUED."""
        ident = _digits(fields.get("id"))
        if ident is None:
            self._malformed("REQ")
            return "malformed", []
        self.counts["req"] += 1
        try:
            op, axes, args = parse_req(fields)
        except ReqError as exc:
            self.counts["req_refused"] += 1
            return "ok", ["SUBMITTED id=%d" % ident, "RES id=%d st=REFUSED why=%s" % (ident, exc.why)]
        link = self.link
        if link is None:
            self.counts["req_refused"] += 1
            return "ok", ["SUBMITTED id=%d" % ident, "RES id=%d st=REFUSED why=no_link" % ident]
        if _is_z_move(op, axes) and fields.get("want") != "Z":
            # Section 5.1, item 9: every Z move carries want=Z. A Z move without it would pass the gantry token unasked, so it is refused.
            self.counts["req_refused"] += 1
            return "ok", ["SUBMITTED id=%d" % ident, "RES id=%d st=REFUSED why=token" % ident]
        self.emit_ordered("SUBMITTED id=%d" % ident)
        link.submit_req(ident, op, axes, args)
        return "ok", []

    # ---- the gantry token and the Z ledger, as the HL1 lines carry them (section 2.3, 5.1; step S10) ----------------------------
    def _on_tok(self, fields, now):
        """TOK id=N want=G (section 5.1). Judged on receipt, under this lock, and answered at once: GRANT with the gepoch, or DENY with its
        reason and the axis that named it. Nothing is pending on this side, so a TOK is never waited on by the sidecar."""
        ident = _digits(fields.get("id"))
        if ident is None:
            self._malformed("TOK")
            return "malformed", []
        if fields.get("want") != "G":
            self.counts["tok_bad"] += 1
            return "ok", ["DENY id=%d why=bad_req" % ident]
        verb, gepoch, why, axis = self.arbiter.grant(now)
        if verb == "GRANT":
            return "ok", ["GRANT id=%d tok=G gepoch=%d" % (ident, gepoch)]
        line = "DENY id=%d why=%s" % (ident, why)
        if axis is not None:
            line += " ax=%d" % axis
        return "ok", [line]

    def _on_rel(self, fields):
        """REL tok=G gepoch=E idle=0|1 att_ms=N (section 2.3). Releases G only when the arbiter's own checks pass (note there)."""
        gepoch = _digits(fields.get("gepoch"))
        idle = fields.get("idle")
        if fields.get("tok") != "G" or gepoch is None or idle not in ("0", "1"):
            self._malformed("REL")
            return "malformed", []
        self.arbiter.release(gepoch, idle == "1")
        return "ok", []

    def _on_suspect(self, fields):
        """SUSPECT axes=a:b:... (section 4.5). The mask replaces the last one; axes=none clears it. A suspect axis is not z_homed."""
        raw = fields.get("axes")
        if raw == "none":
            mask = 0
        elif raw is None:
            self._malformed("SUSPECT")
            return "malformed", []
        else:
            mask = 0
            for part in raw.split(":"):
                if (not _DIGITS.match(part)) or int(part) > 7:
                    self._malformed("SUSPECT")
                    return "malformed", []
                mask |= 1 << int(part)
        ident = None
        if "id" in fields:
            ident = _digits(fields.get("id"))
            if ident is None:
                self._malformed("SUSPECT")
                return "malformed", []
        with self._lock:
            self.arbiter.note_suspect(mask)
            effective = self.arbiter.suspect_mask()
        if ident is None:
            return "ok", []
        # Step S11b: an id asks for an answer, and the answer carries the effective mask (the server's, OR-ed with the sidecar's own).
        return "ok", ["SUBMITTED id=%d" % ident, "RES id=%d st=DONE suspect=%d" % (ident, effective)]

    # ---- RESOLVE and ACKRESTART (section 2.3, step S11b): link-worker jobs, so the reader thread never waits for the PLC ---------------
    def _on_resolve(self, fields):
        """RESOLVE id=N [seq=S]. Queued on the link worker, which answers with exactly one terminal RES after SUBMITTED. A seq that is not
        0..65535, or a key outside id and seq, is bad_req."""
        ident = _digits(fields.get("id"))
        if ident is None:
            self._malformed("RESOLVE")
            return "malformed", []
        seq = None
        if "seq" in fields:
            seq = _digits(fields.get("seq"))
            if seq is None or seq > 0xFFFF:
                return self._refuse_verb(ident, "bad_req")
        if any(key not in ("id", "seq") for key in fields):
            return self._refuse_verb(ident, "bad_req")
        return self._queue_verb(ident, "RESOLVE", {"seq": seq})

    def _on_ackrestart(self, fields):
        """ACKRESTART id=N boot=B by=operator. by=operator is literal: the ARM button never sends this verb (section 2.3), and a line that does
        not say who confirmed is not one. The link worker compares B with the BOOT_COUNT of the status it has just read."""
        ident = _digits(fields.get("id"))
        if ident is None:
            self._malformed("ACKRESTART")
            return "malformed", []
        boot = _digits(fields.get("boot"))
        if (boot is None or boot > 0xFFFF or fields.get("by") != "operator"
                or any(key not in ("id", "boot", "by") for key in fields)):
            return self._refuse_verb(ident, "bad_req")
        return self._queue_verb(ident, "ACKRESTART", {"boot": boot})

    def _refuse_verb(self, ident, why):
        self.counts["verb_refused"] += 1
        return "ok", ["SUBMITTED id=%d" % ident, "RES id=%d st=REFUSED why=%s" % (ident, why)]

    def _queue_verb(self, ident, kind, args):
        self.counts["verb_" + kind.lower()] += 1
        link = self.link
        if link is None:
            return self._refuse_verb(ident, "no_link")
        self.emit_ordered("SUBMITTED id=%d" % ident)
        link.queue_verb(ident, kind, args)
        return "ok", []

    def token_held(self):
        """True while the gantry token G is held (SET_COUNT on a Z axis is refused then, step S11b)."""
        with self._lock:
            return bool(self.arbiter.held)

    def _on_generation(self, value):
        """A generation bump (the nudge, HL1 STOPPED, an observed STOP_EPOCH, or a stop's own send_stop) revokes G and empties the ledger
        (section 5.3, departure 5 of docs/SAFETY-RESIDUALS.md step S10). It runs as a listener of StopGeneration, after the bump's lock is
        released, and it takes this lock, which is an RLock."""
        with self._lock:
            self.arbiter.on_stop()

    def note_axes(self, now, cache, fault, done_seq):
        """The axis snapshot of a fresh axis read (section 5.1): the grant's z_homed test and the ledger's DONE read it. Called by the link
        worker only after a read has succeeded, so the snapshot is never older than its own time."""
        snap = {}
        for axis, s in cache.items():
            snap[int(axis)] = (bool(s.count_valid), int(s.count), bool(s.busy), bool(s.aborted), bool(s.done))
        with self._lock:
            self.arbiter.note_status(now, snap, fault, done_seq)

    def dispatch_z(self, zaxes):
        """The dispatch check of a Z move, called by HeadLink's refusal hook under the link's lock (section 5.3). '' when it may go."""
        with self._lock:
            return self.arbiter.dispatch_refusal(zaxes)

    def _on_stopack(self, fields):
        """STOPACK fire=<n> epoch=<n> (section 2.3, step S8b): the server's acknowledgement of one fire. The newest one is kept, and
        HeadLink.send_stop() reads it. Nothing is answered."""
        fire = _digits(fields.get("fire"))
        epoch = _digits(fields.get("epoch"))
        if fire is None or epoch is None:
            self._malformed("STOPACK")
            return "malformed", []
        self.stopack_count += 1
        self.stopack = {"fire": fire, "epoch": epoch, "order": self.stopack_count, "used": False}
        self.counts["stopack"] += 1
        return "ok", []

    def _on_cfg(self, fields):
        """CFG id=<n> <the seven words> (section 2.3, step S8b). A line without a required word is refused as bad_cfg here. A good one is
        queued on the link, which writes it, or refuses it, on its own thread. With no link the write cannot happen, so it is refused."""
        ident = _digits(fields.get("id"))
        if ident is None:
            self._malformed("CFG")
            return "malformed", []
        cfg = parse_cfg(fields)
        if cfg is None:
            self.counts["cfg_bad"] += 1
            return "ok", ["RES id=%d st=REFUSED why=bad_cfg" % ident]
        self.counts["cfg"] += 1
        if self.link is None:
            return "ok", ["RES id=%d st=REFUSED why=write_failed" % ident]
        self.link.queue_cfg(ident, cfg)
        return "ok", []

    # --- the link's state, as the link worker reports it -------------------------------------------------------------
    def set_link(self, up, armed=None):
        """The link worker's view: up when #1 and #2 are connected and the contract check has passed. Down means not armed as well."""
        with self._lock:
            self.link_up = bool(up)
            self.arbiter.set_link(up)
            if not up:
                self.armed = False
            elif armed is not None:
                self.armed = bool(armed)

    def note_loop(self, now):
        with self._lock:
            self.loop_at = now

    def note_status(self, epoch, stop_latched, now):
        with self._lock:
            self.last_status = {"epoch": int(epoch), "stop_latched": bool(stop_latched), "at": now}

    def emit_ordered(self, line):
        """A reply or an event for the server, in order. With no server connected it is counted and, for a LINK, RESTART or UNRESOLVED line,
        kept for the connection that comes (review item 13: the link worker starts before the server connects, and ST does not carry these
        lines). Any other line is dropped: it answers a request, and there was no request. A full queue is HL1 loss, as it is for a reply.
        The put is made under the lock, so that attach_outbox's replay and a line written at the same moment keep their order."""
        with self._lock:
            ob = self.outbox
            if ob is None or ob.closed():
                self.counts["emit_no_client"] += 1
                self._keep(line)
                return False
            if not ob.put_ordered(line):
                self.note_link_lost("the reply queue is full")
                return False
            return True

    def _keep(self, line):
        """Keeps a state line for the next client. The newest LINK and the newest UNRESOLVED replace their older ones (they are state);
        RESTART lines are events and are kept in order, the oldest dropped past KEPT_RESTART_MAX."""
        verb = line.split(" ", 1)[0]
        if verb not in ("LINK", "RESTART", "UNRESOLVED"):
            return
        if verb != "RESTART":
            self._kept = [item for item in self._kept if item[0] != verb]
        self._kept.append((verb, line))
        restarts = [i for i, item in enumerate(self._kept) if item[0] == "RESTART"]
        for i in reversed(restarts[:max(0, len(restarts) - KEPT_RESTART_MAX)]):
            del self._kept[i]

    def attach_outbox(self, outbox):
        """The connection's outbound queue goes live when its HELLO has been accepted, and nothing is written to a connection before. The
        lines kept since the link worker started are written first, in the order they were written. Returns how many."""
        with self._lock:
            self.outbox = outbox
            kept, self._kept = self._kept, []
            for _verb, line in kept:
                if not outbox.put_ordered(line):
                    self.note_link_lost("the reply queue is full")
                    break
            self.counts["replayed"] += len(kept)
            return len(kept)

    def emit_st(self, line):
        with self._lock:
            ob = self.outbox
        if ob is None or ob.closed():
            return False
        return ob.put_st(line)

    # --- the nudge, the STOP_EPOCH and the beat conditions ----------------------------------------------------------

    def on_nudge(self, data):
        """One datagram on the nudge port. `STOPPED src=<door|main> fire=<n>` moves the generation. Anything else is dropped."""
        try:
            text = data.decode("ascii")
        except (UnicodeDecodeError, AttributeError):
            self.counts["nudge_bad"] += 1
            return False
        parsed = parse_hl1(text)
        if parsed is None or parsed[0] != "STOPPED":
            self.counts["nudge_bad"] += 1
            return False
        fields = parsed[1]
        src = fields.get("src")
        if src not in ("door", "main") or _digits(fields.get("fire")) is None:
            self.counts["nudge_bad"] += 1
            return False
        self.counts["nudge"] += 1
        self.generation.bump("nudge")
        return True

    def observe_stop_epoch(self, epoch):
        """Called by step S8 with each STOP_EPOCH it reads. A change after the first reading moves the generation, and the
        first reading only sets the baseline. Returns True when it moved the generation.
        """
        with self._lock:
            previous = self.last_epoch
            self.last_epoch = epoch
        if previous is None or previous == epoch:
            return False
        self.counts["epoch_advance"] += 1
        self.epoch_moved_at = self._clock()
        self.generation.bump("epoch")
        return True

    def lease_fresh(self, now=None):
        with self._lock:
            return self.lease_is_fresh(now)

    def lease_is_fresh(self, now=None):
        """The lease test without the lock: one attribute read, so the link worker may call it under its own lock (step S9)."""
        now = self._clock() if now is None else now
        return self.lease_at is not None and (now - self.lease_at) < LEASE_TIMEOUT_S

    def abort_hold_active(self, now=None):
        """True inside the abort hold (abort_hold_s, from plc.abort_hold_ms) of the last observed STOP_EPOCH advance (section 3.4)."""
        moved = self.epoch_moved_at
        if moved is None:
            return False
        now = self._clock() if now is None else now
        return (now - moved) < self.abort_hold_s

    def beat_conditions(self, now=None):
        """The conditions of section 7.1 that hold the heartbeat. Returns the names of those that fail; an empty list means
        the beat would be permitted. The beat worker of HeadLink writes HOST_HB only when the list is empty (step S8b).
        """
        with self._lock:
            now = self._clock() if now is None else now
            failing = []
            if self.mode == "plc-t13":
                failing.append("plc_t13_no_beat")
            if not self.lease_fresh(now):
                failing.append("lease_stale")
            if self.parent_dead:
                failing.append("parent_gone")
            if self.link_lost is not None:
                # Regression review rank 2: HL1 to the server is lost. The process exits within PARENT_GRACE_S, but the beat does not wait for
                # that: a server that cannot be reached cannot renew a lease, and the sidecar does not feed the PLC's watchdog meanwhile.
                failing.append("hl1_lost")
            if not self.link_up:
                failing.append("no_link")
            if (self.loop_at is None) or ((now - self.loop_at) >= LOOP_STALE_S):
                failing.append("loop_stale")
            window = self.reset_window_open(now)
            if not (self.armed or window):
                failing.append("disarmed")
            if not window and self.stopgen_lease != self.armgen_lease:
                failing.append("stop_since_arm")
            return failing

    def orphan_reason(self, now=None):
        """The orphan rules of section 7.3: no HELLO within HELLO_DEADLINE_S of start, or no lease for ORPHAN_LEASE_S while
        not armed. Returns the exit code to use, or None.
        """
        with self._lock:
            now = self._clock() if now is None else now
            if not self.hello_ok:
                return EXIT_NO_HELLO if now - self.started_at >= HELLO_DEADLINE_S else None
            if not self.armed:
                since = self.lease_at if self.lease_at is not None else self.hello_at
                if now - since >= ORPHAN_LEASE_S:
                    return EXIT_NO_LEASE
            return None

    # --- the events that end the process ----------------------------------------------------------------------------

    def note_parent_dead(self):
        with self._lock:
            if not self.parent_dead:
                self.parent_dead = True
                log.warning("parent process %d is gone (armed=%s)", self.parent_pid, self.armed)

    def note_link_lost(self, why):
        with self._lock:
            if self.link_lost is None:
                self.link_lost = why
                log.warning("HL1 lost: %s", why)

    def summary(self):
        with self._lock:
            parts = ["%s=%d" % (k, v) for k, v in sorted(self.counts.items())]
            bumps = ["%s=%d" % (k, v) for k, v in sorted(self.generation.bumps.items())]
            return "counts %s stop_gen=%d bumps %s" % (" ".join(parts) or "none", self.generation.value,
                                                     " ".join(bumps) or "none")


# ---- REQ: the server's queued writes (section 2.3, section 3.4, step S9) ---------------------------------------
Z_AXES = tuple(range(8))        # axis a = n-1: the Z lift of nozzle n
R_AXES = tuple(range(8, 16))    # axis 8+(n-1): the R rotation of nozzle n
R8_AXES = (4, 6, 12, 14)        # nozzles 5 and 7: their Z axes (R8) and, by decision 17 option A (decided, 2026-11-04), their R axes
R8_MASK = sum(1 << a for a in R8_AXES)
# Step S11b (docs/HEAD-BACKEND.md section 2.3): ARM, CLEAR_FAULT and SET_COUNT join the REQ operations, with strict keys.
REQ_OPS = ("MOVE_ABS", "MOVE_REL", "VALVE_SET", "ARM", "CLEAR_FAULT", "SET_COUNT")
# The keys each of the three session operations may carry. A key outside the set, or a missing one, is bad_req.
SESSION_REQ_KEYS = {
    "ARM": ("id", "op", "want"),
    "CLEAR_FAULT": ("id", "op", "want", "epoch"),
    "SET_COUNT": ("id", "op", "want", "ax", "val"),
}
S9_REFUSALS = ("r8", "busy", "abort_hold", "lease", "unresolved", "token", "link_down",   # link_down: a status read failed before the write
               "rehome_required", "already_armed", "host_silent", "not_reset")             # step S11b: the arm-sequence refusals
INT32_MIN, INT32_MAX = -(1 << 31), (1 << 31) - 1
UINT32_MAX = (1 << 32) - 1
_REFUSAL_PREFIXES = (
    ("STOP_REQUESTED", "stop"), ("REHOME_REQUIRED", "rehome_required"), ("UNRESOLVED_COMMAND", "unresolved"),
    ("LINK_DOWN", "link_down"), ("LINK_CLOSED", "link_closed"), ("PLC_STOPPED", "plc_stopped"),
    ("contract mismatch", "contract"), ("no status", "no_status"), ("the write queue", "queue_full"),
)


class ReqError(Exception):
    """A REQ refused before it is queued. `why` is the token the server reads."""

    def __init__(self, why):
        super().__init__(why)
        self.why = why


# ---- The gantry token G and the Z ledger (docs/HEAD-BACKEND.md sections 3.4, 5.1 to 5.3; step S10) -----------------------------
# WARNING: not a safety function. The token is a host rule. This arbiter and the server's ZMC backstop enforce it, and nothing on a
# controller does. The grant does not read the ZMC for idleness; the server releases G only after its own idle and settle reads, which
# are flags and a timer, and racking (Y1 against Y2) is undetected. A stop that the sidecar has not read leaves the H15 window open
# (section 6.3). Residual 8 (a stop that two of three controllers accept) is not modelled here. Decision 17 is decided (option A,
# 2026-11-04); decision 16 is not decided; decision 5 is implemented as its recommended option, labelled pending.
# docs/SAFETY-RESIDUALS.md, step S10, states the departures.
PARKED_Z_AXES = (4, 6)              # R8 under plc: nozzles 5 and 7 (decision 17, option A)
ZW_QUEUED = "queued"                # admitted at receipt, not yet dispatched
ZW_WRITTEN = "written"              # dispatch allowed; the PLC write is in progress
ZW_ACKED = "acked"                  # the PLC accepted it; not DONE yet
ZW_LOST = "lost"                    # UNCONFIRMED: it may have run; in flight until the next stop


def _seq_reached(done, seq):
    """The rule of plc_link.seq_reached: DONE_SEQ has reached seq, serial arithmetic mod 65536."""
    return ((done - seq) & 0xFFFF) < 0x8000


class ZAxes(dict):
    """The axes of a Z move, carried to dispatch. It is a dict of axis -> (target, speed, accel), and it names its ledger entry (`ident`)
    and the gantry-token generation current when it was admitted (`gepoch`). plc_link's refusal hook receives this object, so the check at
    dispatch reads these two attributes from it. A move without them is refused at dispatch (fail closed)."""
    ident = None
    gepoch = None


class ZItem:
    """One Z move in the ledger: the Z axes it moves, the token generation it was admitted under, and its state (ZW_*)."""
    __slots__ = ("ident", "axes", "gepoch", "state", "seq")

    def __init__(self, ident, axes, gepoch):
        self.ident = ident
        self.axes = tuple(sorted(axes))
        self.gepoch = gepoch
        self.state = ZW_QUEUED
        self.seq = None


class GantryArbiter:
    """The gantry token G (section 5.1) and the Z ledger (section 5.3). The sidecar's lock is held by every caller, so this class takes
    no lock of its own. The clock is given to each method, so the model checker drives it with a fake one.

    G is granted only when the link is up, the axis snapshot and the lease are fresh, no fault is set, no Z is queued or in flight, and
    every fitted, non-parked Z is at 0 by count (COUNT_VALID set, not BUSY, not suspect). A parked axis (R8) is excluded only while the
    server's declaration is current (r8ok). Each grant moves gepoch on. A Z move is admitted at receipt, and refused `token` while G is
    held. At dispatch it is refused `token` when G is held or its gepoch is no longer current. A stop revokes G and empties the ledger.
    The ledger's release points are stated in docs/SAFETY-RESIDUALS.md, step S10, departure 4.
    """

    def __init__(self):
        self.held = False
        self.gepoch = 0
        self.link_up = False
        self.snap = {}              # axis -> (count_valid, count, busy, aborted, done), from the last axis read
        self.snap_fault = False
        self.snap_done_seq = 0
        self.snap_at = None
        self.lease_at = None
        self.fit = 0xFF             # bit a: Z axis a is a fitted nozzle on this PLC (LEASE fit=); absent means all eight
        self.r8ok = False           # LEASE r8ok=; absent means no declaration, which refuses the grant for a parked axis
        self.suspect = 0            # bit a: the server has marked Z axis a suspect (SUSPECT)
        # bit a: this sidecar has marked Z axis a suspect because a command it did not issue (a SEQ a previous sidecar left, decision 22,
        # option A, pending) was consumed and may have moved it. SUSPECT replaces `suspect` and never touches this mask. Only an
        # accepted SET_COUNT that names the axis clears it. A host belief, not a measurement (residual 10).
        self.suspect_lost = 0
        self.items = {}             # ident -> ZItem
        self.counts = collections.Counter()

    def set_link(self, up):
        self.link_up = bool(up)

    def note_lease(self, now, fit, r8ok):
        self.lease_at = now
        self.fit = int(fit) & 0xFF
        self.r8ok = bool(r8ok)

    def note_suspect(self, mask):
        self.suspect = int(mask) & 0xFF
        self.counts["suspect"] += 1

    def note_suspect_lost(self, mask):
        """Adds the Z axes of a lost command to the sidecar's own suspect mask (decision 22, option A, pending)."""
        self.suspect_lost |= int(mask) & 0xFF
        self.counts["suspect_lost"] += 1

    def clear_suspect_lost(self, mask):
        """An accepted SET_COUNT names these axes: the operator's declared zero ends the sidecar's own suspicion of them."""
        self.suspect_lost &= ~int(mask) & 0xFF
        self.counts["suspect_lost_cleared"] += 1

    def suspect_mask(self):
        """The effective mask the grant reads and the ST line reports: the server's, and the sidecar's own."""
        return (self.suspect | self.suspect_lost) & 0xFF

    def note_status(self, now, snap, fault, done_seq):
        """The axis snapshot of a fresh status read. An ACKED Z item leaves the ledger here when every axis it moves reads DONE: the DONE
        bit set, ABORTED clear, and DONE_SEQ at or past its SEQ (section 2.4). Returns the idents that finished."""
        self.snap = dict(snap)
        self.snap_fault = bool(fault)
        self.snap_done_seq = int(done_seq)
        self.snap_at = now
        finished = []
        for ident, item in list(self.items.items()):
            if item.state != ZW_ACKED:
                continue
            if all(self._axis_done(a, item.seq) for a in item.axes):
                del self.items[ident]
                self.counts["z_done"] += 1
                finished.append(ident)
        return finished

    def _axis_done(self, axis, seq):
        s = self.snap.get(axis)
        if s is None or seq is None:
            return False
        return bool(s[4]) and (not bool(s[3])) and _seq_reached(self.snap_done_seq, seq)

    def _homed(self, axis):
        """section 5.1: COUNT_VALID, COUNT = 0, not BUSY, no FAULT (checked by the caller), and not suspect."""
        if (self.suspect_mask() >> axis) & 1:
            return False
        s = self.snap.get(axis)
        if s is None:
            return False
        count_valid, count, busy = bool(s[0]), int(s[1]), bool(s[2])
        return count_valid and count == 0 and not busy

    def _refusal(self, now):
        """The first reason the grant is refused, and the axis it names, or ('', None). The order is the order of section 5.1."""
        if not self.link_up:
            return ("no_link", None)
        if (self.snap_at is None) or ((now - self.snap_at) >= STATUS_FRESH_S):
            return ("stale_st", None)
        if (self.lease_at is None) or ((now - self.lease_at) >= LEASE_TIMEOUT_S):
            return ("lease", None)
        if self.snap_fault:
            return ("fault", None)
        if any(it.state == ZW_QUEUED for it in self.items.values()):
            return ("z_queued", None)
        if any(it.state in (ZW_WRITTEN, ZW_ACKED, ZW_LOST) for it in self.items.values()):
            return ("z_inflight", None)
        for axis in Z_AXES:
            if not (self.fit >> axis) & 1:
                continue
            if axis in PARKED_Z_AXES:
                if not self.r8ok:
                    return ("r8_undeclared", axis)
                continue
            if not self._homed(axis):
                return ("z_not_up", axis)
        return ("", None)

    def grant(self, now):
        """TOK want=G, judged on receipt. Returns (verb, gepoch, why, axis): GRANT with the current gepoch, or DENY with its reason.
        A TOK while G is held is answered with the same gepoch only when every refusal of a first grant would pass now (review item 5:
        the server forgets its grant when it resets, the sidecar does not, and the state under the held G may have changed since). When one
        fails the answer is DENY and G stays held: nothing is revoked here, so no Z move is admitted that was refused before."""
        why, axis = self._refusal(now)
        if self.held:
            if why:
                self.counts["tok_held_denied"] += 1
                return ("DENY", None, why, axis)
            self.counts["tok_held"] += 1
            return ("GRANT", self.gepoch, "", None)
        if why:
            self.counts["tok_denied"] += 1
            return ("DENY", None, why, axis)
        self.held = True
        self.gepoch += 1
        self.counts["tok_granted"] += 1
        return ("GRANT", self.gepoch, "", None)

    def release(self, gepoch, idle):
        """REL tok=G gepoch=E idle=1. Releases G only when it is held, the gepoch is the current one, and the server attests the gantry
        idle. Anything else keeps G: a token that stays held refuses Z moves, and a wrong release would let Z move under a gantry move."""
        if not self.held:
            self.counts["rel_not_held"] += 1
            return False
        if int(gepoch) != self.gepoch:
            self.counts["rel_stale"] += 1
            return False
        if not idle:
            self.counts["rel_not_idle"] += 1
            return False
        self.held = False
        self.counts["rel"] += 1
        return True

    def admit(self, ident, axes):
        """A Z move at receipt (section 5.3). Returns (why, zaxes): why is '' and zaxes is the ZAxes to submit, or why is 'token' and nothing
        is admitted. The move is refused while G is held."""
        if self.held:
            self.counts["z_refused_held"] += 1
            return ("token", None)
        zaxes = ZAxes(axes)
        zaxes.ident = ident
        zaxes.gepoch = self.gepoch
        self.items[ident] = ZItem(ident, [a for a in zaxes if a in Z_AXES], self.gepoch)
        self.counts["z_admitted"] += 1
        return ("", zaxes)

    def dispatch_refusal(self, zaxes):
        """At dispatch, before the first byte of a Z move: G must not be held, the move's gepoch must be current, and the move must still be
        in the ledger. Returns '' and marks the item WRITTEN when the move may go, else the refusal text."""
        ident = getattr(zaxes, "ident", None)
        if self.held:
            self.counts["z_dispatch_held"] += 1
            return "token: the gantry token is held, so this queued Z move does not go"
        if getattr(zaxes, "gepoch", None) != self.gepoch:
            self.counts["z_dispatch_gepoch"] += 1
            return "token: the gantry token changed after this Z move was admitted"
        item = self.items.get(ident)
        if item is None:
            self.counts["z_dispatch_no_entry"] += 1
            return "token: this Z move has no ledger entry"
        item.state = ZW_WRITTEN
        return ""

    def settle(self, ident, outcome, seq=None):
        """The PLC's answer to a Z move. ACCEPTED: ACKED, with its SEQ. REJECTED, DROPPED and REFUSED: never written, so the item leaves the
        ledger (plc_link returns REFUSED only before the first byte of a command). Anything else (UNCONFIRMED, RESTARTED, an exception):
        the move may have run, so it stays in flight until the next stop."""
        item = self.items.get(ident)
        if item is None:
            return
        if outcome == "ACCEPTED":
            item.state = ZW_ACKED
            item.seq = seq
            return
        if outcome in ("REJECTED", "DROPPED", "REFUSED"):
            del self.items[ident]
            self.counts["z_not_written"] += 1
            return
        item.state = ZW_LOST
        self.counts["z_lost"] += 1

    def on_stop(self):
        """A stop moved the generation: G is revoked on the sidecar, as the server's stop core revokes its own, gepoch moves on, and the
        ledger is emptied. The PLC aborts the moving axes and clears their COUNT_VALID. The axis snapshot read before the stop no longer
        describes the axes, so it is dropped: a grant is refused `stale_st` until a status read follows the stop (the model checker found
        a grant on the pre-stop snapshot, docs/SAFETY-RESIDUALS.md step S10, departure 11)."""
        self.held = False
        self.gepoch += 1
        self.items.clear()
        self.snap = {}
        self.snap_at = None
        self.counts["stop_revoke"] += 1


# The opcodes whose MB_AXIS_MASK names axes (INTERFACE.md 4.5). Another opcode ignores the mask, so a lost one marks nothing suspect on its account.
_SESSION_AXIS_OPS = ("MOVE_ABS", "MOVE_REL", "SET_COUNT")


def _is_z_move(op, axes):
    """True for a MOVE that carries a Z axis. A VALVE_SET never does."""
    if op not in ("MOVE_ABS", "MOVE_REL") or not axes:
        return False
    return any(a in Z_AXES for a in axes)


def _axis_bits(axes):
    return sum(1 << a for a in (axes or {}))


def _aborted_mask(cache):
    return sum(1 << a for a, s in cache.items() if s.aborted)


def _split_ints(text, lo, hi):
    """A ':'-separated list of integers, each in lo..hi. Anything else is ReqError('bad_req')."""
    if text is None:
        raise ReqError("bad_req")
    out = []
    for part in text.split(":"):
        if not _INT.match(part):
            raise ReqError("bad_req")
        value = int(part)
        if not lo <= value <= hi:
            raise ReqError("bad_req")
        out.append(value)
    return out


def parse_req(fields):
    """A REQ line's fields as (op, axes, args). For a move, axes is {axis: (target, speed, accel)} and args is zero; for
    VALVE_SET, axes is None and args is (mask, value, 0, 0). Raises ReqError with bad_op, bad_req or valve_mask."""
    op = fields.get("op")
    if op not in REQ_OPS:
        raise ReqError("bad_op")
    if fields.get("want", "none") not in ("Z", "none"):
        raise ReqError("bad_req")
    if op in SESSION_REQ_KEYS:
        return _parse_session_req(op, fields)
    if op == "VALVE_SET":
        mask = _split_ints(fields.get("mask"), 0, 0xFFFF)
        value = _split_ints(fields.get("value"), 0, 0xFFFF)
        if len(mask) != 1 or len(value) != 1:
            raise ReqError("bad_req")
        if value[0] & ~mask[0]:
            raise ReqError("valve_mask")
        return op, None, (mask[0], value[0], 0, 0)
    axes = _split_ints(fields.get("ax"), 0, 15)
    targets = _split_ints(fields.get("tgt"), INT32_MIN, INT32_MAX)
    speeds = _split_ints(fields.get("spd"), 0, UINT32_MAX)
    accels = _split_ints(fields.get("acc"), 0, UINT32_MAX)
    if not len(axes) == len(targets) == len(speeds) == len(accels) or len(set(axes)) != len(axes):
        raise ReqError("bad_req")
    return op, {a: (t, s, c) for a, t, s, c in zip(axes, targets, speeds, accels)}, (0, 0, 0, 0)


def _parse_session_req(op, fields):
    """ARM, CLEAR_FAULT and SET_COUNT (step S11b). ARM carries nothing. CLEAR_FAULT carries the STOP_EPOCH the host read, 0..65535.
    SET_COUNT carries distinct axes 0..15 and val=0: the host declares only a top, so the count is always zero and the mailbox is never
    asked for another. A key outside the operation's own set is bad_req, as is want=Z (none of the three is a Z move).
    Returns (op, axes, args) as parse_req does: axes is {axis: (0, 0, 0)} for SET_COUNT and None otherwise."""
    if any(key not in SESSION_REQ_KEYS[op] for key in fields) or fields.get("want", "none") != "none":
        raise ReqError("bad_req")
    if op == "ARM":
        return op, None, (0, 0, 0, 0)
    if op == "CLEAR_FAULT":
        epoch = _split_ints(fields.get("epoch"), 0, 0xFFFF)
        if len(epoch) != 1:
            raise ReqError("bad_req")
        return op, None, (epoch[0], 0, 0, 0)
    axes = _split_ints(fields.get("ax"), 0, 15)
    if fields.get("val") != "0" or len(set(axes)) != len(axes):
        raise ReqError("bad_req")
    return op, {a: (0, 0, 0) for a in axes}, (0, 0, 0, 0)


def _slug(text):
    out = re.sub(r"[^a-z0-9_]+", "_", str(text).lower()).strip("_")
    return out or "unknown"


def refusal_why(reason):
    """The why= token for a refusal reason: this module's own tokens, then plc_link's by prefix, then link_refused."""
    head = reason.split(":", 1)[0].strip()
    if head in S9_REFUSALS:
        return head
    for prefix, why in _REFUSAL_PREFIXES:
        if reason.startswith(prefix):
            return why
    return "link_refused"


def res_line(ident, res):
    """The RES line for one settled CommandResult (section 2.3). DONE is never written here: the server derives it from ST."""
    head = "RES id=%d" % ident
    outcome = res.outcome
    if outcome == "ACCEPTED":
        return head + " st=ACKED seq=%d" % res.seq
    if outcome == "REJECTED":
        return head + " st=REFUSED why=%s" % _slug(res.error_name)
    if outcome == "UNCONFIRMED":
        return head + " st=LOST why=unconfirmed outcome=unknown"
    if outcome == "RESTARTED":
        # "Whether it ran is unknown" (plc_link): REFUSED elsewhere means refused before the first byte, so this is LOST, as UNCONFIRMED is
        # (review item 36). The server marks a Z ticket that ends LOST suspect.
        return head + " st=LOST why=restart outcome=unknown"
    if outcome == "DROPPED":
        if res.reason.startswith("stale"):
            return head + " st=EXPIRED"
        return head + " st=DROPPED why=%s" % ("stop" if "stop" in res.reason else "flushed")
    why = refusal_why(res.reason)
    if why == "stop":
        return head + " st=DROPPED why=stop"
    return head + " st=REFUSED why=%s" % why


def parse_cfg(fields):
    """The seven required words of a CFG line (section 2.3) as ArmConfig keyword arguments, or None when one is missing, is not an
    integer, or is out of its range. The PLC checks the values again at the write. This only keeps a line that cannot be a configuration
    out of the write."""
    out = {}
    for key, name in CFG_KEYS:
        value = fields.get(key)
        if value is None or not _INT.match(value):
            return None
        out[name] = int(value)
    if out["valve_policy"] not in (0, 1):
        return None
    if not (1 <= out["wdog_ms"] <= 600000):
        return None
    if out["z_limit_lo"] > 0:
        return None
    for name in ("z_max_speed", "z_max_accel", "r_max_speed", "r_max_accel"):
        if not (0 <= out[name] <= 0xFFFFFFFF):
            return None
    return out


def _value(text):
    """A text made safe for an HL1 value: characters outside the HL1 set become '_', and it is never empty."""
    return _SAFE.sub("_", str(text))[:256] or "_"


# ---------------------------------------------------------------------------------------------------------------------
# The sidecar's two PLC connections (docs/HEAD-BACKEND.md sections 2.1, 2.3, 2.6, 2.7, 7.1 and 7.3; step S8b).
# ---------------------------------------------------------------------------------------------------------------------
def build_head_link(plc_module, sidecar, host, port):
    """The HeadLink for the PLC at host:port: connection #1 `main` and connection #2 `hb`, both Modbus TCP with the PlcLink defaults
    (unit 1, offset 0). Connection #3 `stop` is the server's and is not made here. Nothing connects until open() is called."""
    HeadLink = head_link_class(plc_module)
    main = plc_module.ModbusTcpTransport(host, port, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.25, label="main")
    hb = plc_module.ModbusTcpTransport(host, port, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.25, label="hb")
    return HeadLink(main, hb, sidecar)


def head_link_class(plc_module):
    """HeadLink, a PlcLink whose open() makes the order of section 2.7: connection #1, the contract check, and only then connection #2.
    It is built from the module main() loaded, so it is the PlcLink of the file the server runs. Its queued writer is attached to its own
    stop listeners, and its generation is mirrored from the sidecar's (section 6.3)."""
    PlcLink = plc_module.PlcLink
    ACK, NOT_SENT = plc_module.ACKNOWLEDGED, plc_module.NOT_SENT

    class HeadQueue(plc_module.QueuedWriter):
        """The queued writer of the sidecar. Three things the base class does not do, all for the REQ path: it tells the link which REQ a
        job is while the job runs (so that the link can write RES st=WRITING just before the first byte, review item 6), it can refuse
        everything still queued with a reason of its own (item 9), and its stop takes a time limit (completion-pass item 22)."""

        def _run_one(self, job):
            ident = None
            label = job.ticket.label
            if label.startswith("REQ "):
                try:
                    ident = int(label[4:])
                except ValueError:
                    ident = None
            self.link._writing.ident = ident
            try:
                super()._run_one(job)
            finally:
                self.link._writing.ident = None

        def refuse_all(self, reason):
            """Settles every job still queued as REFUSED with `reason`, on this thread. A job already taken by the worker is not touched.
            Returns how many."""
            jobs = []
            with self._dropping:
                while True:
                    try:
                        jobs.append(self._q.get_nowait())
                    except _queue.Empty:
                        break
            for job in jobs:
                job.ticket.state = "DROPPED"
                self._settle(job.ticket.future, self.link._result(job.code, "REFUSED", reason=reason))
            return len(jobs)

        def stop(self, timeout=2.0):
            self._stop.set()
            if self._thread is not None:
                self._thread.join(timeout=timeout)
            self._thread = None
            self.flush("writer stopped")

    class HeadLink(PlcLink):
        def __init__(self, main, hb, sidecar, regmap=None, clock=None):
            super().__init__(main, stop=None, hb=hb, regmap=regmap, clock=clock, autostart_threads=False,
                             external_heartbeat=True)
            self.sidecar = sidecar
            self.hl_state = "down"          # up, down or contract_mismatch
            self.hl_emitted = "down"        # the state last written as LINK; the first 'down' is implied and never written
            self.hl_missed = 0
            self._next_try = None
            self._backoff_i = 0
            self._force_down = ""
            self._beat_fails = 0
            self._restart_seen = 0
            self._unresolved_key = None
            self._unresolved_mark = None
            self._restart_classified = False  # the first link-up of this process has been classified (section 2.3, step S9b)
            self._lost_seq = None           # (seq, op name) of a SEQ this process found written and not consumed: refused until a RESOLVE clears it
            # Decision 22, option A (pending, docs/HEAD-BACKEND.md section 12.22): the lost SEQ's axis mask (MB_AXIS_MASK, read with its opcode),
            # and, once the PLC has consumed it, what the PLC said about it. None until then.
            self._lost_axes = 0
            self._lost_state = None         # None, or {"ack": ACK_STATUS name, "err": LAST_ERROR name} once ACK_SEQ has reached the lost SEQ
            self._verb_jobs = collections.deque()      # RESOLVE and ACKRESTART, run by the link worker (step S11b)
            self._verb_lock = threading.Lock()
            self._axis_cache = {}           # AXSTAT per axis from the last pass (section 2.3 ST masks, step S9)
            self._cfg_jobs = collections.deque()
            self._cfg_lock = threading.Lock()
            self._halt = threading.Event()
            self._threads = []
            # Review item 12: the link lock is re-entrant, so that the link worker can read STATUS and the axis groups under ONE acquisition
            # and can wait for it with a time limit (a command holds it through its writes, its acknowledgement waits and its resends).
            self._lock = threading.RLock()
            self._status_pub = None         # the newest STATUS any thread read: the command thread reads it too, while it waits for an ack
            self._loop_ok = True            # whether the pass just made counts as a pass of the link worker for loop_stale
            self._writing = threading.local()   # .ident: the REQ the queue worker is running (review item 6)
            # The queued writer for mailbox commands (step S8b: only BYE's DISARM goes through it; REQ is not wired until step S9).
            # Its constructor attaches it to this link's stop listeners, so a stop drops what it holds.
            self.queue = HeadQueue(self, max_queue=32, max_age_s=5.0)
            sidecar.generation.add_listener(self._mirror_generation)
            sidecar.link = self

        # ---- the generation mirror (section 6.3)
        def _mirror_generation(self, value):
            """The sidecar's generation has moved to `value`. The link's stop generation takes it FIRST, so no command issued before
            the bump can write after it, and only then do the link's stop listeners run, which drop the queued jobs."""
            with self._gen_lock:
                self._stop_gen = int(value)
            self._run_stop_listeners()

        def _read_status_locked(self, adopt=False):
            """plc_link's read, and the newest STATUS is kept for the link worker (review item 12): while a command holds the link lock the
            worker cannot read, but the command thread reads STATUS every few milliseconds while it waits for an acknowledgement."""
            st = super()._read_status_locked(adopt)
            self._status_pub = st
            return st

        # ---- connection #1 and #2, in the order of section 2.7
        def open(self):
            """Connection #1 first, then the contract check (IF_MAGIC, IF_VERSION, LAYOUT_ID, and the CAPS read), then connection #2.
            Nothing is written to #2 before the check passes, so no heartbeat is written before it (section 2.1). Returns '' when both
            connections are up, and otherwise the reason."""
            self._closed = False
            try:
                with self._lock:
                    self._connect_main_locked()
                    bad = self._contract_bad
            except plc_module.TransportError as exc:
                return "main: %s" % exc
            if bad:
                return "contract: %s" % bad
            try:
                self._hb_tr.connect()
            except plc_module.TransportError as exc:
                return "hb: %s" % exc
            return ""

        # ---- the worker threads
        def start(self):
            """Starts the link worker, the beat worker and the queued writer's worker. They are daemon threads."""
            self.queue.start()
            for name, target in (("hl-link", self._run_link), ("hl-beat", self._run_beat)):
                t = threading.Thread(target=target, name=name, daemon=True)
                t.start()
                self._threads.append(t)

        def stop_threads(self, deadline=None):
            """Ends the workers. Called when the sidecar exits; the threads are daemons, so the join is short. With a `deadline` (a
            time.monotonic() value) every join takes what is left of it (completion-pass item 22)."""
            self._halt.set()
            for t in self._threads:
                t.join(timeout=_left(deadline, 0.5))
            self.queue.stop(timeout=_left(deadline, 2.0))

        def _run_link(self):
            while not self._halt.is_set():
                try:
                    self.link_step()
                except Exception as exc:           # a failed pass takes the link down and is counted, and the worker goes on
                    self.sidecar.counts["link_pass_error"] += 1
                    log.exception("link pass failed")
                    self._force_down = "a link pass failed: %s" % exc
                if self._loop_ok:
                    self.sidecar.note_loop(self.sidecar._clock())
                self._halt.wait(POLL_S)

        def _run_beat(self):
            period = max(0.01, float(self.T.host_hb_period_ms) / 1000.0)
            nxt = time.monotonic()
            while not self._halt.is_set() and not self.sidecar.bye:
                self.beat_pass()
                nxt += period
                now = time.monotonic()
                if nxt < now:
                    nxt = now
                self._halt.wait(nxt - now)

        # ---- one pass of the link worker (section 2.3)
        def link_step(self):
            """One pass of the link worker: the connection, or else one STATUS poll and the lines it implies. Returns the link's state
            after the pass. The tests drive it directly; the link worker calls it every POLL_S."""
            sc = self.sidecar
            now = sc._clock()
            self._loop_ok = True
            if self.hl_state != "up":
                self._try_connect(now)
                return self.hl_state
            if self._force_down:
                why, self._force_down = self._force_down, ""
                self._go_down(now, "down", why)
                return self.hl_state
            got = self._read_pass()
            if got is None:
                self._busy_pass()
                return self.hl_state
            poll, axis = got
            if poll.status is None:
                self.hl_missed += 1
                if self.hl_missed >= int(getattr(self.T, "link_lost_after_missed_polls", MISSED_POLLS_DOWN)):
                    self._go_down(now, "down", "%d polls in a row failed (%s)" % (self.hl_missed, poll.error))
                return self.hl_state
            self.hl_missed = 0
            if self._contract_bad:
                self._go_down(now, "contract_mismatch", self._contract_bad)
                return self.hl_state
            self._on_status(poll.status, now, axis)
            return self.hl_state

        def _read_pass(self):
            """STATUS and the axis groups, read under ONE acquisition of the link lock (review items 11 and 12), so that no command's write
            falls between the two reads. Returns (poll, axis), where axis is the dict of AxisStatus or None when that read failed or was not
            made, or None when a command held the lock for LINK_LOCK_WAIT_S (the caller then takes the STATUS the command thread read)."""
            if not self._lock.acquire(timeout=LINK_LOCK_WAIT_S):
                return None
            try:
                poll = self._poll_locked()
                axis = None
                if poll.status is not None and not self._contract_bad:
                    try:
                        axis = self.read_axis_status()
                    except plc_module.TransportError as exc:
                        log.warning("axis status read failed: %s", exc)
                return poll, axis
            finally:
                self._lock.release()

        def _busy_pass(self):
            """A command holds the link lock (review item 12). The worker does not wait for it: it writes an ST from the newest STATUS any thread
            read, with that read's real age and no axis fields, and it runs neither the CFG jobs nor the verb jobs of this pass (both need the lock).
            The pass counts for loop_stale only while that STATUS is younger than LOOP_STALE_S, so a command that never lets go still stops the
            beat. A stop epoch seen in that STATUS moves the generation as it does on any pass. No grant sees this STATUS as an axis snapshot."""
            sc = self.sidecar
            sc.counts["poll_busy"] += 1
            st = self._status_pub
            if st is None:
                self._loop_ok = False
                return
            age = max(0.0, self.clock.monotonic() - st.t)
            self._loop_ok = age < LOOP_STALE_S
            sc.observe_stop_epoch(st.stop_epoch)
            if age < STATUS_FRESH_S:
                sc.set_link(True, armed=st.armed)
                sc.note_status(st.stop_epoch, st.stop_latched, sc._clock() - age)
            sc.emit_st(self._st_line(st, None))

        def _try_connect(self, now):
            if (self._next_try is not None) and (now < self._next_try):
                return
            reason = self.open()
            if reason == "":
                try:
                    self._classify_first_link()
                except plc_module.TransportError as exc:
                    reason = "restart classification: %s" % exc      # fail closed: the link is not up until the read succeeds
            if reason == "":
                self._backoff_i = 0
                self._next_try = None
                self.hl_missed = 0
                self.hl_state = "up"
                self.sidecar.set_link(True)
                self._announce("up")
                return
            self.hl_state = "contract_mismatch" if reason.startswith("contract:") else "down"
            self.sidecar.set_link(False)
            self._announce(self.hl_state)
            delay = LINK_BACKOFF_S[min(self._backoff_i, len(LINK_BACKOFF_S) - 1)]
            self._backoff_i += 1
            self._next_try = now + delay
            self.sidecar.counts["link_retry"] += 1

        def _classify_first_link(self):
            """Section 2.3 and section 10 step S9b: at the first link-up of this process, read MB_OPCODE through MB_SEQ once and compare
            MB_SEQ with the ACK_SEQ that open() has just read. Equal: the last SEQ was consumed, and the RESTART line says so with the
            ACK_STATUS name. One ahead: the SEQ was written and not consumed, so it is reported on UNRESOLVED and refused for the life of
            this process (a PLC scan may still take it). Any other difference classifies nothing. Runs once; a failed read raises
            TransportError and the next attempt reads again."""
            if self._restart_classified:
                return
            C, sc = self.C, self.sidecar
            A = C.A
            n = A.MB_SEQ - A.MB_OPCODE + 1
            with self._lock:
                words = self._main.read_words(A.MB_OPCODE, n)
                st = self._last
            if st is None:
                raise plc_module.TransportError("no status was read at open")
            op_code, seq = words[0], words[n - 1]
            if seq == st.ack_seq:
                names = {code: name for name, code in C.ACKST.items()}
                sc.emit_ordered("RESTART boot=%d lost=%d lost_outcome=consumed ack=%s" % (
                    st.boot_count, seq, _value(names.get(st.ack_status, "?"))))
            elif seq == plc_module.seq_next(st.ack_seq):
                op_name = C.OP_name.get(op_code, str(op_code))
                self._lost_seq = (seq, op_name)
                if op_name in _SESSION_AXIS_OPS:
                    self._lost_axes = int(words[1]) & 0xFFFF
                elif op_code in C.OP_name:
                    self._lost_axes = 0                 # a known opcode that takes no axes: nothing is suspect on its account
                else:
                    self._lost_axes = 0xFFFF            # an opcode this contract does not name: it may have moved anything
                sc.emit_ordered("UNRESOLVED seq=%d op=%s id=none" % (seq, _value(op_name)))
                sc.emit_ordered("RESTART boot=%d lost=%d lost_outcome=written_not_consumed" % (st.boot_count, seq))
            self._restart_classified = True

        def _go_down(self, now, state, why):
            """The link is down (or its contract is refused): the sockets are closed, the sidecar's state says so, the queued CFG jobs are
            refused, and the next connection is tried after the first backoff."""
            self.hl_state = state
            self.hl_missed = 0
            self.sidecar.set_link(False)
            for tr in (self._main, self._hb_tr):
                try:
                    tr.close()
                except Exception:
                    pass
            self._refuse_cfg_jobs("write_failed")
            self._refuse_verb_jobs("link_down")
            # Review item 9: a REQ still queued is refused now. The writer would otherwise take it, reconnect the transport it just lost
            # (plc_link reconnects on the next request) and write it, after the server was told the link is down.
            self.queue.refuse_all("link_down: the link went down while this request was queued, so nothing was written")
            self._announce(state)
            self.sidecar.counts["link_down"] += 1
            log.warning("head PLC link %s: %s", state, why)
            self._backoff_i = 0
            self._next_try = now + LINK_BACKOFF_S[0]

        def _announce(self, state):
            """LINK st=<state>, written when the state differs from the one last written."""
            if state == self.hl_emitted:
                return
            self.hl_emitted = state
            self.sidecar.emit_ordered("LINK st=%s" % state)

        def _on_status(self, st, now, axis=None):
            sc = self.sidecar
            self._announce("up")
            sc.set_link(True, armed=st.armed)
            sc.note_status(st.stop_epoch, st.stop_latched, now)
            sc.observe_stop_epoch(st.stop_epoch)
            if axis is not None:
                self._axis_cache = axis     # the last good cache is kept for the dispatch checks; the ST line below uses only this pass's
                sc.note_axes(now, axis, st.fault, st.done_seq)     # the token's snapshot (section 5.1, step S10)
            if self.restart_count != self._restart_seen:
                self._restart_seen = self.restart_count
                sc.emit_ordered("RESTART boot=%d" % st.boot_count)
                self._void_lost_seq("the PLC restarted")
            self._emit_unresolved_change()
            self._note_lost_consumed(st)
            sc.emit_st(self._st_line(st, axis))
            self._run_cfg_jobs()
            self._run_verb_jobs(st)

        def _emit_unresolved_change(self):
            """UNRESOLVED, written when plc_link's unresolved command appears or clears (section 2.3). Called after each status and after
            a RESOLVE, so that the line a RESOLVE caused comes before the RES that answers it."""
            sc = self.sidecar
            inf = self._unresolved
            key = None if inf is None else (inf.seq, inf.name)
            if key != self._unresolved_key:
                self._unresolved_key = key
                if key is None:
                    self._unresolved_mark = None
                    sc.emit_ordered("UNRESOLVED seq=none")
                else:
                    self._unresolved_mark = sc.stopack_count
                    sc.emit_ordered("UNRESOLVED seq=%d op=%s id=none" % (key[0], _value(key[1])))

        # ---- the SEQ a previous sidecar left written and not consumed (decision 22, option A, pending; section 11.1, step S11b)
        def _void_lost_seq(self, why):
            """A PLC restart re-initialises the mailbox, so the SEQ the previous sidecar left is gone, as plc_link already says of its own
            unresolved command. The sidecar says so and stops refusing on its account. The restart itself is refused separately: REHOME_REQUIRED."""
            if self._lost_seq is None:
                return
            log.warning("lost SEQ %d (%s) voided: %s", self._lost_seq[0], self._lost_seq[1], why)
            self._lost_seq = None
            self._lost_state = None
            self._lost_axes = 0
            self.sidecar.counts["lost_seq_voided"] += 1
            self.sidecar.emit_ordered("UNRESOLVED seq=none")

        def _note_lost_consumed(self, st):
            """The PLC's own ACK_SEQ has reached the lost SEQ: it was consumed, outside any stop of ours, and it may have run. The sidecar reads
            ACK_STATUS and LAST_ERROR from a second read (H6: a block read may be torn), reports the SEQ consumed with an unknown outcome, and
            re-adopts next_seq = next(ACK_SEQ) under the link lock, so that no later command can carry the lost SEQ (the PLC ignores a SEQ that
            equals ACK_SEQ as a retransmission, without running it). It does NOT clear the SEQ: that waits for a RESOLVE (see _do_resolve: one that
            carries `seq=` must name this SEQ, and one without `seq=` clears it as well; whether `seq=` is to be required is open, decision 22)."""
            lost = self._lost_seq
            if lost is None or self._lost_state is not None or st.ack_seq != lost[0]:
                return
            try:
                with self._lock:
                    st2 = self._read_status_locked()
            except plc_module.TransportError as exc:
                log.warning("the confirm read of the lost SEQ failed: %s", exc)     # the next pass reads again
                return
            if st2.ack_seq != lost[0]:
                return
            names = {code: name for name, code in self.C.ACKST.items()}
            self._lost_state = {"ack": _value(names.get(st2.ack_status, "?")), "err": _value(st2.last_error_name)}
            with self._lock:
                self._next_seq = plc_module.seq_next(st2.ack_seq)
            self.sidecar.counts["lost_seq_consumed"] += 1
            self.sidecar.emit_ordered("UNRESOLVED seq=%d op=%s id=none state=consumed outcome=unknown ack=%s axes=%d" % (
                lost[0], _value(lost[1]), self._lost_state["ack"], self._lost_axes))

        def _st_line(self, st, axis=None):
            """The ST line the server reads (headplc.ps1, Set-HeadPlcLinkLine). age_ms is the age of the STATUS read, when the line is written
            (review item 11; the server adds the time since the line arrived). The axis fields (done, aborted, cv, z, r) come from `axis`, the
            axis read of the same pass, and are left out when there is none: the server reads an absent mask as not done and not valid, and
            an absent count list as unknown, so a failed axis read can only make it more careful, where the last pass's masks would have
            looked fresh."""
            if st.fault:
                state = "FAULT"
            elif st.stop_latched:
                state = "STOP_LATCHED"
            elif st.wdog_tripped:
                state = "WDOG_TRIPPED"
            elif st.armed:
                state = "ARMED"
            else:
                state = "IDLE"
            age_ms = max(0, int((self.clock.monotonic() - st.t) * 1000.0))
            with self.sidecar._lock:
                suspect = self.sidecar.arbiter.suspect_mask()
            line = ("ST age_ms=%d epoch=%d boot=%d fault=%d fcode=%d state=%s cause=%s link=up contract=ok ack_seq=%d "
                    "hb_age=%d wdog=%d busy=%d valve_cmd=%d valve_state=%d valve_policy=%d done_seq=%d" % (
                        age_ms, st.stop_epoch, st.boot_count, 1 if st.fault else 0, st.fault_code, state,
                        _value(st.stop_cause_name), st.ack_seq, st.host_hb_age_ms, 1 if st.wdog_tripped else 0,
                        st.busy_mask, st.valve_cmd, st.valve_state, st.active_valve_policy, st.done_seq))
            if axis is not None:
                done = sum(1 << a for a, s in axis.items() if s.done)
                aborted = _aborted_mask(axis)
                cv = sum(1 << a for a, s in axis.items() if s.count_valid)
                z = ":".join(str(axis[a].count) if a in axis else "0" for a in Z_AXES)
                r = ":".join(str(axis[a].count) if a in axis else "0" for a in R_AXES)
                line += " done=%d aborted=%d cv=%d z=%s r=%s" % (done, aborted, cv, z, r)
            return line + " suspect=%d awdog=%d afm=%d" % (suspect, st.active_wdog_ms, st.fault_mask)

        # ---- CFG (section 2.3, step S8b)
        def queue_cfg(self, ident, cfg):
            """A good CFG line. With the PLC link down, or with HL1 to the server lost (re-review of fix chain 2, item 2: from the moment
            the sidecar notes the loss, not from the main thread's generation bump), it is refused now. Otherwise it waits for the link worker,
            which writes it or refuses it."""
            if self.hl_state != "up" or self.sidecar.link_lost is not None:
                self.sidecar.emit_ordered("RES id=%d st=REFUSED why=write_failed" % ident)
                return False
            with self._cfg_lock:
                self._cfg_jobs.append((ident, cfg, self.sidecar.generation.value))
            return True

        def _refuse_cfg_jobs(self, why):
            with self._cfg_lock:
                jobs = list(self._cfg_jobs)
                self._cfg_jobs.clear()
            for ident, _cfg, _gen in jobs:
                self.sidecar.emit_ordered("RES id=%d st=REFUSED why=%s" % (ident, why))

        def _run_cfg_jobs(self):
            with self._cfg_lock:
                jobs = list(self._cfg_jobs)
                self._cfg_jobs.clear()
            for ident, cfg, gen in jobs:
                if self.sidecar.link_lost is not None:     # re-review of fix chain 2, item 2: per job, because the loss can be noticed between two
                    self.sidecar.emit_ordered("RES id=%d st=REFUSED why=write_failed" % ident)
                    continue
                if gen != self.sidecar.generation.value:
                    self.sidecar.emit_ordered("RES id=%d st=DROPPED why=stop" % ident)
                    continue
                try:
                    ok = bool(self.write_config(plc_module.ArmConfig(**cfg)))
                except Exception:
                    ok = False
                if ok:
                    self.sidecar.counts["cfg_done"] += 1
                    self.sidecar.emit_ordered("RES id=%d st=DONE" % ident)
                else:
                    self.sidecar.emit_ordered("RES id=%d st=REFUSED why=write_failed" % ident)

        def write_config(self, cfg):
            """plc_link's config write, refused while HL1 to the server is lost (re-review of fix chain 2, item 2). The test is made under the
            link lock (it is re-entrant), as _down_refusal's is for a command: this call can wait for a lock that a command holds, and a loss
            noticed in that wait must write nothing. False is what _run_cfg_jobs answers REFUSED write_failed."""
            with self._lock:
                if self.sidecar.link_lost is not None:
                    self._event("REFUSED", "CFG write: HL1 to the server is lost, so nothing is written")
                    return False
                return super().write_config(cfg)

        # ---- RESOLVE and ACKRESTART (section 2.3, step S11b): jobs of the link worker, each answered by one terminal RES
        def queue_verb(self, ident, kind, args):
            """A parsed RESOLVE or ACKRESTART. With the link down it is refused now. Otherwise it waits for the link worker, which runs it with the
            status it has just read. The job remembers the stop generation it was queued under: a stop that moves it drops the job. With HL1
            to the server lost it is refused now too (re-review of fix chain 2, item 2)."""
            if self.hl_state != "up" or self.sidecar.link_lost is not None:
                self.sidecar.emit_ordered("RES id=%d st=REFUSED why=link_down" % ident)
                return False
            with self._verb_lock:
                self._verb_jobs.append((ident, kind, args, self.sidecar.generation.value))
            return True

        def _refuse_verb_jobs(self, why):
            with self._verb_lock:
                jobs = list(self._verb_jobs)
                self._verb_jobs.clear()
            for ident, _kind, _args, _gen in jobs:
                self.sidecar.emit_ordered("RES id=%d st=REFUSED why=%s" % (ident, why))

        def _run_verb_jobs(self, st):
            with self._verb_lock:
                jobs = list(self._verb_jobs)
                self._verb_jobs.clear()
            for ident, kind, args, gen in jobs:
                sc = self.sidecar
                if sc.link_lost is not None:               # re-review of fix chain 2, item 2: per job, before the generation check
                    sc.emit_ordered("RES id=%d st=REFUSED why=link_down" % ident)
                    continue
                if gen != sc.generation.value:
                    sc.emit_ordered("RES id=%d st=DROPPED why=stop" % ident)
                    continue
                try:
                    if kind == "RESOLVE":
                        line = self._do_resolve(ident, args["seq"], st)
                    else:
                        line = self._do_ackrestart(ident, args["boot"], st)
                except Exception:                      # a failed job is refused by name and the worker goes on
                    log.exception("%s %d failed", kind, ident)
                    line = "RES id=%d st=REFUSED why=verb_failed" % ident
                sc.emit_ordered(line)

        def _do_resolve(self, ident, seq, st):
            """RESOLVE (section 2.3, 4.2 step 5; decision 22, option A, pending). A fresh lease first: RESOLVE can write the mailbox. Then:
            a SEQ a previous sidecar left is waited for (`not_consumed`) and, once the PLC has consumed it, cleared by a RESOLVE, with next_seq =
            next(ACK_SEQ) and the Z axes of its mask marked suspect. A RESOLVE that carries `seq=` must name that SEQ (else `seq_mismatch`); a
            RESOLVE without `seq=` clears it too, which is what the code does and a test pins (review item 35: this text used to say only a RESOLVE
            that names it clears; whether `seq=` should be required is the owner's, part of decision 22). An in-process unconfirmed command goes through plc_link's
            resolve_stale(), which stops first; nothing unresolved is `nothing`. Returns the terminal RES line. Not a safety function: it tells
            nobody what the command did."""
            sc = self.sidecar
            if not sc.lease_is_fresh():
                return "RES id=%d st=REFUSED why=lease" % ident
            lost = self._lost_seq
            if lost is not None:
                if seq is not None and seq != lost[0]:
                    return "RES id=%d st=REFUSED why=seq_mismatch" % ident
                state = self._lost_state
                if state is None:
                    return "RES id=%d st=REFUSED why=not_consumed" % ident
                with self._lock:
                    self._next_seq = plc_module.seq_next(st.ack_seq)
                with sc._lock:
                    sc.arbiter.note_suspect_lost(self._lost_axes & 0xFF)
                self._lost_seq = None
                self._lost_state = None
                self._lost_axes = 0
                sc.counts["lost_seq_resolved"] += 1
                sc.emit_ordered("UNRESOLVED seq=none")
                return "RES id=%d st=DONE outcome=lost_consumed ack=%s err=%s" % (ident, state["ack"], state["err"])
            inf = self._unresolved
            if inf is None:
                return "RES id=%d st=DONE outcome=nothing" % ident
            if seq is not None and seq != inf.seq:
                return "RES id=%d st=REFUSED why=seq_mismatch" % ident
            res = self.resolve_stale()               # stops first (send_stop), then re-drives the old SEQ into the latched PLC
            self._emit_unresolved_change()
            if res is None:
                return "RES id=%d st=DONE outcome=nothing" % ident
            if res.outcome == "REFUSED":
                if res.reason.startswith("link_down"):         # _resolve_refusal: HL1 to the server was lost after the job began
                    return "RES id=%d st=REFUSED why=link_down" % ident
                return "RES id=%d st=REFUSED why=stop_not_confirmed" % ident
            if res.outcome in ("ACCEPTED", "REJECTED"):
                return "RES id=%d st=DONE outcome=consumed ack=%s err=%s" % (ident, res.outcome, _value(_slug(res.error_name)))
            return "RES id=%d st=REFUSED why=still_unresolved" % ident

        def _do_ackrestart(self, ident, boot, st):
            """ACKRESTART (section 2.3): plc_link's acknowledge_restart(), only with a fresh lease and only when `boot` is the BOOT_COUNT of the
            status the worker has just read. With no restart pending it changes nothing and says so."""
            if not self.sidecar.lease_is_fresh():
                return "RES id=%d st=REFUSED why=lease" % ident
            if boot != st.boot_count:
                return "RES id=%d st=REFUSED why=boot_mismatch" % ident
            if not self.rehome_required:
                return "RES id=%d st=DONE outcome=nothing boot=%d" % (ident, boot)
            self.acknowledge_restart()
            self.sidecar.counts["restart_acknowledged"] += 1
            return "RES id=%d st=DONE outcome=acknowledged boot=%d" % (ident, boot)

        # ---- REQ (section 2.3, section 3.4, step S9)
        def submit_req(self, ident, op, axes, args):
            """Queues one parsed REQ. The caller has written SUBMITTED. QUEUED is written before the settle callback is attached,
            so the worker cannot write ACKED ahead of it. The only caller is Sidecar._on_req, which Sidecar.handle_line calls inside
            `with self._lock`; the worker's WRITING line goes through Sidecar.emit_ordered, which takes that same lock first, so it cannot
            be written until this method has returned and QUEUED is out. (The first fix chain also held a lock of this link's own here; it
            was never what ordered the lines, and it is gone: regression review rank 39. QueuedBeforeWritingTests and
            QueuedBeforeWritingPinTests in test_head_link_review.py pin the order and the three facts above.)"""
            sc = self.sidecar
            if self.hl_state != "up":
                sc.emit_ordered("RES id=%d st=REFUSED why=link_down" % ident)
                return
            if _is_z_move(op, axes):
                # Section 5.3 (step S10): a Z move is admitted on receipt, or refused `token` while G is held. Admission comes before the
                # submit, so that the dispatch check finds its ledger entry; the entry's ZAxes object is what is queued.
                with sc._lock:
                    why, axes = sc.arbiter.admit(ident, axes)
                if why:
                    sc.emit_ordered("RES id=%d st=REFUSED why=%s" % (ident, why))
                    return
            # The worker may take the job the moment it is in the queue; its WRITING line waits for the sidecar's lock, which the caller holds.
            ticket = self.queue.submit(op, axes, args, label="REQ %d" % ident)
            queued = ticket.state != "NOT_QUEUED"
            if queued:
                sc.emit_ordered("RES id=%d st=QUEUED" % ident)
            if not queued:                                    # the queue settled it at once, so the future already holds the result
                res = ticket.future.result()
                self._settle_req(ident, op, axes, res)
                sc.emit_ordered(res_line(ident, res))
                return
            ticket.future.add_done_callback(lambda fut: self._on_req_settled(ident, fut, op, axes))

        def _write_command_locked(self, inf):
            """plc_link's first write of a command, and the point just before its first byte: the REQ that the queue worker is running gets
            RES st=WRITING here (section 2.4; review item 6), once. A resend finds the marker used. So does the re-drive of an earlier
            unresolved command, which has no ticket of its own: it is recognised by `_unresolved` still being set."""
            self._announce_writing()
            return super()._write_command_locked(inf)

        def _announce_writing(self):
            ident = getattr(self._writing, "ident", None)
            if ident is None or self._unresolved is not None:
                return
            self._writing.ident = None
            try:
                self.sidecar.emit_ordered("RES id=%d st=WRITING" % ident)      # waits for the sidecar's lock, so QUEUED has been written by now
            except Exception:                                 # a failed line must not stop the write it announces
                log.exception("WRITING line for REQ %d failed", ident)

        def _settle_req(self, ident, op, axes, res):
            """The arbiter's view of a settled request, and the one rule that a request can end: an ACCEPTED SET_COUNT is the operator's declared
            zero on those axes, so the sidecar's own suspicion of them ends (decision 22, option A, pending)."""
            sc = self.sidecar
            with sc._lock:
                sc.arbiter.settle(ident, res.outcome, getattr(res, "seq", None))
                if op == "SET_COUNT" and res.outcome == "ACCEPTED":
                    sc.arbiter.clear_suspect_lost(_axis_bits(axes) & 0xFF)

        def _on_req_settled(self, ident, fut, op=None, axes=None):
            sc = self.sidecar
            try:
                res = fut.result()
            except Exception:                                 # cancelled, or the worker raised: the PLC may or may not have it
                log.exception("REQ %d settled with an exception", ident)
                with sc._lock:
                    sc.arbiter.settle(ident, "EXCEPTION")     # may have run: it stays in flight until a stop (section 5.3)
                sc.emit_ordered("RES id=%d st=LOST why=exception outcome=unknown" % ident)
                return
            self._settle_req(ident, op, axes, res)
            sc.emit_ordered(res_line(ident, res))

        def _norm_axes(self, axes):
            """plc_link's normalisation, which builds a new dict. A ZAxes keeps its ledger identity through it (step S10): the dispatch
            check reads ident and gepoch from the object that reaches the refusal hook, so they are copied onto the normalised one."""
            out = super()._norm_axes(axes)
            if isinstance(axes, ZAxes):
                kept = ZAxes(out)
                kept.ident = axes.ident
                kept.gepoch = axes.gepoch
                return kept
            return out

        def _refusal(self, code, axes, args):
            """plc_link's own refusals first, then the dispatch checks of section 3.4. Called under the link's lock, immediately
            before the first byte of the command, so every check sees the state the write would meet."""
            why = self._down_refusal(code) or super()._refusal(code, axes, args)
            return why or self._s9_refusal(code, axes, args)

        def _down_refusal(self, code):
            """Review item 9: while the sidecar reports the link down (or its contract refused) no request is written, although plc_link would
            reconnect its transport on the next request. Regression review rank 2: the same while HL1 to the server is lost, because a request
            the server sent before the loss can still be in the writer's hand, waiting for this lock, when the loss is noticed; it is refused
            here, under the lock, whatever thread noticed the loss. DISARM, NOP and STOP_ALL are exempt: BYE's DISARM is the one command that
            makes the PLC safer, and it never comes from a REQ."""
            if self.C.OP_name.get(code, "") in ("DISARM", "NOP", "STOP_ALL"):
                return ""
            if self.hl_state != "up":
                return "link_down: the link is %s, so nothing is written" % self.hl_state
            if self.sidecar.link_lost is not None:
                return "link_down: HL1 to the server is lost, so nothing is written"
            return ""

        def _resolve_refusal(self, inf):
            """plc_link's resolve_stale() re-drives a stale command without passing _refusal (re-review of fix chain 2, item 2). The check that
            a new command passes while the link is down or HL1 is lost is applied to the stale command's own opcode, so a stale DISARM, NOP or
            STOP_ALL is still re-driven, as the dispatch check exempts them for a new command."""
            return self._down_refusal(inf.code)

        def _s9_refusal(self, code, axes, args):
            C, sc = self.C, self.sidecar
            name = C.OP_name.get(code, "")
            now = sc._clock()
            bits = _axis_bits(axes)
            if name in ("MOVE_ABS", "MOVE_REL", "SET_COUNT") and bits & R8_MASK:
                return "r8: nozzles 5 and 7 are parked under plc (axes 4, 6, 12 and 14): nothing is sent"
            if self._lost_seq is not None:
                return ("unresolved: SEQ %d (%s) was written by an earlier sidecar and is not confirmed (lost at restart)"
                        % self._lost_seq)
            if self._unresolved is not None:
                return "unresolved: SEQ %d (%s) was written and is not confirmed" % (self._unresolved.seq, self._unresolved.name)
            on_bits = name == "VALVE_SET" and args[1] != 0
            if (name in ("MOVE_ABS", "MOVE_REL") or on_bits) and not sc.lease_is_fresh(now):
                return "lease: the lease is stale, so no axis moves and no valve turns on"
            if name in ("MOVE_ABS", "MOVE_REL"):
                try:
                    self._read_status_locked()                 # a fresh AXIS_BUSY_MASK, not the poll's
                except plc_module.TransportError as exc:
                    return "link_down: the status read failed before the write (%s)" % exc
                st = self._last
                if st is not None and bits & st.busy_mask:
                    return "busy: AXIS_BUSY_MASK 0x%04x overlaps the axes 0x%04x" % (st.busy_mask, bits)
                if sc.abort_hold_active(now) and bits & _aborted_mask(self._axis_cache):
                    return "abort_hold: an axis is ABORTED inside the hold after a STOP_EPOCH advance"
                if _is_z_move(name, axes):
                    # Section 5.3 (step S10): a Z move, up or down, goes only when G is not held and its gepoch is current. The ledger
                    # marks it written when it may go. A Z move without a ledger entry is refused (fail closed).
                    if not isinstance(axes, ZAxes):
                        return "token: a Z move without a ledger entry is not sent"
                    return sc.dispatch_z(axes)
            if name in ("ARM", "CLEAR_FAULT"):
                return self._session_refusal(name, args, now)
            if name == "SET_COUNT":
                return self._set_count_refusal(bits, now)
            return ""

        def _fresh_status_refusal(self):
            """A fresh STATUS read before the write (under the link's lock). '' when it was read, else the link_down refusal."""
            try:
                self._read_status_locked()
            except plc_module.TransportError as exc:
                return "link_down: the status read failed before the write (%s)" % exc
            return ""

        def _session_refusal(self, name, args, now):
            """ARM and CLEAR_FAULT (step S11b), judged under the link's lock, before the first byte. Each check refuses more than the PLC does,
            and the PLC's own refusals still pass through. Host software, not a safety function."""
            sc = self.sidecar
            if not sc.lease_is_fresh(now):
                return "lease: the lease is stale, so no %s is written" % name
            if self._restart_pending:
                return "rehome_required: a PLC restart has not been acknowledged, so no %s is written (ACKRESTART first, section 4.2)" % name
            why = self._fresh_status_refusal()
            if why:
                return why
            st = self._last
            if st.host_hb_age_ms > st.active_wdog_ms:
                return "host_silent: HOST_HB_AGE_MS %d is over the window of %d ms, which the PLC refuses %s for" % (
                    st.host_hb_age_ms, st.active_wdog_ms, name)
            if name == "ARM" and st.armed:
                return "already_armed: the PLC reads ARMED"
            if name == "CLEAR_FAULT" and args[0] != st.stop_epoch:
                return "not_reset: epoch %d is not the STOP_EPOCH %d the PLC reads now" % (args[0], st.stop_epoch)
            return ""

        def _set_count_refusal(self, bits, now):
            """SET_COUNT (step S11b). R8 is refused above. Here: a fresh lease, no overlap with a busy axis, no axis ABORTED inside the abort hold
            (its run-on may still be moving it, so a declared count would not be true), and no Z axis while the gantry token is held."""
            sc = self.sidecar
            if not sc.lease_is_fresh(now):
                return "lease: the lease is stale, so no count is declared"
            why = self._fresh_status_refusal()
            if why:
                return why
            st = self._last
            if st is not None and bits & st.busy_mask:
                return "busy: AXIS_BUSY_MASK 0x%04x overlaps the axes 0x%04x" % (st.busy_mask, bits)
            if sc.abort_hold_active(now) and bits & _aborted_mask(self._axis_cache):
                return "abort_hold: an axis is ABORTED inside the hold after a STOP_EPOCH advance"
            if bits & 0xFF and sc.token_held():
                return "token: the gantry token is held, so no Z count is declared"
            return ""

        # ---- the beat (section 7.1)
        def beat_pass(self):
            """One HOST_HB write, when section 7.1 permits it: the conditions of Sidecar.beat_conditions must all be met. Returns True when
            the beat was written. BEAT_FAIL_DOWN failures in a row take the link down, so that it reconnects."""
            if self.sidecar.beat_conditions():
                return False
            if self.heartbeat is None:
                return False
            if self.heartbeat.beat():
                self._beat_fails = 0
                self.sidecar.counts["beat"] += 1
                return True
            self._beat_fails += 1
            if self._beat_fails >= BEAT_FAIL_DOWN:
                self._force_down = "%d heartbeat writes failed in a row" % self._beat_fails
                self._beat_fails = 0
            return False

        # ---- STOPACK and send_stop (section 2.3, step S8b)
        def send_stop(self):
            """Writes nothing, and moves the generation: the queued jobs are dropped by the mirror. Returns ACKNOWLEDGED once, for the newest
            STOPACK, when its epoch is the STOP_EPOCH of a fresh STATUS, the PLC reads STOP_LATCHED, and the STOPACK arrived after any
            unresolved command was first seen. Otherwise NOT SENT, with the reason. Only resolve_stale() calls this, and RESOLVE is step S11,
            so nothing calls it in step S8b. An ACKNOWLEDGED here says the latch was read; it does not say that an axis stopped (residual 11
            of docs/HEAD-BACKEND.md). Not a safety function."""
            sc = self.sidecar
            sc.generation.bump("stop")
            with sc._lock:
                ack, fresh, now = sc.stopack, sc.last_status, sc._clock()
                reason = ""
                if (ack is None) or ack["used"]:
                    reason = "no STOPACK is waiting"
                elif (fresh is None) or ((now - fresh["at"]) >= STATUS_FRESH_S):
                    reason = "no fresh STATUS"
                elif ack["epoch"] != fresh["epoch"]:
                    reason = "STOPACK epoch %d is not the PLC's STOP_EPOCH %d" % (ack["epoch"], fresh["epoch"])
                elif not fresh["stop_latched"]:
                    reason = "the PLC does not read STOP_LATCHED"
                elif (self._unresolved_mark is not None) and (ack["order"] <= self._unresolved_mark):
                    reason = "the STOPACK came before the unresolved command was seen"
                if reason:
                    return plc_module.StopReport(NOT_SENT, detail="not confirmed: " + reason)
                ack["used"] = True
            return plc_module.StopReport(ACK, detail="STOPACK fire %d epoch %d; STOP_LATCHED read in a fresh STATUS"
                                         % (ack["fire"], ack["epoch"]))

        # ---- the two exits (section 7.3)
        def bye_disarm(self, deadline=None):
            """BYE (section 7.3, step 1): DISARM goes through the queued writer, and the sidecar waits for it at most BYE_FLUSH_S, or what is
            left of `deadline` (a time.monotonic() value) when that is less. The beat has already stopped, because the beat worker checks the
            BYE flag. Returns what happened, for the log."""
            try:
                ticket = self.queue.submit("DISARM", label="bye")
                res = ticket.future.result(timeout=_left(deadline, BYE_FLUSH_S))
                return "DISARM %s" % (getattr(res, "outcome", res),)
            except Exception as exc:
                return "DISARM not confirmed: %s" % (type(exc).__name__,)

        def parent_death_stop(self):
            """pending decision 16 (docs/HEAD-BACKEND.md section 12, decision 16; section 7.3). The parent process is gone while the cached armed
            flag is set. That flag is Sidecar.armed: only the link worker's passes set it (set_link, from the armed bit of the STATUS a pass
            has just read, a busy pass only when that STATUS is under STATUS_FRESH_S old), and a link going down clears it. This method reads no
            STATUS and puts no age on the flag. So an ARM accepted on the command thread is not in it until the next pass, and an exit in
            that gap writes nothing although the PLC is armed (its own watchdog is then the only stop); a flag set by an old pass stays set
            until the next pass, which can write one STOP_REQ more than was needed. The sidecar writes STOP_REQ = 1 once, on connection #2,
            outside the queue, and then the caller closes its sockets and exits. This is the recommended option of decision 16, which is not
            decided, and this wording (regression review rank 12) changes none of its behaviour. Nothing is written when the flag is clear. A
            failed write is reported and not retried. The write reaches only this PLC, through a network and a scan, and nothing else
            (residual 11 of docs/HEAD-BACKEND.md). Not a safety function."""
            if not self.sidecar.armed:
                return "not armed: nothing written"
            try:
                self._hb_tr.write_single(self.C.A.STOP_REQ, 1)
            except Exception as exc:
                return "failed: %s" % (type(exc).__name__,)
            self.sidecar.counts["parent_stop_req"] += 1
            return "STOP_REQ written"

    HeadLink.__name__ = "HeadLink"
    return HeadLink


def load_plc_link(path=PLC_LINK_PATH):
    """Loads head-plc/host/plc_link.py by its explicit path. The module is registered in sys.modules before it runs, because
    dataclasses with `from __future__ import annotations` need the module there (docs/HEAD-BACKEND.md section 2.2).
    """
    spec = importlib.util.spec_from_file_location("plc_link", path)
    if spec is None or spec.loader is None:
        raise ImportError("cannot load %s" % path)
    module = importlib.util.module_from_spec(spec)
    sys.modules["plc_link"] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        sys.modules.pop("plc_link", None)
        raise
    return module


class SafeRotatingFileHandler(logging.handlers.RotatingFileHandler):
    """A rotating log that cannot take the sidecar down (review item 25). On Windows a rotation renames the open file and fails with
    PermissionError (WinError 32) while any other process holds it open without FILE_SHARE_DELETE (a `Get-Content -Wait`, an indexer). The
    stock handler then raises out of every log call, and after READY stderr is the log, so the traceback is written to the log again and
    ends in RecursionError out of the link worker. Here a failed rotation is counted, the file is reopened for appending, and the next try
    is LOG_ROLLOVER_RETRY_S later. The log grows meanwhile, which is the lesser harm."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.rollover_failures = 0
        self._retry_after = 0.0

    def shouldRollover(self, record):
        if time.monotonic() < self._retry_after:
            return 0
        return super().shouldRollover(record)

    def doRollover(self):
        try:
            super().doRollover()
        except OSError:
            self.rollover_failures += 1
            self._retry_after = time.monotonic() + LOG_ROLLOVER_RETRY_S
            if self.stream is None:
                try:
                    self.stream = self._open()
                except OSError:
                    self.stream = None


def setup_log(log_dir):
    """The log file, size-capped and rotated. Returns its path."""
    os.makedirs(log_dir, exist_ok=True)
    path = os.path.join(log_dir, LOG_NAME)
    handler = SafeRotatingFileHandler(path, maxBytes=256 * 1024, backupCount=3, encoding="utf-8")
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    log.addHandler(handler)
    log.setLevel(logging.INFO)
    log.propagate = False
    logging.raiseExceptions = False     # a logging error must never be written to stderr, which is this log (item 25)
    return path


_STREAM_STATE = threading.local()


class _LogStream:
    """Stands in for sys.stdout and sys.stderr after READY. Writes go to the log, through its rotation. A write that arrives while this
    thread is already inside one (logging's own error report goes to sys.stderr) is dropped, so it cannot recurse (review item 25)."""

    def write(self, text):
        if getattr(_STREAM_STATE, "busy", False):
            return len(text)
        _STREAM_STATE.busy = True
        try:
            for piece in str(text).splitlines():
                if piece.strip():
                    log.info("stdio: %s", piece)
        except Exception:
            pass
        finally:
            _STREAM_STATE.busy = False
        return len(text)

    def flush(self):
        return None


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="head_link_service.py", add_help=True)
    parser.add_argument("--parent-pid", type=int, required=True)
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--mode", required=True, choices=MODES)
    parser.add_argument("--log-dir", default=DEFAULT_LOG_DIR)
    parser.add_argument("--abort-hold-ms", type=int, default=ABORT_HOLD_DEFAULT_MS)
    args = parser.parse_args(argv)
    if not (ABORT_HOLD_MIN_MS <= args.abort_hold_ms <= ABORT_HOLD_MAX_MS):
        parser.error("--abort-hold-ms must be from %d to %d" % (ABORT_HOLD_MIN_MS, ABORT_HOLD_MAX_MS))
    problem = check_endpoint(args.host, args.port, args.mode)
    if problem:
        parser.error(problem)
    return args


def check_endpoint(host, port, mode):
    """The problem with the PLC endpoint, as text, or None. Under plc-sim the host must be loopback."""
    try:
        address = ipaddress.IPv4Address(host)
    except ValueError:
        return "--host must be an IPv4 literal"
    if not (1 <= port <= 65535):
        return "--port must be 1 to 65535"
    if mode == "plc-sim" and not address.is_loopback:
        return "under plc-sim the host must be a loopback address"
    return None


def serve(sc, tcp_listen, udp, stdin_eof):
    """The main loop. Returns the exit code. Runs on the main thread, which reads the HL1 connection and the nudge port."""
    conn = None
    buf = b""
    writer = None
    outbox = None
    next_parent_poll = 0.0
    while True:
        readable = [udp, tcp_listen] if conn is None else [udp, conn]
        ready, _, _ = select.select(readable, [], [], 0.1)
        for sock in ready:
            if sock is udp:
                try:
                    data = udp.recv(512)
                except OSError:
                    data = b""
                if data:
                    sc.on_nudge(data)
            elif sock is tcp_listen:
                # Winsock reports a connection that was reset before accept() as an exception (WSAECONNRESET); a scanner's probe must not
                # end the sidecar (review item 43). The probe is counted and the loop goes on.
                try:
                    new_conn, _ = tcp_listen.accept()
                except OSError:
                    sc.counts["accept_error"] += 1
                    continue
                if conn is not None:
                    new_conn.close()
                    sc.counts["extra_connection"] += 1
                    continue
                conn = new_conn
                conn.settimeout(SEND_TIMEOUT_S)
                # Combined review fix (report item r1-42): TCP_NODELAY, as the server's end of HL1 has it. With Nagle's algorithm on, a small line written behind a segment that
                # is not yet acknowledged can wait for the other end's delayed ACK (about 200 ms on Windows), and the 300 ms ST rule has no room for that. A failure to set it
                # is not a reason to end the link: the option is a latency matter, not a rule.
                try:
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    sc.counts["nodelay_failed"] += 1
                buf = b""
                # The queue is made now and goes live when the HELLO is accepted (attach_outbox): nothing is written to a connection before.
                outbox = Outbox()
                writer = Writer(conn, outbox, sc.note_link_lost)
                writer.start()
            else:
                try:
                    chunk = conn.recv(4096)
                except OSError as exc:
                    chunk = b""
                    sc.note_link_lost("recv failed: %s" % exc)
                if not chunk:
                    sc.note_link_lost("the server closed the connection")
                    break
                buf += chunk
                while b"\n" in buf:
                    raw, buf = buf.split(b"\n", 1)
                    if len(raw) > MAX_LINE + 1:
                        sc.counts["malformed"] += 1
                        continue
                    try:
                        line = raw.decode("ascii")
                    except UnicodeDecodeError:
                        line = None
                    status, replies = sc.handle_line(line if line is not None else "")
                    if status == "hello":
                        sc.attach_outbox(outbox)
                    for reply in replies:
                        if not outbox.put_ordered(reply):
                            sc.note_link_lost("the reply queue is full")
                    if status == "bad_hello":
                        _close(conn, writer, sc, outbox)
                        conn = None
                        writer = None
                        outbox = None
                        break
        now = sc._clock()
        if sc.link_lost is not None:
            # HL1 is lost. If the server died, its pipe and its socket closed together, and this is also the parent-gone exit of section 7.3:
            # the STOP_REQ must not be skipped because the socket was noticed first (review item 2). A live parent is a plain HL1 loss.
            # The look for the parent takes up to PARENT_GRACE_S, and nothing waits for it: the queue and the generation are dealt with
            # first (regression review rank 2), and beat_conditions() already holds the beat. The hold therefore runs for EVERY HL1 loss,
            # before anything is known about the parent, and in the parent-gone path the parent-death STOP_REQ follows it (re-review of
            # fix chain 2, item 3: the hold's log line says nothing about the parent, and the line that does is written after the look).
            _hl1_lost_hold(sc)
            if _parent_gone_soon(sc, stdin_eof):
                _parent_gone_stop(sc)
                _close(conn, writer, sc, outbox)
                _stop_link(sc)
                return EXIT_PARENT_GONE
            log.warning("HL1 lost and the parent is still alive after the grace: exiting %d", EXIT_HL1_LOST)
            _close(conn, writer, sc, outbox)
            return EXIT_HL1_LOST
        if now >= next_parent_poll:
            next_parent_poll = now + PARENT_POLL_S
            if not parent_alive(sc.parent_pid):
                sc.note_parent_dead()
        if sc.parent_dead or stdin_eof.is_set():
            sc.note_parent_dead()
            _parent_gone_stop(sc)
            _close(conn, writer, sc, outbox)
            _stop_link(sc)
            return EXIT_PARENT_GONE
        reason = sc.orphan_reason(now)
        if reason is not None:
            log.warning("orphan: exiting (%s)", "no HELLO" if reason == EXIT_NO_HELLO else "no lease while not armed")
            _close(conn, writer, sc, outbox)
            return reason
        if sc.bye:
            return _bye_exit(sc, conn, writer, outbox)


def _hl1_lost_hold(sc):
    """Regression review rank 2. HL1 to the server is lost, and the process will exit within PARENT_GRACE_S. For that time it must not act
    for a server it cannot reach: every request still queued is refused with the link_down word (the server may no longer be reading, and
    its own stop is running), the stop generation moves (G is revoked, the Z ledger is emptied, the arbiter's snapshot is dropped, the link's
    stop generation takes the new value so that a command issued before it fails its last look, and the CFG and verb jobs held for the old
    generation are dropped), and the heartbeat is held by the hl1_lost condition of beat_conditions(). A request the writer has already taken
    is refused by the link's dispatch check under the link lock (_down_refusal) and, if that check were absent, dropped by the last look
    with the word stop. Neither call here is made under the sidecar's lock: the generation's listeners take it. Each is guarded, so that
    neither can keep parent_death_stop from running after it. Nothing is written to the PLC here.
    It runs for every HL1 loss, whatever the parent is doing: serve calls it before _parent_gone_soon has looked, so its log line makes no
    claim about the parent, and in the parent-gone path the parent-death STOP_REQ follows it (re-review of fix chain 2, item 3). The generation
    bump is not the first thing that refuses the CFG, RESOLVE and ACKRESTART jobs: from the moment the sidecar notes the loss, which can be up to
    one select period before the main thread gets here, queue_cfg, queue_verb, the two job runners, write_config and resolve_stale refuse by
    themselves (item 2 of that review)."""
    refused = 0
    if sc.link is not None:
        try:
            refused = sc.link.queue.refuse_all("link_down: HL1 to the server was lost while this request was queued, so nothing was written")
        except Exception as exc:
            log.warning("HL1 lost: the queue could not be refused (%s)", type(exc).__name__)
    try:
        sc.generation.bump("hl1_lost")
    except Exception as exc:
        log.warning("HL1 lost: the stop generation could not be moved (%s)", type(exc).__name__)
    log.warning("HL1 lost: %d queued request(s) refused, stop generation moved, heartbeat held", refused)


def _parent_gone_soon(sc, stdin_eof, grace=PARENT_GRACE_S):
    """True when the parent is gone now or within `grace` seconds: its process has ended, or stdin has reached end of file. The two close
    when the server dies, at about the moment its HL1 socket does, so the wait is short. Returns False after the grace with a live parent."""
    deadline = time.monotonic() + grace
    while True:
        if stdin_eof.is_set() or not parent_alive(sc.parent_pid):
            sc.note_parent_dead()
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.02)


def _bye_exit(sc, conn, writer, outbox):
    """BYE (section 7.3): DISARM through the queued writer, the flush, the close and the end of the workers, within one deadline of
    BYE_BUDGET_S (completion-pass item 22: the server kills the sidecar 1 s after its BYE, and a kill is not an orderly exit). Each step takes
    what is left. The threads are daemons, so a worker still blocked in a PLC request does not hold the process."""
    deadline = time.monotonic() + BYE_BUDGET_S
    if sc.link is not None:
        log.info("BYE: %s", sc.link.bye_disarm(deadline))
    _flush_and_close(conn, writer, sc, outbox, deadline)
    _stop_link(sc, deadline)
    return EXIT_BYE


def _parent_gone_stop(sc):
    """pending decision 16 (section 7.3): the parent is gone. While the cached armed flag is set the link writes STOP_REQ once, on #2 (see
    HeadLink.parent_death_stop for what that flag is). Nothing else is written. Without a link, or while the flag is clear, nothing is written."""
    if sc.link is None:
        return
    try:
        result = sc.link.parent_death_stop()
    except Exception as exc:
        result = "failed: %s" % (type(exc).__name__,)
    log.warning("parent gone (pending decision 16): %s", result)


def _stop_link(sc, deadline=None):
    if sc.link is not None:
        sc.link.stop_threads(deadline)


def _left(deadline, cap):
    """The time to give a step: `cap` seconds, or what is left of `deadline` (a time.monotonic() value) when that is less."""
    if deadline is None:
        return cap
    return max(0.0, min(cap, deadline - time.monotonic()))


def _close(conn, writer, sc, outbox=None):
    for box in (outbox, sc.outbox):
        if box is not None:
            box.close()
    if conn is not None:
        try:
            conn.close()
        except OSError:
            pass


def _flush_and_close(conn, writer, sc, outbox=None, deadline=None):
    for box in (outbox, sc.outbox):
        if box is not None:
            box.close()
    if writer is not None:
        writer.join(_left(deadline, BYE_FLUSH_S))
    if conn is not None:
        try:
            conn.close()
        except OSError:
            pass


def _stdin_lines(fd):
    """The lines of file descriptor `fd`, read with os.read. The buffered sys.stdin is not used: a daemon thread blocked in
    its readline holds that object's lock, and the interpreter then aborts at shutdown ("could not acquire lock ... at
    interpreter shutdown"). os.read holds no such lock.
    """
    buf = b""
    while True:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            chunk = b""
        if not chunk:
            if buf:
                yield buf
            return
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            yield line


def _stdin_reader(sc, fd, stdin_eof):
    """Reads the token, the first line on stdin. Then it waits: EOF on stdin means the parent is gone (section 2.2)."""
    lines = _stdin_lines(fd)
    first = next(lines, b"")
    text = first.decode("ascii", "replace").strip()
    if not sc.set_token(text):
        log.warning("stdin did not carry a 128-bit token")
    for _ in lines:
        pass
    stdin_eof.set()


def main(argv=None):
    started = time.monotonic()
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        log_path = setup_log(args.log_dir)
    except OSError as exc:
        sys.stderr.write("head_link_service: cannot open the log: %s\n" % exc)
        return EXIT_BIND
    log.info("start: mode %s, parent pid %d, root %s", args.mode, args.parent_pid, ROOT)
    try:
        plc_module = load_plc_link()
        log.info("plc_link loaded from %s", PLC_LINK_PATH)
    except Exception as exc:  # the server treats any failure here as a failed start
        log.error("plc_link did not load: %s", exc)
        sys.stderr.write("head_link_service: plc_link did not load: %s\n" % exc)
        return EXIT_NO_PLC_LINK
    sc = Sidecar(args.mode, args.parent_pid, clock=time.monotonic, abort_hold_ms=args.abort_hold_ms)
    sc.started_at = started
    log.info("abort hold %d ms (plc.abort_hold_ms)", args.abort_hold_ms)
    try:
        build_head_link(plc_module, sc, args.host, args.port)
    except Exception as exc:
        log.error("the head PLC link could not be built: %s", exc)
        sys.stderr.write("head_link_service: the head PLC link could not be built: %s\n" % exc)
        return EXIT_NO_PLC_LINK
    try:
        tcp_listen = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp_listen.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 0)
        tcp_listen.bind(("127.0.0.1", 0))
        tcp_listen.listen(1)
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", 0))
        # Review item 44: no SIO_UDP_CONNRESET here. This socket only receives, and Winsock reports WSAECONNRESET on a UDP socket that has SENT
        # to a port nothing listens on, so the condition cannot arise; serve() treats an OSError from recv as an empty datagram in any case.
        # (CPython's socket.ioctl takes only SIO_RCVALL, SIO_KEEPALIVE_VALS and SIO_LOOPBACK_FAST_PATH, so the code could not be issued here.)
    except OSError as exc:
        log.error("cannot bind 127.0.0.1: %s", exc)
        sys.stderr.write("head_link_service: cannot bind 127.0.0.1: %s\n" % exc)
        return EXIT_BIND
    tcp_port = tcp_listen.getsockname()[1]
    udp_port = udp.getsockname()[1]
    ready = "HL1 READY port=%d nudge=%d\n" % (tcp_port, udp_port)
    os.write(1, ready.encode("ascii"))
    # After READY, fd 1 is pointed at the null device. That closes the pipe the server reads, so no later write can fill it.
    # stdout and stderr then go to the log (section 2.2).
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, 1)
    os.close(devnull)
    stream = _LogStream()
    sys.stdout = stream
    sys.stderr = stream
    sys.__stdout__ = stream
    sys.__stderr__ = stream
    log.info("HL1 READY port=%d nudge=%d (log %s)", tcp_port, udp_port, log_path)

    stdin_eof = threading.Event()
    try:
        stdin_fd = sys.__stdin__.fileno()
    except (AttributeError, ValueError, OSError):
        stdin_fd = None
    if stdin_fd is None:
        stdin_eof.set()
    else:
        threading.Thread(target=_stdin_reader, args=(sc, stdin_fd, stdin_eof),
                         name="stdin-token", daemon=True).start()
    if sc.link is not None:
        sc.link.start()
    code = serve(sc, tcp_listen, udp, stdin_eof)
    log.info("exit %d: %s", code, sc.summary())
    for sock in (tcp_listen, udp):
        try:
            sock.close()
        except OSError:
            pass
    return code


if __name__ == "__main__":
    sys.exit(main())
