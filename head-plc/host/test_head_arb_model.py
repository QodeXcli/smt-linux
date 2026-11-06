#!/usr/bin/env python3
"""test_head_arb_model.py: the arbiter model checker of docs/HEAD-BACKEND.md section 5.3 (step S10).

A breadth-first search over the states reachable by the letters below. The arbiter is the real GantryArbiter class of
head_link_service.py, driven with a discrete clock (one tick is half a second, so the lease goes stale at 3 ticks and the
status at 1, as LEASE_TIMEOUT_S and STATUS_FRESH_S say). Around it is a small world: the PLC's axes 0 (a fitted nozzle) and 4
(nozzle 5, parked under plc), the gantry, the server's own view of its token, and the stop sources. Invariants I1 to I6 are
checked on every transition. Eleven mutants each remove one guard, and the test asserts which of them the search kills.

Combined review item 22 (2026-11-05, group sidecar) widened it. The server's belief in G (`tok_gepoch`) is now separate from the
arbiter's own `held`: the server drops its belief on every stop it runs and on a reset of its token state (the letter SERVER_RESET), while
the sidecar keeps G until a stop reaches it. The PLC can lose power (PLC_POR: counts invalid, fault set, no stop) and be homed again
(PLC_HOME); a lease can run out at once (LEASE_EXPIRE); the lease's `r8ok` varies; and the server's suspect mark on axis 0 varies. A
gantry start needs the SERVER's belief, and I1 reads the live PLC state (valid count at 0, not busy, no fault). I7 says the server never
believes it holds G when the arbiter does not, and I8 says a GRANT is never answered while a first-grant refusal holds, held or not. M13
puts the old behaviour back (a TOK while G is held answers GRANT without looking) and the search must kill it.

Stated gap, not modelled (docs/HEAD-BACKEND.md section 5.3): a PLC power-on inside the 300 ms for which the last axis snapshot is still
fresh. A grant, first or repeated, is judged on a snapshot that is up to 300 ms old, and a PLC that lost power inside that window is not seen
until the next read. PLC_POR is therefore enabled only when no fresh snapshot exists. It is also enabled only while the gantry is still and no
Z write is in the ledger, the queue or the air, so that it does not collide with the stop arrangement the rest of the model covers. A
second stated gap: it is also enabled only while the SERVER holds no grant. A server that holds G when the PLC loses power can start a gantry
move before its next STATUS shows the new BOOT_COUNT (it then stops, head_plc_fault); no sidecar rule closes that latency.

What is NOT modelled, so that nothing here reads as a claim about it:
  - the PLC's own STOP_LATCHED and count refusals (a write the host dispatches is taken as delivered);
  - the settle tick's length, the abort hold's length (both are ticks here), and the racking of Y1 against Y2;
  - partial-order reduction: the visited set alone bounds the search, and the state count is printed, not claimed smaller;
  - the letters of section 5.3 as the design names them: this file has 24, one per transition (a letter that the design
    names once is split where its directions, axes or outcomes differ), with the reductions in the module constants below.
Run from the repository root:  python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py'
"""
import collections
import importlib.util
import os
import sys
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
SCRIPT = os.path.join(ROOT, "head_link_service.py")


def _load_sidecar():
    if "head_link_service" in sys.modules:
        return sys.modules["head_link_service"]
    spec = importlib.util.spec_from_file_location("head_link_service", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules["head_link_service"] = module
    spec.loader.exec_module(module)
    return module


hl = _load_sidecar()
GantryArbiter = hl.GantryArbiter
ZAxes = hl.ZAxes
ZW_QUEUED, ZW_WRITTEN, ZW_ACKED, ZW_LOST = hl.ZW_QUEUED, hl.ZW_WRITTEN, hl.ZW_ACKED, hl.ZW_LOST

# ---- the model's constants ------------------------------------------------------------------------------------------------
TICK_S = 0.5               # one model tick; LEASE_TIMEOUT_S (1.5) is 3 ticks, STATUS_FRESH_S (0.3) is 1 tick
LEASE_CAP = 3              # ages past the thresholds are equal, so each is capped at its threshold (the state space stays finite): the lease is
SNAP_CAP = 1               # stale from 3 ticks (1.5 s), the snapshot from 1 tick (0.5 s over 0.3 s). Both were 4 before item 22, which kept
                           # states apart that no rule tells apart; the cap changes no verdict and removed about a third of the states.
AXES = (0, 4)              # 0: a fitted nozzle's Z; 4: nozzle 5's Z, parked under plc (R8)
PARKED = 4
FIT = (1 << 0) | (1 << 4)  # the fitted Z axes of the model's PLC
MAX_IDENT = 2              # Z submissions per path with the full alphabet. It was 3 before the letters of item 22 were added; they multiply the
                           # states by about 4, and the search would have gone from 5 s to 100 s a file. The S10 alphabet is still searched at 3.
MAX_IDENT_S10 = 3          # Z submissions per path with the S10 alphabet (the letters before item 22), so the earlier claim is kept
MAX_STOPS = 2              # stops issued per path, whether the sidecar saw them or not
HOLD_TICKS = 2             # the abort hold after the sidecar observes a stop, in ticks
DEPTH = 10                 # section 5.3: depth 10
BUDGET_S = 120.0           # section 5.3: the search fails past 120 s

AIDX = {0: 0, 4: 1}
NEW_LETTERS = (("LEASE_RENEW", False), ("LEASE_EXPIRE",), ("SERVER_RESET",), ("PLC_POR",), ("PLC_HOME",), ("SUSPECT", True), ("SUSPECT", False))
KILLED_ALONE = ("M1", "M2", "M3", "M6", "M7", "M8", "M9", "M10", "M11", "M13")
EQUIVALENT = ("M4", "M5")  # no counterexample alone: each is implied by another guard (SAFETY-RESIDUALS step S10, departures 9 and 12)
MUTANTS = KILLED_ALONE + EQUIVALENT
# A stated gap, not a guard and not a mutant. With it in `mut` the letter TOK is also enabled while a stop the server ran is still unread by
# the sidecar (the nudge was lost and the STOP_EPOCH has not been read, so up to one status poll). A grant made then is revoked, silently, when
# the sidecar reads the epoch, and the server keeps believing it holds G (I7). The server's own stop core drops its belief at the stop, so
# the interleaving needs a route that asks for G within that window; no route is known to, and nothing prevents it. The search finds it, and
# the test records that it does (docs/HEAD-BACKEND.md section 5.3, combined review item 22).
GAP_TOK_AFTER_UNREAD_STOP = "GAP_TOK_AFTER_UNREAD_STOP"

# The letters. A SUBMIT of a down move (target -1) is the server's Z-down gate (section 5.2): it is enabled only when the gantry
# is still and settled and no stop is unseen. An up move needs none of that.
LETTERS = (
    ("SUBMIT", 0, False), ("SUBMIT", 0, True), ("SUBMIT", 4, False), ("SUBMIT", 4, True),
    ("DISPATCH",), ("ANSWER_OK",), ("ANSWER_LOST",),
    ("MOVE_DONE", 0), ("MOVE_DONE", 4),
    ("TOK",), ("REL",),
    ("GANTRY_START",), ("GANTRY_ARRIVE",), ("SETTLE",),
    ("STOP_NUDGED",), ("STOP_LOST",), ("OBSERVE_EPOCH",),
    ("READ_STATUS",), ("LEASE_RENEW", True), ("LEASE_RENEW", False), ("LEASE_EXPIRE",), ("LINK_UP",), ("LINK_DROP",),
    ("TICK",), ("ABORT_CLEAR", 0), ("ABORT_CLEAR", 4),
    ("SERVER_RESET",), ("PLC_POR",), ("PLC_HOME",), ("SUSPECT", True), ("SUSPECT", False),
)

S10_LETTERS = tuple(l for l in LETTERS if l not in NEW_LETTERS)

# ---- the state -------------------------------------------------------------------------------------------------------
# snap: None, or ((axis, count_valid, count, busy, aborted, done), ...) for both axes, read at snap_age ticks ago.
# items: ((ident, axes, gepoch, state, seq), ...), the arbiter's ledger.
# pending: ((ident, seq, axis), ...), the writes dispatched and not yet answered, oldest first.
# queue: ((ident, axis, target, gepoch, stop_gen, nudges, epochs), ...), the admitted Z moves not yet dispatched, oldest first.
# axes: one (count, count_valid, busy, target, aborted, done, seq) per entry of AXES.
# held, gepoch, link_up, snap_done_seq: the arbiter's own fields. tok_gepoch: the gepoch the server was granted, None when the server
# does not believe it holds G (server_held is `tok_gepoch is not None`; it is dropped by a stop the server runs and by SERVER_RESET).
# fault: the PLC's FAULT flag. snap_fault: the flag in the arbiter's snapshot. r8ok: the declaration in the last lease. suspect: the
# server's suspect mark on axis 0.
# moving, settled: the gantry. hold: abort-hold ticks left. unseen: a stop was issued and the sidecar has not read it.
# nudges, epochs: stops the sidecar has observed by nudge and by STOP_EPOCH. stops: stops issued. stop_gen: the sidecar's own
# generation, which moves on each observed stop (the queue checks it at dispatch).
STATE_FIELDS = ("held gepoch link_up snap snap_done_seq snap_age lease_age tok_gepoch items pending queue axes done_seq "
                "next_seq moving settled hold unseen nudges epochs stops stop_gen next_ident fault snap_fault r8ok suspect")
State = collections.namedtuple("State", STATE_FIELDS)


def initial():
    homed = (0, True, False, None, False, False, 0)
    return State(held=False, gepoch=0, link_up=False, snap=None, snap_done_seq=0, snap_age=None, lease_age=None,
                 tok_gepoch=None, items=(), pending=(), queue=(), axes=(homed, homed), done_seq=0, next_seq=1,
                 moving=False, settled=True, hold=0, unseen=False, nudges=0, epochs=0, stops=0, stop_gen=0, next_ident=1,
                 fault=False, snap_fault=False, r8ok=True, suspect=False)


class _Arbiter(GantryArbiter):
    """The real arbiter, with one guard removed by a mutant. Each override hides or rewrites exactly the state that guard reads, and
    calls the real method, so every other check is the real one."""

    def __init__(self, mut):
        super().__init__()
        self.mut = mut

    def grant(self, now):
        if "M13" in self.mut and self.held:
            return ("GRANT", self.gepoch, "", None)     # M13: the old behaviour (review item 5): a TOK while G is held is answered at once
        kill = set()
        if "M1" in self.mut:
            kill.add(ZW_QUEUED)
        if "M2" in self.mut:
            kill |= {ZW_WRITTEN, ZW_ACKED, ZW_LOST}
        if not kill:
            return super().grant(now)
        saved = self.items
        self.items = {i: it for i, it in saved.items() if it.state not in kill}
        try:
            return super().grant(now)
        finally:
            self.items = saved

    def admit(self, ident, axes):
        if "M3" not in self.mut:
            return super().admit(ident, axes)
        held, self.held = self.held, False
        try:
            return super().admit(ident, axes)
        finally:
            self.held = held

    def dispatch_refusal(self, zaxes):
        if "M4" in self.mut:
            zaxes.gepoch = self.gepoch          # the gepoch check cannot fail: the move carries the current one
        return super().dispatch_refusal(zaxes)

    def on_stop(self):
        if "M12" not in self.mut:
            return super().on_stop()
        snap, at = self.snap, self.snap_at      # M12: the pre-stop snapshot is kept, as it was before departure 11
        super().on_stop()
        self.snap, self.snap_at = snap, at


def _arbiter(s, mut):
    arb = _Arbiter(mut)
    arb.held = s.held
    arb.gepoch = s.gepoch
    arb.link_up = s.link_up
    if s.snap is not None:
        arb.snap = {a: (cv, cnt, busy, ab, done) for (a, cv, cnt, busy, ab, done) in s.snap}
    arb.snap_done_seq = s.snap_done_seq
    arb.snap_at = None if s.snap_age is None else -s.snap_age * TICK_S
    arb.lease_at = None if s.lease_age is None else -s.lease_age * TICK_S
    arb.fit = FIT
    arb.r8ok = s.r8ok
    arb.suspect = 1 if s.suspect else 0
    arb.snap_fault = s.snap_fault
    for ident, axes, gepoch, state, seq in s.items:
        item = hl.ZItem(ident, axes, gepoch)
        item.state = state
        item.seq = seq
        arb.items[ident] = item
    return arb


def _with_arbiter(s, arb, **changes):
    """The state after an arbiter call: its fields, and the model's own changes. The snapshot is the arbiter's: a stop drops it."""
    items = tuple(sorted((i, it.axes, it.gepoch, it.state, it.seq) for i, it in arb.items.items()))
    fields = dict(held=arb.held, gepoch=arb.gepoch, link_up=arb.link_up, items=items, snap_done_seq=arb.snap_done_seq)
    if arb.snap_at is None:
        fields.update(snap=None, snap_age=None, snap_fault=False)
    else:
        fields.update(snap=tuple(sorted((a,) + tuple(v) for a, v in arb.snap.items())), snap_fault=arb.snap_fault)
    fields.update(changes)
    return s._replace(**fields)


def _set_axis(s, axis, **changes):
    idx = AIDX[axis]
    names = ("count", "count_valid", "busy", "target", "aborted", "done", "seq")
    cur = dict(zip(names, s.axes[idx]))
    cur.update(changes)
    axes = list(s.axes)
    axes[idx] = tuple(cur[n] for n in names)
    return tuple(axes)


def _stop_world(s):
    """The PLC's side of a stop: moving axes are aborted, lose COUNT_VALID and stop; the gantry stops."""
    axes = list(s.axes)
    for idx, (count, cv, busy, target, aborted, done, seq) in enumerate(axes):
        if busy:
            axes[idx] = (count, False, False, None, True, done, seq)
    return dict(axes=tuple(axes), moving=False, settled=False)


def _sidecar_stop(arb, s):
    """The sidecar observes a stop: the arbiter's generation bump (revoke G, empty the ledger, drop the snapshot), the queue and the
    pending writes go with it, the stop generation moves, and the abort hold starts.
    The model takes a stop by its effect and not by its source. The sources of StopGeneration.bump in head_link_service.py are the STOPPED
    line ("hl1"), the UDP nudge, the advance of the STOP_EPOCH, send_stop() and, since the regression review rank 2, every loss of HL1,
    whatever the parent is doing ("hl1_lost", in _hl1_lost_hold; it was worded "with the parent alive" until the re-review of fix chain 2,
    item 3). All of them end in arbiter.on_stop() and the drop of the queue, so one more source is not a new letter. Neither the beat
    condition hl1_lost nor the CFG, RESOLVE and ACKRESTART jobs that the sidecar refuses from the moment it notes the loss (re-review item 2)
    is modelled: the model has no heartbeat, no job queue of the link worker and no link_lost."""
    arb.on_stop()
    return dict(queue=(), pending=(), stop_gen=s.stop_gen + 1, hold=HOLD_TICKS)


def _violations(s):
    """The state invariants, checked on every state: I1 on the live PLC state (not the arbiter's snapshot), and I7."""
    out = []
    if s.moving:
        count, cv, busy = s.axes[0][0], s.axes[0][1], s.axes[0][2]
        if not (cv and count == 0 and not busy) or s.fault:
            out.append("I1: the gantry moves while a non-parked Z is not z_homed")
        if s.items:
            out.append("I1: the gantry moves while a Z move is in the ledger")
    if s.tok_gepoch is not None and not (s.held and s.tok_gepoch == s.gepoch):
        out.append("I7: the server believes it holds G and the arbiter does not")
    return out


def step(s, letter, mut, max_ident=None):
    """The successor of s under one letter and the violations the transition shows, as (state, [names]). None when the letter is not
    enabled in s. The transitions of the honest arbiter are the ones with no mutant named."""
    kind = letter[0]
    if kind == "SUBMIT":
        axis, down = letter[1], letter[2]
        if s.next_ident > (MAX_IDENT if max_ident is None else max_ident):
            return None
        if down and not (s.settled and not s.moving and not s.unseen):
            return None                                   # section 5.2: the Z-down gate
        ident = s.next_ident
        target = -1 if down else 0
        if not s.link_up:
            return s._replace(next_ident=ident + 1), []   # refused link_down before admission
        arb = _arbiter(s, mut)
        why, zaxes = arb.admit(ident, {axis: (target, 1000, 20000)})
        if why:
            return s._replace(next_ident=ident + 1), []   # refused token at receipt; nothing admitted
        queue = s.queue + ((ident, axis, target, zaxes.gepoch, s.stop_gen, s.nudges, s.epochs),)
        return _with_arbiter(s, arb, queue=queue, next_ident=ident + 1), []

    if kind == "DISPATCH":
        if not s.queue:
            return None
        ident, axis, target, gepoch, stop_gen, nudges, epochs = s.queue[0]
        count, cv, busy, _tgt, aborted, done, _seq = s.axes[AIDX[axis]]
        arb = _arbiter(s, mut)
        refusal = ""
        if not s.link_up:
            refusal = "link_down"
        elif axis == PARKED and "M11" not in mut:
            refusal = "r8"
        elif stop_gen != s.stop_gen and "M5" not in mut:
            refusal = "stop"
        elif (s.lease_age is None or s.lease_age >= 3) and "M7" not in mut:
            refusal = "lease"
        elif busy and "M8" not in mut:
            refusal = "busy"
        elif aborted and s.hold > 0 and "M9" not in mut:
            refusal = "abort_hold"
        else:
            zaxes = ZAxes({axis: (target, 1000, 20000)})
            zaxes.ident = ident
            zaxes.gepoch = gepoch
            refusal = arb.dispatch_refusal(zaxes)
        if refusal:
            arb.settle(ident, "REFUSED")
            return _with_arbiter(s, arb, queue=s.queue[1:]), []
        # The write goes to the PLC. The dispatch-time invariants are checked on the state the write meets.
        viol = []
        if target == -1 and (s.moving or s.held):
            viol.append("I2: a Z-down write goes while the gantry moves or G is held")
        if busy:
            viol.append("I3: a write goes to an axis whose BUSY flag is set")
        if aborted and s.hold > 0:
            viol.append("I3: a write goes to an aborted axis inside its hold")
        if nudges != s.nudges or epochs != s.epochs:
            viol.append("I4: a write admitted before an observed stop goes after it")
        if s.lease_age is None or s.lease_age >= 3:
            viol.append("I5: a motion write goes under a stale lease")
        if axis == PARKED:
            viol.append("I6: a write goes to the parked axis")
        seq = s.next_seq
        axes = _set_axis(s, axis, busy=True, target=target, done=False, seq=seq)
        pending = s.pending + ((ident, seq, axis),)
        return _with_arbiter(s, arb, queue=s.queue[1:], pending=pending, axes=axes, next_seq=seq + 1), viol

    if kind in ("ANSWER_OK", "ANSWER_LOST"):
        if not s.pending:
            return None
        ident, seq, _axis = s.pending[0]
        arb = _arbiter(s, mut)
        if ident not in arb.items:
            return None
        if kind == "ANSWER_OK":
            arb.settle(ident, "ACCEPTED", seq)
        else:
            arb.settle(ident, "UNCONFIRMED")
        return _with_arbiter(s, arb, pending=s.pending[1:]), []

    if kind == "MOVE_DONE":
        axis = letter[1]
        count, cv, busy, target, aborted, done, seq = s.axes[AIDX[axis]]
        if not busy:
            return None
        axes = _set_axis(s, axis, count=target, busy=False, target=None, done=True)
        return s._replace(axes=axes, done_seq=seq), []

    if kind == "TOK":
        if s.unseen and GAP_TOK_AFTER_UNREAD_STOP not in mut:
            return None                                   # the server does not ask for G while a stop it ran is unread (see GAP_ below)
        arb = _arbiter(s, mut)
        first_grant_refusal = GantryArbiter._refusal(arb, 0)[0]       # what a first grant would be refused for, now
        verb, gepoch, _why, _ax = arb.grant(0)
        viol = []
        if verb == "GRANT" and first_grant_refusal:
            viol.append("I8: a GRANT was answered while a first-grant refusal (%s) holds (G held: %s)" % (first_grant_refusal, s.held))
        tok = gepoch if verb == "GRANT" else s.tok_gepoch
        return _with_arbiter(s, arb, tok_gepoch=tok), viol

    if kind == "REL":
        if not s.held or s.tok_gepoch is None:
            return None                                   # the server releases only a grant it believes it holds
        if "M10" not in mut and (s.moving or not s.settled):
            return None                                   # the server releases only once the gantry is idle and settled
        arb = _arbiter(s, mut)
        if not arb.release(s.tok_gepoch, True):
            return None
        return _with_arbiter(s, arb, tok_gepoch=None), []

    if kind == "GANTRY_START":
        if not (s.tok_gepoch is not None and not s.moving and s.link_up and not s.unseen and not s.suspect):
            return None                                   # the server starts a gantry move only on its own belief in G, with no stop unread
                                                          # and no suspect mark of its own on a Z it has
        return s._replace(moving=True, settled=False), []

    if kind == "GANTRY_ARRIVE":
        if not s.moving:
            return None
        return s._replace(moving=False), []

    if kind == "SETTLE":
        if s.moving or s.settled:
            return None
        return s._replace(settled=True), []

    if kind in ("STOP_NUDGED", "STOP_LOST"):
        if s.stops >= MAX_STOPS:
            return None
        if kind == "STOP_LOST":
            if s.unseen:
                return None
            return s._replace(**_stop_world(s), unseen=True, stops=s.stops + 1, tok_gepoch=None), []
        arb = _arbiter(s, mut)
        world = _stop_world(s)
        changes = _sidecar_stop(arb, s)
        return _with_arbiter(s, arb, **dict(world, **changes), unseen=False, nudges=s.nudges + 1, stops=s.stops + 1,
                             tok_gepoch=None), []

    if kind == "OBSERVE_EPOCH":
        if not s.unseen:
            return None
        arb = _arbiter(s, mut)
        if "M6" in mut:
            return s._replace(unseen=False, epochs=s.epochs + 1), []   # the STOP_EPOCH advance is seen, and the generation is not bumped
        changes = _sidecar_stop(arb, s)
        return _with_arbiter(s, arb, **changes, unseen=False, epochs=s.epochs + 1), []

    if kind == "READ_STATUS":
        if not s.link_up:
            return None
        snap = tuple((a, cv, cnt, busy, ab, done) for a, (cnt, cv, busy, _t, ab, done, _s) in zip(AXES, s.axes))
        arb = _arbiter(s, mut)
        arb.note_status(0, {a: (cv, cnt, busy, ab, done) for (a, cv, cnt, busy, ab, done) in snap}, s.fault, s.done_seq)
        return _with_arbiter(s, arb, snap=snap, snap_age=0, snap_done_seq=s.done_seq, snap_fault=s.fault), []

    if kind == "LEASE_RENEW":
        arb = _arbiter(s, mut)
        arb.note_lease(0, FIT, letter[1])
        return _with_arbiter(s, arb, lease_age=0, r8ok=letter[1]), []

    if kind == "LEASE_EXPIRE":
        if s.lease_age is None or s.lease_age >= LEASE_CAP:
            return None
        return s._replace(lease_age=LEASE_CAP), []              # the lease runs out at once, G held or not

    if kind == "SERVER_RESET":
        if s.tok_gepoch is None:
            return None
        return s._replace(tok_gepoch=None), []            # Reset-GantryTokenState: the server forgets its grant; the sidecar does not

    if kind == "PLC_POR":
        # A PLC that lost power: every count invalid, FAULT set, nothing aborted, no stop. Enabled only while no fresh snapshot exists (the
        # first stated gap above), the gantry is still, no Z write is anywhere in the arrangement, and the SERVER does not believe it holds G.
        # The last condition is the second stated gap: a server that holds a grant when the PLC loses power can start a gantry move before the
        # next STATUS read shows the new BOOT_COUNT, at which the server stops (head_plc_fault). Nothing in the sidecar can close that
        # latency, and the model does not claim it does. The arbiter may still hold G (the server may have reset): that is item 5's case.
        if s.moving or s.items or s.queue or s.pending or (s.snap_age is not None and s.snap_age < 1) or s.tok_gepoch is not None:
            return None
        if s.fault and not any(a[1] for a in s.axes):
            return None
        axes = tuple((0, False, False, None, False, False, a[6]) for a in s.axes)
        return s._replace(axes=axes, fault=True), []

    if kind == "PLC_HOME":
        # The operator's declared zero on the axes whose count is invalid (SET_COUNT 0), and the fault cleared (CLEAR_FAULT).
        if s.moving or s.items or s.queue or s.pending or not (s.fault or not all(a[1] for a in s.axes)):
            return None
        axes = tuple((a[0], True, a[2], a[3], a[4], a[5], a[6]) if a[1] else (0, True, False, None, a[4], a[5], a[6]) for a in s.axes)
        return s._replace(axes=axes, fault=False), []

    if kind == "SUSPECT":
        if s.suspect == letter[1] or s.moving:
            return None
        return s._replace(suspect=letter[1]), []

    if kind == "LINK_UP":
        if s.link_up:
            return None
        arb = _arbiter(s, mut)
        arb.set_link(True)
        return _with_arbiter(s, arb), []

    if kind == "LINK_DROP":
        if not s.link_up:
            return None
        arb = _arbiter(s, mut)
        arb.set_link(False)
        return _with_arbiter(s, arb), []

    if kind == "TICK":
        lease = s.lease_age if s.lease_age is None else min(s.lease_age + 1, LEASE_CAP)
        snap_age = s.snap_age if s.snap_age is None else min(s.snap_age + 1, SNAP_CAP)
        return s._replace(lease_age=lease, snap_age=snap_age, hold=max(s.hold - 1, 0)), []

    if kind == "ABORT_CLEAR":
        axis = letter[1]
        if s.hold > 0 or not s.axes[AIDX[axis]][4]:
            return None
        return s._replace(axes=_set_axis(s, axis, aborted=False)), []

    raise ValueError("unknown letter %r" % (letter,))


def _path(parent, s):
    out = []
    while parent[s] is not None:
        s, letter = parent[s]
        out.append(letter)
    out.reverse()
    return out


def explore(mut=frozenset(), depth=DEPTH, budget_s=BUDGET_S, letters=None, max_ident=None):
    """The breadth-first search. Returns a dict: violations (names, empty when none), path (letters to the first violation, or None),
    states (distinct states seen), depth (the depth reached), seconds, used (the letters that were enabled somewhere). Raises
    RuntimeError past budget_s."""
    start = initial()
    parent = {start: None}
    frontier = [start]
    t0 = time.monotonic()
    reached = 0
    used = set()
    for level in range(depth):
        nxt = []
        for s in frontier:
            for letter in (LETTERS if letters is None else letters):
                res = step(s, letter, mut, max_ident)
                if res is None:
                    continue
                used.add(letter)
                ns, viol = res
                viol = viol + _violations(ns)
                if viol:
                    return {"violations": viol, "path": _path(parent, s) + [letter], "states": len(parent),
                            "depth": level + 1, "seconds": time.monotonic() - t0, "used": used}
                if ns in parent:
                    continue
                parent[ns] = (s, letter)
                nxt.append(ns)
        reached = level + 1
        if time.monotonic() - t0 > budget_s:
            raise RuntimeError("the model search passed its %.0f s budget at depth %d with %d states" % (budget_s, reached, len(parent)))
        frontier = nxt
        if not frontier:
            break
    return {"violations": [], "path": None, "states": len(parent), "depth": reached, "seconds": time.monotonic() - t0, "used": used}


class ArbiterModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.baseline = explore()

    def test_the_honest_arbiter_has_no_counterexample_to_depth_ten(self):
        r = self.baseline
        sys.stderr.write("\n  arbiter model: %d states to depth %d in %.1f s, no counterexample\n" % (
            r["states"], r["depth"], r["seconds"]))
        self.assertEqual(r["violations"], [], "%s after %s" % (r["violations"], r["path"]))
        self.assertGreater(r["states"], 1000, "the search must explore more than a trivial state space")
        self.assertLess(r["seconds"], BUDGET_S)

    def test_each_guard_removed_alone_is_killed_by_a_counterexample(self):
        for m in KILLED_ALONE:
            with self.subTest(mutant=m):
                r = explore(frozenset([m]))
                self.assertTrue(r["violations"], "%s survived" % m)
                self.assertTrue(r["path"], "%s has no counterexample path" % m)

    def test_the_two_equivalent_guards_survive_alone_as_recorded(self):
        # M4 (the gepoch check at dispatch) and M5 (the stop-generation check at dispatch) cannot fail while the grant and the stop
        # keep their own checks: a live ledger entry always carries the current gepoch and stop generation, because the grant needs an
        # empty ledger and every observed stop empties it. These are owner review items (SAFETY-RESIDUALS, step S10, departures 9 and 12).
        for m in EQUIVALENT:
            with self.subTest(mutant=m):
                r = explore(frozenset([m]))
                self.assertEqual(r["violations"], [], "%s now has a counterexample: %s" % (m, r["path"]))

    def test_a_grant_after_a_stop_needs_a_status_read_after_it(self):
        # Departure 11 (SAFETY-RESIDUALS step S10): the model found a grant on the snapshot read before a stop, and on_stop now drops it.
        # M12 puts the old behaviour back, and the search must find the counterexample it allowed.
        r = explore(frozenset(["M12"]))
        self.assertTrue(r["violations"], "M12 (the pre-stop snapshot kept) survived")
        self.assertIn(("STOP_NUDGED",), r["path"])

    def test_the_s10_alphabet_is_still_clean_at_three_submissions(self):
        # The letters before item 22, with the earlier bound of three Z submissions per path: the claim of step S10 is kept.
        r = explore(letters=S10_LETTERS, max_ident=MAX_IDENT_S10)
        sys.stderr.write("\n  arbiter model, S10 alphabet (%d letters), %d submissions: %d states in %.1f s, no counterexample\n" % (
            len(S10_LETTERS), MAX_IDENT_S10, r["states"], r["seconds"]))
        self.assertEqual(r["violations"], [], "%s after %s" % (r["violations"], r["path"]))
        self.assertGreater(r["states"], 1000)

    def test_every_letter_is_enabled_somewhere_in_the_honest_search(self):
        # A letter that is never enabled would make the search look wider than it is (PLC_POR has several conditions). Axis 4 is the parked
        # nozzle's: no write reaches it while the R8 guard holds, so it never moves, and those two letters exist for mutant M11 only.
        only_for_m11 = {("MOVE_DONE", 4), ("ABORT_CLEAR", 4)}
        self.assertEqual(sorted(set(LETTERS) - only_for_m11 - self.baseline["used"]), [])
        self.assertEqual(sorted(only_for_m11 & self.baseline["used"]), [])

    def test_the_old_behaviour_of_item_5_is_killed_by_the_search(self):
        # M13: a TOK while G is held is answered GRANT without looking. I8 (a GRANT while a first-grant refusal holds) names it.
        r = explore(frozenset(["M13"]))
        self.assertTrue(r["violations"], "M13 survived")
        self.assertTrue(r["violations"][0].startswith(("I8", "I1")), r["violations"])
        self.assertIn(("TOK",), r["path"])

    def test_the_divergence_path_of_item_5_is_denied_by_the_honest_arbiter_and_granted_by_m13(self):
        # G granted; the server forgets it (SERVER_RESET) while the sidecar keeps G; the PLC loses power (counts invalid, FAULT, no stop);
        # the server asks again. The honest arbiter answers DENY (its snapshot is stale), so the server never believes it holds G and the
        # gantry does not start. M13 answers GRANT, and the gantry starts on a PLC whose Z counts are invalid (I1, on the live PLC state).
        path = [("LEASE_RENEW", True), ("LINK_UP",), ("READ_STATUS",), ("TOK",), ("SERVER_RESET",), ("TICK",), ("PLC_POR",), ("TOK",),
                ("GANTRY_START",)]
        honest = self.replay(path, frozenset())
        self.assertEqual([viol for _l, _en, viol in honest if viol], [])
        self.assertEqual(honest[-1][1], False, "the honest arbiter denied the TOK, so a gantry start is not enabled")
        m13 = self.replay(path, frozenset(["M13"]))
        self.assertTrue(m13[-1][1])
        self.assertTrue(any("I1" in v for v in m13[-1][2]), m13[-1])

    @staticmethod
    def replay(path, mut):
        s, out = initial(), []
        for letter in path:
            res = step(s, letter, mut)
            if res is None:
                out.append((letter, False, []))
                continue
            s, viol = res
            out.append((letter, True, viol + _violations(s)))
        return out

    def test_a_tok_after_an_unread_stop_is_the_recorded_gap_and_the_search_finds_it(self):
        # The gap named at GAP_TOK_AFTER_UNREAD_STOP. If this stops finding it, a rule closed the gap: update section 5.3 of the design.
        r = explore(frozenset([GAP_TOK_AFTER_UNREAD_STOP]))
        self.assertTrue(r["violations"], "the recorded gap is no longer found")
        self.assertTrue(r["violations"][0].startswith("I7"), r["violations"])
        self.assertIn(("OBSERVE_EPOCH",), r["path"])

    def test_the_kill_list_names_every_mutant_once(self):
        self.assertEqual(sorted(MUTANTS), sorted(set(MUTANTS)))
        self.assertEqual(len(MUTANTS), 12)             # M1 to M11 and M13; M12 (departure 11) is an extra and has its own test


if __name__ == "__main__":
    unittest.main()
