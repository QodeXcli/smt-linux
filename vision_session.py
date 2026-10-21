"""
Calibration sessions for the 0201 accuracy work (plan0201, commit C4): the motion plan as data,
the measurement taken at each of its stops, the verdict on the result, and the store of
immutable, content-addressed calibration records.

What a session is
-----------------
A session PLANS a calibration and never performs it. Its plan is a list of ops that the console
page (webui/index.html, commit C5) executes one at a time through the PS server, after hamed has
approved the whole envelope in one confirm dialog with his hand on the E-stop:

    {op:"moveto", x, y}            {op:"z", nozzle, mm}        {op:"r", nozzle, steps}
    {op:"wait", ms}                {op:"light", cam:"upper"|"lower", state:1}
    {op:"ask", fa}                 {op:"measure", what:"dots"|"tip", cam, frames, pose}

Every op carries i (its 0-based place in the plan) and why_fa (one Persian line for the page).
An ask op also carries reason and detail (section 7's id, for VISION_FA); a measure op marked
rejog follows an ask, and is taken wherever the operator left the gantry.
At a measure op the page calls camera_service, which takes settled fresh frames (plan0201
section 3), measures each one with measure_one() and hands them to on_sample(). The session
checks the stop against its prediction and may re-plan what is left (replace_remaining): the new
ops are checked against the soft limits here before they are returned, and the page checks them
again before it runs one. finish() fits, grades the fit (verdict_for) and returns the record;
camera_service stores it.

    open_session(kind, params, status, calib, active, now)   plan0201's Session(kind, ...)
    session.steps                       the plan
    session.measure_spec(i)             what camera_service must measure at step i
    session.measure_one(i, img)         one frame's measurement (pure)
    session.on_sample(i, frames, status, settle)   -> {ok, live, replace_remaining?, insert?}
                                                     or {ok:false, reason, detail, abort}
    session.finish()                    -> {kind, result, verdict, record, samples, frames}

Kinds: plate (B1: the top camera and the gantry scale, over the glass dot plate) and tipgrid
(B2: the bottom camera, mapped with a nozzle tip). axes, part, part_turns and part_verify come
with commits C6 and C7; until then open_session refuses them with not_available.

Coordinates follow vision_core (plan0201 section 2). The gantry pose of a stop is the one
/api/status reports when the page asks for the sample, and every fit uses it relative to the
session's start pose (absolute machine coordinates of several hundred mm would make the
fits' normal matrices look singular).

Records
-------
Store(root): root/records/<id>.json is the record; root/records/<id>.samples.json holds every
measurement it was fitted from, so the fit can be recomputed offline, and its sha256 is inside
the record; root/active.json is {kind: record id}. A record is immutable: its id is
vision_core.record_id(kind, body), the sha256 of its own canonical JSON, so a changed byte is a
different record (Store.verify). Files are written atomically (a temporary file, then
os.replace) and a record file is never overwritten. A record whose verdict is ok is activated
when it is saved; warn needs one click (Store.activate); fail is never activated.

Nothing here moves the machine, opens a socket or reads a camera. Time comes only from the
injected `now`, and Store touches only the directory it is given.

WARNING What is NOT claimed here - the standing residuals every plan below runs under:
  * The E-stop is single-channel and needs a person; there is no external device monitoring
    and no guard interlock.
  * Nothing detects Y1/Y2 racking. The plate session's yaw figure is a one-off indicator, not a
    monitor.
  * No controller or drive enforces a travel limit: the soft limits exist only in host
    software, relative to the datum set in this session. check_plan_limits REFUSES a plan that
    leaves them; it never clamps one.
  * The head and gantry boards acknowledge nothing: a Z height or an R angle in a status is
    what was SENT, not where the nozzle is, and no stop is known to reach Z or R.
  * A verdict grades a fit. It is not a safety function, and an ok calibration makes no motion
    safe.
"""

import hashlib
import json
import math
import os
import re
import sys
import threading
import time

import numpy as np

import vision_core as vcore

SCHEMA = vcore.SCHEMA

# Every reason id the page can receive from /api/v2, so its VISION_FA (commit C5) can be checked
# against one list. camera_service.V2_REASONS is the part camera_service answers itself.
REASONS = (
    # plan0201 section 7: each has its Persian message there
    "camera_offline", "camera_stale", "not_settled", "pixel_format", "image_size_changed",
    "camera_changed", "session_busy", "runner_active", "plan_outside_limits", "too_few_dots",
    "index_ambiguous", "fit_residual", "ref_focus_not_set", "tip_not_found", "focus_not_found",
    "z_not_moved", "nozzle_unhomed", "nozzle_not_measured", "no_bottom_map", "r_not_turned",
    "views_disagree", "terminals_not_found", "terminal_spacing", "size_mismatch",
    "extra_material", "off_axis", "angle_too_large", "reference_nozzle_missing",
    "origin_refused", "stopped",
    # camera_service /api/v2, commit C3 (not in section 7; the page needs Persian for them)
    "no_lattice", "camera_reconnected", "vision_unavailable", "internal_error", "bad_request",
    "bad_json", "not_found", "method_not_allowed",
    # this module, commit C4 (not in section 7 either):
    #   not_available       a session kind that arrives with C6/C7 (detail.kind, detail.commit)
    #   pose_mismatch       the gantry is not where the plan put it at a measurement (more than
    #                       POSE_TOL_MM off, or the datum changed during the run): a skipped
    #                       move, a jog, a Reset, or a gantry moved between begin and the first
    #                       stop. The run stops; detail.k is the stop
    #   scale_mismatch      the plate moved scale_x / scale_y times as far as the gantry was
    #                       commanded, outside SCALE_RANGE (0.75..1.25), where the bootstrap's
    #                       indexing cannot be trusted: EITHER the pitch entered is not the
    #                       plate's (twice or half of it is mostly index_ambiguous at the first
    #                       small moves already; twice that slips through reads about 1.33 here)
    #                       OR the gantry's pulses/mm is that far off - the session cannot tell
    #                       which. Inside the range the scale is measured and reported, not
    #                       gated (section 7). detail: k, pitch_mm, scale_x, scale_y, lo, hi
    #   tip_near_edge       the tip grid's half-span, shrunk to keep the tip inside the frame from
    #                       where it started, would be under half of what the field of view
    #                       allows (detail: k, n, u, v, half_mm, min_half_mm, w, h): the tip is
    #                       near the image edge. Bring it to the middle of the image, run again
    #   z_unknown           a plate session before any head reset has homed the nozzles
    #                       (z_homed not true): every height is unknown (detail.why not_homed).
    #                       A nozzle one reset did not home is not refused: the envelope lists it
    #                       (z_unknown, z_known false) for the confirm dialog
    #   session_incomplete  finish before every measurement of the plan was taken
    #   fit_failed          the measurements could not be fitted at all (detail.error)
    "not_available", "pose_mismatch", "scale_mismatch", "tip_near_edge", "z_unknown", "session_incomplete",
    "fit_failed",
)

# What each session kind produces, and the record kinds the store keeps (camera_service.CAL_KINDS).
CAL_KINDS = ("top_plate", "bottom_map", "nozzle_axes", "r_cal")
LATER_KINDS = {"axes": "C6", "part": "C7", "part_turns": "C7", "part_verify": "C7"}

# plan0201 section 3, "Settle and freshness": frames that must agree at each measurement.
SETTLE_FRAMES = {"top": 2, "bottom": 3}
# The live preview each camera's matrix bridge drives (camera_service's capture loop).
PREVIEW_PX = {"top": (960, 640), "bottom": (640, 512)}
# A stop is measured only where the plan put the gantry: a moveto lands within half a pulse
# (1 um at 500 pulses/mm) and /api/status reports it to 1 um, so 10 um is a different pose.
POSE_TOL_MM = 0.01
# camera_service's dots rule (DOTS_MIN, DOTS_MAX_RMS_PITCH there), the same numbers.
DOTS_MIN = 9
DOTS_MAX_RMS_PITCH = 0.1
# Z is never acknowledged, so a plan waits after it: 300 ms + z_ms_per_mm per mm moved.
WAIT_BASE_MS = 300
Z_MS_PER_MM = 100.0
# Plate mm per commanded mm the plate bootstrap can index through (scale_mismatch outside it).
# Its 0.3-pitch moves are checked to 0.1 pitch of their length (vision_core.check_assignment),
# which holds the scale to 0.67..1.33; a pitch entered at twice the plate's aliases to 1.33.
SCALE_RANGE = (0.75, 1.25)

_RECORD_ID = re.compile(r"^[a-z0-9_]+-[0-9a-f]{16}\Z")
_FA_DIGITS = str.maketrans("0123456789.", "۰۱۲۳۴۵۶۷۸۹٫")
LEVELS = ("ok", "warn", "fail")


class Refusal(Exception):
    """An answer with ok false: HTTP status, reason id (REASONS), detail, and whether the session
    is over (abort). camera_service turns it into its JSON answer."""

    def __init__(self, status, reason, abort=False, **detail):
        super().__init__(reason)
        self.status, self.reason, self.abort, self.detail = int(status), reason, bool(abort), detail

    def body(self):
        return {"ok": False, "reason": self.reason, "detail": self.detail, "abort": self.abort}


# =======================================================================================
# Small pieces
# =======================================================================================

def _num(v):
    """v as a finite float, or None. A boolean is not a number (JSON true is not 1)."""
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    v = float(v)
    return v if math.isfinite(v) else None


def _iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def fa_num(x, nd=0, signed=False):
    """A number in Persian digits for a why_fa line: '٫' as the decimal point, a minus sign
    (U+2212) after a left-to-right mark so it stays in front of the number. '؟' when unknown."""
    v = _num(x)
    if v is None:
        return "؟"
    s = ("%.*f" % (nd, abs(v))).translate(_FA_DIGITS)
    if v < 0 and round(abs(v), nd) != 0:
        return "‎−" + s
    return ("‎+" + s) if signed else s


def _plain(o):
    """JSON-safe copy (numpy types plain, non-finite numbers null): what a record will read back as."""
    return json.loads(vcore.canonical_json(o).decode("utf-8"))


def _op(op, why_fa, **fields):
    d = {"op": op}
    d.update(fields)
    d["why_fa"] = why_fa
    return d


def _number(ops, start=0):
    """Give each op its place: i = start, start + 1, ..."""
    for k, op in enumerate(ops):
        op["i"] = start + k
    return ops


def _wait_ms(mm_moved, z_ms_per_mm=Z_MS_PER_MM):
    return int(round(WAIT_BASE_MS + float(z_ms_per_mm) * abs(float(mm_moved))))


def _limits_box(limits):
    """(x_min, x_max, y_min, y_max) of /api/status limits ($cal), or None when they are missing,
    not numbers, or empty."""
    if not isinstance(limits, dict):
        return None
    vals = [_num(limits.get(k)) for k in ("x_min_safe_mm", "x_max_safe_mm", "y_min_safe_mm", "y_max_safe_mm")]
    if any(v is None for v in vals) or not (vals[0] < vals[1] and vals[2] < vals[3]):
        return None
    return tuple(vals)


STATUS_KEYS = ("x", "y", "datum_id", "datum_source", "z_homed", "z_unhomed", "z_heights", "r_steps",
               "rotations", "limits", "nozzle_count", "armed")


def status_subset(status):
    """The part of /api/status a session uses and a record keeps (plan0201 section 5.1)."""
    if not isinstance(status, dict):
        return {}
    out = {k: status.get(k) for k in STATUS_KEYS if k in status}
    zc = status.get("z_cfg")
    if isinstance(zc, dict) and "z_pulses_per_mm" in zc:
        out["z_cfg"] = {"z_pulses_per_mm": zc.get("z_pulses_per_mm")}
    return _plain(out)


def _status_xy(status):
    if not isinstance(status, dict):
        raise Refusal(400, "bad_request", param="status")
    x, y = _num(status.get("x")), _num(status.get("y"))
    if x is None or y is None:
        raise Refusal(400, "bad_request", param="status.x/y", x=status.get("x"), y=status.get("y"))
    return x, y


def _z_steps(status, n):
    """Commanded Z of nozzle n in steps (below home), or None when not reported."""
    zh = status.get("z_heights") if isinstance(status, dict) else None
    if not isinstance(zh, dict):
        return None
    return _num(zh.get("z_%d" % n))


def _z_ppm(status):
    zc = status.get("z_cfg") if isinstance(status, dict) else None
    v = _num(zc.get("z_pulses_per_mm")) if isinstance(zc, dict) else None
    return v if v and v > 0 else None


def _nozzle_count(status):
    v = _num(status.get("nozzle_count")) if isinstance(status, dict) else None
    return int(v) if v and v >= 1 else 12


def _unhomed(status):
    """The fitted nozzles whose height is unknown: every one when no head reset has homed them
    (z_homed not true), else those in z_unhomed - the ones the last reset did not see reach
    their home sensor, which webui-server.ps1 reports as 'it may still be down'."""
    count = _nozzle_count(status)
    if not isinstance(status, dict) or status.get("z_homed") is not True:
        return list(range(1, count + 1))
    raw = status.get("z_unhomed") if isinstance(status.get("z_unhomed"), list) else []
    nums = {int(v) for v in (_num(x) for x in raw) if v is not None and v == int(v)}
    return sorted(n for n in nums if 1 <= n <= count)


def _raise_ops(status, keep=(), z_ms_per_mm=Z_MS_PER_MM):
    """z -> 0 for every nozzle the status believes is down (and homed), except `keep`, then one
    wait for the deepest. plan0201 section 1: the server lets the gantry travel with a nozzle up
    to 10 mm down, so a plan raises them itself before it moves the gantry.
    WARNING: a belief, not a measurement - Z is not acknowledged, and a nozzle whose height is
    unknown (no head reset this session, or one that did not home) reads 0 and is not raised."""
    ppm = _z_ppm(status) or 100.0
    unhomed = status.get("z_unhomed") if isinstance(status.get("z_unhomed"), list) else []
    if status.get("z_homed") is not True:
        return []
    ops, deepest = [], 0.0
    for n in range(1, _nozzle_count(status) + 1):
        z = _z_steps(status, n)
        if n in keep or n in unhomed or z is None or z <= 0:
            continue
        mm = z / ppm
        deepest = max(deepest, mm)
        ops.append(_op("z", "بالا بردن نازل %s پیش از حرکت گانتری" % fa_num(n),
                       nozzle=n, mm=0.0))
    if ops:
        ms = _wait_ms(deepest, z_ms_per_mm)
        ops.append(_op("wait", "صبر تا نازل‌ها بالا بروند؛ برد هد پایان حرکت را خبر نمی‌دهد",
                       ms=ms))
    return ops


def _serpentine(half, n):
    """n x n points over [-half, half]^2, row by row, every other row reversed."""
    vals = [-half + 2.0 * half * k / (n - 1) for k in range(n)]
    pts = []
    for j, y in enumerate(vals):
        xs = vals if j % 2 == 0 else vals[::-1]
        pts += [(x, y) for x in xs]
    return pts


def _param(params, name, default, lo, hi, integer=False):
    v = params.get(name, default) if isinstance(params, dict) else default
    num = _num(v)
    if num is None or not (lo <= num <= hi) or (integer and num != int(num)):
        raise Refusal(400, "bad_request", param="params." + name, value=v, min=lo, max=hi)
    return int(num) if integer else num


# =======================================================================================
# Soft limits
# =======================================================================================

def check_plan_limits(steps, limits, start_xy, from_index=0):
    """Refuse - never clamp - a plan whose moves leave the soft limits.

    Every moveto from steps[from_index] on is checked against /api/status limits (x/y min/max
    _safe_mm). The first one outside gives {reason: "plan_outside_limits", detail: {k, x, y, d,
    start}}: k is that step's 1-based number in the plan (op i + 1), x/y its target, and d the
    shift (mm, rounded up to 0.1) that would bring EVERY remaining move inside - the plan is laid
    out around the start pose, so moving the start (the plate, or the camera's start position)
    by d toward the middle of the table fixes it when the plan fits at all. A target that is not
    a number, limits that are missing or empty, or a start that is not a number refuse too
    (detail.why), with k naming the step when there is one. Otherwise None.

    WARNING: these limits exist only in host software, relative to the datum set this session;
    no controller or drive enforces any travel limit on this machine."""
    def refuse(k=None, x=None, y=None, d=None, why=None):
        det = {"k": k, "x": x, "y": y, "d": d, "start": list(start) if start else None}
        if why:
            det["why"] = why
        return {"reason": "plan_outside_limits", "detail": det}

    start = None
    try:
        sx, sy = float(start_xy[0]), float(start_xy[1])
        if math.isfinite(sx) and math.isfinite(sy):
            start = (sx, sy)
    except Exception:
        start = None
    box = _limits_box(limits)
    if box is None:
        return refuse(why="no_limits")
    if start is None:
        return refuse(why="no_start")
    x0, x1, y0, y1 = box
    first, worst = None, 0.0
    for idx in range(max(0, int(from_index)), len(steps)):
        op = steps[idx]
        if not isinstance(op, dict) or op.get("op") != "moveto":
            continue
        k = int(op.get("i", idx)) + 1
        x, y = _num(op.get("x")), _num(op.get("y"))
        if x is None or y is None:
            return refuse(k, op.get("x"), op.get("y"), why="not_a_number")
        excess = max(x0 - x, x - x1, y0 - y, y - y1, 0.0)
        if excess > 0.0:
            worst = max(worst, excess)
            if first is None:
                first = (k, x, y)
    if first is None:
        return None
    return refuse(first[0], round(first[1], 3), round(first[2], 3), math.ceil(worst * 10.0 - 1e-9) / 10.0)


# =======================================================================================
# The plans
# =======================================================================================

def plate_half_span(plate_mm):
    """How far the plate session goes from its start: a third of the plate, at most 16 mm."""
    return min(0.32 * float(plate_mm), 16.0)


def plate_boot_mm(pitch_mm):
    """How far the plate bootstrap moves from the start: its 2 mm moves, or 0.3 pitch."""
    return max(2.0, 0.3 * float(pitch_mm))


def plan_plate(start, pitch_mm, plate_mm, n=5, A_est=None):
    """The plate session's stops (B1), as moveto + measure ops.

    Bootstrap (0,0), (0.3 p, 0), (0, 0.3 p) - under half a pitch, so the dots' index at each is
    certain whatever the plate's rotation or mirror - then (2, 0) and (0, 2), predicted from the
    first three; then an n x n serpentine at +-H, H = min(0.32 plate_mm, 16) mm; then back to
    (0, 0) for the repeat figure. Offsets are mm from `start`, the pose the operator set over
    the middle of the plate. PlateSession refuses a plate and pitch whose bootstrap would go
    further than H (plate_boot_mm).

    The plan does NOT open with a move to the start: its first op is the measurement there, so
    a gantry moved between begin and the run (another window's jog, a page left in its confirm
    dialog) is a pose_mismatch at that first measurement, with nothing moved - not a long move
    back to the start that nobody confirmed.

    Without A_est the grid is square in gantry axes - the plan the operator confirms. With A_est
    (plate mm per commanded mm, from the bootstrap) it is square in PLATE axes, so the camera
    stays on the plate whatever its rotation, and shrunk if needed so that no stop goes further
    than H in either gantry axis: never outside the envelope confirmed with the first plan.

    WARNING - this plan moves the gantry 30 times by up to +-16 mm; nozzles must be up (the
    session raises any it believes down, and refuses to begin before a head reset has homed
    them; a nozzle that reset did not home is listed in the envelope as unknown). The E-stop is
    single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is
    undetected; no controller or drive enforces a travel limit, and the soft limits are host-only
    and relative to this session's datum; the boards acknowledge nothing, so a Z height is a
    belief, and no software stop is proven to reach the head board's Z lifts (the effect of 106r
    on a Z lift is unproven)."""
    sx, sy = float(start[0]), float(start[1])
    p = float(pitch_mm)
    H = plate_half_span(plate_mm)
    n = int(n)
    boot = [(0.0, 0.0), (0.3 * p, 0.0), (0.0, 0.3 * p), (2.0, 0.0), (0.0, 2.0)]
    if A_est is None:
        grid = _serpentine(H, n)
    else:
        Ai = np.linalg.inv(np.asarray(A_est, dtype=np.float64).reshape(2, 2))
        q = np.asarray(_serpentine(1.0, n))
        d = q @ Ai.T
        m = float(np.abs(d).max())
        grid = [tuple(v) for v in (d * (H / m if m > 0 else 0.0))]
    poses = boot + grid + [(0.0, 0.0)]
    N = len(poses)
    ops = []
    for k, (dx, dy) in enumerate(poses):
        if k == 0:
            why = None      # measured where the gantry stands: no move to the start
        elif k < 3:
            why = "جابه‌جایی کوچک %s mm برای شناختن جهت صفحه" % fa_num(0.3 * p, 2)
        elif k < len(boot):
            why = "جابه‌جایی %s mm برای سنجیدن جهت و مقیاس" % fa_num(2)
        elif k < N - 1:
            why = "توقف %s از %s: شبکه‌ی ±%s mm روی صفحه" % (fa_num(k + 1), fa_num(N), fa_num(H, 1))
        else:
            why = "برگشت به نقطه‌ی شروع برای سنجش تکرارپذیری"
        if why:
            ops.append(_op("moveto", why, x=round(sx + dx, 4), y=round(sy + dy, 4)))
        ops.append(_op("measure", "اندازه‌گیری نقطه‌های صفحه در توقف %s از %s" % (fa_num(k + 1), fa_num(N)),
                       what="dots", cam="top", frames=SETTLE_FRAMES["top"], pose=k))
    return _number(ops)


TIP_BOOT_MM = 0.1


def tip_grid_half(J_est, w, h, max_half_mm=2.0, tip_px=None, tip_r_px=0.0):
    """The tip grid's half-span H (mm): max_half_mm, shrunk to the field of view.

    plan0201 section 3: H = min(max_half_mm, 0.25 min(w, h) / ||J_est||) (spectral norm). And,
    when the tip's pixel at the start is known, small enough that every corner of the grid keeps
    the whole tip (radius + 10 px) inside the frame - a start off the image centre shrinks it
    further. J_est None: max_half_mm (nothing is known yet)."""
    H = float(max_half_mm)
    if J_est is None:
        return H
    J = np.asarray(J_est, dtype=np.float64).reshape(2, 2)
    H = min(H, 0.25 * min(w, h) / float(np.linalg.norm(J, 2)))
    if tip_px is not None:
        p = np.asarray(tip_px, dtype=np.float64)
        m = float(tip_r_px) + 10.0
        lo, hi = np.array([m, m]), np.array([w - 1 - m, h - 1 - m])
        for s in ((1, 1), (1, -1), (-1, 1), (-1, -1)):
            dp = J @ np.array(s, dtype=np.float64)
            for a in range(2):
                if dp[a] > 0:
                    H = min(H, (hi[a] - p[a]) / dp[a])
                elif dp[a] < 0:
                    H = min(H, (lo[a] - p[a]) / dp[a])
    return max(H, 0.0)


def plan_tip_grid(start, J_est, w, h, max_half_mm=2.0, n=5, tip_px=None, tip_r_px=0.0, nozzle=1):
    """The bottom-camera map's stops (B2), as moveto + measure ops.

    Bootstrap (0, 0), (0.1, 0), (0, 0.1) mm from `start`, then an n x n serpentine at +-H
    (tip_grid_half: max_half_mm until J_est is known, then shrunk to the field of view), then a
    move back to the start. 3 + n^2 measured stops: 28 with n = 5, after 27 moves, and the move
    back. Like plan_plate, it opens with the measurement where the gantry stands, never with a
    move to the start (a gantry moved since begin is a pose_mismatch there, with nothing moved).

    WARNING - this plan moves the gantry by up to +-max_half_mm with nozzle `nozzle` DOWN at the
    focus depth hamed set by hand over the bottom camera; R is not commanded, and any other
    nozzle the status believes down is raised first by the session. The E-stop is
    single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is
    undetected; no controller or drive enforces a travel limit, and the soft limits are host-only
    and relative to this session's datum; the head board acknowledges nothing, so the nozzle's
    height is a belief, and no software stop is proven to reach the head board's Z lifts (the
    effect of 106r on a Z lift is unproven)."""
    sx, sy = float(start[0]), float(start[1])
    H = tip_grid_half(J_est, w, h, max_half_mm, tip_px, tip_r_px)
    b = TIP_BOOT_MM
    poses = [(0.0, 0.0), (b, 0.0), (0.0, b)] + _serpentine(H, int(n))
    N = len(poses)
    ops = []
    for k, (dx, dy) in enumerate(poses):
        if k == 0:
            why = None      # measured where the gantry stands: no move to the start
        elif k < 3:
            why = "جابه‌جایی کوچک %s mm برای شناختن جهت و مقیاس دوربین پایین" % fa_num(b, 1)
        else:
            why = "توقف %s از %s: شبکه‌ی ±%s mm" % (fa_num(k + 1), fa_num(N), fa_num(H, 2))
        if why:
            ops.append(_op("moveto", why, x=round(sx + dx, 4), y=round(sy + dy, 4)))
        ops.append(_op("measure", "اندازه‌گیری مرکز نوک نازل %s در توقف %s از %s" % (fa_num(nozzle), fa_num(k + 1), fa_num(N)),
                       what="tip", cam="bottom", frames=SETTLE_FRAMES["bottom"], pose=k, nozzle=int(nozzle)))
    ops.append(_op("moveto", "برگشت به نقطه‌ی شروع", x=round(sx, 4), y=round(sy, 4)))
    return _number(ops)


# =======================================================================================
# One frame's measurements (camera_service's settle loop calls these on every fresh frame)
# =======================================================================================

def on_plate(ij, pitch_mm, plate_mm):
    """bool per dot: does its session index lie on the plate? The session's index origin is pose
    0's dot nearest the image centre, and the start is set over the plate's middle (plan_plate),
    so a plate dot is within plate_mm / 2 of it in each plate axis - plus a pitch of slack for a
    start that is not dead centre. What lies beyond is the surface round the plate: a plate
    smaller than the field (the HC9-36-1.5's 36 mm glass in a 49 x 33 mm view) shows it at every
    stop, and a dot-sized feature there (a tapped hole, a screw head, a pad) is not a plate dot.
    Measured with the dot's index, so to half a pitch, inside the pitch of slack. A start off the
    middle moves the window with it: on the far side a plate whose dots reach its edge loses its
    last rows (fewer dots, never a wrong one; the HC9's dots end 6 mm inside its glass), and on
    the near side more of the surround is kept (simulated, 6 mm off in both axes among 400 such
    features: index_ambiguous, as without the rule)."""
    lim = float(plate_mm) / 2.0 + float(pitch_mm)
    return (np.abs(np.asarray(ij, dtype=np.float64).reshape(-1, 2)) * float(pitch_mm) <= lim + 1e-9).all(axis=1)


def measure_dots_first(img, pitch_mm, plate_mm=None):
    """The first plate image: detect_blobs -> index_lattice -> fit_plate, with camera_service's
    dots rule (too_few_dots below DOTS_MIN; no_lattice when the indexed dots do not fit a grid to
    DOTS_MAX_RMS_PITCH of a pitch). With plate_mm, a dot indexed off the plate (on_plate) is
    dropped before the fit and counted in n_off_plate. Returns {ok, points, ij, fit, polarity,
    pitch_px, um_per_px, n_off_plate} or {ok: false, reason, detail}."""
    H, W = img.shape
    det = vcore.detect_blobs(img)
    n_found = 0 if det is None else len(det["points"])
    lat = vcore.index_lattice(det["points"], W, H) if n_found >= DOTS_MIN else None
    if lat is None:
        return {"ok": False, "reason": "too_few_dots", "detail": {"n": n_found, "min": DOTS_MIN}}
    ij, mask = lat
    P, IJ = det["points"][mask], ij[mask]
    n_off = 0
    if plate_mm is not None:
        on = on_plate(IJ, pitch_mm, plate_mm)
        n_off = int((~on).sum())
        P, IJ = P[on], IJ[on]
        if len(P) < DOTS_MIN:
            return {"ok": False, "reason": "too_few_dots", "detail": {"n": int(len(P)), "min": DOTS_MIN, "off_plate": n_off}}
    fit = vcore.fit_plate(P, IJ, pitch_mm, W, H) if len(P) >= DOTS_MIN else None
    dec = vcore.decompose_2x2(fit["J_mm_per_px"]) if fit is not None else None
    um = 1000.0 * math.sqrt(abs(dec["det"])) if dec is not None else 0.0
    if not (um > 0.0 and math.isfinite(um)):
        return {"ok": False, "reason": "too_few_dots", "detail": {"n": int(len(P)), "min": DOTS_MIN}}
    lim_um = DOTS_MAX_RMS_PITCH * float(pitch_mm) * 1000.0
    if not fit["rms_um"] <= lim_um:
        return {"ok": False, "reason": "no_lattice",
                "detail": {"n": int(fit["n"]), "rms_um": round(float(fit["rms_um"]), 1),
                           "lim_um": round(lim_um, 1), "pitch_mm": float(pitch_mm)}}
    return {"ok": True, "points": P, "ij": IJ, "fit": fit, "polarity": det["polarity"],
            "pitch_px": float(pitch_mm) * 1000.0 / um, "um_per_px": um, "n_outliers": det["n_outliers"],
            "n_off_plate": n_off}


def measure_dots_later(img, pitch_px, polarity):
    """A later plate image: the dots only (detect_blobs in the first image's polarity). Indexing
    is the session's job (assign_to_session against the first image's model)."""
    det = vcore.detect_blobs(img, polarity=polarity)
    n = 0 if det is None else len(det["points"])
    if n < DOTS_MIN:
        return {"ok": False, "reason": "too_few_dots", "detail": {"n": n, "min": DOTS_MIN}}
    return {"ok": True, "points": det["points"], "pitch_px": float(pitch_px), "polarity": det["polarity"],
            "n_outliers": det["n_outliers"]}


# A tip must stand out of the image: detect_tip alone fits a "tip" to sensor noise on a frame
# with none in it (measured: r 4.6 px, sharpness 4.7 on an empty 1280x1024 frame, noise 2 DN).
TIP_MIN_CONTRAST_SIGMA = 8.0    # metal against background, in noise sigmas ...
TIP_MIN_CONTRAST_DN = 10.0      # ... and in grey levels, for a frame with almost no noise


def tip_contrast(img, u, v, r):
    """(contrast, noise sigma) in grey levels around a circle detect_tip found: the median of the
    metal just inside the edge (0.75-0.92 r: a ring's metal, not its bore) against the median of
    the background just outside (1.25-1.6 r), whose MAD gives the noise. (None, None) when a band
    has fewer than 8 pixels in the frame."""
    H, W = img.shape
    R = 1.6 * r + 2.0
    x0, x1 = max(0, int(math.floor(u - R))), min(W, int(math.ceil(u + R)) + 1)
    y0, y1 = max(0, int(math.floor(v - R))), min(H, int(math.ceil(v + R)) + 1)
    if x1 <= x0 or y1 <= y0:
        return None, None
    sub = np.asarray(img[y0:y1, x0:x1], dtype=np.float64)
    yy, xx = np.mgrid[y0:y1, x0:x1]
    d = np.hypot(xx - u, yy - v) / r
    inner, outer = sub[(d >= 0.75) & (d <= 0.92)], sub[(d >= 1.25) & (d <= 1.6)]
    if inner.size < 8 or outer.size < 8:
        return None, None
    m_out = float(np.median(outer))
    return abs(float(np.median(inner)) - m_out), 1.4826 * float(np.median(np.abs(outer - m_out)))


def measure_tip(img, near=None, search_px=None, nozzle=1):
    """One nozzle tip, sub-pixel (vision_core.detect_tip), or tip_not_found - also for a circle
    that does not stand out of the noise (TIP_MIN_CONTRAST_*: detail why "contrast")."""
    try:
        t = vcore.detect_tip(img, near, search_px)
    except ValueError:
        t = None
    if t is None:
        return {"ok": False, "reason": "tip_not_found", "detail": {"n": int(nozzle)}}
    c, sigma = tip_contrast(img, t["u"], t["v"], t["r_px"])
    lim = None if sigma is None else max(TIP_MIN_CONTRAST_DN, TIP_MIN_CONTRAST_SIGMA * sigma)
    if c is None or not c >= lim:
        return {"ok": False, "reason": "tip_not_found",
                "detail": {"n": int(nozzle), "why": "contrast", "contrast": None if c is None else round(c, 1),
                           "noise": None if sigma is None else round(sigma, 2), "min": None if lim is None else round(lim, 1)}}
    return dict(t, ok=True, contrast=c, noise=sigma)


# =======================================================================================
# Sessions
# =======================================================================================

class _Abort(Exception):
    def __init__(self, reason, **detail):
        super().__init__(reason)
        self.reason, self.detail = reason, detail


class Session:
    """The machinery every calibration session shares: the plan and its numbering, which step
    may be measured next, the pose and camera checks at each measurement, re-planning under the
    soft limits, the samples kept for the record, and finish(). A kind supplies _params,
    _preconditions, _plan, measure_one, _accept and _finish. Make one with open_session()."""

    kind = None             # "plate" | "tipgrid"
    record_kind = None      # what finish() produces: "top_plate" | "bottom_map"
    cam = None              # the camera it measures with

    def __init__(self, params, status, calib=None, active=None, now=None):
        if now is None:
            now = time.time
        self.now = now if callable(now) else (lambda: float(now))
        self.t_begin = float(self.now())
        self.session_id = None      # set by camera_service; goes into the record
        self.calib = calib if isinstance(calib, dict) else None
        self.active = active if isinstance(active, dict) else {}
        self.start = _status_xy(status)
        self.start_at_begin = self.start
        self.start_moves = []       # the starts the operator moved the run to (an ask step's jog)
        self.limits = status.get("limits")
        if _limits_box(self.limits) is None:
            raise Refusal(400, "bad_request", param="status.limits", value=self.limits)
        self.status0 = status_subset(status)
        self.datum_id = status.get("datum_id")
        self.params = self._params(params if isinstance(params, dict) else {})
        self._preconditions(status)
        self.samples = []           # one entry per measured stop, for the sidecar
        self.serial = None          # the camera all samples must come from (first sample's)
        self.size = None            # (w, h) all samples must have
        self.cam_meta = {}
        self.ended = None           # why the session is over: aborted reason, or "finished"
        self.frames = {}            # "first" / "last": the evidence frames
        self.steps = _number(self._plan())
        self.next_i = self._next_measure(-1)
        problem = check_plan_limits(self.steps, self.limits, self.start)
        if problem:
            raise Refusal(409, problem["reason"], **problem["detail"])

    # --- for the kinds ---------------------------------------------------------------
    def _params(self, params):
        return {}

    def _preconditions(self, status):
        pass

    def _plan(self):
        raise NotImplementedError

    def measure_one(self, i, img):
        raise NotImplementedError

    def _accept(self, i, op, frames, g, d, status, settle):
        raise NotImplementedError

    def _finish(self):
        raise NotImplementedError

    def _provenance(self):
        return {}

    # --- plan bookkeeping -------------------------------------------------------------
    def _next_measure(self, after):
        for k in range(after + 1, len(self.steps)):
            if self.steps[k].get("op") == "measure":
                return k
        return None

    def n_measures(self):
        return sum(1 for op in self.steps if op.get("op") == "measure")

    def _planned_pose(self, i):
        for k in range(i - 1, -1, -1):
            if self.steps[k].get("op") == "moveto":
                return float(self.steps[k]["x"]), float(self.steps[k]["y"])
        return self.start

    def _replace_after(self, i, ops):
        """steps[i+1:] := ops, numbered on from i + 1 and checked against the soft limits first.
        Returns the new ops; a re-plan that leaves the limits ends the run (_Abort)."""
        new = self.steps[:i + 1] + _number([dict(op) for op in ops], i + 1)
        problem = check_plan_limits(new, self.limits, self.start, from_index=i + 1)
        if problem:
            raise _Abort(problem["reason"], **problem["detail"])
        self.steps = new
        return new[i + 1:]

    def _check_i(self, i):
        if self.ended:
            raise Refusal(409, "not_found", abort=True, why="session_over", ended=self.ended)
        if isinstance(i, bool) or not isinstance(i, int) or self.next_i is None or i != self.next_i:
            raise Refusal(400, "bad_request", param="i", value=i, expected=self.next_i)
        return i

    def _end(self, reason, **detail):
        self.ended = reason
        return {"ok": False, "reason": reason, "detail": detail, "abort": True}

    # --- the protocol camera_service drives --------------------------------------------
    def measure_spec(self, i):
        """What step i needs measured: {i, cam, what, frames, pose}. Refuses (400 bad_request)
        anything but the next measure op of the plan - no step is skipped or measured twice."""
        i = self._check_i(i)
        op = self.steps[i]
        return {"i": i, "cam": op["cam"], "what": op["what"],
                "frames": max(int(op.get("frames", 1)), SETTLE_FRAMES[op["cam"]]), "pose": op.get("pose")}

    def on_measure_failure(self, i, reason, detail):
        """A frame of step i could not be measured (too_few_dots, no_lattice, tip_not_found...).
        Every C4 kind stops there: the plan's geometry has taken the view off the plate or the
        tip, or it was never on it, and a guess would poison the calibration."""
        self._check_i(i)
        op = self.steps[i]
        return self._end(reason, **dict(detail or {}, k=int(op.get("pose", 0)) + 1, i=i))

    def check_pose(self, i, status):
        """Is the machine where the plan put it for step i? status: /api/status, re-read by the
        page right before it asks for the sample. None when it is; otherwise the run ends here
        with pose_mismatch ({ok: false, reason, detail, abort: true}): the datum changed since
        begin (a Reset or a re-home moved every coordinate), or x/y is more than POSE_TOL_MM
        from the planned stop (a move that was refused, skipped or jogged over). A measure op
        marked rejog (the one after an ask step) is the exception: the operator was asked to move
        the gantry, so only the datum is checked there. camera_service calls it before taking any
        frame; on_sample calls it again."""
        i = self._check_i(i)
        k = int(self.steps[i].get("pose", 0))
        g = _status_xy(status)
        px, py = self._planned_pose(i)
        if status.get("datum_id") != self.datum_id:
            return self._end("pose_mismatch", k=k + 1, i=i, why="datum", datum_id=status.get("datum_id"),
                             datum_at_begin=self.datum_id)
        if self.steps[i].get("rejog"):
            return None
        if not (abs(g[0] - px) <= POSE_TOL_MM and abs(g[1] - py) <= POSE_TOL_MM):
            return self._end("pose_mismatch", k=k + 1, i=i, why="xy", x=g[0], y=g[1], px=px, py=py,
                             tol_mm=POSE_TOL_MM)
        return None

    def envelope(self):
        """What the plan moves, for the page's one confirm dialog: the gantry moves and how far
        from the start they go in each axis (mm), the Z commands, the R commands, the nozzle
        the plan keeps down on purpose (None when it keeps none down), and the nozzles whose
        height nobody knows: z_unknown lists those the last head reset did not home (they may
        be down - the plan cannot raise them, and the server lets the gantry travel over them),
        and z_known is False whenever that list is not empty. A re-plan never leaves the
        envelope it was begun with: plan_plate keeps every stop within +-H per gantry axis, and
        tip_grid_half only shrinks H."""
        sx, sy = self.start
        mv = [op for op in self.steps if op.get("op") == "moveto"]
        unknown = _unhomed(self.status0)
        return {"moves": len(mv), "measures": self.n_measures(),
                "half_x_mm": round(max([abs(float(op["x"]) - sx) for op in mv] or [0.0]), 4),
                "half_y_mm": round(max([abs(float(op["y"]) - sy) for op in mv] or [0.0]), 4),
                "z": [{"nozzle": op["nozzle"], "mm": op["mm"]} for op in self.steps if op.get("op") == "z"],
                "r": [{"nozzle": op["nozzle"], "steps": op["steps"]} for op in self.steps if op.get("op") == "r"],
                "nozzle_down": self._nozzle_down(), "z_known": not unknown, "z_unknown": unknown}

    def _nozzle_down(self):
        return None

    def on_sample(self, i, frames, status, settle=None):
        """Step i's settled frames: [(seq, img, meta, result)] with result = measure_one(i, img)
        for each, all ok. status: /api/status, re-read by the page right before the call.
        Returns {ok, live, replace_remaining?, insert?} or {ok: false, reason, detail, abort}."""
        bad = self.check_pose(i, status)
        if bad:
            return bad
        op = self.steps[i]
        k = int(op.get("pose", 0))
        g = _status_xy(status)
        if not frames:
            raise Refusal(400, "bad_request", param="frames")
        meta = frames[0][2] or {}
        serial, size = meta.get("serial"), (meta.get("w"), meta.get("h"))
        if self.size is None:
            self.serial, self.size = serial, size
            self.cam_meta = {"pixel_type": meta.get("pixel_type"), "exposure": meta.get("exposure"),
                             "gain": meta.get("gain")}
        elif serial != self.serial:
            return self._end("camera_changed", k=k + 1, i=i, cam=self.cam, serial=serial, cal_serial=self.serial,
                             record=None)
        elif size != self.size:
            return self._end("image_size_changed", k=k + 1, i=i, cam=self.cam, w=size[0], h=size[1],
                             cw=self.size[0], ch=self.size[1], record=None)
        if op.get("rejog") and (g[0], g[1]) != tuple(self.start):
            # The operator moved the gantry at the ask step: the run starts again from here.
            self.start_moves.append({"i": i, "from": list(self.start), "to": [g[0], g[1]]})
            self.start = (g[0], g[1])
        d = (g[0] - self.start[0], g[1] - self.start[1])
        try:
            out = self._accept(i, op, frames, g, d, status, settle or {})
        except _Abort as a:
            return self._end(a.reason, **a.detail)
        seq, img, meta, _r = frames[0]
        if "first" not in self.frames:
            self.frames["first"] = {"which": "first", "i": i, "pose": k, "seq": seq, "img": img, "meta": meta}
        seq, img, meta, _r = frames[-1]
        self.frames["last"] = {"which": "last", "i": i, "pose": k, "seq": seq, "img": img, "meta": meta}
        self.next_i = self._next_measure(i)
        out = dict(out, ok=True)
        out["live"] = dict(out.get("live") or {}, pose=k + 1, poses=self.n_measures(),
                           done=self.next_i is None)
        return out

    def _sample_entry(self, i, op, frames, g, d, status, settle):
        """The sidecar's common part of one measured stop."""
        return {"i": i, "pose": int(op.get("pose", 0)), "g": [g[0], g[1]], "d": [d[0], d[1]],
                "planned": list(self._planned_pose(i)),
                "status": {k: status.get(k) for k in ("x", "y", "datum_id") if k in status},
                "frames": [{"seq": f[0], "frame_num": (f[2] or {}).get("frame_num"),
                            "host_ts": (f[2] or {}).get("host_ts")} for f in frames],
                "spread_px": settle.get("spread_px"), "elapsed_s": settle.get("elapsed_s")}

    def finish(self):
        """Fit, grade and describe. Returns {kind, result, verdict, record, samples, frames}:
        record is the body to store (camera_service adds the software block and the evidence
        images, then Store.save), samples the sidecar, frames the first and last frames of the
        run for the evidence archive."""
        if self.ended:
            raise Refusal(409, "not_found", abort=True, why="session_over", ended=self.ended)
        if self.next_i is not None:
            raise Refusal(409, "session_incomplete", done=len(self.samples), total=self.n_measures(),
                          next_i=self.next_i)
        try:
            result = _plain(self._finish())
        except ValueError as e:
            self.ended = "fit_failed"
            raise Refusal(200, "fit_failed", abort=True, error=str(e))
        verdict = verdict_for(self.record_kind, result)
        t_end = float(self.now())
        expected = vcore.EXPECTED_SERIALS.get(self.cam)
        record = {
            "schema": SCHEMA,
            "kind": self.record_kind,
            "created_utc": _iso(t_end),
            # The camera and image size the result belongs to: camera_service refuses to measure
            # against this record with another camera (camera_changed) or size.
            "camera": {"cam": self.cam, "serial": self.serial, "expected_serial": expected,
                       "serial_matches_doc": None if self.serial is None else self.serial == expected,
                       "pixel_type": self.cam_meta.get("pixel_type"), "exposure": self.cam_meta.get("exposure"),
                       "gain": self.cam_meta.get("gain")},
            "image": {"w": self.size[0], "h": self.size[1]},
            "session": {"id": self.session_id, "kind": self.kind, "params": self.params,
                        "begun_utc": _iso(self.t_begin), "finished_utc": _iso(t_end),
                        "start": list(self.start), "start_at_begin": list(self.start_at_begin),
                        "start_moves": self.start_moves, "n_steps": len(self.steps), "n_samples": len(self.samples)},
            "provenance": dict({"datum_id": self.datum_id, "datum_source": self.status0.get("datum_source"),
                                "status_at_begin": self.status0, "software": None}, **self._provenance()),
            "result": result,
            "verdict": verdict,
            "evidence": [],
        }
        samples = {"schema": SCHEMA, "kind": self.record_kind, "session_id": self.session_id,
                   "start": list(self.start), "image": {"w": self.size[0], "h": self.size[1]},
                   "samples": self.samples}
        self.ended = "finished"
        frames = [self.frames[w] for w in ("first", "last") if w in self.frames]
        return {"kind": self.record_kind, "result": result, "verdict": verdict, "record": record,
                "samples": samples, "frames": frames}


class PlateSession(Session):
    """B1: the glass dot plate under the top camera, about 31 stops (plan_plate).

    Pose 0 is indexed on its own (index_lattice) and its px -> plate model is the session's
    frame. Every later pose is indexed against it (assign_to_session) from a predicted offset:
    T_0 for the two 0.3-pitch bootstrap moves (with the commanded distance passed as moved_mm),
    then the affine fit over the poses so far. check_assignment's index_ambiguous ends the run -
    the plate moved, or the gantry lost steps. Before that rule, and before pose 0's fit, a dot
    indexed off the plate (on_plate: the surface round a plate smaller than the field) is dropped
    and counted (off_plate), so it can neither end the run nor enter the fit. After the bootstrap
    the grid is re-planned in plate axes with A_est (replace_remaining). finish() is the joint
    fit, solve_plate_session."""

    kind, record_kind, cam = "plate", "top_plate", "top"
    N_BOOT = 5

    def _params(self, p):
        # Defaults: the plate hamed was told to buy (plan0201-steps, "Plate chosen" 2026-10-19),
        # a DEVision HC9-36-1.5 - 9 x 9 dots of 1.5 mm at a 3.0 mm pitch, 36 mm glass. Any other
        # plate is these two parameters; nothing else in the session assumes this one.
        out = {"pitch_mm": _param(p, "pitch_mm", 3.0, 0.05, 10.0),
               "plate_mm": _param(p, "plate_mm", 36.0, 5.0, 300.0),
               "pitch_tol_um": _param(p, "pitch_tol_um", 2.0, 0.0, 100.0),
               "grid_n": _param(p, "grid_n", 5, 3, 9, integer=True),
               "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0)}
        # The bootstrap's 2 mm and 0.3-pitch moves must stay inside the third of the plate the
        # page promises (plate_half_span): a plate under 6.25 mm, or a pitch over 3.3 H, cannot.
        boot, half = plate_boot_mm(out["pitch_mm"]), plate_half_span(out["plate_mm"])
        if boot > half:
            raise Refusal(400, "bad_request", param="params.plate_mm", value=out["plate_mm"],
                          pitch_mm=out["pitch_mm"], boot_mm=round(boot, 4), half_mm=round(half, 4))
        return out

    def _preconditions(self, status):
        # Nozzle heights nobody knows: the plan could neither raise them nor say they are up.
        # A nozzle the last reset did not home goes into the envelope (z_unknown) instead.
        if status.get("z_homed") is not True:
            raise Refusal(409, "z_unknown", why="not_homed", z_homed=status.get("z_homed"))

    def _plan(self):
        self.model0 = self.c = self.polarity = self.pitch_px = None
        self.obs, self.T, self.D = [], [], []
        self.fit0 = None
        p = self.params
        ops = [_op("light", "روشن کردن چراغ بالا تا نقطه‌های صفحه دیده شوند", cam="upper", state=1)]
        ops += _raise_ops(self.status0, (), p["z_ms_per_mm"])
        return ops + plan_plate(self.start, p["pitch_mm"], p["plate_mm"], p["grid_n"])

    def measure_one(self, i, img):
        pose = int(self.steps[i].get("pose", 0))
        try:
            if pose == 0:
                return measure_dots_first(img, self.params["pitch_mm"], self.params["plate_mm"])
            return measure_dots_later(img, self.pitch_px, self.polarity)
        except ValueError as e:
            return {"ok": False, "reason": "too_few_dots", "detail": {"n": 0, "min": DOTS_MIN, "error": str(e)}}

    def _A_est(self):
        f = vcore.fit_affine(np.asarray(self.D), np.asarray(self.T))
        return f["M"], f["t"]

    def _check_scale(self, k, i):
        """The plate moves as far as the gantry is commanded, times the gantry's own scale -
        which is what this session measures (CLAUDE.md: the pulses/mm chain is unverified), so
        it is reported, not gated (plan0201 section 7). Only a scale the bootstrap's indexing
        cannot be trusted at is refused: outside SCALE_RANGE, scale_mismatch - a pitch entered
        wrong (twice the plate's aliases to about 1.33) or a gantry that far off, which the
        session cannot tell apart."""
        A, _t = self._A_est()
        sx, sy = float(np.hypot(*A[:, 0])), float(np.hypot(*A[:, 1]))
        lo, hi = SCALE_RANGE
        if not (lo <= sx <= hi and lo <= sy <= hi):
            raise _Abort("scale_mismatch", k=k + 1, i=i, pitch_mm=self.params["pitch_mm"],
                         scale_x=round(sx, 4), scale_y=round(sy, 4), lo=lo, hi=hi)
        return A

    def _accept(self, i, op, frames, g, d, status, settle):
        k = int(op["pose"])
        pitch = self.params["pitch_mm"]
        r0 = frames[0][3]
        P = np.round(np.asarray(r0["points"], dtype=np.float64), 4)
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        live = {"stage": "bootstrap" if k < self.N_BOOT else "grid"}
        replace = None
        if k == 0:
            H, W = frames[0][1].shape
            self.c = np.array([(W - 1) / 2.0, (H - 1) / 2.0])
            fit = r0["fit"]
            self.model0, self.fit0 = fit["model"], fit
            self.polarity, self.pitch_px = r0["polarity"], r0["pitch_px"]
            ij = np.asarray(r0["ij"], dtype=np.int64)
            T = vcore.apply_poly(self.model0, self.c[None, :])[0]
            off = int(r0.get("n_off_plate") or 0)
            entry.update(n_dots=int(len(P)), off_plate=off, polarity=self.polarity, um_per_px=r0["um_per_px"],
                         fit={k_: fit[k_] for k_ in ("rms_um", "max_um", "n", "rejected", "deg", "distortion_max_um", "hull_frac")})
            live.update(n_dots=int(len(P)), off_plate=off, um_per_px=round(r0["um_per_px"], 4), polarity=self.polarity)
            keep = np.ones(len(P), dtype=bool)
        else:
            if k < 3:
                T_pred, moved = self.T[0], float(np.hypot(d[0] - self.D[0][0], d[1] - self.D[0][1]))
            else:
                A, t = self._A_est()
                T_pred, moved = A @ np.asarray(d) + t, None
            ij, T, err = vcore.assign_to_session(P, self.model0, self.c, T_pred, pitch)
            # The plate's dots only (on_plate), before the index_ambiguous rule: what lies round a
            # small plate would otherwise count as dots off their index - with the HC9's 52-81 dots
            # at a stop, a few dozen such features are over its 20 % - and end the run as a plate
            # that moved. T is then taken again from the plate's dots alone.
            on = on_plate(ij, pitch, self.params["plate_mm"])
            off = int((~on).sum())
            if off:
                P = P[on]
                if len(P) < DOTS_MIN:
                    raise _Abort("too_few_dots", k=k + 1, i=i, n=int(len(P)), min=DOTS_MIN, off_plate=off)
                ij, T, err = vcore.assign_to_session(P, self.model0, self.c, T_pred, pitch)
            ok, reason, det = vcore.check_assignment(T, T_pred, err, pitch, moved_mm=moved)
            entry.update(T_pred=list(map(float, T_pred)), check=det, off_plate=off)
            if not ok:
                raise _Abort(reason, k=k + 1, i=i, e=det.get("e"), bad_frac=round(det["bad_frac"], 3),
                             shift_mm=round(det["shift_mm"], 4), moved_mm=moved, off_plate=off)
            keep = err <= 0.3
            if int(keep.sum()) < DOTS_MIN:
                raise _Abort("too_few_dots", k=k + 1, i=i, n=int(keep.sum()), min=DOTS_MIN, off_plate=off)
            live.update(n_dots=int(keep.sum()), off_plate=off, shift_um=round(1000.0 * float(np.hypot(*(T - T_pred))), 1),
                        bad_frac=round(float(det["bad_frac"]), 3))
        P, ij = P[keep], ij[keep]
        self.obs.append({"g": np.asarray(d, dtype=np.float64), "P": P, "ij": ij})
        self.T.append(np.asarray(T, dtype=np.float64))
        self.D.append((float(d[0]), float(d[1])))
        entry.update(T=list(map(float, T)), n_used=int(len(P)), P=P.tolist(), ij=ij.astype(int).tolist())
        self.samples.append(entry)
        if k >= 2:
            A = self._check_scale(k, i)
            if k == self.N_BOOT - 1:
                # The bootstrap is done: the grid, square on the PLATE now, inside the confirmed
                # gantry envelope (plan_plate with A_est).
                p = self.params
                full = plan_plate(self.start, p["pitch_mm"], p["plate_mm"], p["grid_n"], A_est=A)
                # full: the first stop's measure, then a moveto + measure per stop
                replace = self._replace_after(i, full[2 * self.N_BOOT - 1:])
                live["stage"] = "grid"
        out = {"live": live}
        if replace is not None:
            out["replace_remaining"] = replace
        return out

    def _provenance(self):
        p = self.params
        return {"plate": {"pitch_mm": p["pitch_mm"], "pitch_tol_um": p["pitch_tol_um"], "plate_mm": p["plate_mm"]}}

    def _finish(self):
        W, H = self.size
        p = self.params
        sol = vcore.solve_plate_session(self.obs, p["pitch_mm"], W, H)
        if sol is None:
            raise ValueError("too_few_samples")
        lim = self.limits if isinstance(self.limits, dict) else {}
        ppm = (_num(lim.get("pulses_per_mm_x")), _num(lim.get("pulses_per_mm_y")))
        gs = vcore.gantry_scale_report(sol["A"], sol["A_sigma"],
                                       tuple(float("nan") if v is None else v for v in ppm))
        cam = vcore.decompose_2x2(sol["J_mm_per_px"])
        D = np.asarray(self.D)
        span = np.ptp(D, axis=0)
        tol_mm = p["pitch_tol_um"] / 1000.0
        floor = [tol_mm / float(s) if s > 0 else None for s in span]
        claimed = [None if f is None or sg is None else max(sg, f) for f, sg in zip(floor, (gs["sigma_x"], gs["sigma_y"]))]
        pw, ph = PREVIEW_PX["top"]
        div = W / float(pw)
        bridge = vcore.cam_preview_matrix(sol["J_mm_per_px"], sol["A"], div) if abs(H / float(ph) - div) < 1e-9 else None
        npp = sol["dots_per_pose"]
        return {
            "pitch_mm": p["pitch_mm"], "pitch_tol_um": p["pitch_tol_um"], "plate_mm": p["plate_mm"],
            "n_poses": int(sol["n_poses"]), "n_dots": int(sol["n_dots"]), "rejected": int(sol["rejected"]),
            # What the joint fit kept, per pose (pins its T_k) and over the session (pins the lens
            # model P0): the verdict grades dots_per_pose_min and hull_frac; lens_dots is what
            # chose the degree, reported (_CHECKS says why it is not graded).
            "dots_per_pose": npp, "dots_per_pose_min": int(min(npp)), "dots_per_pose_median": float(np.median(npp)),
            "lens_dots": int(sol["lens_dots"]), "hull_frac": float(sol["hull_frac"]), "deg": int(sol["deg"]),
            "intrinsic_rms_um": sol["intrinsic_rms_um"], "intrinsic_max_um": sol["intrinsic_max_um"],
            "gantry_rms_um": sol["gantry_rms_um"], "repeat_um": sol["repeat_um"],
            "yaw_urad": sol["yaw_urad"], "yaw_slope_urad_per_mm_y": sol["yaw_slope_urad_per_mm_y"],
            "camera": {"J_mm_per_px": sol["J_mm_per_px"], "um_per_px": 1000.0 * math.sqrt(abs(cam["det"])),
                       "rot_deg": cam["rot_deg"], "nonortho_deg": cam["nonortho_deg"], "mirrored": cam["mirrored"],
                       "poly": {k: sol["poly"][k] for k in ("c", "s", "deg", "coef", "hull")},
                       "distortion_max_um_pose0": self.fit0["distortion_max_um"]},
            # A: plate mm per commanded mm, T_k = A.(g_k - g_ref) + t. The suggested pulses/mm is
            # REPORT ONLY: applying it moves every taught position and the soft limits, and is
            # hamed's decision (stop, edit machine-state.json, restart, re-home, re-run B1-B3).
            "gantry": {"A": sol["A"], "A_sigma": sol["A_sigma"], "t_mm": sol["t"], "g_ref": list(self.start),
                       "scale_x": gs["scale_x"], "scale_y": gs["scale_y"], "sigma_x": gs["sigma_x"],
                       "sigma_y": gs["sigma_y"], "scale_floor_x": floor[0], "scale_floor_y": floor[1],
                       "sigma_claimed_x": claimed[0], "sigma_claimed_y": claimed[1],
                       "nonortho_mrad": gs["nonortho_mrad"], "mirrored": gs["mirrored"],
                       "plate_rot_deg": vcore.decompose_2x2(sol["A"])["rot_deg"],
                       "ppm_now": list(ppm), "ppm_suggested": gs["ppm_suggested"], "ppm_applied": False},
            "Tk_mm": sol["Tk"], "d_mm": D,
            # The page's existing cam_* (preview px per +1 mm of gantry for a fixed mark).
            "cam_preview": bridge, "preview": {"w": pw, "h": ph, "div": div},
            "image": {"w": W, "h": H},
        }


class TipGridSession(Session):
    """B2: the bottom camera mapped with a nozzle tip, 28 stops (plan_tip_grid).

    The nozzle must already be down at focus over the camera (set by hand: the session never
    lowers it) and must have homed. Pose 0 searches the whole frame; the bootstrap poses search
    around it; after them J_est (fit_affine over 3 poses) must show the feature FOLLOWING the
    gantry (a speck on the lens does not), the grid is re-planned with H shrunk to the field of
    view, and every later tip is searched around its prediction. A tip started so near the image
    edge that H would keep less than EDGE_KEEP of what the field allows ends the run there
    (tip_near_edge) rather than map the camera over a few um. finish() is fit_tip_grid. A tip
    not found at the first stop is an ask step, not the end of the run (on_measure_failure)."""

    kind, record_kind, cam = "tipgrid", "bottom_map", "bottom"
    N_BOOT = 3
    J_MIN_PX_PER_MM = 5.0       # a "tip" moving < 5 px per mm (> 200 um/px) did not follow the gantry
    MAX_ASKS = 3                # times the operator is asked to bring the tip into view before the run ends
    EDGE_KEEP = 0.5             # the grid kept by a tip off the image centre, at least (tip_near_edge)
    ASK_FA = "نوک نازل %s در تصویر دوربین پایین نیست. نازل را با جوگ در تصویر بیاورید و «ادامه» را بزنید (یا «لغو»)."

    def on_measure_failure(self, i, reason, detail):
        """plan0201 section 7's ask step. At the FIRST stop a missing tip does not end the run: the
        plan gets an ask op - hamed jogs the nozzle into the image and presses continue - and the
        first measurement again, marked rejog: it takes the pose he left the gantry at as the new
        start, and the rest of the plan is laid out again from there (and checked against the soft
        limits again). Anywhere else, or after MAX_ASKS asks, the run ends as for every kind.
        WARNING the jog is the operator's own motion, with the nozzle down at its hand-set depth;
        nothing here sees it, and the E-stop (single-channel, a person) is the only stop."""
        self._check_i(i)
        op = self.steps[i]
        if reason != "tip_not_found" or int(op.get("pose", 0)) != 0 or self.asks >= self.MAX_ASKS:
            return Session.on_measure_failure(self, i, reason, detail)
        self.asks += 1
        n = self.params["nozzle"]
        ask = _op("ask", "نوک نازل %s دیده نشد: آوردن آن در تصویر با جوگ" % fa_num(n),
                  fa=self.ASK_FA % fa_num(n), reason="tip_not_found", detail={"n": n})
        again = {key: v for key, v in op.items() if key != "i"}
        again.update(rejog=True, why_fa="اندازه‌گیری دوباره‌ی نوک نازل %s، از جایی که با جوگ آورده شد" % fa_num(n))
        try:
            new = self._replace_after(i, [ask, again] + [dict(o) for o in self.steps[i + 1:]])
        except _Abort as a:
            return self._end(a.reason, **a.detail)
        self.next_i = i + 2
        return {"ok": True, "replace_remaining": new,
                "live": {"stage": "ask", "asked": self.asks, "max_asks": self.MAX_ASKS, "pose": 1,
                         "poses": self.n_measures(), "done": False, "not_found": dict(detail or {}, n=n)}}

    def _params(self, p):
        return {"nozzle": _param(p, "nozzle", 1, 1, 12, integer=True),
                "max_half_mm": _param(p, "max_half_mm", 2.0, 0.1, 5.0),
                "grid_n": _param(p, "grid_n", 5, 3, 9, integer=True),
                "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0)}

    def _preconditions(self, status):
        n = self.params["nozzle"]
        if n > _nozzle_count(status):
            raise Refusal(400, "bad_request", param="params.nozzle", value=n, nozzle_count=_nozzle_count(status))
        unhomed = status.get("z_unhomed") if isinstance(status.get("z_unhomed"), list) else []
        if n in unhomed:
            raise Refusal(409, "nozzle_unhomed", n=n)
        z = _z_steps(status, n)
        ppm = _z_ppm(status) or 100.0
        if status.get("z_homed") is not True or z is None or z <= 0:
            raise Refusal(409, "ref_focus_not_set", n=n, z_mm=None if z is None or status.get("z_homed") is not True else z / ppm)
        self.z_steps = z

    def _nozzle_down(self):
        n = self.params["nozzle"]
        return {"nozzle": n, "z_steps": self.z_steps, "z_mm": self.z_steps / (_z_ppm(self.status0) or 100.0),
                "set_by": "hand"}

    def _plan(self):
        self.D, self.PX, self.R, self.S = [], [], [], []
        self.J_est = self.half = None
        self.asks = 0
        p = self.params
        n = p["nozzle"]
        ops = [_op("light", "روشن کردن چراغ پایین تا نوک نازل %s دیده شود" % fa_num(n), cam="lower", state=1)]
        ops += _raise_ops(self.status0, (n,), p["z_ms_per_mm"])
        w, h = 1280, 1024     # the plan before any frame: H = max_half_mm, w/h unused without J
        return ops + plan_tip_grid(self.start, None, w, h, p["max_half_mm"], p["grid_n"], nozzle=n)

    def measure_one(self, i, img):
        pose = int(self.steps[i].get("pose", 0))
        n = self.params["nozzle"]
        if pose == 0:
            return measure_tip(img, None, None, n)
        r0 = self.R[0]
        if self.J_est is None:
            near, search = self.PX[0], 2.0 * r0 + 20.0
        else:
            d = np.array(self._planned_pose(i)) - np.array(self.start)
            near, search = self.PX[0] + self.J_est @ (d - np.asarray(self.D[0])), max(2.5 * r0, 25.0)
        r = measure_tip(img, near, search, n)
        if r["ok"] and not (0.75 <= r["r_px"] / r0 <= 1.25):
            return {"ok": False, "reason": "tip_not_found",
                    "detail": {"n": n, "why": "radius", "r_px": round(r["r_px"], 2), "r0_px": round(r0, 2)}}
        return r

    def _accept(self, i, op, frames, g, d, status, settle):
        k = int(op["pose"])
        n = self.params["nozzle"]
        res = [f[3] for f in frames]
        u = float(np.mean([r["u"] for r in res]))
        v = float(np.mean([r["v"] for r in res]))
        r_px = float(np.mean([r["r_px"] for r in res]))
        sharp = float(np.mean([r["sharpness"] for r in res]))
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        entry.update(u=u, v=v, r_px=r_px, sharpness=sharp, edge_rms_px=float(max(r["edge_rms_px"] for r in res)),
                     polarity=res[-1]["polarity"], z_steps=_z_steps(status, n))
        self.D.append((float(d[0]), float(d[1])))
        self.PX.append(np.array([u, v]))
        self.R.append(r_px)
        self.S.append(sharp)
        self.samples.append(entry)
        live = {"stage": "bootstrap" if k < self.N_BOOT else "grid", "u": round(u, 3), "v": round(v, 3),
                "r_px": round(r_px, 2), "sharpness": round(sharp, 1)}
        out = {}
        if op.get("rejog") and self.start_moves and self.start_moves[-1]["i"] == i:
            # A new start: the rest of the plan again, from it (the soft limits are checked again).
            p = self.params
            full = plan_tip_grid(self.start, None, 1280, 1024, p["max_half_mm"], p["grid_n"], nozzle=n)
            out["replace_remaining"] = self._replace_after(i, full[1:])     # after the first measure
            live["start_moved"] = self.start_moves[-1]
        if k == self.N_BOOT - 1:
            J = vcore.fit_affine(np.asarray(self.D), np.asarray(self.PX))["M"]
            sv = np.linalg.svd(J, compute_uv=False)
            moved = float(np.hypot(*(self.PX[-1] - self.PX[0])))
            if not (float(sv[-1]) >= self.J_MIN_PX_PER_MM):
                raise _Abort("tip_not_found", k=k + 1, i=i, n=n, why="did_not_follow", moved_px=round(moved, 2))
            self.J_est = J
            w, h = self.size
            half = tip_grid_half(J, w, h, self.params["max_half_mm"], self.PX[0], self.R[0])
            # A tip near the image edge shrinks the grid towards nothing, and a map fitted over
            # a few um of travel is the bootstrap's J again, with 25 stops counted on top of it.
            # The tip's start may cost at most half of what the field of view allows.
            room = tip_grid_half(J, w, h, self.params["max_half_mm"])
            if not half >= self.EDGE_KEEP * room:
                raise _Abort("tip_near_edge", k=k + 1, i=i, n=n, u=round(float(self.PX[0][0]), 1),
                             v=round(float(self.PX[0][1]), 1), half_mm=round(half, 4),
                             min_half_mm=round(self.EDGE_KEEP * room, 4), w=w, h=h)
            self.half = half
            full = plan_tip_grid(self.start, J, w, h, self.params["max_half_mm"], self.params["grid_n"],
                                 tip_px=self.PX[0], tip_r_px=self.R[0], nozzle=n)
            # full: the first stop's measure, then a moveto + measure per stop, then the way back
            out["replace_remaining"] = self._replace_after(i, full[2 * self.N_BOOT - 1:])
            live.update(stage="grid", half_mm=round(self.half, 3),
                        um_per_px_est=round(1000.0 / math.sqrt(abs(float(np.linalg.det(J)))), 3))
        out["live"] = live
        return out

    def _finish(self):
        W, H = self.size
        n = self.params["nozzle"]
        tg = vcore.fit_tip_grid(np.asarray(self.D), np.asarray(self.PX))
        J, p0 = tg["J"], tg["p0"]
        c = np.array([(W - 1) / 2.0, (H - 1) / 2.0])
        pw, ph = PREVIEW_PX["bottom"]
        div = W / float(pw)
        bridge = vcore.bcam_preview_matrix(J, div) if abs(H / float(ph) - div) < 1e-9 else None
        out = {
            "nozzle": n, "J": J, "J_sigma": tg["J_sigma"], "p0_px": p0, "g_ref": list(self.start),
            "rms_px": tg["rms_px"], "max_px": tg["max_px"], "n": len(self.D),
            # stops at different places (to 1 um): what the verdict counts - 25 measurements of
            # one spot are not 25 stops
            "n_distinct": len({(round(dx, 3), round(dy, 3)) for dx, dy in self.D}),
            # um per px of COMMANDED gantry motion: a true optical scale needs the plate (B1).
            "um_per_px": tg["um_per_px"], "rot_deg": tg["rot_deg"], "mirrored": tg["mirrored"],
            "half_mm": self.half, "tip_r_px": float(np.median(self.R)), "sharpness_median": float(np.median(self.S)),
            "z_steps": self.z_steps, "z_ppm": _z_ppm(self.status0),
            # Where the tip (not the axis: R was not turned, the runout is in it) sits on the
            # image centre: g = g_ref + J^-1 (c - p0).
            "g_tip_on_centre": np.asarray(self.start) + vcore.px_to_mm(J, c - p0),
            "bcam_preview": bridge, "preview": {"w": pw, "h": ph, "div": div},
            "image": {"w": W, "h": H}, "um_per_px_true": None, "top_plate_id": None, "um_per_px_true_why": None,
        }
        # The true scale through the active plate record's A - only a record that verified when
        # the session began (camera_service hands one that did not as {id, verified: False, why},
        # with no result to take anything from).
        top = self.active.get("top_plate")
        if not isinstance(top, dict):
            out["um_per_px_true_why"] = "no_top_plate"
            return out
        if top.get("verified") is False:
            out["um_per_px_true_why"] = "top_plate_unverified"
            out["top_plate_unverified"] = {"id": top.get("id"), "why": top.get("why")}
            return out
        gantry = (top.get("result") or {}).get("gantry") if isinstance(top.get("result"), dict) else None
        A = gantry.get("A") if isinstance(gantry, dict) else None
        try:
            Jt = J @ vcore._inv2(A)
            um = 1000.0 / math.sqrt(abs(float(np.linalg.det(Jt))))
            if not math.isfinite(um):
                raise ValueError("not_finite")
            out["um_per_px_true"], out["top_plate_id"] = um, top.get("id")
        except (ValueError, TypeError, AttributeError, IndexError, ZeroDivisionError):
            out["um_per_px_true_why"] = "top_plate_A_unusable"
        return out


_SESSION_KINDS = {"plate": PlateSession, "tipgrid": TipGridSession}


def open_session(kind, params, status, calib=None, active=None, now=None):
    """plan0201's Session(kind, params, status, calib, active, now): a new session with its plan,
    or Refusal - not_available for a kind that arrives later (axes: C6; part, part_turns,
    part_verify: C7), bad_request, ref_focus_not_set / nozzle_unhomed (tipgrid), z_unknown
    (plate: no head reset has homed the nozzles), or plan_outside_limits when the plan would
    leave the soft limits (before any step runs).
    active: {kind: record} of the active calibration records that VERIFY; a kind whose active
    record does not verify is {id, verified: False, why} - no result, so nothing is taken from
    it, and the record says so (the tip grid's um_per_px_true_why). now: a clock (callable,
    epoch seconds)."""
    if kind in LATER_KINDS:
        raise Refusal(501, "not_available", kind=kind, commit=LATER_KINDS[kind])
    cls = _SESSION_KINDS.get(kind)
    if cls is None:
        raise Refusal(400, "bad_request", param="kind", value=kind,
                      allowed=sorted(list(_SESSION_KINDS) + list(LATER_KINDS)))
    if not isinstance(status, dict):
        raise Refusal(400, "bad_request", param="status")
    return cls(params, status, calib, active, now)


# =======================================================================================
# Verdicts (plan0201 section 7)
# =======================================================================================

# (result key, rule, ok limit, unit, Persian name). warn up to 2x the limit (half, for a count or
# a fraction).
#
# top_plate's data checks follow what pins each part of the joint fit (vision_core.
# solve_plate_session), so they mean the same for any plate - plan0201 section 7's "median >= 200
# dots per pose" assumed a dense plate, and the 9 x 9 HC9-36-1.5 shows at most 81 at a stop:
#   dots_per_pose_min >= 9    DOTS_MIN, the floor every stop is already held to (too_few_dots),
#                             graded again after the joint fit's outlier rule - which can take
#                             more of a stop's dots. Above it the count does not limit the
#                             gantry: a pose's offset T_k is the mean of its dots through the
#                             shared P0, so one kept dot e off moves it by e/n, and a kept dot is
#                             at most _robust_keep's 4 x 1.4826 x the median residual off (about
#                             5.5 um in a simulated HC9 session): 0.6 um at 9 dots, and A by under
#                             5e-6 (simulated), against a scale sigma near 5e-5. The HC9's fewest
#                             at a stop, simulated from a centred start: 52 at 16 um/px, 24 with a
#                             1.5x smaller field (15 there when the start is a pitch off the middle
#                             in both axes). Warn at 5-8, fail at 3-4; under 3, solve_plate_session
#                             refuses.
#   hull_frac >= 0.40         the hull of every kept dot, all poses together, as a fraction of the
#                             frame: where P0 was fitted (apply_poly flags anything outside it).
#                             0.40 is choose_degree's other condition for the cubic - fitted to a
#                             smaller patch it extrapolates wildly. The HC9's 31 stops cover 0.87
#                             of the frame at 16 um/px (0.81 with the smaller field); one stop 0.36.
#   repeat_um <= 10 um        the plan ends where it began (plan_plate), and this is how far the
#                             plate seems to have moved between the two: a plate that slipped or
#                             crept during the run, or a gantry that does not come back. Nothing
#                             else here sees it - the joint fit takes most of it into A, not into
#                             gantry_rms: simulated, a 30 um slip part-way through left gantry_rms
#                             at 9.2 um and the gantry scale 1.7e-3 (9 sigma) off, or the squareness
#                             1.7 mrad; 40 um of steady creep, 8.5 um and 1.2e-3. A clean session
#                             reads 0.5-2.5 um with 1 um of gantry scatter per move (simulated).
#                             10 um is a decision, not a measurement - this gantry's repeatability
#                             is unmeasured - and a slip or creep under it is NOT detected: it
#                             moves the gantry scale by up to about 5e-5 per um over the HC9's
#                             23 mm grid (simulated), so up to about 5e-4 at the limit. The figure
#                             exists only when the last stop's reported x/y is the first's
#                             (missing: fail); /api/status reports the demand position, so a
#                             return to the start reads the same.
# lens_dots is reported, not graded: every dot less one per pose for its T_k (plus one: fit_plate's
# count, for a single pose) is what pins P0, and choose_degree's cubic needs 100 of them. At the ok
# limits of n_poses (20) and dots_per_pose_min (9) it is at least 20 x 8 + 1 = 161, so with
# hull_frac >= 0.40 the fit is the cubic a lens's radial r^3 term needs; below those limits they
# already warn. A check that can never decide the verdict would only look like one more guard.
_CHECKS = {
    "top_plate": (
        ("intrinsic_rms_um", "le", 2.0, "um", "خطای مدل دوربین بالا (rms)"),
        ("intrinsic_max_um", "le", 8.0, "um", "بیشترین خطای مدل دوربین بالا"),
        ("gantry_rms_um", "le", 10.0, "um", "خطای مدل حرکت گانتری (rms)"),
        ("n_poses", "ge", 20, "count", "تعداد توقف‌های اندازه‌گیری‌شده"),
        ("dots_per_pose_min", "ge", DOTS_MIN, "count", "کمترین تعداد نقطه در یک توقف"),
        ("hull_frac", "ge", 0.40, "ratio", "بخشی از تصویر که نقطه‌های همه‌ی توقف‌ها پوشانده‌اند"),
        ("repeat_um", "le", 10.0, "um", "اختلاف برگشت به نقطه‌ی شروع (لغزش صفحه یا گانتری)"),
    ),
    "bottom_map": (
        ("rms_px", "le", 0.3, "px", "خطای نقشه‌ی دوربین پایین (rms)"),
        ("max_px", "le", 1.0, "px", "بیشترین خطای نقشه‌ی دوربین پایین"),
        # section 7's n >= 20, counted at different places: a grid shrunk to one spot is not 20 stops
        ("n_distinct", "ge", 20, "count", "تعداد جاهای متفاوتِ اندازه‌گیری‌شده"),
    ),
}
# Checks in um that are not a fit's residual, so residual_detail never words them as one.
_NOT_RESIDUAL = ("repeat_um",)


def _grade(value, rule, limit, warn_factor=2.0):
    """ok / warn / fail of one figure. A value that is missing or not a number fails."""
    v = _num(value)
    if v is None:
        return "fail"
    if rule == "le":
        return "ok" if v <= limit else ("warn" if v <= warn_factor * limit else "fail")
    return "ok" if v >= limit else ("warn" if v >= limit / warn_factor else "fail")


def _check(cid, level, value, limit, warn_limit, unit, fa):
    return {"id": cid, "ok": level == "ok", "level": level, "value": _num(value), "limit": limit,
            "warn_limit": warn_limit, "unit": unit, "fa": fa}


def verdict_for(kind, result):
    """{level: "ok"|"warn"|"fail", checks: [{id, ok, level, value, limit, warn_limit, unit, fa}]}
    by plan0201 section 7; the level is the worst check's.

      top_plate   intrinsic rms <= 2 um, max <= 8 um, gantry rms <= 10 um, >= 20 poses, >= 9
                  (DOTS_MIN) dots kept at every pose, a union hull >= 0.40 of the frame, back at
                  the start within 10 um (_CHECKS says why each); warn up to 2x those (half, for
                  counts and the hull)
      bottom_map  rms <= 0.3 px, max <= 1 px, n_distinct (stops at different places) >= 20;
                  warn up to 2x (half, for the count)
      nozzle_axes per measured nozzle: circle rms <= 5 um (warn <= 10), >= 6 angles (else fail);
                  result {"nozzles": {"<n>": {"rms_um", "n_angles"} | {"skipped": reason}}}
      r_cal       angle rms <= 1 deg, |closure| <= 2 deg, 0.5 <= |k_R| / 17.778 <= 2, else warn;
                  r_not_turned fails; result = vision_core.r_scale_from_turns' fields
    Everything else is reported, not graded. A verdict grades a fit: it is not a safety
    function."""
    checks = []
    res = result if isinstance(result, dict) else {}
    if kind in _CHECKS:
        for key, rule, lim, unit, fa in _CHECKS[kind]:
            warn = 2.0 * lim if rule == "le" else lim / 2.0
            checks.append(_check(key, _grade(res.get(key), rule, lim), res.get(key), lim, warn, unit, fa))
    elif kind == "nozzle_axes":
        noz = res.get("nozzles") if isinstance(res.get("nozzles"), dict) else {}
        measured = 0
        for n in sorted(noz, key=lambda s: int(s) if str(s).isdigit() else 99):
            one = noz[n] if isinstance(noz[n], dict) else {}
            if one.get("skipped"):
                continue
            measured += 1
            checks.append(_check("axis_rms_um_%s" % n, _grade(one.get("rms_um"), "le", 5.0), one.get("rms_um"), 5.0, 10.0,
                                 "um", "خطای دایره‌ی محور نازل %s" % fa_num(int(n) if str(n).isdigit() else 0)))
            na = _num(one.get("n_angles"))
            checks.append(_check("angles_%s" % n, "ok" if na is not None and na >= 6 else "fail", na, 6, 6, "count",
                                 "تعداد زاویه‌های نازل %s" % fa_num(int(n) if str(n).isdigit() else 0)))
        if not measured:
            checks.append(_check("nozzles_measured", "fail", 0, 1, 1, "count",
                                 "تعداد نازل‌های اندازه‌گیری‌شده"))
    elif kind == "r_cal":
        if res.get("reason") == "r_not_turned" or _num(res.get("k_r")) is None:
            checks.append(_check("r_turned", "fail", None, None, None, "deg",
                                 "چرخیدن نازل در هر گام"))
        else:
            rms, clo = _num(res.get("angle_rms_deg")), _num(res.get("closure_deg"))
            ratio = abs(float(res["k_r"])) / vcore.K_R_DEFAULT
            checks.append(_check("angle_rms_deg", "ok" if rms is not None and rms <= 1.0 else "warn", rms, 1.0, None, "deg",
                                 "پراکندگی زاویه‌ها"))
            checks.append(_check("closure_deg", "ok" if clo is not None and abs(clo) <= 2.0 else "warn", clo, 2.0, None, "deg",
                                 "بسته‌شدن دور (برگشت به زاویه‌ی اول)"))
            checks.append(_check("k_r_ratio", "ok" if 0.5 <= ratio <= 2.0 else "warn", ratio, [0.5, 2.0], None, "ratio",
                                 "نسبت گام بر درجه به عدد کارخانه"))
    else:
        checks.append(_check("kind", "fail", None, None, None, None, "نوع ناشناخته"))
    level = max((c["level"] for c in checks), key=LEVELS.index) if checks else "fail"
    return {"level": level, "checks": checks}


def residual_detail(verdict, result=None):
    """The fit_residual message's detail for a warn or fail verdict, else None: the worst check -
    a residual before a count - as {check, level, value, limit, unit, fa, x, lim}.

    x and lim are what section 7's template interpolates as 'x um ... lim um', so they are set
    ONLY for a residual: um as it is, px converted with the result's um_per_px. For anything
    else - a count (too few stops, too few dots per stop), an angle, a ratio, a px figure with
    no scale to convert it, or a length that is not a fit's residual (_NOT_RESIDUAL: the plate's
    return to its start, whose remedy is a plate that cannot slip, not a cleaner plate) - x and
    lim are None, and value / limit / unit / fa (the check's Persian name) say what fell short;
    the page words that case from fa, never with the residual template."""
    if not verdict or verdict.get("level") == "ok":
        return None
    bad = [c for c in verdict.get("checks", []) if c["level"] != "ok"]
    if not bad:
        return None

    def residual(c):
        return c["unit"] in ("um", "px") and c["id"] not in _NOT_RESIDUAL

    bad.sort(key=lambda c: (-LEVELS.index(c["level"]), not residual(c)))
    c = bad[0]
    x = lim = None
    v, limit = _num(c["value"]), _num(c["limit"])
    um = _num((result or {}).get("um_per_px"))
    if residual(c) and c["unit"] == "um":
        x, lim = v, limit
    elif residual(c) and um is not None and um > 0:
        x, lim = (None if v is None else v * um), (None if limit is None else limit * um)
    return {"check": c["id"], "level": c["level"], "value": c["value"], "limit": c["limit"], "unit": c["unit"],
            "fa": c["fa"], "x": None if x is None else round(x, 2), "lim": None if lim is None else round(lim, 2)}


def key_fa(kind, result):
    """The one-line Persian summary of a record, for the history and the summary tiles."""
    r = result if isinstance(result, dict) else {}
    try:
        if kind == "top_plate":
            g = r.get("gantry") or {}
            sx, sy = _num(g.get("scale_x")), _num(g.get("scale_y"))
            sq = _num(g.get("nonortho_mrad"))
            return "%s µm/px · X %s٪ · Y %s٪ · گونیا %s µm در ۱۰۰ mm" % (
                fa_num((r.get("camera") or {}).get("um_per_px"), 2),
                fa_num(None if sx is None else (sx - 1.0) * 100.0, 2, True),
                fa_num(None if sy is None else (sy - 1.0) * 100.0, 2, True),
                fa_num(None if sq is None else abs(sq) * 100.0, 0))
        if kind == "bottom_map":
            return "%s µm/px (با حرکت گانتری) · آینه‌ای: %s" % (
                fa_num(r.get("um_per_px"), 2), "بله" if r.get("mirrored") else "خیر")
        if kind == "nozzle_axes":
            noz = r.get("nozzles") if isinstance(r.get("nozzles"), dict) else {}
            got = [v for v in noz.values() if isinstance(v, dict) and not v.get("skipped")]
            runs = [_num(v.get("runout_um")) for v in got]
            runs = [x for x in runs if x is not None]
            return "%s نازل · لنگی بیشینه %s µm" % (
                fa_num(len(got)), fa_num(max(runs) if runs else None, 0))
        if kind == "r_cal":
            return "%s گام بر درجه · جهت اندازه‌گیری‌شده" % fa_num(r.get("k_r"), 2, True)
    except Exception:
        pass
    return ""


# =======================================================================================
# The records store
# =======================================================================================

def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _atomic_write(path, data):
    """data -> path through a temporary file and os.replace, so a reader never sees half a file
    and a crash never leaves one under the final name. Windows: a reader holding the file open
    can make os.replace fail for a moment, so it is tried a few times."""
    tmp = "%s.%d.%d.tmp" % (path, os.getpid(), threading.get_ident())
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    for attempt in range(5):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:
            if attempt == 4:
                try:
                    os.remove(tmp)
                except OSError:
                    pass
                raise
            time.sleep(0.05)


class Store:
    """Calibration records under `root` (camera_service: <dir>/vision-cal):

        records/<id>.json            the record, canonical JSON, never overwritten
        records/<id>.samples.json    its measurements; sha256 and size inside the record
        active.json                  {kind: id} of the record each consumer uses

    The id is vision_core.record_id(kind, record without its id): kind-<16 hex>. Callers that
    share a Store between threads serialise save/activate themselves (camera_service holds a
    lock); every write is atomic on its own."""

    def __init__(self, root):
        self.root = root
        self.records = os.path.join(root, "records")
        self.active_path = os.path.join(root, "active.json")

    @staticmethod
    def valid_id(rid):
        return isinstance(rid, str) and bool(_RECORD_ID.match(rid))

    def _path(self, rid, suffix=".json"):
        if not self.valid_id(rid):
            raise Refusal(400, "bad_request", param="id", value=rid)
        return os.path.join(self.records, rid + suffix)

    def _write_once(self, path, data):
        if os.path.exists(path):
            with open(path, "rb") as f:
                if f.read() == data:
                    return
            raise ValueError("%s exists with other content - records are immutable" % os.path.basename(path))
        _atomic_write(path, data)

    @staticmethod
    def _prepare(record, samples):
        body = _plain(record)
        body.pop("id", None)
        kind = body.get("kind")
        if kind not in CAL_KINDS:
            raise ValueError("not a calibration kind: %r" % (kind,))
        sb = None
        if samples is not None:
            sb = vcore.canonical_json(samples)
            n = len(samples.get("samples", [])) if isinstance(samples, dict) else None
            body["samples"] = {"sha256": _sha(sb), "bytes": len(sb), "n": n}
        else:
            body["samples"] = None
        return vcore.record_id(kind, body), body, sb

    @classmethod
    def id_of(cls, record, samples=None):
        """The id save() will give this record - so evidence written before it can name it."""
        return cls._prepare(record, samples)[0]

    def save(self, record, samples=None):
        """Store a record (and its samples sidecar) and return its id. The same record saved
        twice is the same file; nothing is ever overwritten."""
        rid, body, sb = self._prepare(record, samples)
        os.makedirs(self.records, exist_ok=True)
        if sb is not None:
            self._write_once(self._path(rid, ".samples.json"), sb)
        self._write_once(self._path(rid), vcore.canonical_json(dict(body, id=rid)))
        return rid

    def get(self, rid):
        """The record, or Refusal: 404 not_found when there is none, 500 internal_error when the
        file cannot be read."""
        path = self._path(rid)
        if not os.path.exists(path):
            raise Refusal(404, "not_found", id=rid)
        try:
            with open(path, "rb") as f:
                rec = json.loads(f.read().decode("utf-8"))
        except Exception as e:
            raise Refusal(500, "internal_error", error="vision-cal/records/%s.json: %s: %s" % (rid, type(e).__name__, e))
        if not isinstance(rec, dict):
            raise Refusal(500, "internal_error", error="vision-cal/records/%s.json is not a JSON object" % rid)
        return rec

    def verify(self, rid):
        """(ok, why): the record hashes to its own id and name, and its samples sidecar to the
        sha256 the record holds."""
        rec = self.get(rid)
        body = {k: v for k, v in rec.items() if k != "id"}
        if rec.get("id") != rid:
            return False, "the record's id is %r, its file name %r" % (rec.get("id"), rid)
        if vcore.record_id(body.get("kind"), body) != rid:
            return False, "the record does not hash to its id"
        smp = rec.get("samples")
        if isinstance(smp, dict):
            try:
                with open(self._path(rid, ".samples.json"), "rb") as f:
                    if _sha(f.read()) != smp.get("sha256"):
                        return False, "the samples file does not match the sha256 in the record"
            except OSError as e:
                return False, "the samples file cannot be read: %s" % e
        return True, None

    def _active_raw(self):
        if not os.path.exists(self.active_path):
            return {}
        try:
            with open(self.active_path, "rb") as f:
                act = json.loads(f.read().decode("utf-8"))
        except Exception as e:
            raise Refusal(500, "internal_error", error="vision-cal/active.json: %s: %s" % (type(e).__name__, e))
        if not isinstance(act, dict):
            raise Refusal(500, "internal_error", error="vision-cal/active.json is not a JSON object")
        return act

    def active(self):
        """{kind: id} from active.json ({} when there is none). A file that cannot be read, or a
        calibration kind whose entry is not a record id, is Refusal 500 - like camera_service's
        _active_calibration, a pointer that cannot be read never passes for no calibration."""
        act = self._active_raw()
        out = {}
        for kind in CAL_KINDS:
            rid = act.get(kind)
            if rid is None:
                continue
            if not self.valid_id(rid) or not rid.startswith(kind + "-"):
                raise Refusal(500, "internal_error", error="vision-cal/active.json: %s is not a %s record id" % (kind, kind))
            out[kind] = rid
        return out

    def activate(self, rid):
        """Make record `rid` the active one of its kind; returns the new {kind: id}. Refused:
        not_found, a record that does not verify (internal_error), and a fail-level verdict
        (fit_residual, 409) - a failed calibration is kept for the history and never used.
        active.json is rewritten whole (temporary file, then os.replace); keys it holds that
        are not calibration kinds are kept as they were."""
        rec = self.get(rid)
        ok, why = self.verify(rid)
        if not ok:
            raise Refusal(500, "internal_error", error="vision-cal/records/%s.json: %s" % (rid, why))
        level = (rec.get("verdict") or {}).get("level")
        if level not in ("ok", "warn"):
            det = dict(residual_detail(rec.get("verdict"), rec.get("result")) or {}, id=rid, level=level)
            raise Refusal(409, "fit_residual", **det)
        self.active()       # refuses an active.json that cannot be read, before it is replaced
        act = self._active_raw()
        act[rec["kind"]] = rid
        os.makedirs(self.root, exist_ok=True)
        _atomic_write(self.active_path, vcore.canonical_json(act))
        return self.active()

    def history(self, kind=None, limit=30):
        """[{id, kind, created_utc, key_fa, verdict, active}], newest first. A record file that
        cannot be read is listed with verdict null and key_fa naming the problem."""
        try:
            names = os.listdir(self.records)
        except OSError:
            return []
        act = self.active()
        rows = []
        for name in names:
            if not name.endswith(".json") or name.endswith(".samples.json"):
                continue
            rid = name[:-5]
            if not self.valid_id(rid) or (kind and not rid.startswith(kind + "-")):
                continue
            try:
                rec = self.get(rid)
                rows.append({"id": rid, "kind": rec.get("kind"), "created_utc": rec.get("created_utc"),
                             "key_fa": key_fa(rec.get("kind"), rec.get("result")),
                             "verdict": (rec.get("verdict") or {}).get("level"),
                             "active": act.get(rec.get("kind")) == rid})
            except Refusal as r:
                rows.append({"id": rid, "kind": rid.rsplit("-", 1)[0], "created_utc": None,
                             "key_fa": str(r.detail.get("error")), "verdict": None, "active": False})
        rows.sort(key=lambda r: (r["created_utc"] or "", r["id"]), reverse=True)
        return rows[:max(1, int(limit))]


def summary(rec):
    """What /api/v2/cal/active shows of one record."""
    if not isinstance(rec, dict):
        return None
    return {"id": rec.get("id"), "kind": rec.get("kind"), "created_utc": rec.get("created_utc"),
            "verdict": (rec.get("verdict") or {}).get("level"), "key_fa": key_fa(rec.get("kind"), rec.get("result")),
            "camera": rec.get("camera"), "image": rec.get("image"), "datum_id": (rec.get("provenance") or {}).get("datum_id"),
            "result": rec.get("result")}


def bridges(active_records):
    """The matrices the page posts to /api/topcam/cal (cam_*) and ?cam=bottom (bcam_*), from the
    active top_plate and bottom_map records; None where there is none. The caller passes only
    records that verified (camera_service: a record that no longer hashes to its id moves
    nothing, and drives no centring); one marked verified False gives None here too."""
    def pick(kind, key):
        rec = active_records.get(kind) if isinstance(active_records, dict) else None
        if not isinstance(rec, dict) or rec.get("verified") is False:
            return None
        res = rec.get("result")
        return res.get(key) if isinstance(res, dict) else None
    return {"cam_preview": pick("top_plate", "cam_preview"), "bcam_preview": pick("bottom_map", "bcam_preview")}


def software_block(paths):
    """The software a record was made with: sha256 of each named source file (None when it
    cannot be read) and the python / OpenCV / numpy versions. paths: {name: file path}."""
    files = {}
    for name in sorted(paths):
        try:
            with open(paths[name], "rb") as f:
                files[name] = _sha(f.read())
        except Exception:
            files[name] = None
    return {"sha256": files, "python": sys.version.split()[0],
            "cv2": getattr(vcore.cv2, "__version__", None), "numpy": getattr(np, "__version__", None),
            "platform": sys.platform}


# =======================================================================================
# Offsets
# =======================================================================================

def _ps_true(v):
    """PowerShell's truth of a value read from JSON (what `if ($v)` does)."""
    if v is None:
        return False
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return v != 0
    if isinstance(v, str):
        return len(v) > 0
    if isinstance(v, list):
        return False if not v else (_ps_true(v[0]) if len(v) == 1 else True)
    return True     # an object, even an empty one


def _ps_string(v):
    """PowerShell's [string] of a value read from JSON, as far as the comparisons below need it:
    a string as it is, null '', a boolean True / False, an array its elements joined by spaces,
    a whole double without its '.0'. An object never reads as a frame name (json text here)."""
    if v is None:
        return ""
    if isinstance(v, bool):
        return "True" if v else "False"
    if isinstance(v, str):
        return v
    if isinstance(v, list):
        return " ".join(_ps_string(e) for e in v)
    if isinstance(v, float) and math.isfinite(v) and v.is_integer():
        return str(int(v))
    if isinstance(v, (int, float)):
        return str(v)
    return json.dumps(v)


def _ps_finite(v, max_abs):
    """webui-server.ps1 Test-FiniteNumber: a JSON number (not a boolean or a string), finite,
    |v| <= max_abs."""
    return _num(v) is not None and abs(float(v)) <= max_abs


def infer_offset_frame(calib):
    """The frame nozzle-calibration.json's offsets are in: "nozzle_1" or "top_camera_legacy".
    Mirrors webui-server.ps1 Get-CalibFrame line for line (commit C2):
      offset_frame when present (PowerShell-true) -> that string;
      else top_link present (not null) -> "nozzle_1";
      else nozzle 1's offset_source starts with "imprint" (case-sensitive) and its offset is
        two finite numbers within 1000 mm, not both 0 -> "top_camera_legacy";
      else "nozzle_1"."""
    if calib is None:
        return "nozzle_1"
    if not isinstance(calib, dict):
        return "nozzle_1"
    of = calib.get("offset_frame")
    if _ps_true(of):
        return _ps_string(of)
    if calib.get("top_link") is not None:
        return "nozzle_1"
    noz = calib.get("nozzles")
    n1 = noz.get("1") if _ps_true(noz) and isinstance(noz, dict) else None
    src = _ps_string(n1.get("offset_source") if isinstance(n1, dict) else None)
    if not _ps_true(n1) or not src.startswith("imprint"):
        return "nozzle_1"
    x, y = n1.get("offset_x_mm"), n1.get("offset_y_mm")
    if _ps_finite(x, 1000) and _ps_finite(y, 1000) and not (_ps_finite(x, 0) and _ps_finite(y, 0)):
        return "top_camera_legacy"
    return "nozzle_1"
