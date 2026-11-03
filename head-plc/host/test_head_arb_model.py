#!/usr/bin/env python3
"""test_head_arb_model.py: the arbiter model checker of docs/HEAD-BACKEND.md section 5.3 (step S10).

A breadth-first search over the states reachable by the letters below. The arbiter is the real GantryArbiter class of
head_link_service.py, driven with a discrete clock (one tick is half a second, so the lease goes stale at 3 ticks and the
status at 1, as LEASE_TIMEOUT_S and STATUS_FRESH_S say). Around it is a small world: the PLC's axes 0 (a fitted nozzle) and 4
(nozzle 5, parked under plc), the gantry, the server's own view of its token, and the stop sources. Invariants I1 to I6 are
checked on every transition. Eleven mutants each remove one guard, and the test asserts which of them the search kills.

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
CAP = 4                    # ages past the thresholds are equal, so they are capped here (the state space stays finite)
AXES = (0, 4)              # 0: a fitted nozzle's Z; 4: nozzle 5's Z, parked under plc (R8)
PARKED = 4
FIT = (1 << 0) | (1 << 4)  # the fitted Z axes of the model's PLC
MAX_IDENT = 3              # Z submissions per path
MAX_STOPS = 2              # stops issued per path, whether the sidecar saw them or not
HOLD_TICKS = 2             # the abort hold after the sidecar observes a stop, in ticks
DEPTH = 10                 # section 5.3: depth 10
BUDGET_S = 120.0           # section 5.3: the search fails past 120 s

AIDX = {0: 0, 4: 1}
KILLED_ALONE = ("M1", "M2", "M3", "M6", "M7", "M8", "M9", "M10", "M11")
EQUIVALENT = ("M4", "M5")  # no counterexample alone: each is implied by another guard (SAFETY-RESIDUALS step S10, departures 9 and 12)
MUTANTS = KILLED_ALONE + EQUIVALENT

# The letters. A SUBMIT of a down move (target -1) is the server's Z-down gate (section 5.2): it is enabled only when the gantry
# is still and settled and no stop is unseen. An up move needs none of that.
LETTERS = (
    ("SUBMIT", 0, False), ("SUBMIT", 0, True), ("SUBMIT", 4, False), ("SUBMIT", 4, True),
    ("DISPATCH",), ("ANSWER_OK",), ("ANSWER_LOST",),
    ("MOVE_DONE", 0), ("MOVE_DONE", 4),
    ("TOK",), ("REL",),
    ("GANTRY_START",), ("GANTRY_ARRIVE",), ("SETTLE",),
    ("STOP_NUDGED",), ("STOP_LOST",), ("OBSERVE_EPOCH",),
    ("READ_STATUS",), ("LEASE_RENEW",), ("LINK_UP",), ("LINK_DROP",),
    ("TICK",), ("ABORT_CLEAR", 0), ("ABORT_CLEAR", 4),
)

# ---- the state -------------------------------------------------------------------------------------------------------
# snap: None, or ((axis, count_valid, count, busy, aborted, done), ...) for both axes, read at snap_age ticks ago.
# items: ((ident, axes, gepoch, state, seq), ...), the arbiter's ledger.
# pending: ((ident, seq, axis), ...), the writes dispatched and not yet answered, oldest first.
# queue: ((ident, axis, target, gepoch, stop_gen, nudges, epochs), ...), the admitted Z moves not yet dispatched, oldest first.
# axes: one (count, count_valid, busy, target, aborted, done, seq) per entry of AXES.
# held, gepoch, link_up, snap_done_seq: the arbiter's own fields. tok_gepoch: the gepoch the server was granted.
# moving, settled: the gantry. hold: abort-hold ticks left. unseen: a stop was issued and the sidecar has not read it.
# nudges, epochs: stops the sidecar has observed by nudge and by STOP_EPOCH. stops: stops issued. stop_gen: the sidecar's own
# generation, which moves on each observed stop (the queue checks it at dispatch).
STATE_FIELDS = ("held gepoch link_up snap snap_done_seq snap_age lease_age tok_gepoch items pending queue axes done_seq "
                "next_seq moving settled hold unseen nudges epochs stops stop_gen next_ident")
State = collections.namedtuple("State", STATE_FIELDS)


def initial():
    homed = (0, True, False, None, False, False, 0)
    return State(held=False, gepoch=0, link_up=False, snap=None, snap_done_seq=0, snap_age=None, lease_age=None,
                 tok_gepoch=None, items=(), pending=(), queue=(), axes=(homed, homed), done_seq=0, next_seq=1,
                 moving=False, settled=True, hold=0, unseen=False, nudges=0, epochs=0, stops=0, stop_gen=0, next_ident=1)


class _Arbiter(GantryArbiter):
    """The real arbiter, with one guard removed by a mutant. Each override hides or rewrites exactly the state that guard reads, and
    calls the real method, so every other check is the real one."""

    def __init__(self, mut):
        super().__init__()
        self.mut = mut

    def grant(self, now):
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
    arb.r8ok = True
    arb.suspect = 0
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
        fields.update(snap=None, snap_age=None)
    else:
        fields.update(snap=tuple(sorted((a,) + tuple(v) for a, v in arb.snap.items())))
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
    pending writes go with it, the stop generation moves, and the abort hold starts."""
    arb.on_stop()
    return dict(queue=(), pending=(), stop_gen=s.stop_gen + 1, hold=HOLD_TICKS)


def _violations(s):
    """The state invariant (I1), checked on every state."""
    out = []
    if s.moving:
        count, cv, busy = s.axes[0][0], s.axes[0][1], s.axes[0][2]
        if not (cv and count == 0 and not busy):
            out.append("I1: the gantry moves while a non-parked Z is not z_homed")
        if s.items:
            out.append("I1: the gantry moves while a Z move is in the ledger")
    return out


def step(s, letter, mut):
    """The successor of s under one letter and the violations the transition shows, as (state, [names]). None when the letter is not
    enabled in s. The transitions of the honest arbiter are the ones with no mutant named."""
    kind = letter[0]
    if kind == "SUBMIT":
        axis, down = letter[1], letter[2]
        if s.next_ident > MAX_IDENT:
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
        arb = _arbiter(s, mut)
        verb, gepoch, _why, _ax = arb.grant(0)
        tok = gepoch if verb == "GRANT" else s.tok_gepoch
        return _with_arbiter(s, arb, tok_gepoch=tok), []

    if kind == "REL":
        if not s.held or s.tok_gepoch is None:
            return None
        if "M10" not in mut and (s.moving or not s.settled):
            return None                                   # the server releases only once the gantry is idle and settled
        arb = _arbiter(s, mut)
        if not arb.release(s.tok_gepoch, True):
            return None
        return _with_arbiter(s, arb), []

    if kind == "GANTRY_START":
        if not (s.held and not s.moving and s.link_up and not s.unseen):
            return None                                   # the server starts a gantry move only under G and with no stop unread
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
            return s._replace(**_stop_world(s), unseen=True, stops=s.stops + 1), []
        arb = _arbiter(s, mut)
        world = _stop_world(s)
        changes = _sidecar_stop(arb, s)
        return _with_arbiter(s, arb, **dict(world, **changes), unseen=False, nudges=s.nudges + 1, stops=s.stops + 1), []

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
        arb.note_status(0, {a: (cv, cnt, busy, ab, done) for (a, cv, cnt, busy, ab, done) in snap}, False, s.done_seq)
        return _with_arbiter(s, arb, snap=snap, snap_age=0, snap_done_seq=s.done_seq), []

    if kind == "LEASE_RENEW":
        arb = _arbiter(s, mut)
        arb.note_lease(0, FIT, True)
        return _with_arbiter(s, arb, lease_age=0), []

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
        lease = s.lease_age if s.lease_age is None else min(s.lease_age + 1, CAP)
        snap_age = s.snap_age if s.snap_age is None else min(s.snap_age + 1, CAP)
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


def explore(mut=frozenset(), depth=DEPTH, budget_s=BUDGET_S):
    """The breadth-first search. Returns a dict: violations (names, empty when none), path (letters to the first violation, or None),
    states (distinct states seen), depth (the depth reached), seconds. Raises RuntimeError past budget_s."""
    start = initial()
    parent = {start: None}
    frontier = [start]
    t0 = time.monotonic()
    reached = 0
    for level in range(depth):
        nxt = []
        for s in frontier:
            for letter in LETTERS:
                res = step(s, letter, mut)
                if res is None:
                    continue
                ns, viol = res
                viol = viol + _violations(ns)
                if viol:
                    return {"violations": viol, "path": _path(parent, s) + [letter], "states": len(parent),
                            "depth": level + 1, "seconds": time.monotonic() - t0}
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
    return {"violations": [], "path": None, "states": len(parent), "depth": reached, "seconds": time.monotonic() - t0}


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

    def test_the_kill_list_names_every_mutant_once(self):
        self.assertEqual(sorted(MUTANTS), sorted(set(MUTANTS)))
        self.assertEqual(len(MUTANTS), 11)


if __name__ == "__main__":
    unittest.main()
