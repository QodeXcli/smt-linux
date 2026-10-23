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
    {op:"ask", fa}                 {op:"measure", what:"dots"|"tip"|"sharpness", cam, frames, pose}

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

Kinds: plate (B1: the top camera and the gantry scale, over the glass dot plate), tipgrid
(B2: the bottom camera, mapped with a nozzle tip) and axes (B3, commit C6: each nozzle's rotation
axis on the bottom camera, its focus depth and its runout, and the offsets they give in the
nozzle_1 frame - propose_offsets), and part, part_turns and part_verify (commit C7): a part on the
nozzle seen from three R angles, the R scale and its direction from a part, and the rotate-and-
verify of a correction. A part session's finish writes evidence (pick_verify or pick_reject) rather
than a calibration record; part_verify reports and stores nothing.

A further kind, focus, is the nozzle-tip autofocus: one nozzle's Z is stepped through a short window
round the depth the operator set by hand, the bottom camera's detection-free focus score
(vision_core.focus_stats) is read at each depth, and the nozzle is left at the sharpest one. Like
part_verify it reports and stores nothing, it has no bottom map and moves no gantry, and it is the
only kind whose whole plan is Z: plan_focus and FocusSession carry the standing residuals below in
their own docstrings.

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
    #   not_available       a session kind that arrives with a later commit (detail.kind,
    #                       detail.commit). Since C7 no kind is refused this way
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
    # this module, commit C6 (B3, not in section 7):
    #   nozzle_no_offset    a nozzle of the axes run has no offset in the nozzle-calibration data
    #                       the page sent (detail: n, frame), or the page sent none: the gantry
    #                       pose that brings it over the bottom camera would be a guess. Nothing
    #                       moved. Untick the nozzle, or measure its offset first (the nozzle-1
    #                       frame wizard) or enter a measured one by hand, and run again. A factory
    #                       seed is not a measurement, so it is not a remedy
    "nozzle_no_offset",
    #   z_scale_unknown     the status has no z_cfg.z_pulses_per_mm (a positive number), so a Z
    #                       depth in mm cannot be computed: refused before anything is sent. B3
    #                       always needs it; B1 and B2 need it only when a nozzle is down. The
    #                       scale itself is read from the head configuration by the server and is
    #                       checked by nothing (docs/SAFETY-RESIDUALS.md, 2026-10-20, 0201 C6).
    #                       detail: n, why (no_z_cfg)
    #   r_not_turned        also B3 (B2's R calibration already uses it): a nozzle's tip moved less
    #                       than AXES_TURN_FLOOR_UM across its eight views, or its views do not
    #                       describe a circle, so R is not seen to turn it. For nozzle 1 the run
    #                       ends (it is the reference); for another nozzle it is skipped with this
    #                       reason and no offset is proposed for it. detail: n, tip_spread_um,
    #                       floor_um, fit (B3); the B2 detail is d, e, n
    "z_scale_unknown",
    #   (C7, the part kinds - part, part_turns, part_verify)
    #   r_cal_missing       the part session with executor "server" has no verified active r_cal
    #                       record: R's signed k_R, which says which way a nozzle turns a part, is
    #                       not measured, and the factory figure is not allowed to decide it. Run
    #                       part_turns (the R scale check) first. detail: n, why (server | turn). turn:
    #                       a part_verify that turns R needs the measured scale the check used (the
    #                       active record, k_r_assumed false) - the factory figure never turns a part
    #   part_move_too_large part_verify's gantry move (|gantry_add|, limit PART_VERIFY_MAX_MM) or its
    #                       rotation (|r_steps|, limit PART_R_STEPS_MAX) is larger than it may be:
    #                       refused before anything moves. detail: n, why (gantry | rotation), d, lim,
    #                       r_steps, r_lim. The part check gives the same reason as its VERDICT when its
    #                       own correction is past these limits (detail.in_check true): a check whose
    #                       correction part_verify could not carry out is never ok
    "r_cal_missing", "part_move_too_large",
    #   (the nozzle-tip autofocus - the focus kind; the page's VISION_FA needs Persian for each)
    #   focus_window_too_short  less than two steps (0.5 mm) of room above the nozzle's hand-set depth that
    #                       stays below home, or a window that spans fewer than two steps (the bottom is
    #                       cut at the machine's deepest allowed depth when the status gives it): nothing
    #                       is sent. detail: n, room_mm, need_mm, z_ref_mm, top_mm, bottom_mm
    #   focus_dark          the middle of the picture is too dark to score (below vision_core.FOCUS_MEAN_MIN
    #                       grey levels). Also the live route's refusal. detail: mean, min (+ n, z_mm)
    #   focus_no_signal     a frame's score is not a finite number, or the frame cannot be scored at all
    #                       (detail.why not_finite / unusable_frame). A curve that is ~0 at every depth is
    #                       NOT this: it ends as focus_flat (no nozzle in view, a covered lens, a lamp that
    #                       is off all look like that)
    #   focus_flat, focus_peak_above_window, focus_peak_below_window, focus_low_prominence,
    #   focus_saturated, focus_exposure_unstable, focus_verify_failed
    #                       the fail verdicts of a scan that ran to its end (vision_core.FocusScan's flat /
    #                       peak_above_window / peak_below_window / low_prominence / saturated /
    #                       exposure_unstable, and focus_verify). Each is the REASON of a finish answer
    #                       with verdict fail, after the nozzle was sent back to the hand-set depth
    #   focus_move_budget   a bug guard: the running plan would send more Z moves than the window
    #                       allows, or a move outside the window, or a second nozzle. The run ends where
    #                       it is. detail: why, moves, max
    "focus_window_too_short", "focus_dark", "focus_no_signal", "focus_flat", "focus_peak_above_window",
    "focus_peak_below_window", "focus_low_prominence", "focus_saturated", "focus_exposure_unstable",
    "focus_verify_failed", "focus_move_budget",
)

# What each session kind produces, and the record kinds the store keeps (camera_service.CAL_KINDS).
CAL_KINDS = ("top_plate", "bottom_map", "nozzle_axes", "r_cal")
LATER_KINDS = {}     # kinds answered not_available until their commit landed (none since C7)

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


def _z_max_down(status):
    """The deepest Z the host will send, in mm (z_cfg.z_max_down_mm), or None when the status does not carry it.
    The PowerShell host refuses a Z step past it (Move-NozzleZ); no controller or drive does."""
    zc = status.get("z_cfg") if isinstance(status, dict) else None
    v = _num(zc.get("z_max_down_mm")) if isinstance(zc, dict) else None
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


def _raise_ops(status, keep=(), z_ms_per_mm=Z_MS_PER_MM, why=None):
    """z -> 0 for every nozzle the status believes is down (and homed), except `keep`, then one
    wait for the deepest. plan0201 section 1: the server lets the gantry travel with a nozzle up
    to 10 mm down, so a plan raises them itself before it moves the gantry.
    WARNING: a belief, not a measurement - Z is not acknowledged, and a nozzle whose height is
    unknown (no head reset this session, or one that did not home) reads 0 and is not raised.
    The depth of a nozzle that is down is in mm only with the status's z_pulses_per_mm: without it
    the plan is refused (z_scale_unknown) rather than assuming 100 pulses/mm; a plan with nothing
    down needs no scale and is not refused for lacking one.
    why: the Persian line of each raise, with one %s for the nozzle number (the default says it is
    done before the gantry moves, which a plan that moves no gantry - the autofocus - must not say).
    These are Z commands under the standing residuals: the E-stop is single-channel and needs a person;
    there is no EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces
    a travel limit; the head board acknowledges nothing, so the raise is a belief and the wait a guess;
    no software stop is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
    ppm = _z_ppm(status)
    unhomed = status.get("z_unhomed") if isinstance(status.get("z_unhomed"), list) else []
    if status.get("z_homed") is not True:
        return []
    ops, deepest = [], 0.0
    for n in range(1, _nozzle_count(status) + 1):
        z = _z_steps(status, n)
        if n in keep or n in unhomed or z is None or z <= 0:
            continue
        if ppm is None:
            raise Refusal(409, "z_scale_unknown", n=n, why="no_z_cfg")
        mm = z / ppm
        deepest = max(deepest, mm)
        ops.append(_op("z", (why or "بالا بردن نازل %s پیش از حرکت گانتری") % fa_num(n),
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
# B3: the nozzles' rotation axes, focus depths and offsets (commit C6)
# =======================================================================================

AXES_NOZZLES = [1, 3, 4, 6]     # plan0201 section 6: 5 has no tip, 7 and 8 were off on the old machine
AXES_WINDOW_MM = (-1.0, 0.5)    # the focus sweep, mm from nozzle 1's hand-set depth (+ is deeper)
AXES_WINDOW_UP_MAX_MM = 2.0     # the highest a sweep may start above that depth
AXES_WINDOW_DOWN_MAX_MM = 1.0   # the deepest a sweep may go below it (bad_request beyond: a decision,
                                # not a measured clearance - nobody has measured how far below the
                                # focus the tip meets the bottom camera's window)
AXES_SWEEP_STEP_MM = 0.25
AXES_TURNS = 7                  # R: the first view, then 7 turns of `steps`, then back by 7 x steps
AXES_RECENTRE_MM = 2.0          # how far (per axis) the later stations may follow nozzle 1's measured axis
AXES_TIP_SEARCH_FRAC = 0.3      # a later nozzle's tip is looked for within 0.3 x min(w, h) px of where expected
AXES_ROI_R = 2.5                # the sharpness window: +-(2.5 r + 20) px round the tip that was found
AXES_ROI_PAD_PX = 20.0
# A nozzle is seen to turn only when its tip moves at least this far (um, peak distance from the
# mean of its views) and its views describe a circle. A DECISION, not a measurement: the tip-centre
# noise of this camera is measured nowhere on this machine, and the simulated rig's is about 1 um.
# A runout under the floor, and a head board that did not turn the nozzle, read the same - the views
# do not move - so both are reported as not turned rather than measured as a centred axis. This is
# the check that stops a dead R from being written as a runout of 0 um with an axis at the tip.
AXES_TURN_FLOOR_UM = 3.0


def _turned(fit, tip_spread_um):
    """Is a nozzle seen to turn? Its views must describe a circle (fit "circle", not the mean of
    the views) and the tip must have moved AXES_TURN_FLOOR_UM across them (tip_spread_um, from the
    view positions and not from the fit). Used by the session, which skips or ends on False, and by
    the verdict, which fails on it."""
    s = _num(tip_spread_um)
    return fit == "circle" and s is not None and s >= AXES_TURN_FLOOR_UM


def axes_params(p):
    """B3's params, checked (bad_request outside the ranges), with plan0201 section 5.1's defaults:
    nozzles [1, 3, 4, 6] (sorted, so nozzle 1 is first when listed), focus_window_mm [-1.0, 0.5]
    (a single number is the depth below, with -1.0 above), steps 800, r_ms_per_step 0.3,
    z_ms_per_mm 100, recentre_mm 2.0."""
    p = p if isinstance(p, dict) else {}
    raw = p.get("nozzles", AXES_NOZZLES)
    if not isinstance(raw, (list, tuple)) or not raw or len(raw) > 12:
        raise Refusal(400, "bad_request", param="params.nozzles", value=raw)
    nozzles = []
    for v in raw:
        n = _num(v)
        if n is None or n != int(n) or not 1 <= n <= 12 or int(n) in nozzles:
            raise Refusal(400, "bad_request", param="params.nozzles", value=raw, min=1, max=12)
        nozzles.append(int(n))
    win = p.get("focus_window_mm", list(AXES_WINDOW_MM))
    if _num(win) is not None:
        lo, hi = AXES_WINDOW_MM[0], _num(win)
    elif isinstance(win, (list, tuple)) and len(win) == 2 and _num(win[0]) is not None and _num(win[1]) is not None:
        lo, hi = _num(win[0]), _num(win[1])
    else:
        raise Refusal(400, "bad_request", param="params.focus_window_mm", value=win)
    if not (-AXES_WINDOW_UP_MAX_MM <= lo <= -AXES_SWEEP_STEP_MM and AXES_SWEEP_STEP_MM <= hi <= AXES_WINDOW_DOWN_MAX_MM):
        raise Refusal(400, "bad_request", param="params.focus_window_mm", value=win,
                      min=[-AXES_WINDOW_UP_MAX_MM, AXES_SWEEP_STEP_MM], max=[-AXES_SWEEP_STEP_MM, AXES_WINDOW_DOWN_MAX_MM])
    return {"nozzles": sorted(nozzles), "focus_window_mm": [lo, hi],
            "steps": _param(p, "steps", 800, 200, 1600, integer=True),
            "r_ms_per_step": _param(p, "r_ms_per_step", 0.3, 0.0, 10.0),
            "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0),
            "recentre_mm": _param(p, "recentre_mm", AXES_RECENTRE_MM, 0.0, 5.0)}


def axes_sweep(z_ref_mm, window):
    """The focus sweep's depths (mm down): z_ref + k x 0.25 for every k with lo <= k x 0.25 <= hi,
    above home (> 0). Never deeper than z_ref + hi: a window that is not a multiple of the step
    stops at the multiple above it."""
    lo, hi = float(window[0]), float(window[1])
    k0 = int(math.ceil(lo / AXES_SWEEP_STEP_MM - 1e-9))
    k1 = int(math.floor(hi / AXES_SWEEP_STEP_MM + 1e-9))
    pts = [round(float(z_ref_mm) + k * AXES_SWEEP_STEP_MM, 4) for k in range(k0, k1 + 1)]
    return [z for z in pts if z > 0.0]


def axes_seeds(calib, nozzles):
    """Where the plan expects each nozzle relative to nozzle 1: seed_n - seed_1 from the
    nozzle-calibration data the page sent (calib.nozzles["n"].offset_x_mm / offset_y_mm, in
    whatever frame the file is in - the difference is the same in both). In the nozzle_1 frame a
    missing nozzle 1 is 0, 0 by definition. A nozzle with no finite offset is nozzle_no_offset
    (409): where to put the gantry for it would be a guess. Returns ({n: (dx, dy)}, frame)."""
    frame = infer_offset_frame(calib)
    noz = calib.get("nozzles") if isinstance(calib, dict) and isinstance(calib.get("nozzles"), dict) else {}

    def seed(n):
        e = noz.get(str(n))
        x = _num(e.get("offset_x_mm")) if isinstance(e, dict) else None
        y = _num(e.get("offset_y_mm")) if isinstance(e, dict) else None
        if x is None or y is None or abs(x) > 1000.0 or abs(y) > 1000.0:
            return None
        return x, y

    s1 = seed(1)
    if s1 is None:
        if frame != "nozzle_1":
            raise Refusal(409, "nozzle_no_offset", n=1, frame=frame)
        s1 = (0.0, 0.0)
    out = {}
    for n in nozzles:
        if n == 1:
            out[1] = (0.0, 0.0)
            continue
        s = seed(n)
        if s is None:
            raise Refusal(409, "nozzle_no_offset", n=n, frame=frame, calib=calib is not None)
        out[n] = (s[0] - s1[0], s[1] - s1[1])
    return out, frame


def _r_wait_ms(steps, r_ms_per_step):
    return int(round(WAIT_BASE_MS + float(r_ms_per_step) * abs(float(steps))))


def _poses(ops, k0):
    """Number the measure ops' pose (the stop number messages give) from k0 on."""
    k = int(k0)
    for op in ops:
        if op.get("op") == "measure":
            op["pose"] = k
            k += 1
    return ops


def axes_station(G, seed_rel):
    """The gantry pose for a nozzle whose seed is seed_rel (seed_n - seed_1) from nozzle 1, when
    G puts nozzle 1 where it is wanted: G - (seed_n - seed_1) (the server's bcc - off_n)."""
    return round(float(G[0]) - float(seed_rel[0]), 4), round(float(G[1]) - float(seed_rel[1]), 4)


def _axes_head(n, station, z_ref, sweep, p, move):
    """One nozzle up to its focus: [the move to its station - every nozzle is up by then - and Z
    down to nozzle 1's hand-set depth,] the measurement that finds the tip, the focus sweep."""
    N = fa_num(n)
    zms = p["z_ms_per_mm"]
    frames = SETTLE_FRAMES["bottom"]
    ops = []
    if move:
        ops.append(_op("moveto", "بردن نازل %s روی دوربین پایین؛ همه‌ی نازل‌ها بالا هستند" % N,
                       x=round(station[0], 4), y=round(station[1], 4)))
        ops.append(_op("z", "پایین بردن نازل %s تا عمقی که برای نازل ۱ تنظیم کردید (%s mm)" % (N, fa_num(z_ref, 2)),
                       nozzle=n, mm=round(z_ref, 4)))
        ops.append(_op("wait", "صبر تا نازل %s پایین برود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N,
                       ms=_wait_ms(z_ref, zms)))
    ops.append(_op("measure", "پیدا کردن نوک نازل %s در تصویر دوربین پایین" % N,
                   what="tip", cam="bottom", frames=frames, nozzle=n, stage="locate"))
    prev = z_ref
    for k, z in enumerate(sweep):
        ops.append(_op("z", "جستجوی فوکوس نازل %s: عمق %s mm (%s از %s)" % (N, fa_num(z, 2), fa_num(k + 1), fa_num(len(sweep))),
                       nozzle=n, mm=round(z, 4)))
        ops.append(_op("wait", "صبر تا نازل %s به عمق تازه برسد" % N, ms=_wait_ms(z - prev, zms)))
        ops.append(_op("measure", "تیزی نوک نازل %s در عمق %s mm" % (N, fa_num(z, 2)),
                       what="sharpness", cam="bottom", frames=frames, nozzle=n, stage="sweep", z_mm=round(z, 4)))
        prev = z
    return ops


def _axes_tail(n, peak, prev, p):
    """One nozzle from its focus on: Z to the sharpest depth, the tip at 8 angles (the first view,
    then 7 turns of `steps`), back by 7 x steps (net 0) and a closure view, Z up."""
    N = fa_num(n)
    zms, rms, s = p["z_ms_per_mm"], p["r_ms_per_step"], int(p["steps"])
    frames = SETTLE_FRAMES["bottom"]
    ops = [_op("z", "بردن نازل %s به عمق تیزترین تصویر (%s mm)" % (N, fa_num(peak, 2)), nozzle=n, mm=round(peak, 4)),
           _op("wait", "صبر تا نازل %s به عمق فوکوس برسد" % N, ms=_wait_ms(peak - prev, zms)),
           _op("measure", "نوک نازل %s در زاویه‌ی ۱ از %s" % (N, fa_num(AXES_TURNS + 1)),
               what="tip", cam="bottom", frames=frames, nozzle=n, stage="angle", j=0)]
    for j in range(1, AXES_TURNS + 1):
        ops.append(_op("r", "چرخش نازل %s، %s از %s (%s گام)" % (N, fa_num(j), fa_num(AXES_TURNS), fa_num(s, 0, True)),
                       nozzle=n, steps=s))
        ops.append(_op("wait", "صبر تا چرخش نازل %s تمام شود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N, ms=_r_wait_ms(s, rms)))
        ops.append(_op("measure", "نوک نازل %s در زاویه‌ی %s از %s" % (N, fa_num(j + 1), fa_num(AXES_TURNS + 1)),
                       what="tip", cam="bottom", frames=frames, nozzle=n, stage="angle", j=j))
    back = -AXES_TURNS * s
    ops.append(_op("r", "برگرداندن چرخش نازل %s (%s گام؛ جمع چرخش‌ها صفر)" % (N, fa_num(back)), nozzle=n, steps=back))
    ops.append(_op("wait", "صبر تا چرخش برگشت نازل %s تمام شود" % N, ms=_r_wait_ms(back, rms)))
    ops.append(_op("measure", "نوک نازل %s پس از برگشت چرخش (بسته‌شدن دور)" % N,
                   what="tip", cam="bottom", frames=frames, nozzle=n, stage="closure"))
    ops.append(_op("z", "بالا بردن نازل %s" % N, nozzle=n, mm=0.0))
    ops.append(_op("wait", "صبر تا نازل %s بالا برود" % N, ms=_wait_ms(peak, zms)))
    return ops


def axes_nozzle_ops(n, station, z_ref, sweep, p, move):
    """Everything one nozzle's measurement sends, as the plan is confirmed: the tail's depth is
    z_ref until the sweep has found the focus (the session re-plans it then, never deeper than
    the sweep's deepest point).
    WARNING - this moves the gantry to the nozzle's station (when `move`), lowers that nozzle over
    the bottom camera to z_ref and the sweep's depths, and turns R by 7 x steps and back. The
    standing residuals hold for every one of these moves: the E-stop is single-channel and needs a
    person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is
    undetected; no controller or drive enforces a travel limit (the soft limits are host-only,
    relative to the session's datum); the head board acknowledges nothing, so every Z height and R
    angle here is what was sent; and no software stop is proven to reach the Z lifts (the effect of
    106r on a Z lift is unproven)."""
    return _axes_head(n, station, z_ref, sweep, p, move) + _axes_tail(n, z_ref, sweep[-1], p)


def plan_axes(status, calib, params=None, G=None):
    """B3's plan (plan0201 section 5.1, commit C6): each listed nozzle's rotation axis on the
    bottom camera, its focus depth and its runout. Returns (ops, info).

      * Nozzle 1 first, where the gantry stands and at the depth hamed set by hand over the bottom
        camera (z_ref = its commanded Z). ref_focus_not_set (409) when no head reset has homed the
        nozzles or nozzle 1 is not down (z_1 = 0); nozzle_unhomed when nozzle 1 is one the reset
        did not home - its depth is the reference for every other nozzle.
      * Every other nozzle at G - (seed_n - seed_1), seeds from `calib` (axes_seeds; a nozzle
        with none is nozzle_no_offset). G is where the gantry stands; the session moves G to
        nozzle 1's measured axis (g_1*) once it has it, when that is within recentre_mm.
      * The lower lamp is turned on; every nozzle the status believes down, other than nozzle 1
        when it is measured, is raised first (and nozzle 1 too when it is not).
      * A listed nozzle the last head reset did not home is skipped (info.skipped:
        nozzle_unhomed): it is never lowered, and the run goes on without it.
      * Per nozzle: the tip found at z_ref (an ask step when it is not in the image), a focus
        sweep from z_ref - 1.0 to z_ref + 0.5 mm in 0.25 mm steps (never deeper than z_ref + the
        window), Z to the sharpest depth, the tip at 8 angles - 7 turns of +steps, each followed
        by a wait and a view - then -7 x steps (net 0) and a closure view, then Z up.
      * Every gantry move comes after every nozzle is up again (z 0) - stricter than plan0201's
        "before every move longer than 2 mm".

    WARNING - this plan moves the gantry between the nozzles' stations, lowers ONE nozzle at a
    time over the bottom camera to at most nozzle 1's hand-set depth + the window (0.5 mm), and
    turns R by 7 x 800 steps and back. The E-stop is single-channel and needs a person; there is
    no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no
    controller or drive enforces a travel limit - the soft limits are host-only, relative to this
    session's datum; the head board acknowledges nothing, so every Z height and R angle here is
    what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is
    unproven): a nozzle the run leaves down stays down until the operator raises it. A run that
    ends part-way leaves R at the last angle it was sent, up to 7 x steps from zero, and no R return
    is sent: the run's end is not a return to the start, and nothing here moves R back.
    Z depths are in mm from z_pulses_per_mm of the status; without that scale the plan is refused
    (z_scale_unknown), never planned at an assumed 100 pulses/mm. That scale is read from the head
    configuration by the server and is checked by nothing."""
    p = axes_params(params)
    sx, sy = _status_xy(status)
    count = _nozzle_count(status)
    for n in p["nozzles"]:
        if n > count:
            raise Refusal(400, "bad_request", param="params.nozzles", value=n, nozzle_count=count)
    ppm = _z_ppm(status)
    if ppm is None:
        raise Refusal(409, "z_scale_unknown", n=1, why="no_z_cfg")
    z1 = _z_steps(status, 1)
    if status.get("z_homed") is not True:
        raise Refusal(409, "ref_focus_not_set", n=1, z_mm=None, why="not_homed")
    unhomed = _unhomed(status)
    if 1 in unhomed:
        raise Refusal(409, "nozzle_unhomed", n=1, why="reference")
    if z1 is None or z1 <= 0:
        raise Refusal(409, "ref_focus_not_set", n=1, z_mm=None if z1 is None else z1 / ppm)
    z_ref = z1 / ppm
    sweep = axes_sweep(z_ref, p["focus_window_mm"])
    if len(sweep) < 3:
        raise Refusal(409, "ref_focus_not_set", n=1, z_mm=z_ref, why="sweep_too_short")
    skipped = {n: "nozzle_unhomed" for n in p["nozzles"] if n in unhomed}
    order = [n for n in p["nozzles"] if n not in skipped]
    seeds, frame = axes_seeds(calib, order)
    G = (sx, sy) if G is None else (float(G[0]), float(G[1]))
    ops = [_op("light", "روشن کردن چراغ پایین تا نوک نازل‌ها دیده شود", cam="lower", state=1)]
    ops += _raise_ops(status, (1,) if 1 in order else (), p["z_ms_per_mm"])
    stations = {}
    for n in order:
        at_start = n == 1
        stations[n] = (sx, sy) if at_start else axes_station(G, seeds[n])
        ops += axes_nozzle_ops(n, stations[n], z_ref, sweep, p, not at_start)
    info = {"z_ref_mm": z_ref, "z_ref_steps": z1, "z_ppm": ppm,
            "order": order, "skipped": skipped, "seeds": seeds, "seed_frame": frame, "sweep": sweep,
            "G": G, "stations": stations, "params": p}
    return _number(_poses(ops, 0)), info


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


# A tip must stand out of the image: detect_tip alone used to fit a "tip" to sensor noise on a frame
# with none in it (measured: r 4.6 px, sharpness 4.7 on an empty 1280x1024 frame, noise 2 DN). The gate
# lives in vision_core now, where detect_tip applies it to every candidate BEFORE the hole rule; these names
# stay so that a caller and a test that read them here keep reading the same numbers.
TIP_MIN_CONTRAST_SIGMA = vcore.TIP_MIN_CONTRAST_SIGMA    # metal against background, in noise sigmas ...
TIP_MIN_CONTRAST_DN = vcore.TIP_MIN_CONTRAST_DN          # ... and in grey levels, for a frame with almost no noise
tip_contrast = vcore.tip_contrast


def measure_tip(img, near=None, search_px=None, nozzle=1):
    """One nozzle tip, sub-pixel (vision_core.detect_tip_why), or tip_not_found with detail why = the code
    detect_tip_why gives (saturated, flat, touches_edge, no_circle, no_edge, not_round, contrast, ambiguous; for
    contrast also contrast, noise, min - the figures this function always reported - and for the others the
    numbers that code carries, among them cands: what was seen)."""
    try:
        t, why = vcore.detect_tip_why(img, near, search_px)
    except ValueError:
        t, why = None, {"code": "bad_near"}
    if t is None:
        detail = {"n": int(nozzle), "why": why["code"]}
        detail.update((k, v) for k, v in why.items() if k != "code")
        return {"ok": False, "reason": "tip_not_found", "detail": detail}
    c, sigma = tip_contrast(img, t["u"], t["v"], t["r_px"])
    lim = None if sigma is None else max(TIP_MIN_CONTRAST_DN, TIP_MIN_CONTRAST_SIGMA * sigma)
    if c is None or not c >= lim:       # detect_tip_why has qualified it by the same figures; kept as a backstop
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
    disposition = "record"  # what finish() is for: a calibration record (the part kinds say otherwise)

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
        self.frames = {}            # "first" / "last": the evidence frames; a kind keeps more by name
                                    # (PartSession view_0..view_2, PartTurnsSession angle_j and closure,
                                    # AxesSession nozzle_<n>), and its _finish reads them from here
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
        if op.get("rejog"):
            self._on_rejog(i, op, g)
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

    def _on_rejog(self, i, op, g):
        """A measure marked rejog (the one after an ask step) at gantry pose g: the operator moved
        the gantry at the ask. The plate and tip-grid plans are laid out around their start, so
        the run starts again from here: the start moves to g (start_moves records it, and the
        page re-centres the envelope it confirmed on the new start). AxesSession overrides it."""
        if (g[0], g[1]) != tuple(self.start):
            self.start_moves.append({"i": i, "from": list(self.start), "to": [g[0], g[1]]})
            self.start = (g[0], g[1])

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
        # The first and last frames of the run, then any a kind keeps by name (AxesSession: one
        # per nozzle, "nozzle_<n>"), in name order.
        frames = [self.frames[w] for w in ("first", "last") if w in self.frames]
        frames += [self.frames[w] for w in sorted(self.frames) if w not in ("first", "last")]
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
        ppm = _z_ppm(status)
        if status.get("z_homed") is not True or z is None or z <= 0:
            raise Refusal(409, "ref_focus_not_set", n=n,
                          z_mm=None if z is None or status.get("z_homed") is not True or ppm is None else z / ppm)
        if ppm is None:     # the nozzle is down, and its depth is reported in mm: no scale, no plan
            raise Refusal(409, "z_scale_unknown", n=n, why="no_z_cfg")
        self.z_steps, self.z_ppm = z, ppm

    def _nozzle_down(self):
        n = self.params["nozzle"]
        return {"nozzle": n, "z_steps": self.z_steps, "z_mm": self.z_steps / self.z_ppm, "set_by": "hand"}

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
            "z_steps": self.z_steps, "z_ppm": self.z_ppm,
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


def nozzle_axis(views, J, c, g_ref, closure=None):
    """One nozzle's rotation axis from its tip seen at several R angles (plan0201 section 3).

    views: [{u, v, g: [x, y], r_steps}] - the tip's centre (px) and the gantry pose of each view,
    first view first. J: the bottom map (px per commanded mm, vision_core convention p = J g +
    p0), c: the image centre ((w - 1) / 2, (h - 1) / 2), g_ref: the pose the numbers are taken
    relative to (the fit's conditioning only).

    Each view gives w_j = g_j - J^-1 (t_j - c): the gantry pose that would put THAT view's tip on
    the image centre. As R turns, w_j goes round a circle whose centre is the pose that puts the
    AXIS on the centre - g_n* - and whose radius is the runout; vision_core.axis_from_points
    fits it (the circle when the runout is well above the noise and the views surround it, the
    mean otherwise, with runout 0). The tip minus the axis is g_n* - w_j, so the phase (machine
    angle, atan2(y, x)) is that vector's at the first view, taken at that view's r_steps - no
    steps-per-degree is assumed. A closure view (R back by the sum of the turns) gives
    closure_um, how far from the first view it came back. axis_px is where the axis is in the
    image with the gantry at the first view's pose.

    tip_spread_um is how far the tip moved across its views: the largest distance of a view's w_j
    from the mean of them, in um, taken from the view positions and not from the fit. A tip that R
    did not turn has a spread at the noise, and so does a centred one: _turned() reads a spread
    under AXES_TURN_FLOOR_UM as not turned, for both.

    Returns {axis_pose, axis_px, pose, runout_um, rms_um, fit, phase_deg, phase_r_steps,
    n_angles, step_deg, closure_um, points_um, tip_spread_um}."""
    Jm = np.asarray(J, dtype=np.float64).reshape(2, 2)
    Ji = vcore._inv2(Jm)
    c = np.asarray(c, dtype=np.float64)
    g_ref = np.asarray(g_ref, dtype=np.float64)

    def w_of(v):
        t = np.array([float(v["u"]), float(v["v"])])
        g = np.array([float(v["g"][0]), float(v["g"][1])])
        return g - g_ref - Ji @ (t - c)

    W = np.array([w_of(v) for v in views])
    if len(W) < 3 or not np.isfinite(W).all():
        raise ValueError("too_few_points")
    a, r, rms = vcore.axis_from_points(W)
    a = np.asarray(a, dtype=np.float64)
    fit = "circle" if r > 0 else "mean"
    off = a[None, :] - W                  # tip minus axis, machine mm, one row per view
    phase = math.degrees(math.atan2(off[0, 1], off[0, 0])) if fit == "circle" else None
    step = None
    if fit == "circle" and len(W) >= 2:
        th = np.degrees(np.arctan2(off[:, 1], off[:, 0]))
        dth = [((float(b) - float(x) + 180.0) % 360.0) - 180.0 for x, b in zip(th[:-1], th[1:])]
        step = float(np.median(dth))
    pose = np.array([float(views[0]["g"][0]), float(views[0]["g"][1])])
    axis_pose = g_ref + a
    spread = float(np.max(np.hypot(*(W - W.mean(axis=0)).T))) * 1000.0
    out = {"axis_pose": axis_pose, "axis_px": c + Jm @ (pose - axis_pose), "pose": pose,
           "runout_um": 1000.0 * float(r), "rms_um": 1000.0 * float(rms), "fit": fit,
           "phase_deg": phase, "phase_r_steps": views[0].get("r_steps"), "n_angles": int(len(W)),
           "step_deg": step, "closure_um": None, "points_um": 1000.0 * (W - a[None, :]),
           "tip_spread_um": spread}
    if closure is not None:
        out["closure_um"] = 1000.0 * float(np.hypot(*(w_of(closure) - W[0])))
    return out


def propose_offsets(result, datum_id=None):
    """The /api/calibration/apply-offsets body a B3 result gives, in the nozzle_1 frame (plan0201
    section 2): bottom_camera_center = g_1* (the gantry pose that puts nozzle 1's axis on the
    image centre), off_1 = (0, 0), off_n = -d_n = g_1* - g_n*, so the server's bcc - off_n is
    g_n* for every nozzle measured. Each nozzle also carries its focus depth (focus_z_steps) and
    runout (wobble_um, wobble_phase_deg - the phase at the record's phase_r_steps). A nozzle whose
    fit is the mean (no circle above the noise, so its axis is not measured) is left out, and so
    is a skipped one: no runout of 0 um is ever written for a tip R did not turn. record_id is the
    page's to add (a record cannot hold its own id). None when nozzle 1 was not measured (or its
    fit is the mean): offsets relative to it cannot be formed (reference_nozzle_missing), and
    nothing is proposed for the file.
    WARNING a focus_z_steps written to the file marks the nozzle calibrated, and from then on
    the server's move-to-bottom-cam lowers it to that depth on its own - open loop (Z is not
    acknowledged). The standing residuals hold for that motion: the E-stop is single-channel and
    needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2
    racking is undetected; no controller or drive enforces a travel limit (the soft limits are
    host-only); the vendor boards acknowledge nothing; and the effect of 106r on a Z lift is
    unproven, so no software stop is known to reach that nozzle's Z lift."""
    noz = result.get("nozzles") if isinstance(result, dict) and isinstance(result.get("nozzles"), dict) else {}
    one = noz.get("1")
    if (not isinstance(one, dict) or one.get("skipped") or one.get("fit") == "mean"
            or not isinstance(one.get("axis_pose"), (list, tuple))):
        return None
    g1 = [float(one["axis_pose"][0]), float(one["axis_pose"][1])]
    out = {"offset_frame": "nozzle_1", "datum_id": datum_id,
           "bottom_camera_center": {"x_mm": g1[0], "y_mm": g1[1]}, "nozzles": {}}
    for key in sorted(noz, key=lambda s: int(s) if str(s).isdigit() else 99):
        v = noz[key]
        if (not isinstance(v, dict) or v.get("skipped") or v.get("fit") == "mean"
                or not isinstance(v.get("axis_pose"), (list, tuple))):
            continue
        if str(key) == "1":
            ox = oy = 0.0
        else:
            ox, oy = g1[0] - float(v["axis_pose"][0]), g1[1] - float(v["axis_pose"][1])
        e = {"offset_x_mm": ox, "offset_y_mm": oy}
        if _num(v.get("focus_z_steps")) is not None:
            e["focus_z_steps"] = int(v["focus_z_steps"])
        if _num(v.get("runout_um")) is not None:
            e["wobble_um"] = round(float(v["runout_um"]), 2)
        if _num(v.get("phase_deg")) is not None:
            e["wobble_phase_deg"] = round(float(v["phase_deg"]), 2)
        out["nozzles"][str(key)] = e
    return out


class AxesSession(Session):
    """B3: each listed nozzle's rotation axis, focus depth and runout on the bottom camera, and the
    offsets they give in the nozzle_1 frame (plan_axes; propose_offsets).

    Needs the active bottom map (B2) - its J turns pixels into mm, and the frames must come from
    its camera at its size - else no_bottom_map. Per nozzle the session finds the tip at nozzle
    1's hand-set depth (an ask step when it is not in the image: hamed jogs it into view, and the
    rest of that nozzle's views are taken where he left the gantry), sweeps the depth, and
    decides there:
      * a sharpness that barely changes over the sweep (Z_FLAT_REL) - the head board did not move
        Z - ends the run: z_not_moved;
      * a sharpest view at either end of the sweep skips the nozzle (focus_not_found): it is
        raised and the run goes on;
      * otherwise Z goes to the sharpest depth (a parabola through the best view and its two
        neighbours, on whole Z steps) and the tip is seen at 8 angles and once more after R comes
        back. A tip lost there ends the run.
      * a tip whose 8 views do not describe a circle, or move less than AXES_TURN_FLOOR_UM across
        them (_turned), was not seen to turn: for nozzle 1 the run ends (r_not_turned, it is the
        reference); for any other nozzle it is skipped with r_not_turned and no offset is proposed.
    Nozzle 1's axis, once measured, is g_1*: the later stations move to g_1* - (seed_n - seed_1)
    when that is within recentre_mm of where they were planned, per axis (the envelope hamed
    confirmed says so); beyond it they stay where they were, which still brings each tip where
    nozzle 1's was, and the record says why. The tip a later nozzle is looked for at is where
    nozzle 1's was, moved by J for the gantry's offset from where nozzle 1 was found (_expected_px),
    whichever nozzle was measured first.
    WARNING the same residuals as plan_axes, each stated in full: the E-stop is single-channel and
    needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2
    racking is undetected; no controller or drive enforces a travel limit (the soft limits are
    host-only, relative to this session's datum); the vendor boards acknowledge nothing, so Z and R
    are beliefs; no software stop is proven to reach the Z lifts (the effect of 106r on a Z lift
    is unproven); and a run that ends part-way leaves R at the last angle it was sent, up to 7 x
    steps from zero, and sends no R return (the nozzle being measured is left down too)."""

    kind, record_kind, cam = "axes", "nozzle_axes", "bottom"
    MAX_ASKS = 3
    # The sweep's sharpness must change by at least 5 % of its largest value, or Z did not move.
    # A decision: a tip's sharpness in its window varies 0.4 % between frames (simulated, 2 DN of
    # noise), so 5 % is far above that; a lens whose depth of field is so deep that 1.5 mm of
    # travel changes the sharpness by less would read as z_not_moved too, and nobody has
    # measured this lens's.
    Z_FLAT_REL = 0.05
    ASK_FA = TipGridSession.ASK_FA

    def _params(self, p):
        return axes_params(p)

    def _preconditions(self, status):
        bm, J = _bottom_J(self.active)
        self.bmap, self.J = bm, J
        ops, info = plan_axes(status, self.calib, self.params)
        self.plan0, self.info = ops, info
        self.z_ref, self.ppm, self.sweep_pts = info["z_ref_mm"], info["z_ppm"], info["sweep"]
        self.order, self.seeds = info["order"], info["seeds"]
        self.skipped = {n: {"skipped": r} for n, r in info["skipped"].items()}
        self.G = info["G"]
        self.recentre = {"applied": False, "shift_mm": None, "limit_mm": self.params["recentre_mm"], "why": None}
        self.asks = {n: 0 for n in self.order}
        self.jogged, self.jogs = {}, []
        self.loc, self.ref = {}, None
        self.sweeps = {n: [] for n in self.order}
        self.focus, self.tips, self.axes = {}, {n: [] for n in self.order}, {}
        self.identity_checked = False

    def _plan(self):
        return [dict(op) for op in self.plan0]

    def _nozzle_down(self):
        # No nozzle is kept down while the gantry moves: nozzle 1 is measured where it stands and
        # raised before the first move, and every other nozzle goes down only at its station.
        return None

    def envelope(self):
        """Session.envelope plus what B3 adds for the confirm and for checking a re-plan against
        it: z_max, the deepest each nozzle is sent (a re-plan may send a nozzle to its focus,
        never deeper than this); recentre_mm, how far the later stations may follow nozzle 1's
        measured axis, per axis; the sweep's depths; the nozzles measured and those skipped."""
        env = Session.envelope(self)
        zmax = {}
        for op in self.steps:
            if op.get("op") == "z":
                zmax[op["nozzle"]] = max(zmax.get(op["nozzle"], 0.0), float(op["mm"]))
        env.update(z_max=[{"nozzle": n, "mm": zmax[n]} for n in sorted(zmax)], recentre_mm=self.params["recentre_mm"],
                   sweep_mm=[self.sweep_pts[0], self.sweep_pts[-1]], z_ref_mm=self.z_ref, nozzles=list(self.order),
                   skipped=[{"nozzle": n, "reason": v["skipped"]} for n, v in sorted(self.skipped.items())])
        return env

    # --- where the gantry is for a measurement ------------------------------------------
    def _planned_pose(self, i):
        op = self.steps[i]
        n = op.get("nozzle")
        if op.get("op") == "measure" and n in self.jogged:
            return self.jogged[n]
        return Session._planned_pose(self, i)

    def _on_rejog(self, i, op, g):
        """The operator jogged the tip into view at an ask step: the rest of THIS nozzle's views
        are taken where he left the gantry. The start - and the envelope he confirmed, which the
        page measures from it - stays where it was: the next station is planned, not jogged."""
        n = op.get("nozzle")
        planned = Session._planned_pose(self, i)
        if abs(g[0] - planned[0]) > POSE_TOL_MM or abs(g[1] - planned[1]) > POSE_TOL_MM:
            self.jogged[n] = (g[0], g[1])
            self.jogs.append({"i": i, "nozzle": n, "from": [planned[0], planned[1]], "to": [g[0], g[1]]})

    def on_measure_failure(self, i, reason, detail):
        """section 7's ask step, for the measurement that finds a nozzle's tip: hamed jogs it into
        view and presses continue, and that measurement is taken again, marked rejog (the whole
        frame is searched, wherever he left the gantry). After MAX_ASKS asks for one nozzle, or a
        tip lost anywhere else (the sweep's window, the 8 angles), the run ends as for every kind.
        WARNING the jog is the operator's own motion, with this nozzle down at nozzle 1's
        hand-set depth; nothing here sees it. The standing residuals hold for it as for every move:
        the E-stop is single-channel and needs a person, and it is the only stop; there is no
        external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no
        controller or drive enforces a travel limit; the vendor boards acknowledge nothing; and the
        effect of 106r on a Z lift is unproven, so no software stop is known to reach that
        nozzle's Z lift."""
        self._check_i(i)
        op = self.steps[i]
        n = op.get("nozzle")
        if reason != "tip_not_found" or op.get("stage") != "locate" or self.asks.get(n, 0) >= self.MAX_ASKS:
            return Session.on_measure_failure(self, i, reason, detail)
        self.asks[n] += 1
        ask = _op("ask", "نوک نازل %s دیده نشد: آوردن آن در تصویر با جوگ" % fa_num(n),
                  fa=self.ASK_FA % fa_num(n), reason="tip_not_found", detail={"n": n})
        again = {key: v for key, v in op.items() if key != "i"}
        again.update(rejog=True, why_fa="پیدا کردن دوباره‌ی نوک نازل %s، از جایی که با جوگ آورده شد" % fa_num(n))
        try:
            new = self._replace_after(i, [ask, again] + [dict(o) for o in self.steps[i + 1:]])
        except _Abort as a:
            return self._end(a.reason, **a.detail)
        self.next_i = i + 2
        return {"ok": True, "replace_remaining": new,
                "live": {"stage": "ask", "nozzle": n, "asked": self.asks[n], "max_asks": self.MAX_ASKS,
                         "pose": int(op.get("pose", 0)) + 1, "poses": self.n_measures(), "done": False,
                         "not_found": dict(detail or {}, n=n)}}

    # --- one frame ---------------------------------------------------------------------
    def _expected_px(self):
        """Where the next nozzle's tip should be. A station is G - (seed_n - seed_1), so with right
        seeds every nozzle's tip sits where nozzle 1's would at G. The reference is the first tip
        measured, and self.ref["g1"] is the G that reference's station stands for (its station plus
        its seed relative to nozzle 1, which is 0 for nozzle 1 itself): so the expected pixel is the
        reference's, moved by J for the gantry's move from that G to the current G. That is where it
        was found when nothing was jogged or followed, and about the image centre once the stations
        follow nozzle 1's axis (G = g_1*). Seeds are approximate, so the search around it is wide
        (AXES_TIP_SEARCH_FRAC). Nozzle 1 need not be in the run: with nozzles [3, 4] the reference
        is nozzle 3, and its g1 is G, not its station."""
        dg = np.asarray(self.G, dtype=np.float64) - np.asarray(self.ref["g1"], dtype=np.float64)
        return np.asarray(self.ref["px"], dtype=np.float64) + self.J @ dg

    def measure_one(self, i, img):
        op = self.steps[i]
        n = int(op["nozzle"])
        stage = op.get("stage")
        H, W = img.shape
        if stage == "locate":
            if op.get("rejog") or self.ref is None:
                return measure_tip(img, None, None, n)
            return measure_tip(img, self._expected_px(), AXES_TIP_SEARCH_FRAC * min(W, H), n)
        u, v, r0 = self.loc[n]
        if stage == "sweep":
            h = AXES_ROI_R * r0 + AXES_ROI_PAD_PX
            roi = (u - h, v - h, u + h + 1.0, v + h + 1.0)
            return {"ok": True, "sharpness": vcore.sharpness(img, roi),
                    "roi": [int(round(t)) for t in roi]}
        last = self.tips[n][-1] if self.tips[n] else {"u": u, "v": v}
        r = measure_tip(img, (last["u"], last["v"]), max(3.0 * r0, 30.0), n)
        if r["ok"] and not (0.75 <= r["r_px"] / r0 <= 1.25):
            return {"ok": False, "reason": "tip_not_found",
                    "detail": {"n": n, "why": "radius", "r_px": round(r["r_px"], 2), "r0_px": round(r0, 2)}}
        return r

    # --- one measured stop -------------------------------------------------------------
    def _check_identity(self, i, k):
        """The frames must come from the camera, at the size, the bottom map was made with (see
        _check_bottom_identity)."""
        _check_bottom_identity(self.bmap, self.size, self.serial, i, k)
        self.identity_checked = True

    def _rest(self, n):
        """The ops for every nozzle after n in the run, at the stations G gives now."""
        ops = []
        after = self.order[self.order.index(n) + 1:]
        for m in after:
            st = axes_station(self.G, self.seeds[m])
            ops += axes_nozzle_ops(m, st, self.z_ref, self.sweep_pts, self.params, True)
        return ops

    def _raise_now(self, n, from_mm):
        return [_op("z", "بالا بردن نازل %s" % fa_num(n), nozzle=n, mm=0.0),
                _op("wait", "صبر تا نازل %s بالا برود" % fa_num(n), ms=_wait_ms(from_mm, self.params["z_ms_per_mm"]))]

    def _accept(self, i, op, frames, g, d, status, settle):
        k = int(op.get("pose", 0))
        if not self.identity_checked:
            self._check_identity(i, k)
        n = int(op["nozzle"])
        stage = op.get("stage")
        res = [f[3] for f in frames]
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        rs = status.get("r_steps") if isinstance(status.get("r_steps"), dict) else {}
        entry.update(nozzle=n, stage=stage, z_steps=_z_steps(status, n), r_steps=_num(rs.get("r_%d" % n)))
        live = {"stage": stage, "nozzle": n}
        out = {}
        if stage == "sweep":
            s = float(np.mean([r["sharpness"] for r in res]))
            entry.update(z_mm=float(op["z_mm"]), sharpness=s, roi=res[-1]["roi"])
            self.samples.append(entry)
            self.sweeps[n].append((float(op["z_mm"]), s))
            live.update(z_mm=float(op["z_mm"]), sharpness=round(s, 2), sweep=len(self.sweeps[n]), sweeps=len(self.sweep_pts))
            if len(self.sweeps[n]) == len(self.sweep_pts):
                out = self._after_sweep(i, k, n, live)
            out["live"] = live
            return out
        u = float(np.mean([r["u"] for r in res]))
        v = float(np.mean([r["v"] for r in res]))
        r_px = float(np.mean([r["r_px"] for r in res]))
        sharp = float(np.mean([r["sharpness"] for r in res]))
        entry.update(u=u, v=v, r_px=r_px, sharpness=sharp, edge_rms_px=float(max(r["edge_rms_px"] for r in res)),
                     polarity=res[-1]["polarity"], j=op.get("j"))
        self.samples.append(entry)
        live.update(u=round(u, 3), v=round(v, 3), r_px=round(r_px, 2), sharpness=round(sharp, 1))
        if stage == "locate":
            self.loc[n] = (u, v, r_px)
            if self.ref is None:
                # g1: the gantry pose at which nozzle 1 would stand for this tip's station (the
                # station plus this nozzle's seed relative to nozzle 1). See _expected_px.
                s = self.seeds[n]
                self.ref = {"nozzle": n, "px": (u, v), "g1": (g[0] + s[0], g[1] + s[1])}
        else:
            self.tips[n].append({"u": u, "v": v, "r_px": r_px, "g": [g[0], g[1]], "r_steps": entry["r_steps"],
                                 "stage": stage, "j": op.get("j"), "i": i})
            if stage == "angle" and op.get("j") == 0:
                seq, img, meta, _r = frames[-1]
                which = "nozzle_%d" % n
                self.frames[which] = {"which": which, "i": i, "pose": k, "seq": seq, "img": img, "meta": meta}
            if stage == "closure":
                out = self._after_series(i, n, live)
        out["live"] = live
        return out

    def _after_sweep(self, i, k, n, live):
        """The sweep of nozzle n is complete: z_not_moved, focus_not_found, or its focus."""
        zs = [z for z, _s in self.sweeps[n]]
        ss = [s for _z, s in self.sweeps[n]]
        top = max(ss)
        rel = (top - min(ss)) / top if top > 0 else 0.0
        if not rel >= self.Z_FLAT_REL:
            raise _Abort("z_not_moved", n=n, k=k + 1, i=i, rel=round(rel, 4), lim=self.Z_FLAT_REL,
                         z_mm=zs, sharpness=[round(s, 3) for s in ss])
        kmax = int(np.argmax(ss))
        if kmax in (0, len(ss) - 1):
            self.skipped[n] = {"skipped": "focus_not_found", "a": zs[0], "b": zs[-1], "z_mm": zs,
                               "sharpness": [round(s, 3) for s in ss]}
            ops = self._raise_now(n, zs[-1]) + self._rest(n)
            live.update(skipped="focus_not_found", a=zs[0], b=zs[-1])
            return {"replace_remaining": self._replace_after(i, _poses(ops, k + 1))}
        y0, y1, y2 = ss[kmax - 1], ss[kmax], ss[kmax + 1]
        den = y0 - 2.0 * y1 + y2
        x = 0.0 if den == 0 else 0.5 * (y0 - y2) / den
        x = min(0.5, max(-0.5, x))
        steps = int(round((zs[kmax] + x * AXES_SWEEP_STEP_MM) * self.ppm))
        peak = round(steps / self.ppm, 4)
        if peak > zs[-1]:           # never deeper than the sweep went (cannot happen inside it)
            steps, peak = int(math.floor(zs[-1] * self.ppm + 1e-9)), zs[-1]
        self.focus[n] = {"focus_mm": peak, "focus_z_steps": steps, "z_mm": zs, "sharpness": [round(s, 3) for s in ss],
                         "k": kmax, "vertex": x, "rel": rel}
        ops = _axes_tail(n, peak, zs[-1], self.params) + self._rest(n)
        live.update(focus_mm=peak, focus_z_steps=steps)
        return {"replace_remaining": self._replace_after(i, _poses(ops, k + 1))}

    def _c(self):
        W, H = self.size
        return np.array([(W - 1) / 2.0, (H - 1) / 2.0])

    def _after_series(self, i, n, live):
        """Nozzle n's views are complete: its axis. For nozzle 1 that is g_1*, and the later
        stations follow it when it is within recentre_mm.
        A tip that was not seen to turn (_turned: a circle, and AXES_TURN_FLOOR_UM of travel) is not
        an axis: nozzle 1 ends the run (r_not_turned - every offset is relative to it, and the
        nozzles after it would be sent on a reference that did not turn); any other nozzle is
        skipped with r_not_turned and the run goes on. Nothing is written for either."""
        views = [t for t in self.tips[n] if t["stage"] == "angle"]
        clo = [t for t in self.tips[n] if t["stage"] == "closure"]
        try:
            ax = nozzle_axis(views, self.J, self._c(), self.start_at_begin, clo[-1] if clo else None)
        except ValueError as e:
            raise _Abort("fit_failed", n=n, i=i, error=str(e))
        seen = {"n": n, "fit": ax["fit"], "tip_spread_um": round(ax["tip_spread_um"], 3),
                "floor_um": AXES_TURN_FLOOR_UM}
        live.update(runout_um=round(ax["runout_um"], 2), rms_um=round(ax["rms_um"], 2),
                    tip_spread_um=seen["tip_spread_um"], floor_um=AXES_TURN_FLOOR_UM)
        if not _turned(ax["fit"], ax["tip_spread_um"]):
            if n == 1:
                raise _Abort("r_not_turned", i=i, **seen)
            self.skipped[n] = dict(seen, skipped="r_not_turned")
            live.update(skipped="r_not_turned")
            return {}
        self.axes[n] = ax
        if n != 1:
            return {}
        rest_nozzles = self.order[self.order.index(n) + 1:]
        shift = (float(ax["axis_pose"][0]) - self.G[0], float(ax["axis_pose"][1]) - self.G[1])
        lim = self.params["recentre_mm"]
        self.recentre["shift_mm"] = [shift[0], shift[1]]
        if not rest_nozzles:
            self.recentre["why"] = "no_later_nozzle"
            return {}
        if not (abs(shift[0]) <= lim and abs(shift[1]) <= lim):
            self.recentre["why"] = "beyond_limit"
            live.update(recentre="beyond_limit", shift_mm=[round(shift[0], 4), round(shift[1], 4)], limit_mm=lim)
            return {}
        self.G = (float(ax["axis_pose"][0]), float(ax["axis_pose"][1]))
        self.recentre.update(applied=True, why=None)
        k = int(self.steps[i].get("pose", 0))
        ops = self._raise_now(n, self.focus[n]["focus_mm"]) + self._rest(n)
        live.update(recentre="applied", shift_mm=[round(shift[0], 4), round(shift[1], 4)])
        return {"replace_remaining": self._replace_after(i, _poses(ops, k + 1))}

    def _provenance(self):
        return {"bottom_map_id": self.bmap.get("id"), "calib_frame": self.info["seed_frame"]}

    def _finish(self):
        W, H = self.size
        c = self._c()
        g1 = self.axes[1]["axis_pose"] if 1 in self.axes else None
        nozzles = {}
        for n in self.params["nozzles"]:
            if n in self.skipped:
                nozzles[str(n)] = dict(self.skipped[n])
                continue
            if n not in self.axes:      # cannot happen once every measurement is in
                nozzles[str(n)] = {"skipped": "not_measured"}
                continue
            ax = dict(self.axes[n])
            f = self.focus.get(n, {})
            ax.update(focus_z_steps=f.get("focus_z_steps"), focus_mm=f.get("focus_mm"),
                      sweep={"z_mm": f.get("z_mm"), "sharpness": f.get("sharpness"), "k": f.get("k"), "rel": f.get("rel")},
                      d_mm=None if g1 is None else np.asarray(ax["axis_pose"]) - np.asarray(g1),
                      seed_rel_mm=list(self.seeds[n]), asks=self.asks.get(n, 0),
                      evidence={"frame": "nozzle_%d" % n,
                                "samples": [s_i for s_i, s in enumerate(self.samples) if s.get("nozzle") == n]})
            nozzles[str(n)] = ax
        result = {
            "nozzles": nozzles, "reference_nozzle": 1, "g_1_star": g1,
            "z_ref_mm": self.z_ref, "z_ref_steps": self.info["z_ref_steps"], "z_ppm": self.ppm,
            "focus_window_mm": self.params["focus_window_mm"],
            "sweep_mm": self.sweep_pts, "steps": self.params["steps"],
            "seed_frame": self.info["seed_frame"], "stations_followed_axis": self.recentre,
            "jogs": self.jogs, "bottom_map_id": self.bmap.get("id"), "J": self.J, "image": {"w": W, "h": H},
            "image_centre_px": c, "g_ref": list(self.start_at_begin),
            # R is commanded in steps; no steps-per-degree is assumed anywhere in this result.
            "k_r_assumed": False,
        }
        prop = propose_offsets(_plain(result), self.datum_id)
        result["proposal"] = prop
        result["proposal_reason"] = None if prop is not None else "reference_nozzle_missing"
        return result


# =======================================================================================
# C7: a part on the nozzle (plan0201 section 6): the 3-view check, part_turns, part_verify
# =======================================================================================

PART_S90_FALLBACK = 1600        # 90 deg at K_R_DEFAULT (17.778 steps/deg), the factory figure: flagged
PART_TURN_MOVES = 7             # part_turns: 8 views (the first, then 7 turns), then back by 7 x steps
PART_TURN_STEPS_DEFAULT = 800   # 45 deg at the factory figure
PART_TURN_STEPS_RANGE = (400, 1000)   # 22..56 deg a move: each turns the part 10 deg or more, none 90
PART_STATION_SKIP_MM = 0.05     # the gantry stays where it is when its station is this close
PART_VERIFY_MAX_MM = 0.4        # part_verify moves the gantry this far at most, out and back
PART_R_STEPS_MAX = 1700         # part_verify turns the nozzle at most this many steps (about 95 deg)
PART_R_POSE_TOL_STEPS = 2       # part_verify with a turn: R must still be where the check left it, to this
PART_CROP_MM = 2.0              # the evidence crop reaches this far from the part's centre, each way
PART_EXECUTORS = ("page", "server")
PART_RUN_FIELDS = ("run_uid", "ref", "board", "feeder", "attempt")
PART_PKG_NAMES = tuple(sorted(vcore.PACKAGES))

PART_RESIDUALS = (
    "The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) "
    "and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel "
    "limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards "
    "acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is "
    "known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is "
    "lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R "
    "at the last angle sent."
)


def _bottom_J(active):
    """(record, J) of the active bottom map, when it verifies and its J is usable. Otherwise
    no_bottom_map (409): pixels cannot be turned into mm, so nothing is measured or moved."""
    bm = active.get("bottom_map") if isinstance(active, dict) else None
    J = None
    if isinstance(bm, dict) and bm.get("verified") is not False and isinstance(bm.get("result"), dict):
        try:
            J = np.asarray(bm["result"].get("J"), dtype=np.float64).reshape(2, 2)
            vcore._inv2(J)
            if not np.isfinite(J).all():
                J = None
        except (ValueError, TypeError):
            J = None
    if J is None:
        why = "unverified" if isinstance(bm, dict) and bm.get("verified") is False else ("unusable" if isinstance(bm, dict) else "none")
        raise Refusal(409, "no_bottom_map", why=why, id=bm.get("id") if isinstance(bm, dict) else None)
    return bm, J


def _check_bottom_identity(bmap, size, serial, i, k):
    """The frames must come from the camera, at the size, the bottom map was made with: its J is
    what turns their pixels into mm. _Abort (the run ends) otherwise."""
    cam = bmap.get("camera") if isinstance(bmap.get("camera"), dict) else {}
    im = bmap.get("image") if isinstance(bmap.get("image"), dict) else {}
    cw, ch = im.get("w"), im.get("h")
    if (cw, ch) != tuple(size):
        raise _Abort("image_size_changed", k=k + 1, i=i, cam="bottom", w=size[0], h=size[1], cw=cw, ch=ch,
                     record=bmap.get("id"))
    if cam.get("serial") is not None and cam.get("serial") != serial:
        raise _Abort("camera_changed", k=k + 1, i=i, cam="bottom", serial=serial, cal_serial=cam.get("serial"),
                     record=bmap.get("id"))


def _active_k_r(active):
    """(signed k_R, record id) of the active r_cal record, when it verifies and carries a finite,
    non-zero k_r; (None, id or None) otherwise. The figure is measured by part_turns only."""
    rec = active.get("r_cal") if isinstance(active, dict) else None
    if not isinstance(rec, dict) or rec.get("verified") is False or not isinstance(rec.get("result"), dict):
        return None, (rec.get("id") if isinstance(rec, dict) else None)
    k = _num(rec["result"].get("k_r"))
    if k is None or k == 0.0:
        return None, rec.get("id")
    return k, rec.get("id")


def _r_now(status, n):
    """R's commanded steps for nozzle n in a status (the server's belief: the boards acknowledge
    nothing), or None when the status does not carry it."""
    rs = status.get("r_steps") if isinstance(status, dict) else None
    return _num(rs.get("r_%d" % n)) if isinstance(rs, dict) else None


def _verify_move_check(corr):
    """part_verify's own limits (PART_VERIFY_MAX_MM on the gantry move, PART_R_STEPS_MAX on the
    turn) applied to a part check's correction (C7 review). Returns (True, None, None), or
    (False, "part_move_too_large", detail) with in_check true: a correction past them could never be
    verified, so the check must not call the part ok. |gantry_add| is |v| for a rotation's own
    coupling, so for 0603 (d_max 0.5 mm) the gantry limit of 0.4 mm is the one that bites."""
    add = [float(x) for x in np.asarray(corr["gantry_add_mm"], dtype=np.float64).reshape(2)]
    d = math.hypot(*add)
    rs = int(corr["r_steps"])
    if d > PART_VERIFY_MAX_MM or abs(rs) > PART_R_STEPS_MAX:
        return False, "part_move_too_large", {
            "why": "gantry" if d > PART_VERIFY_MAX_MM else "rotation", "d": round(d, 4),
            "lim": PART_VERIFY_MAX_MM, "r_steps": rs, "r_lim": PART_R_STEPS_MAX, "in_check": True}
    return True, None, None


def part_station(calib, n):
    """Where nozzle n goes over the bottom camera: bottom_camera_center - (seed_n - seed_1), the
    server's bcc - off_n, from the nozzle-calibration data the page sent. Returns (bcc, station,
    seed_rel, frame). nozzle_no_offset (409) when the bottom camera centre is missing: the gantry
    pose for the nozzle would be a guess."""
    bcc = calib.get("bottom_camera_center") if isinstance(calib, dict) else None
    x = _num(bcc.get("x_mm")) if isinstance(bcc, dict) else None
    y = _num(bcc.get("y_mm")) if isinstance(bcc, dict) else None
    seeds, frame = axes_seeds(calib, [n])          # nozzle_no_offset when an offset is missing
    if x is None or y is None:
        raise Refusal(409, "nozzle_no_offset", n=n, frame=frame, why="no_bottom_camera_center")
    return (x, y), axes_station((x, y), seeds[n]), seeds[n], frame


def _part_focus(calib, status, n, T):
    """Nozzle n's focus, from the nozzle-calibration data: its focus_z_steps, and only when the
    nozzle is marked calibrated (the server marks it when such a figure is written). The Z to lower
    it to for a part of thickness T is focus - T, in mm of the status's z scale. Refusals:
    z_scale_unknown (no scale to convert steps), nozzle_not_measured (no focus or not calibrated),
    bad_request (a focus above the part's own depth: the part would sit above its focus)."""
    ppm = _z_ppm(status)
    if ppm is None:
        raise Refusal(409, "z_scale_unknown", n=n, why="no_z_cfg")
    noz = calib.get("nozzles") if isinstance(calib, dict) and isinstance(calib.get("nozzles"), dict) else {}
    e = noz.get(str(n))
    fz = _num(e.get("focus_z_steps")) if isinstance(e, dict) else None
    if fz is None or fz <= 0:
        raise Refusal(409, "nozzle_not_measured", n=n, why="no_focus")
    if e.get("calibrated") is not True:
        raise Refusal(409, "nozzle_not_measured", n=n, why="not_calibrated")
    focus_mm = fz / ppm
    z_part = focus_mm - T
    if z_part < 0.0:
        raise Refusal(400, "bad_request", param="calib.nozzles.%d.focus_z_steps" % n, value=fz,
                      why="focus_above_part", T_mm=T, focus_mm=round(focus_mm, 4))
    return {"focus_z_steps": int(fz), "focus_mm": focus_mm, "z_part_mm": z_part, "z_ppm": ppm}


def _part_homed(status, n):
    """A part on a nozzle whose height nobody knows is refused: no head reset homed the nozzles
    (z_unknown), or the reset did not see this nozzle reach its home sensor (nozzle_unhomed)."""
    if not isinstance(status, dict) or status.get("z_homed") is not True:
        raise Refusal(409, "z_unknown", n=n, why="not_homed")
    if n in _unhomed(status):
        raise Refusal(409, "nozzle_unhomed", n=n, why="part_nozzle")


def _part_head_ops(status, calib, n, pk, z_ms):
    """The head of every part plan: the lower lamp; every nozzle the status believes down goes up
    (and the wait for it); the gantry to nozzle n's station unless it is within PART_STATION_SKIP_MM
    already; nozzle n down to focus - T; the wait for it. Returns (ops, info).
    WARNING this moves the gantry and lowers nozzle n to a depth it reaches by belief - the Z
    height is what was sent. The standing residuals hold: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""
    fo = _part_focus(calib, status, n, pk["T"])
    bcc, station, seed, frame = part_station(calib, n)
    sx, sy = _status_xy(status)
    N = fa_num(n)
    ops = [_op("light", "روشن کردن چراغ پایین تا نوک و قطعه دیده شوند", cam="lower", state=1)]
    ops += _raise_ops(status, (), z_ms)
    moved = math.hypot(station[0] - sx, station[1] - sy) > PART_STATION_SKIP_MM
    if moved:
        ops.append(_op("moveto", "بردن نازل %s روی دوربین پایین؛ همه‌ی نازل‌ها بالا هستند" % N,
                       x=round(station[0], 4), y=round(station[1], 4)))
    ops.append(_op("z", "پایین بردن نازل %s تا فوکوس منهای ضخامت قطعه (%s mm)" % (N, fa_num(fo["z_part_mm"], 3)),
                   nozzle=n, mm=round(fo["z_part_mm"], 4)))
    ops.append(_op("wait", "صبر تا نازل %s پایین برود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N,
                   ms=_wait_ms(fo["z_part_mm"], z_ms)))
    info = {"nozzle": n, "pkg": pk["name"], "T_mm": pk["T"], "bcc": list(bcc), "station": list(station),
            "seed_rel_mm": list(seed), "seed_frame": frame, "moved": moved, "start": [sx, sy],
            "g0": [station[0], station[1]] if moved else [sx, sy],
            "focus_z_steps": fo["focus_z_steps"], "focus_mm": round(fo["focus_mm"], 4),
            "z_part_mm": round(fo["z_part_mm"], 4), "z_ppm": fo["z_ppm"]}
    return ops, info


def plan_part(status, calib, p, k_meas=None, r_cal_id=None):
    """The part session's plan (plan0201 section 6, C7): the 3-view check of a part on nozzle n.

      * the head (_part_head_ops): lamp, every nozzle that is down goes up, the gantry to the
        station, nozzle n down to focus - T;
      * view 0 at the nozzle's R angle; R +S90, a wait, view 1; R +S90, a wait, view 2.
      S90 = round(90 |k_R|) from the active r_cal (k_meas), else PART_S90_FALLBACK, flagged
      (k_r_assumed). executor "server" with no measured k_R is refused (r_cal_missing): the server
      cannot be left to assume which way R turns.
      No ask op: a part that is not seen ends the run with its reason (on_measure_failure).

    Returns (ops, info). WARNING this plan moves the gantry to the bottom camera and lowers
    nozzle n to focus - T; R turns by 2 x S90 and is NOT turned back, so the nozzle keeps the part
    at its last angle. The standing residuals hold: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""
    n, pk = p["nozzle"], vcore.PACKAGES[p["pkg"]]
    pk = dict(pk, name=p["pkg"])
    _part_homed(status, n)
    if p["executor"] == "server" and k_meas is None:
        raise Refusal(409, "r_cal_missing", n=n, why="server")
    if k_meas is None:
        s90, k_used, assumed = PART_S90_FALLBACK, vcore.K_R_DEFAULT, True
    else:
        s90, k_used, assumed = int(round(90.0 * abs(k_meas))), float(k_meas), False
    ops, info = _part_head_ops(status, calib, n, pk, p["z_ms_per_mm"])
    N = fa_num(n)
    for k in range(3):
        if k:
            ops.append(_op("r", "چرخش نازل %s به‌اندازه‌ی ۹۰ درجه (%s گام)، بار %s از ۲" % (N, fa_num(s90, 0, True), fa_num(k)),
                           nozzle=n, steps=s90))
            ops.append(_op("wait", "صبر تا چرخش نازل %s تمام شود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N,
                           ms=_r_wait_ms(s90, p["r_ms_per_step"])))
        ops.append(_op("measure", "عکس قطعه روی نازل %s، زاویه‌ی %s از ۳" % (N, fa_num(k + 1)),
                       what="part", cam="bottom", frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="view", k=k))
    info.update(s90_steps=s90, k_r=k_used, k_r_assumed=assumed, k_r_measured=k_meas, r_cal_id=r_cal_id)
    return _number(_poses(ops, 0)), info


def plan_part_turns(status, calib, p):
    """part_turns' plan (C7): the R scale and its direction from a part held on nozzle n. Its
    head is plan_part's; then the part at 8 angles - the first view, then 7 turns of `steps` with a
    view after each - then R back by 7 x steps (net 0) and a closure view. Nothing is raised at the
    end: the part stays on the nozzle, as after plan_part.
    WARNING this plan turns R by 7 x steps and back, and moves the gantry to the bottom camera. The
    standing residuals hold: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""
    n, pk = p["nozzle"], dict(vcore.PACKAGES[p["pkg"]], name=p["pkg"])
    _part_homed(status, n)
    ops, info = _part_head_ops(status, calib, n, pk, p["z_ms_per_mm"])
    s = int(p["steps"])
    N = fa_num(n)
    ops.append(_op("measure", "نوک و قطعه‌ی نازل %s در زاویه‌ی ۱ از ۸" % N, what="part", cam="bottom",
                   frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="angle", j=0, cum=0))
    for j in range(1, PART_TURN_MOVES + 1):
        ops.append(_op("r", "چرخش نازل %s، %s از ۸ (%s گام)" % (N, fa_num(j + 1), fa_num(s, 0, True)), nozzle=n, steps=s))
        ops.append(_op("wait", "صبر تا چرخش نازل %s تمام شود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N,
                       ms=_r_wait_ms(s, p["r_ms_per_step"])))
        ops.append(_op("measure", "قطعه‌ی نازل %s در زاویه‌ی %s از ۸" % (N, fa_num(j + 1)), what="part", cam="bottom",
                       frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="angle", j=j, cum=j * s))
    back = -PART_TURN_MOVES * s
    ops.append(_op("r", "برگرداندن چرخش نازل %s (%s گام؛ جمع چرخش‌ها صفر)" % (N, fa_num(back)), nozzle=n, steps=back))
    ops.append(_op("wait", "صبر تا چرخش برگشت نازل %s تمام شود" % N, ms=_r_wait_ms(back, p["r_ms_per_step"])))
    ops.append(_op("measure", "قطعه‌ی نازل %s پس از برگشت چرخش (بسته‌شدن دور)" % N, what="part", cam="bottom",
                   frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="closure", j=None, cum=0))
    info.update(steps=s, turn_moves=PART_TURN_MOVES)
    return _number(_poses(ops, 0)), info


def plan_part_verify(status, part, p):
    """part_verify's plan (C7): R by the correction (r_steps), a measurement of the angle and the
    centre; the gantry by gantry_add, a measurement of the centre (|m4 - a| is the XY residual);
    the gantry back to g0. Report only: nothing is stored and nothing is corrected.
    The nozzle is not raised. A rotation of 0 steps sends no R datagram at all.
    WARNING this plan turns R and moves the gantry by up to PART_VERIFY_MAX_MM and back, while the
    part is on the nozzle at its last Z. The standing residuals hold: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""
    n = part["nozzle"]
    g0, add, rs = part["g0"], part["gantry_add_mm"], int(part["r_steps"])
    N = fa_num(n)
    ops = []
    if rs:
        ops.append(_op("r", "چرخش نازل %s به‌اندازه‌ی اصلاح (%s گام)" % (N, fa_num(rs, 0, True)), nozzle=n, steps=rs))
        ops.append(_op("wait", "صبر تا چرخش نازل %s تمام شود؛ برد هد پایان حرکت را خبر نمی‌دهد" % N,
                       ms=_r_wait_ms(rs, p["r_ms_per_step"])))
    ops.append(_op("measure", "قطعه‌ی نازل %s بعد از چرخش، پیش از حرکت گانتری" % N, what="part", cam="bottom",
                   frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="verify_rot"))
    ops.append(_op("moveto", "حرکت گانتری به‌اندازه‌ی اصلاح (%s، %s mm)" % (fa_num(add[0], 4, True), fa_num(add[1], 4, True)),
                   x=round(g0[0] + add[0], 4), y=round(g0[1] + add[1], 4)))
    ops.append(_op("measure", "قطعه‌ی نازل %s بعد از حرکت گانتری: باید روی محور باشد" % N, what="part", cam="bottom",
                   frames=SETTLE_FRAMES["bottom"], nozzle=n, stage="verify_xy"))
    ops.append(_op("moveto", "برگشت گانتری به نقطه‌ی قطعه", x=round(g0[0], 4), y=round(g0[1], 4)))
    return _number(_poses(ops, 0))


def part_params(p):
    """part's params, checked. nozzle 1..12 (required), pkg 0201/0402/0603, target_deg (required,
    the machine angle the part is to be put at), expected_deg (the pick angle, optional: when given
    the part's skew from it is what is bounded), d_max_mm and dtheta_max_deg (the package's own
    limits unless given), executor page (the default) or server, run (required with server:
    run_uid, ref, board, feeder, attempt), r_ms_per_step (0.3), z_ms_per_mm (100)."""
    p = p if isinstance(p, dict) else {}
    out = _part_common(p)
    pk = vcore.PACKAGES[out["pkg"]]
    target = _num(p.get("target_deg"))
    if target is None or not -180.0 <= target <= 180.0:
        raise Refusal(400, "bad_request", param="params.target_deg", value=p.get("target_deg"), min=-180, max=180)
    exp = p.get("expected_deg")
    if exp is not None:
        exp = _num(exp)
        if exp is None or not -180.0 <= exp <= 180.0:
            raise Refusal(400, "bad_request", param="params.expected_deg", value=p.get("expected_deg"))
    dmax = _param(p, "d_max_mm", float(pk["d_max"]), 0.01, 2.0)
    dth = _param(p, "dtheta_max_deg", float(pk["dtheta_max"]), 0.0, 90.0)
    executor = p.get("executor", "page")
    if executor not in PART_EXECUTORS:
        raise Refusal(400, "bad_request", param="params.executor", value=executor, allowed=list(PART_EXECUTORS))
    run = None
    if executor == "server":
        raw = p.get("run")
        if not isinstance(raw, dict):
            raise Refusal(400, "bad_request", param="params.run", why="server_needs_run_context", fields=list(PART_RUN_FIELDS))
        run = {}
        for key in PART_RUN_FIELDS:
            val = raw.get(key)
            if key == "attempt":
                a = _num(val)
                if a is None or a != int(a) or a < 1:
                    raise Refusal(400, "bad_request", param="params.run.attempt", value=val)
                run[key] = int(a)
            elif isinstance(val, bool) or not isinstance(val, (str, int)) or str(val).strip() == "" or len(str(val)) > 64:
                raise Refusal(400, "bad_request", param="params.run." + key, value=val)
            else:
                run[key] = str(val)
    out.update(target_deg=float(target), expected_deg=None if exp is None else float(exp), d_max_mm=dmax,
               dtheta_max_deg=dth, executor=executor, run=run)
    return out


def _part_common(p):
    """The fields every part kind takes: nozzle, pkg, and the wait speeds."""
    n = _num(p.get("nozzle"))
    if n is None or n != int(n) or not 1 <= n <= 12:
        raise Refusal(400, "bad_request", param="params.nozzle", value=p.get("nozzle"), min=1, max=12)
    pkg = p.get("pkg", "0201")
    if not isinstance(pkg, str) or pkg not in vcore.PACKAGES:
        raise Refusal(400, "bad_request", param="params.pkg", value=pkg, allowed=list(PART_PKG_NAMES))
    return {"nozzle": int(n), "pkg": pkg,
            "r_ms_per_step": _param(p, "r_ms_per_step", 0.3, 0.0, 10.0),
            "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0)}


def part_turns_params(p):
    """part_turns' params: nozzle and pkg as part; steps (800: 45 deg at the factory figure), kept
    within PART_TURN_STEPS_RANGE - a move under 10 deg is not seen, a move of 90 deg or more is
    ambiguous on a two-terminal chip."""
    p = p if isinstance(p, dict) else {}
    out = _part_common(p)
    lo, hi = PART_TURN_STEPS_RANGE
    out["steps"] = _param(p, "steps", PART_TURN_STEPS_DEFAULT, lo, hi, integer=True)
    return out


def part_verify_params(p):
    """part_verify's params: part, the finish result of a part session that said ok. Checked here
    field by field: the gantry move within PART_VERIFY_MAX_MM and the rotation within
    PART_R_STEPS_MAX - a larger one is refused (part_move_too_large) before anything moves."""
    p = p if isinstance(p, dict) else {}
    part = p.get("part")
    if not isinstance(part, dict):
        raise Refusal(400, "bad_request", param="params.part", why="no_part_result")

    def bad(why, **det):
        raise Refusal(400, "bad_request", param="params.part", why=why, **det)

    if part.get("verdict") != "ok":
        bad("verdict_not_ok", verdict=part.get("verdict"), part_reason=part.get("reason"))
    n = _num(part.get("nozzle"))
    if n is None or n != int(n) or not 1 <= n <= 12:
        bad("nozzle", value=part.get("nozzle"))
    if not isinstance(part.get("pkg"), str) or part.get("pkg") not in vcore.PACKAGES:
        bad("pkg", value=part.get("pkg"))
    for key, cnt in (("g0", 2), ("gantry_add_mm", 2), ("axis_mm", 2), ("v_mm", 2)):
        val = part.get(key)
        if not isinstance(val, (list, tuple)) or len(val) != cnt or any(_num(x) is None for x in val):
            bad("not_numbers", key=key)
    for key in ("target_deg", "rotate_deg_actual", "theta_meas_deg"):
        if _num(part.get(key)) is None:
            bad("not_numbers", key=key)
    rs = _num(part.get("r_steps"))
    if rs is None or rs != int(rs):
        bad("not_numbers", key="r_steps")
    rs = int(rs)
    if not isinstance(part.get("bottom_map_id"), str) or not isinstance(part.get("datum_id"), str):
        bad("ids")
    if part.get("r_cal_id") is not None and not isinstance(part.get("r_cal_id"), str):
        bad("ids")
    r0 = _num(part.get("r_steps_at_check"))
    if r0 is None or r0 != int(r0):
        bad("not_numbers", key="r_steps_at_check")
    add = [float(x) for x in part["gantry_add_mm"]]
    if math.hypot(*add) > PART_VERIFY_MAX_MM or abs(rs) > PART_R_STEPS_MAX:
        raise Refusal(409, "part_move_too_large", n=int(n), why="gantry" if math.hypot(*add) > PART_VERIFY_MAX_MM else "rotation",
                      d=round(math.hypot(*add), 4), lim=PART_VERIFY_MAX_MM, r_steps=rs, r_lim=PART_R_STEPS_MAX)
    # k_r_assumed, r_cal_id and r_steps_at_check are what the check measured with: a turn is refused
    # unless they still hold (PartVerifySession._preconditions). Passed through as the check gave them.
    return {"part": {"nozzle": int(n), "pkg": part["pkg"], "g0": [float(x) for x in part["g0"]],
                     "gantry_add_mm": add, "axis_mm": [float(x) for x in part["axis_mm"]],
                     "v_mm": [float(x) for x in part["v_mm"]], "target_deg": float(part["target_deg"]),
                     "r_steps": rs, "rotate_deg_actual": float(part["rotate_deg_actual"]),
                     "theta_meas_deg": float(part["theta_meas_deg"]), "bottom_map_id": part["bottom_map_id"],
                     "datum_id": part["datum_id"], "k_r_assumed": part.get("k_r_assumed"),
                     "r_cal_id": part.get("r_cal_id"), "r_steps_at_check": int(r0)},
            "r_ms_per_step": _param(p, "r_ms_per_step", 0.3, 0.0, 10.0),
            "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0)}


def _average_views(res):
    """One measurement from a stop's settled frames (each a measure_chip result, all ok): the mean
    centre, the mean image angle (a mod-180 mean: the angle is doubled, averaged and halved), the
    mean sizes, the smallest area ratio, the most pairs, the largest sigma. The image is the last
    frame's, which the record's size is taken from."""
    def mean(key):
        vals = [_num(r.get(key)) for r in res]
        return None if any(v is None for v in vals) else float(np.mean(vals))

    th2 = [math.radians(2.0 * float(r["theta_img_deg"])) for r in res]
    th = math.degrees(0.5 * math.atan2(float(np.mean(np.sin(th2))), float(np.mean(np.cos(th2))))) % 180.0
    sig = [_num(r.get("sigma_px")) for r in res]
    return {"ok": True, "reason": None, "detail": {}, "u": mean("u"), "v": mean("v"), "theta_img_deg": th,
            "len_mm": mean("len_mm"), "wid_mm": mean("wid_mm"), "sep_mm": mean("sep_mm"),
            "area_ratio": min(float(r["area_ratio"]) for r in res),
            "n_pairs": max(int(r["n_pairs"]) for r in res),
            "sigma_px": None if any(s is None for s in sig) else max(sig),
            "image": dict(res[-1]["image"]), "frames": len(res)}


def _crop_box(u, v, J, W, H):
    """The evidence crop round a centre (u, v): PART_CROP_MM each way, clipped to the frame.
    Returns {x0, y0, w, h} in full-resolution pixels."""
    smax = float(np.linalg.svd(np.asarray(J, dtype=np.float64).reshape(2, 2), compute_uv=False)[0])
    h = int(math.ceil(PART_CROP_MM * smax))
    cu, cv = int(round(u)), int(round(v))
    x0, y0 = max(0, cu - h), max(0, cv - h)
    x1, y1 = min(W, cu + h + 1), min(H, cv + h + 1)
    return {"x0": x0, "y0": y0, "w": max(0, x1 - x0), "h": max(0, y1 - y0)}


def _part_views_plain(views):
    """The view measurements a record keeps (no image; the image is the evidence)."""
    keep = ("u", "v", "theta_img_deg", "sep_mm", "len_mm", "wid_mm", "sigma_px", "frames", "area_ratio", "n_pairs")
    return [{k: vw.get(k) for k in keep} for vw in views]


class _PartSession(Session):
    """What the three part kinds share: the active bottom map's J (no_bottom_map otherwise), the
    frames' camera and size checked against that map, the averaged measurement of each stop, the
    frame kept for the evidence, and the view that R's signed k_R comes from (r_cal)."""

    cam = "bottom"
    disposition = None      # set by each part kind: "evidence" or "report" (the turns kind records)

    def _preconditions(self, status):
        self.bmap, self.J = _bottom_J(self.active)
        self.identity_checked = False
        self.views = {}          # key -> the stop's averaged measurement
        self.r_at = {}           # key -> R's commanded steps at that stop (the status's belief)
        self.k_meas, self.r_cal_id = _active_k_r(self.active)

    def _key(self, op):
        raise NotImplementedError

    def _near(self, op, c):
        return c

    def measure_one(self, i, img):
        H, W = img.shape
        return vcore.measure_chip(img, self._near(self.steps[i], vcore._centre(W, H)), self.J, self.pkg_name)

    def _accept(self, i, op, frames, g, d, status, settle):
        k = int(op.get("pose", 0))
        if not self.identity_checked:
            _check_bottom_identity(self.bmap, self.size, self.serial, i, k)
            self.identity_checked = True
        n = int(op["nozzle"])
        res = [f[3] for f in frames]
        avg = _average_views(res)
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        rs = status.get("r_steps") if isinstance(status.get("r_steps"), dict) else {}
        entry.update(nozzle=n, stage=op.get("stage"), z_steps=_z_steps(status, n), r_steps=_num(rs.get("r_%d" % n)))
        self.samples.append(entry)
        key = self._key(op)
        self.views[key] = avg
        self.r_at[key] = entry.get("r_steps")
        seq, img, meta, _r = frames[-1]
        self.frames[key] = {"which": key, "i": i, "pose": k, "seq": seq, "img": img, "meta": meta}
        live = {"stage": op.get("stage"), "k": op.get("k"), "nozzle": n, "u": round(avg["u"], 3), "v": round(avg["v"], 3),
                "theta_img_deg": round(avg["theta_img_deg"], 2), "sep_mm": round(avg["sep_mm"], 4)}
        out = self._after(i, op, avg, live)
        out["live"] = live
        return out

    def _after(self, i, op, avg, live):
        return {}

    def _view_meta(self, key):
        fr = self.frames.get(key) or {}
        meta = fr.get("meta") or {}
        return {"seq": fr.get("seq"), "frame_num": meta.get("frame_num"), "host_ts": meta.get("host_ts")}

    def _c(self):
        W, H = self.size
        return vcore._centre(W, H)


class PartSession(_PartSession):
    """The part on the nozzle, seen from three R angles (plan_part): view 0 at the nozzle's angle,
    then +S90 twice. finish runs part_from_views (the offset v and the angle at view 2, theta_meas),
    place_correction with the signed k_R when one is measured (else the factory figure, flagged,
    with the other figure beside it for comparison), and correction_bounds_ok (the skew from
    expected_deg when given), then _verify_move_check: an ok verdict is one part_verify can carry
    out (the same gantry and rotation limits), so a larger correction is a reject, part_move_too_large. The verdict ok or reject goes into a pick_verify or pick_reject
    evidence record, which camera_service writes; no calibration record is stored, and nothing
    is activated.

    WARNING the same residuals as plan_part: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""

    kind, record_kind = "part", None
    disposition = "evidence"

    def _params(self, p):
        return part_params(p)

    def _preconditions(self, status):
        _PartSession._preconditions(self, status)
        self.plan0, self.info = plan_part(status, self.calib, self.params, self.k_meas, self.r_cal_id)
        self.s90 = self.info["s90_steps"]
        self.z_part = self.info["z_part_mm"]
        self.pkg_name = self.params["pkg"]
        self.g0 = tuple(self.info["g0"])

    def _plan(self):
        return [dict(op) for op in self.plan0]

    def _nozzle_down(self):
        return self.params["nozzle"]

    def _key(self, op):
        return "view_%d" % int(op["k"])

    def _provenance(self):
        return {"bottom_map_id": self.bmap.get("id"), "r_cal_id": self.r_cal_id, "k_r": self.info["k_r"],
                "k_r_assumed": self.info["k_r_assumed"], "s90_steps": self.s90, "station": self.info["station"],
                "bcc": self.info["bcc"], "focus_z_steps": self.info["focus_z_steps"], "z_part_mm": self.z_part,
                "T_mm": self.info["T_mm"], "calib_frame": self.info["seed_frame"]}

    def _finish(self):
        W, H = self.size
        c = self._c()
        Ji = vcore._inv2(self.J)
        n, pkg = self.params["nozzle"], self.pkg_name
        vws = [self.views["view_%d" % k] for k in range(3)]
        k_r = self.k_meas
        pv = vcore.part_from_views(vws, self.J, pkg, k_r=k_r)
        base = {"kind": "part", "nozzle": n, "pkg": pkg, "target_deg": self.params["target_deg"],
                "expected_deg": self.params["expected_deg"], "executor": self.params["executor"],
                "run": self.params["run"], "g0": list(self.g0), "z_part_mm": self.z_part,
                "focus_z_steps": self.info["focus_z_steps"], "bottom_map_id": self.bmap.get("id"),
                "r_cal_id": self.r_cal_id, "k_r": self.info["k_r"], "k_r_assumed": self.info["k_r_assumed"],
                "datum_id": self.datum_id, "scale_source": "gantry_commanded", "J": np.asarray(self.J),
                "image": {"w": W, "h": H}, "centre_px": c, "s90_steps": self.s90,
                "views": [dict(_part_views_plain([vws[k]])[0], k=k, frame=self._view_meta("view_%d" % k),
                               crop=_crop_box(vws[k]["u"], vws[k]["v"], self.J, W, H)) for k in range(3)],
                "d_max_mm": self.params["d_max_mm"], "dtheta_max_deg": self.params["dtheta_max_deg"],
                # R's commanded steps where the check left it (view 2, the last stop): a part_verify that
                # turns R from here must find R still there (PartVerifySession._preconditions).
                "r_steps_at_check": None if self.r_at.get("view_2") is None else int(self.r_at["view_2"])}
        if not pv["ok"]:
            return dict(base, verdict="reject", reason=pv["reason"], detail=pv.get("detail") or {},
                        sigma_um=pv.get("sigma_um"), rotations_deg=pv.get("rotations_deg"), v_mm=None,
                        axis_mm=None, theta_meas_deg=None, correction=None, correction_default=None,
                        r_steps=None, rotate_deg=None, rotate_deg_actual=None, gantry_add_mm=None, bounds=None)
        v_mm, theta = np.asarray(pv["v_mm"], dtype=np.float64), float(pv["theta_meas_deg"])
        k_used = vcore.K_R_DEFAULT if k_r is None else k_r
        corr = vcore.place_correction(v_mm, theta, self.params["target_deg"], k_used)
        corr_default = None if k_r is None else vcore.place_correction(v_mm, theta, self.params["target_deg"], vcore.K_R_DEFAULT)
        ok, why, det = vcore.correction_bounds_ok(corr, pv, pkg, self.params["d_max_mm"], self.params["dtheta_max_deg"],
                                                  expected_deg=self.params["expected_deg"])
        if ok:
            # ok must mean verifiable: part_verify refuses a move past these limits, so a correction past
            # them is a reject here, with the same reason and numbers. The correction stays in the
            # evidence (for the record); the answer does not carry it (camera_service). A move within the
            # limits keeps the bounds detail (the skew's basis and figure); only a refusal replaces it.
            vok, vwhy, vdet = _verify_move_check(corr)
            if not vok:
                ok, why, det = vok, vwhy, vdet
        verdict = "ok" if ok else "reject"
        bounds = {"ok": bool(ok), "reason": None if ok else why, "detail": _plain(det)}
        return dict(base, verdict=verdict, reason=None if ok else why, detail={} if ok else _plain(det),
                    sigma_um=pv["sigma_um"], rotations_deg=pv["rotations_deg"],
                    v_mm=v_mm, axis_mm=np.asarray(pv["axis_mm"]), theta_meas_deg=theta,
                    sep_mm=pv["sep_mm"], len_mm=pv["len_mm"], wid_mm=pv["wid_mm"], area_ratio=pv["area_ratio"],
                    n_pairs=pv["n_pairs"], correction=corr, correction_default=corr_default,
                    r_steps=corr["r_steps"], rotate_deg=corr["rotate_deg"],
                    rotate_deg_actual=corr["rotate_deg_actual"], gantry_add_mm=corr["gantry_add_mm"], bounds=bounds)

    def finish(self):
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
        self.ended = "finished"
        t_end = float(self.now())
        body = part_evidence_body(self.session_id, result, _iso(t_end))
        frames = [self.frames[k] for k in ("view_0", "view_1", "view_2")]
        return {"kind": "part", "disposition": "evidence", "verdict": result["verdict"], "reason": result["reason"],
                "detail": result["detail"], "result": result, "evidence": body, "frames": frames,
                "samples": {"schema": SCHEMA, "kind": "part", "session_id": self.session_id,
                            "start": list(self.start), "image": {"w": self.size[0], "h": self.size[1]},
                            "samples": self.samples}}


def part_evidence_body(session_id, result, created_utc):
    """The pick_verify or pick_reject record's body (the content its id names): the verdict, the
    three views with their crops (the frame numbers and host times, the crop boxes), the offset,
    the angle, the correction, the sigma and the bounds it was judged by, the calibration ids the
    numbers came from, the datum, and scale_source 'gantry_commanded' - the figures are in the
    gantry's commanded mm through the bottom map's J, not the approximate MICRONS_PER_PIXEL that
    the older bottom-camera records carry with scale_verified false."""
    ok = result.get("verdict") == "ok"
    return {"schema": SCHEMA, "kind": "pick_verify" if ok else "pick_reject", "outcome": "ok" if ok else "reject",
            "session_id": session_id, "created_utc": created_utc, "reason": result.get("reason"),
            "detail": result.get("detail") or {}, "nozzle": result["nozzle"], "pkg": result["pkg"],
            "target_deg": result["target_deg"], "expected_deg": result["expected_deg"],
            "executor": result["executor"], "run": result["run"],
            "views": result["views"], "v_mm": result["v_mm"], "axis_mm": result["axis_mm"],
            "theta_meas_deg": result["theta_meas_deg"], "sigma_um": result["sigma_um"],
            "rotations_deg": result["rotations_deg"], "sep_mm": result.get("sep_mm"), "len_mm": result.get("len_mm"),
            "wid_mm": result.get("wid_mm"), "area_ratio": result.get("area_ratio"), "n_pairs": result.get("n_pairs"),
            "correction": result["correction"], "correction_default": result["correction_default"],
            "r_steps": result["r_steps"], "rotate_deg": result["rotate_deg"],
            "rotate_deg_actual": result["rotate_deg_actual"], "gantry_add_mm": result["gantry_add_mm"],
            "bounds": result["bounds"], "d_max_mm": result["d_max_mm"], "dtheta_max_deg": result["dtheta_max_deg"],
            "calibration": {"bottom_map": result["bottom_map_id"], "r_cal": result["r_cal_id"]},
            "k_r": result["k_r"], "k_r_assumed": result["k_r_assumed"], "datum_id": result["datum_id"],
            "scale_source": "gantry_commanded", "g0": result["g0"], "z_part_mm": result["z_part_mm"],
            "focus_z_steps": result["focus_z_steps"], "J": result["J"], "image": result["image"],
            "centre_px": result["centre_px"], "s90_steps": result["s90_steps"]}


class PartTurnsSession(Session):
    """part_turns: the R scale and its direction from a part held on the nozzle (plan_part_turns).
    finish runs r_scale_from_turns over the 9 views (8 angles, then the closure), the centre's
    repeatability at the closure against the first view, and stores an r_cal record - activated
    when its verdict is ok (verdict_for's r_cal rule: angle rms, closure, the scale against the
    factory figure, r_not_turned).

    WARNING the same residuals as plan_part_turns: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""

    kind, record_kind, cam = "part_turns", "r_cal", "bottom"
    disposition = "record"

    def _params(self, p):
        return part_turns_params(p)

    def _preconditions(self, status):
        self.bmap, self.J = _bottom_J(self.active)
        self.identity_checked = False
        self.views = {}
        self.plan0, self.info = plan_part_turns(status, self.calib, self.params)

    def _plan(self):
        return [dict(op) for op in self.plan0]

    def _nozzle_down(self):
        return self.params["nozzle"]

    def measure_one(self, i, img):
        H, W = img.shape
        return vcore.measure_chip(img, vcore._centre(W, H), self.J, self.params["pkg"])

    def _accept(self, i, op, frames, g, d, status, settle):
        k = int(op.get("pose", 0))
        if not self.identity_checked:
            _check_bottom_identity(self.bmap, self.size, self.serial, i, k)
            self.identity_checked = True
        n = int(op["nozzle"])
        avg = _average_views([f[3] for f in frames])
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        rs = status.get("r_steps") if isinstance(status.get("r_steps"), dict) else {}
        entry.update(nozzle=n, stage=op.get("stage"), j=op.get("j"), cum=op.get("cum"),
                     r_steps=_num(rs.get("r_%d" % n)))
        self.samples.append(entry)
        key = "closure" if op.get("stage") == "closure" else "angle_%d" % int(op["j"])
        self.views[key] = dict(avg, cum=int(op["cum"]))
        seq, img, meta, _r = frames[-1]
        self.frames[key] = {"which": key, "i": i, "pose": k, "seq": seq, "img": img, "meta": meta}
        live = {"stage": op.get("stage"), "j": op.get("j"), "nozzle": n, "theta_img_deg": round(avg["theta_img_deg"], 2),
                "u": round(avg["u"], 3), "v": round(avg["v"], 3)}
        return {"live": live}

    def _finish(self):
        W, H = self.size
        c = vcore._centre(W, H)
        Ji = vcore._inv2(self.J)
        keys = ["angle_%d" % j for j in range(PART_TURN_MOVES + 1)] + ["closure"]
        vws = [self.views[k] for k in keys]
        steps_cum = [float(vw["cum"]) for vw in vws]
        theta = [vcore.image_angle_to_machine(vw["theta_img_deg"], self.J) for vw in vws]
        M = [Ji @ (np.array([vw["u"], vw["v"]]) - c) for vw in vws]
        rs = vcore.r_scale_from_turns(steps_cum, theta)
        repeat_um = 1000.0 * float(np.hypot(*(M[-1] - M[0])))
        return dict(rs, nozzle=self.params["nozzle"], pkg=self.params["pkg"], steps=self.params["steps"],
                    steps_cum=steps_cum, theta_deg=theta, centre_m_mm=M, centre_repeat_um=repeat_um,
                    centre_repeat_basis="closure_vs_first_view", bottom_map_id=self.bmap.get("id"),
                    image={"w": W, "h": H}, k_r_assumed=False)

    def _provenance(self):
        return {"bottom_map_id": self.bmap.get("id"), "calib_frame": self.info["seed_frame"],
                "station": self.info["station"], "focus_z_steps": self.info["focus_z_steps"],
                "z_part_mm": self.info["z_part_mm"], "T_mm": self.info["T_mm"]}


class PartVerifySession(_PartSession):
    """part_verify: R by the correction, then the gantry by gantry_add and back (plan_part_verify).
    Report only: finish gives the residuals - the angle after the turn (against the target), the
    centre after the turn (against a + R(delta).v), and |m4 - a| after the gantry move, the XY
    residual - and stores nothing.

    WARNING the same residuals as plan_part_verify: The E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum); the head and gantry boards acknowledge nothing, so every Z height and R angle here is what was SENT, and no software stop is known to reach Z or R (106r's effect on a Z lift is unproven). A part held at Z = focus - T is lowered by a belief about the nozzle's height; a run that ends part-way leaves the nozzle down and R at the last angle sent."""

    kind, record_kind = "part_verify", None
    disposition = "report"

    def _params(self, p):
        return part_verify_params(p)

    def _preconditions(self, status):
        _PartSession._preconditions(self, status)
        part = self.params["part"]
        if part["bottom_map_id"] != self.bmap.get("id"):
            raise Refusal(409, "no_bottom_map", why="changed", id=self.bmap.get("id"), part_id=part["bottom_map_id"])
        if status.get("datum_id") != part["datum_id"]:
            raise Refusal(409, "pose_mismatch", why="datum", datum_id=status.get("datum_id"),
                          datum_at_part=part["datum_id"])
        sx, sy = _status_xy(status)
        g0 = part["g0"]
        if not (abs(sx - g0[0]) <= POSE_TOL_MM and abs(sy - g0[1]) <= POSE_TOL_MM):
            raise Refusal(409, "pose_mismatch", why="xy", x=sx, y=sy, px=g0[0], py=g0[1], tol_mm=POSE_TOL_MM)
        if part["r_steps"] != 0:
            # A turn (the correction) is relative: it lands on whatever angle R is at when it starts. So a
            # turn needs the scale it was computed with to be the measured, active one (the factory figure
            # never turns a part), and R to be where the check left it. A 0-step verify (↔) turns nothing.
            k_act, rid_act = _active_k_r(self.active)
            if part["k_r_assumed"] is not False or k_act is None or part["r_cal_id"] != rid_act:
                raise Refusal(409, "r_cal_missing", n=part["nozzle"], why="turn", r_cal_id=part["r_cal_id"], active=rid_act)
            n = part["nozzle"]
            r_now = _r_now(status, n)
            if r_now is None or abs(r_now - part["r_steps_at_check"]) > PART_R_POSE_TOL_STEPS:
                raise Refusal(409, "pose_mismatch", why="r", n=n, r_now=r_now, r_at_check=part["r_steps_at_check"],
                              tol_steps=PART_R_POSE_TOL_STEPS)
        self.plan0 = plan_part_verify(status, part, self.params)
        self.part = part
        self.a = np.asarray(part["axis_mm"], dtype=np.float64)
        self.v = np.asarray(part["v_mm"], dtype=np.float64)
        self.dphi = float(part["rotate_deg_actual"])
        self.pkg_name = part["pkg"]

    def _plan(self):
        return [dict(op) for op in self.plan0]

    def _nozzle_down(self):
        return self.part["nozzle"]

    def _key(self, op):
        return op["stage"]

    def _near(self, op, c):
        if op.get("stage") == "verify_rot":
            return c + self.J @ (self.a + vcore.rot(self.dphi) @ self.v)
        return c + self.J @ self.a

    def _after(self, i, op, avg, live):
        if op.get("stage") != "verify_rot":
            return {}
        th = vcore.image_angle_to_machine(avg["theta_img_deg"], self.J)
        live.update(residual_deg=round(vcore.wrap(th - self.part["target_deg"], 180.0), 3))
        return {}

    def _finish(self):
        W, H = self.size
        c = self._c()
        Ji = vcore._inv2(self.J)
        t3, t4 = self.views["verify_rot"], self.views["verify_xy"]
        M3 = Ji @ (np.array([t3["u"], t3["v"]]) - c)
        M4 = Ji @ (np.array([t4["u"], t4["v"]]) - c)
        pred3 = self.a + vcore.rot(self.dphi) @ self.v
        th3 = vcore.image_angle_to_machine(t3["theta_img_deg"], self.J)
        th4 = vcore.image_angle_to_machine(t4["theta_img_deg"], self.J)
        tgt = self.part["target_deg"]
        return {"kind": "part_verify", "verdict": "report", "reason": None, "detail": {},
                "nozzle": self.part["nozzle"], "pkg": self.part["pkg"], "target_deg": tgt,
                "rotate_deg_actual": self.dphi, "r_steps": self.part["r_steps"],
                "gantry_add_mm": self.part["gantry_add_mm"], "g0": self.part["g0"],
                "theta_after_rot_deg": th3, "rotate_residual_deg": vcore.wrap(th3 - tgt, 180.0),
                "centre_after_rot_mm": M3, "centre_pred_mm": pred3,
                "centre_residual_um": 1000.0 * float(np.hypot(*(M3 - pred3))),
                "theta_after_move_deg": th4, "theta_residual_after_move_deg": vcore.wrap(th4 - tgt, 180.0),
                "xy_residual_um": 1000.0 * float(np.hypot(*(M4 - self.a))), "m4_mm": M4, "axis_mm": self.a,
                "bottom_map_id": self.bmap.get("id"), "datum_id": self.part["datum_id"], "image": {"w": W, "h": H}}

    def finish(self):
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
        self.ended = "finished"
        return {"kind": "part_verify", "disposition": "report", "verdict": "report", "reason": None, "detail": {},
                "result": result, "evidence": None, "frames": [],
                "samples": {"schema": SCHEMA, "kind": "part_verify", "session_id": self.session_id,
                            "samples": self.samples}}


# =======================================================================================
# The nozzle-tip autofocus (session kind "focus")
# =======================================================================================
# One nozzle's Z is moved through a short window round the depth the operator set by hand, the
# bottom camera's detection-free focus score (vision_core.focus_stats) is read at each depth, and
# the nozzle is left at the sharpest one. NOTHING here is a measurement of the machine: every
# number in this section that is not a unit conversion is a DECISION, and the scan's behaviour was
# studied on SIMULATED frames only (docs/camera-integration.md, "فوکوس خودکار نوک نازل").
#
# WARNING What this section is NOT: a safety function. Its Z moves run under the standing
# residuals: a single-channel E-stop that needs a person; no external device monitoring (EDM) and
# no guard interlock; Y1/Y2 racking undetected; no controller- or drive-enforced travel limit (the
# window below exists in this software and in the page that executes the plan, nowhere else); a
# head board that acknowledges nothing, so every depth is a belief; and an unproven effect of 106r
# on a Z lift. The bounds that DO hold, because the plan is built from them and checked against
# them before any re-plan is returned (FocusSession._checked): the first move of the chosen
# nozzle is up; every depth lies inside [top, bottom], never at home and never deeper than
# z_ref + AXES_WINDOW_DOWN_MAX_MM; the descent is monotone, one step at a time, and ends after two
# falls; one return move up to the estimate; at most max_z_moves moves of that nozzle; no other
# nozzle moves after the bootstrap, no gantry move and no R turn is ever planned.

FOCUS_STEP_MM = AXES_SWEEP_STEP_MM
FOCUS_WINDOW_MM = (-2.0, 0.5)           # DECISION: the default window, mm from the hand-set depth (+ is deeper)
# lo is held to the range the fixture (scripts/fixtures/focus_session_contract.json) gives: at least two
# steps above the hand-set depth. DESIGN R4a would allow one step (-0.25); the stricter range was taken.
FOCUS_LO_RANGE = (-AXES_WINDOW_UP_MAX_MM, -2.0 * AXES_SWEEP_STEP_MM)
FOCUS_HI_RANGE = (AXES_SWEEP_STEP_MM, AXES_WINDOW_DOWN_MAX_MM)
FOCUS_ROOM_STEPS = 2                    # steps of room the scan needs above the hand-set depth
FOCUS_FRAMES = SETTLE_FRAMES["bottom"]  # fresh frames per depth; the score of a depth is their median
FOCUS_LEFT_AT_FA = ("روی عمق برآوردشده‌ی تیزترین تصویر پس از موفقیت؛ روی عمقی که خودتان گذاشته بودید وقتی نتیجه‌ی جستجو رد شود "
                    "(همه‌ی عمق‌ها اسکن شده‌اند یا بازبینی رد شده)؛ ولی اگر وسط کار چیزی رد کند (فریم‌های یک عمق به هم نخواندند، "
                    "تصویر تازه نرسید، گانتری از جایش رفت، فرمانی رد شد، سرویس قطع شد) یا STOP و لغو زده شود، هرجا آخرین فرمان "
                    "فرستاده‌شده آن را گذاشته باشد، که ممکن است تا ته بازه (پیش‌فرض %s mm، دست‌بالا %s mm) پایین‌تر از عمق شما باشد، "
                    "و اجرای بعدی همان‌جا را عمق دست‌تنظیم خودش می‌گیرد (همه دستور داده‌شده‌اند، نه اندازه‌گیری‌شده)"
                    % (fa_num(FOCUS_WINDOW_MM[1], 1), fa_num(AXES_WINDOW_DOWN_MAX_MM, 1)))
FOCUS_SCAN_REASONS = {"flat": "focus_flat", "peak_above_window": "focus_peak_above_window",
                      "peak_below_window": "focus_peak_below_window", "low_prominence": "focus_low_prominence",
                      "saturated": "focus_saturated", "exposure_unstable": "focus_exposure_unstable",
                      "no_signal": "focus_no_signal"}


def _mm(steps, ppm):
    """Z steps -> mm, to a millionth: a multiple of 1/ppm for any ppm up to 1000 per mm."""
    return round(float(steps) / float(ppm), 6)


def focus_params(p):
    """The autofocus's params, checked (bad_request outside the ranges): nozzle 1..12 (default 1),
    window_mm [lo, hi] in mm from the nozzle's hand-set depth (+ is deeper; default [-2.0, 0.5];
    lo from -AXES_WINDOW_UP_MAX_MM to -2 steps, hi from one step to AXES_WINDOW_DOWN_MAX_MM -
    the B3 decisions about how far a nozzle may go above and below that depth), z_ms_per_mm
    (default 100). A single number is not a window. Returns the normalised dict.
    This decides how far a nozzle may be sent; it moves nothing. The standing residuals hold for
    every Z move the window allows: the E-stop is single-channel and needs a person; there is no
    EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a
    travel limit, so these ranges exist only in this software; the head board acknowledges
    nothing, so every depth is a belief; no software stop is proven to reach the head board's Z
    lifts; the effect of 106r on a Z lift is unproven."""
    p = p if isinstance(p, dict) else {}
    nozzle = _param(p, "nozzle", 1, 1, 12, integer=True)
    win = p.get("window_mm", list(FOCUS_WINDOW_MM))
    lo = hi = None
    if isinstance(win, (list, tuple)) and len(win) == 2:
        lo, hi = _num(win[0]), _num(win[1])
    if lo is None or hi is None or not (FOCUS_LO_RANGE[0] <= lo <= FOCUS_LO_RANGE[1]
                                        and FOCUS_HI_RANGE[0] <= hi <= FOCUS_HI_RANGE[1]):
        raise Refusal(400, "bad_request", param="params.window_mm", value=win,
                      lo=list(FOCUS_LO_RANGE), hi=list(FOCUS_HI_RANGE))
    return {"nozzle": nozzle, "window_mm": [lo, hi], "z_ms_per_mm": _param(p, "z_ms_per_mm", Z_MS_PER_MM, 0.0, 2000.0)}


def focus_envelope(n, z_ref_steps, ppm, p, z_max_mm=None):
    """The depths nozzle n may be sent, from its hand-set depth z_ref_steps (Z steps below home) and
    the scale ppm, as whole steps: the step (FOCUS_STEP_MM in whole steps), top = max(z_ref + lo, one
    step) - never the home position -, bottom = z_ref + hi (never deeper), cut at z_max_mm - the deepest
    Z the host will send, when the status carries it - and never past it (bottom_clamped says so; a hand-set depth
    that is itself past it is refused, the restore could not be sent) - max_depths = 1 +
    floor((bottom - top) / step) and max_z_moves = max_depths + 2 (the first move up and each deeper
    depth, the return to the estimate, the restore after a failure). focus_window_too_short (409)
    when there is less than FOCUS_ROOM_STEPS steps of room between top and the hand-set depth, or
    less than two steps between top and bottom: the scan could not tell a peak from a slope.
    WARNING This bounds every Z move the autofocus sends, and the bound is in this software only.
    The E-stop is single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2
    racking is undetected; no controller or drive enforces a travel limit; the head board
    acknowledges nothing, so every depth is a belief, what was sent and never a measurement; no
    software stop is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is
    unproven."""
    ppm = float(ppm)
    zr = int(round(float(z_ref_steps)))
    step = max(1, int(round(FOCUS_STEP_MM * ppm)))
    lo, hi = p["window_mm"]
    top = max(zr + int(math.ceil(lo * ppm - 1e-9)), step)
    bottom = zr + int(math.floor(hi * ppm + 1e-9))
    cap = None if z_max_mm is None else int(math.floor(float(z_max_mm) * ppm + 1e-9))
    clamped = cap is not None and bottom > cap
    if clamped:
        bottom = cap
    if zr - top < FOCUS_ROOM_STEPS * step or bottom - top < 2 * step or (cap is not None and zr > cap):
        raise Refusal(409, "focus_window_too_short", n=n, room_mm=_mm(zr - top, ppm),
                      need_mm=_mm(FOCUS_ROOM_STEPS * step, ppm), z_ref_mm=_mm(zr, ppm), top_mm=_mm(top, ppm),
                      bottom_mm=_mm(bottom, ppm), z_max_mm=None if cap is None else _mm(cap, ppm))
    depths = 1 + (bottom - top) // step
    return {"nozzle": n, "z_ppm": ppm, "z_ref_steps": zr, "z_ref_mm": _mm(zr, ppm), "step_steps": step,
            "step_mm": _mm(step, ppm), "top_steps": top, "bottom_steps": bottom, "top_mm": _mm(top, ppm),
            "bottom_mm": _mm(bottom, ppm), "window_rel_mm": [lo, hi],
            "window_abs_mm": [_mm(top, ppm), _mm(bottom, ppm)], "max_depths": depths, "max_z_moves": depths + 2,
            "top_rel_mm": (top - zr) / ppm, "bottom_rel_mm": (bottom - zr) / ppm,
            "z_max_mm": None if cap is None else _mm(cap, ppm), "bottom_clamped": clamped}


def focus_move_ops(env, z_ms_per_mm, to_steps, from_steps, why_z, why_wait):
    """One Z move of the chosen nozzle and the wait after it (_wait_ms of the distance moved,
    never shorter): [z, wait]. The caller decides the depth; focus_move_ops only words it.
    WARNING These are Z commands under the standing residuals: the E-stop is single-channel and
    needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected; no
    controller or drive enforces a travel limit; the head board acknowledges nothing, so the
    wait is a guess at when the move has ended and the depth a belief; no software stop is
    proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
    ppm = env["z_ppm"]
    return [_op("z", why_z, nozzle=env["nozzle"], mm=_mm(to_steps, ppm)),
            _op("wait", why_wait, ms=_wait_ms(abs(to_steps - from_steps) / ppm, z_ms_per_mm))]


def _focus_measure_op(env, stage, z_steps, k, why):
    return _op("measure", why, what="focus", cam="bottom", frames=FOCUS_FRAMES, nozzle=env["nozzle"], stage=stage,
               z_mm=_mm(z_steps, env["z_ppm"]), pose=k)


def _focus_why_scan(env, z_steps):
    N, ppm = fa_num(env["nozzle"]), env["z_ppm"]
    return ("فوکوس خودکار: نازل %s یک گام (%s mm) پایین‌تر، عمق %s mm (دستور داده‌شده)"
            % (N, fa_num(env["step_mm"], 2), fa_num(z_steps / ppm, 2)))


WHY_WAIT_FA = "صبر تا نازل %s به عمق تازه برسد؛ برد هد پایان حرکت را خبر نمی‌دهد"


def plan_focus(status, params=None):
    """The autofocus's plan for one nozzle (session kind focus): returns (ops, info). Needs no bottom
    map, no calibration and no offset - only a head reset that homed the nozzles and a nozzle the
    operator has lowered by hand over the bottom camera (its commanded Z is the reference z_ref).

      * the lower lamp on; every OTHER nozzle the status believes down raised first (_raise_ops with
        keep = the chosen nozzle) and waited for;
      * then the chosen nozzle's FIRST move: UP, to the top of the window (top = max(z_ref + lo, one
        step), never the home position), waited for (_wait_ms), and the first measure (frames =
        FOCUS_FRAMES, what focus). The rest is planned one depth at a time by FocusSession as the
        scores come in (replace_remaining): a step deeper, ..., and at the end one move up to the
        estimate, or - after any failure - the restore move to z_ref.
      * no moveto, no r, no other nozzle's z after the bootstrap: the gantry stays where the operator
        put it (Session.check_pose holds the run to that pose).
    Refusals (nothing is sent): z_scale_unknown (the status has no z_cfg.z_pulses_per_mm: a depth
    in mm would be a guess; it is never assumed to be 100), ref_focus_not_set (no head reset has
    homed the nozzles, or the nozzle is not down), nozzle_unhomed (the last head reset did not
    home it), focus_window_too_short (focus_envelope, which also cuts the bottom at z_cfg.z_max_down_mm
    when the status carries it), bad_request.

    WARNING - this plan lowers and raises ONE nozzle, in steps, between top and bottom, over the
    bottom camera, and raises the others. The standing residuals hold for every one of these
    moves: the E-stop is single-channel and needs a person, and it is the only stop; there is no EDM
    and no guard interlock (EDM is external device monitoring); Y1/Y2 racking is undetected; no
    controller or drive enforces a travel limit - the window is host software and the page that
    executes the plan, nothing else; the head board acknowledges nothing, so every Z height here is
    what was SENT, a belief, and no software stop is proven to reach the head board's Z lifts (the
    effect of 106r on a Z lift is unproven). A run that is stopped leaves the nozzle wherever its
    last sent move left it, and nothing here moves it back. The Z scale is read from the head
    configuration by the server and is checked by nothing."""
    p = focus_params(params)
    _status_xy(status)
    n = p["nozzle"]
    count = _nozzle_count(status)
    if n > count:
        raise Refusal(400, "bad_request", param="params.nozzle", value=n, nozzle_count=count)
    ppm = _z_ppm(status)
    if ppm is None:
        raise Refusal(409, "z_scale_unknown", n=n, why="no_z_cfg")
    if status.get("z_homed") is not True:
        raise Refusal(409, "ref_focus_not_set", n=n, z_mm=None, why="not_homed")
    if n in _unhomed(status):
        raise Refusal(409, "nozzle_unhomed", n=n, why="reference")
    z = _z_steps(status, n)
    if z is None or z <= 0:
        raise Refusal(409, "ref_focus_not_set", n=n, z_mm=None if z is None else z / ppm)
    env = focus_envelope(n, z, ppm, p, _z_max_down(status))
    N = fa_num(n)
    zms = p["z_ms_per_mm"]
    ops = [_op("light", "روشن کردن چراغ پایین تا نوک نازل دیده شود", cam="lower", state=1)]
    raised = _raise_ops(status, (n,), zms, "بالا بردن نازل %%s تا فقط نازل %s برای فوکوس پایین بماند" % N)
    ops += raised
    ops += focus_move_ops(env, zms, env["top_steps"], env["z_ref_steps"],
                          "فوکوس خودکار: نازل %s را %s mm بالا ببر، تا بالای پنجره‌ی جستجو (عمق %s mm؛ دستور داده‌شده)"
                          % (N, fa_num((env["z_ref_steps"] - env["top_steps"]) / ppm, 2), fa_num(env["top_mm"], 2)),
                          WHY_WAIT_FA % N)
    ops.append(_focus_measure_op(env, "scan", env["top_steps"], 0,
                                 "تیزی تصویر نازل %s در عمق %s mm (عمق ۱ از حداکثر %s)"
                                 % (N, fa_num(env["top_mm"], 2), fa_num(env["max_depths"]))))
    info = dict(env, params=p, raised=[op["nozzle"] for op in raised if op["op"] == "z"])
    return _number(ops), info


class FocusSession(Session):
    """The nozzle-tip autofocus on the bottom camera (plan_focus). One nozzle, lowered by hand to its
    working depth over the camera, is moved UP to the top of its window, then DOWN one step at a time
    with a settled score read at each depth (vision_core.focus_depth: the median of FOCUS_FRAMES
    frames' V, their spread held to focus_settle_tol), by vision_core.FocusScan: it stops after two
    consecutive falls or at the bottom, whichever is first. A peak that stands clear is estimated by
    a parabola on 1/S^2 (focus_peak), the nozzle makes ONE move back up to the estimate, and a score
    read there must be about what the scan saw at its best depth (focus_verify). Any failure - a
    dark or empty picture, a flat curve, a peak at either end of the window, low prominence, a
    clipped picture, a drifting exposure, a failed verify - ends the scan with the restore move to
    the depth the operator set, and the finish answer says which check blocked (verdict fail).
    A frame that does not settle, a stale camera or a gantry that is not where the plan put it
    END the run where it stands: the nozzle keeps the last depth that was sent, which the page
    states.

    disposition "report": nothing is stored and no calibration is touched; the focus depth is the
    nozzle's, in commanded mm, and nothing uses it as a calibration value. Everything numeric here
    was studied on SIMULATED frames; no frame of this machine's bottom camera has been scored.

    WARNING the same residuals as plan_focus, each stated in full: the E-stop is single-channel and
    needs a person; there is no EDM and no guard interlock (EDM is external device monitoring);
    Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the window is checked
    by FocusSession._checked and by the page, nowhere else); the head board acknowledges nothing,
    so every Z height is a belief - what was sent, never a measurement - and no software stop is
    proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven. A run
    that ends part-way leaves the nozzle at the last depth it was sent, inside the window."""

    kind, record_kind, cam = "focus", None, "bottom"
    disposition = "report"

    def _params(self, p):
        return focus_params(p)

    def _preconditions(self, status):
        """Plan the first Z moves (plan_focus: the other nozzles up, then the focused one to the top of the window)
        and set up the scan that decides the rest. WARNING these are Z commands under the standing residuals: the
        E-stop is single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is
        undetected; no controller or drive enforces a travel limit; the head board acknowledges nothing, so every
        depth is a belief; no software stop is proven to reach the head board's Z lifts; the effect of 106r on a Z
        lift is unproven."""
        ops, info = plan_focus(status, self.params)
        self.plan0, self.info = ops, info
        self.nozzle, self.ppm = info["nozzle"], info["z_ppm"]
        self.fp = vcore.FocusParams(step=info["step_mm"], frames=FOCUS_FRAMES)
        self.scan = vcore.FocusScan(info["top_rel_mm"], info["bottom_rel_mm"], self.fp)
        self.rows = []              # one per scored depth: z_steps, z_mm, score, sigma, mean, sat, spread, tol
        self.sent = info["top_steps"]    # the chosen nozzle's last SENT depth (steps) as the plan stands
        self.verdict = self.reason = self.stopped = None
        self.detail = {}
        self.scan_result = self.verify = None
        self.est_steps = self.left_steps = None
        self.roi = None

    def _plan(self):
        return [dict(op) for op in self.plan0]

    def _nozzle_down(self):
        return self.nozzle

    def envelope(self):
        """Session.envelope plus what the autofocus adds for the confirm dialog and for checking a
        re-plan against it: z_max (the deepest the chosen nozzle may be sent - the window's bottom,
        not the deepest depth planned so far) and focus {nozzle, z_ref_mm, z_ref_steps, window_rel_mm,
        window_abs_mm, step_mm, max_depths, max_z_moves, raised, left_at, z_max_mm, bottom_clamped}.
        These are commanded beliefs: the head board acknowledges nothing and no controller or drive
        enforces them (the single-channel E-stop that needs a person is the only stop; there is no EDM
        and no guard interlock; the effect of 106r on a Z lift is unproven)."""
        env = Session.envelope(self)
        f = self.info
        env.update(z_max=[{"nozzle": self.nozzle, "mm": f["bottom_mm"]}],
                   focus={"nozzle": self.nozzle, "z_ref_mm": f["z_ref_mm"], "z_ref_steps": f["z_ref_steps"],
                          "window_rel_mm": list(f["window_rel_mm"]), "window_abs_mm": list(f["window_abs_mm"]),
                          "step_mm": f["step_mm"], "max_depths": f["max_depths"], "max_z_moves": f["max_z_moves"],
                          "raised": list(f["raised"]), "left_at": FOCUS_LEFT_AT_FA, "z_max_mm": f["z_max_mm"],
                          "bottom_clamped": f["bottom_clamped"]})
        return env

    # --- one frame ---------------------------------------------------------------------
    def measure_one(self, i, img):
        """vision_core.focus_stats of the frame, with `problem` (frame_problem: dark | no_signal | None).
        A frame that is dark is NOT a measurement failure here: it comes back ok so that the settle
        check does not wait on frames that will never agree, and _accept ends the scan with the
        restore. A frame the metric cannot score at all (not a 2-D frame, a window too small) is."""
        try:
            st = vcore.focus_stats(img)
        except ValueError as e:
            return {"ok": False, "reason": "focus_no_signal", "detail": {"n": self.nozzle, "why": "unusable_frame",
                                                                          "error": str(e)}}
        st["ok"] = True
        st["problem"] = vcore.frame_problem(st)
        st["roi"] = [int(t) for t in st["roi"]]
        return st

    # --- the plan one depth at a time --------------------------------------------------
    def _checked(self, i, k, ops, kind):
        """The guard every re-plan passes before it is returned (a bug guard: nothing in the normal flow can
        trip it, and a test makes it trip on purpose). kind is what the ops are for - "scan" (one step deeper
        than the last sent depth), "estimate" (one move up to a depth the scan has seen, not deeper than the last
        sent) or "restore" (the hand-set depth). Every op must be a z, wait or measure (what focus, bottom
        camera) of the CHOSEN nozzle; every z must be a whole number of Z steps inside [top, bottom] (the
        restore: the hand-set depth); and the nozzle's z ops in the whole plan must not exceed max_z_moves.
        Refused with _Abort("focus_move_budget", why=...) - the run ends where it stands, the nozzle at the last
        depth sent. WARNING the standing residuals hold: the E-stop is single-channel and needs a person; there
        is no EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel
        limit, so this check and the page's are the only bound; the head board acknowledges nothing, so the
        depths checked here are what was sent; no software stop is proven to reach the head board's Z lifts; the
        effect of 106r on a Z lift is unproven."""
        f, ppm = self.info, self.ppm
        zs = []
        for op in ops:
            name = op.get("op")
            if name not in ("z", "wait", "measure"):
                raise _Abort("focus_move_budget", why="op", op=name, i=i)
            if name != "wait" and op.get("nozzle") != self.nozzle:
                raise _Abort("focus_move_budget", why="nozzle", op=name, nozzle=op.get("nozzle"), i=i)
            if name == "measure" and (op.get("what") != "focus" or op.get("cam") != "bottom"):
                raise _Abort("focus_move_budget", why="measure", what=op.get("what"), i=i)
            if name == "z":
                s = float(op["mm"]) * ppm
                steps = int(round(s))
                # _mm rounds the millimetres it sends to a millionth, so mm x ppm can miss the whole step by up to
                # 0.5e-6 x ppm steps (15.999984 for 16 steps at 33.3 per mm); anything larger is a depth off the grid
                if abs(s - steps) > 0.5e-6 * ppm + 1e-9:
                    raise _Abort("focus_move_budget", why="not_a_whole_step", mm=op["mm"], i=i)
                zs.append(steps)
        for steps in zs:
            inside = f["top_steps"] <= steps <= f["bottom_steps"]
            if kind == "restore":
                ok = steps == f["z_ref_steps"]
            elif kind == "scan":
                ok = inside and steps == self.sent + f["step_steps"]
            else:
                ok = inside and steps <= self.sent
            if not ok:
                raise _Abort("focus_move_budget", why=kind, z_steps=steps, sent=self.sent, top=f["top_steps"],
                             bottom=f["bottom_steps"], i=i)
        before = sum(1 for op in self.steps[:i + 1] if op.get("op") == "z" and op.get("nozzle") == self.nozzle)
        moves = before + len(zs)
        if moves > f["max_z_moves"]:
            raise _Abort("focus_move_budget", why="moves", moves=moves, max=f["max_z_moves"], i=i)
        return self._replace_after(i, _poses(ops, k + 1))

    def _scan_ops(self, z_steps, k):
        """The ops of ONE scan step: the chosen nozzle one step deeper than the last sent depth, the wait, and the
        measure at that depth. WARNING this plans a Z move under the standing residuals: the E-stop is
        single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected;
        no controller or drive enforces a travel limit; the head board acknowledges nothing, so the depth is what
        was sent, never what was reached; no software stop is proven to reach the head board's Z lifts; the effect
        of 106r on a Z lift is unproven."""
        f = self.info
        N = fa_num(self.nozzle)
        return (focus_move_ops(f, self.params["z_ms_per_mm"], z_steps, self.sent, _focus_why_scan(f, z_steps),
                               WHY_WAIT_FA % N)
                + [_focus_measure_op(f, "scan", z_steps, k + 1,
                                     "تیزی تصویر نازل %s در عمق %s mm (عمق %s از حداکثر %s)"
                                     % (N, fa_num(z_steps / self.ppm, 2), fa_num(k + 2), fa_num(f["max_depths"])))])

    def _estimate_ops(self, est_steps, k):
        """The ops that end the scan: ONE move UP to the estimated peak (never deeper than the last sent depth), the
        wait, and the verify measure there. WARNING this plans a Z move under the standing residuals: the E-stop is
        single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected;
        no controller or drive enforces a travel limit; the head board acknowledges nothing, so the depth is what
        was sent, never what was reached; no software stop is proven to reach the head board's Z lifts; the effect
        of 106r on a Z lift is unproven."""
        f = self.info
        N = fa_num(self.nozzle)
        return (focus_move_ops(f, self.params["z_ms_per_mm"], est_steps, self.sent,
                               "برگشت نازل %s به بالا تا عمق برآوردشده‌ی تیزترین تصویر (%s mm؛ دستور داده‌شده)"
                               % (N, fa_num(est_steps / self.ppm, 2)), "صبر تا نازل %s به عمق برآوردشده برسد؛ برد هد پایان حرکت را خبر نمی‌دهد" % N)
                + [_focus_measure_op(f, "verify", est_steps, k + 1,
                                     "بازبینی: تیزی تصویر نازل %s در عمق برآوردشده‌ی %s mm" % (N, fa_num(est_steps / self.ppm, 2)))])

    def _restore_ops(self):
        """The ops after a failure: the chosen nozzle back to the depth the operator set, and the wait. WARNING this
        plans a Z move under the standing residuals: the E-stop is single-channel and needs a person; there is no
        EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit;
        the head board acknowledges nothing, so the return is what was sent, never what happened; no software stop
        is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
        f = self.info
        N = fa_num(self.nozzle)
        return focus_move_ops(f, self.params["z_ms_per_mm"], f["z_ref_steps"], self.sent,
                              "برگرداندن نازل %s به عمقی که خودتان گذاشته بودید (%s mm؛ دستور داده‌شده)"
                              % (N, fa_num(f["z_ref_mm"], 2)),
                              "صبر تا نازل %s به عمق اولیه برگردد؛ برد هد پایان حرکت را خبر نمی‌دهد" % N)

    def _best(self):
        """Index of the best (highest score) scored depth so far, or -1."""
        b = -1
        for j, r in enumerate(self.rows):
            if b < 0 or r["score"] > self.rows[b]["score"]:
                b = j
        return b

    # --- one measured depth ------------------------------------------------------------
    def _accept(self, i, op, frames, g, d, status, settle):
        """One depth's settled frames. Decides what the nozzle does next - one step deeper, the single
        move back up to the estimate, or the restore after a failure - and returns it as
        replace_remaining, checked by _checked first.
        WARNING this decides a Z move under the standing residuals: the E-stop is single-channel and
        needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected; no controller
        or drive enforces a travel limit; the head board acknowledges nothing, so the depth the sample
        is attributed to is the one that was SENT and may not be where the nozzle is; no software stop is
        proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
        f, n, ppm = self.info, self.nozzle, self.ppm
        k = int(op.get("pose", 0))
        stage = op.get("stage")
        z_steps = int(round(float(op["z_mm"]) * ppm))
        res = [fr[3] for fr in frames]
        self.roi = res[-1]["roi"]
        entry = self._sample_entry(i, op, frames, g, d, status, settle)
        entry.update(nozzle=n, stage=stage, z_mm=_mm(z_steps, ppm), z_steps=z_steps, z_seen_steps=_z_steps(status, n))
        problem = next((r["problem"] for r in res if r.get("problem")), None)
        dep = None if problem else vcore.focus_depth(res, self.fp)
        if dep is not None:
            entry.update(score=dep["score"], sigma=dep["sigma"], mean=dep["mean"], sat=dep["sat"],
                         spread=dep["spread"], tol=dep["tol"])
        self.samples.append(entry)
        live = {"stage": stage, "nozzle": n, "z_mm": _mm(z_steps, ppm), "rel_mm": round((z_steps - f["z_ref_steps"]) / ppm, 6)}
        if problem:
            low = min(r["mean"] for r in res)
            if problem == "dark":
                return self._fail(i, k, "focus_dark", {"mean": low, "min": vcore.FOCUS_MEAN_MIN, "z_mm": _mm(z_steps, ppm)}, live)
            return self._fail(i, k, "focus_no_signal", {"why": "not_finite", "mean": low, "z_mm": _mm(z_steps, ppm)}, live)
        live.update(score=dep["score"], sigma=dep["sigma"], mean=dep["mean"], sat=dep["sat"], spread=dep["spread"], tol=dep["tol"])
        if stage == "verify":
            return self._after_verify(i, k, z_steps, dep, live)
        return self._after_depth(i, k, z_steps, dep, live)

    def _live_scan(self, live):
        b = self._best()
        live.update(depth_k=len(self.rows), depth_max=self.info["max_depths"],
                    best_mm=None if b < 0 else self.rows[b]["z_mm"], falls=self.scan.falls)

    def _after_depth(self, i, k, z_steps, dep, live):
        """One scan depth scored: feed the scan, then decide the next Z move - one step deeper, the single move back
        up to the estimate (never deeper than the deepest depth scanned, never above the top of the window), or the
        restore after a failure - each checked by _checked before it is returned. WARNING this decides a Z move under
        the standing residuals: the E-stop is single-channel and needs a person; there is no EDM and no guard
        interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit; the head board
        acknowledges nothing, so the depth scored is the one that was sent and may not be where the nozzle is; no
        software stop is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
        f = self.info
        self.rows.append({"z_steps": z_steps, "z_mm": _mm(z_steps, self.ppm), "score": dep["score"], "sigma": dep["sigma"],
                          "mean": dep["mean"], "sat": dep["sat"], "spread": dep["spread"], "tol": dep["tol"]})
        self._live_scan(live)
        r = self.scan.feed((z_steps - f["z_ref_steps"]) / self.ppm, dep["score"], dep["sigma"], dep["sat"], dep["mean"])
        if r[0] == "move":
            nxt = z_steps + f["step_steps"]
            if nxt > f["bottom_steps"] or abs(r[1] - (nxt - f["z_ref_steps"]) / self.ppm) > 1e-6:
                raise _Abort("focus_move_budget", why="scan_disagrees", asked=r[1], z_steps=nxt, i=i)
            new = self._checked(i, k, self._scan_ops(nxt, k), "scan")
            self.sent = nxt
            return {"replace_remaining": new, "live": live}
        if r[0] == "fail":
            self.scan_result, self.stopped = r[2], r[2].get("stopped")
            return self._fail(i, k, FOCUS_SCAN_REASONS[r[1]], {}, live)
        res = r[1]
        self.scan_result, self.stopped = res, res["stopped"]
        deepest = max(row["z_steps"] for row in self.rows)
        est = int(round((f["z_ref_mm"] + res["z"]) * self.ppm))
        est = max(f["top_steps"], min(est, deepest))            # never deeper than the deepest depth scanned
        self.est_steps = est
        new = self._checked(i, k, self._estimate_ops(est, k), "estimate")
        self.sent = est
        live.update(estimate_mm=_mm(est, self.ppm), method=res["method"])
        return {"replace_remaining": new, "live": live}

    def _after_verify(self, i, k, z_steps, dep, live):
        """The verify depth scored: the run ends here with the nozzle left at the estimate (verdict ok), or with the
        restore move to the hand-set depth (focus_verify_failed). WARNING this decides a Z move under the standing
        residuals: the E-stop is single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2
        racking is undetected; no controller or drive enforces a travel limit; the head board acknowledges nothing,
        so where the nozzle is left is what was sent, never measured; no software stop is proven to reach the head
        board's Z lifts; the effect of 106r on a Z lift is unproven."""
        res = self.scan_result
        need = vcore.focus_verify_need(res, dep["sigma"], self.fp)
        ok = vcore.focus_verify(res, dep["score"], dep["sigma"], self.fp)
        self.verify = {"depth_mm": _mm(z_steps, self.ppm), "score": dep["score"], "need": need, "ok": ok,
                       "sigma": dep["sigma"], "spread": dep["spread"], "tol": dep["tol"]}
        self._live_scan(live)
        live.update(need=need, verify_ok=ok)
        if ok:
            self.verdict, self.left_steps = "ok", z_steps
            return {"live": live}
        return self._fail(i, k, "focus_verify_failed", {"need": need, "got": dep["score"], "depth_mm": _mm(z_steps, self.ppm)}, live)

    def _fail(self, i, k, reason, extra, live):
        """End the scan with `reason`: the restore move to the hand-set depth is the only continuation
        (no measure op remains, so the page goes to finish). The nozzle is NOT left where it failed.
        WARNING this sends a Z move after a failure, under the standing residuals: the E-stop is
        single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is
        undetected; no controller or drive enforces a travel limit; the head board acknowledges nothing,
        so the nozzle's return to the hand-set depth is what was sent, not what happened; no software
        stop is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
        f = self.info
        self.verdict, self.reason = "fail", reason
        self.detail = self._fail_detail(reason, extra)
        if "depth_k" not in live:
            self._live_scan(live)
        new = self._checked(i, k, self._restore_ops(), "restore")
        self.sent = self.left_steps = f["z_ref_steps"]
        live.update(failed=reason, failed_detail=self.detail)
        return {"replace_remaining": new, "live": live}

    def _fail_detail(self, reason, extra):
        """detail of a fail verdict: the fixture's keys (nozzle, direction, z_ref_mm, left_at_mm,
        window_abs_mm, best_mm) and, added, the numbers the check that blocked compared."""
        f, fp, rows = self.info, self.fp, self.rows
        b = self._best()
        d = {"nozzle": self.nozzle,
             "direction": {"focus_peak_above_window": "up", "focus_peak_below_window": "down"}.get(reason),
             "z_ref_mm": f["z_ref_mm"], "left_at_mm": f["z_ref_mm"], "window_abs_mm": list(f["window_abs_mm"]),
             "best_mm": None if b < 0 else rows[b]["z_mm"], "depth_k": len(rows), "depth_max": f["max_depths"]}
        if rows:
            ss = [r["score"] for r in rows]
            sig = max(r["sigma"] for r in rows)
            if reason in ("focus_flat", "focus_no_signal"):
                d.update(range=max(ss) - min(ss), max_score=max(ss), sigma=sig, need_k=fp.flat_k, need=fp.flat_k * sig)
            elif reason == "focus_peak_above_window":
                d.update(top_mm=f["top_mm"])
            elif reason == "focus_peak_below_window":
                d.update(bottom_mm=f["bottom_mm"])
            elif reason == "focus_low_prominence":
                s0, sp = rows[0]["score"], rows[b]["score"]
                d.update(ratio=None if s0 <= 0 else sp / s0, need_ratio=fp.prom_rel,
                         sigma_units=(sp - s0) / max(rows[0]["sigma"], rows[b]["sigma"]) if max(rows[0]["sigma"], rows[b]["sigma"]) > 0 else None,
                         need_sigma=fp.prom_k)
            elif reason == "focus_saturated":
                d.update(sat=rows[b]["sat"], max=vcore.FOCUS_SAT_MAX)
            elif reason == "focus_exposure_unstable":
                means = [r["mean"] for r in rows]
                drift, jitter = vcore.focus_mean_drift(means), vcore.focus_mean_jitter(means)
                d.update(drift=drift, max=vcore.FOCUS_MEAN_DRIFT_MAX, jitter=jitter, jitter_max=vcore.FOCUS_MEAN_JITTER_MAX,
                         which="trend" if drift is not None and drift > vcore.FOCUS_MEAN_DRIFT_MAX else "jitter")
        d.update(extra)
        return d

    # --- the answer --------------------------------------------------------------------
    def _result(self):
        f, rows, ppm = self.info, self.rows, self.ppm
        b = self._best()
        ok = self.verdict == "ok"
        W, H = self.size
        moves = sum(1 for op in self.steps if op.get("op") == "z" and op.get("nozzle") == self.nozzle)
        peak_steps = self.est_steps if ok else None
        return {"kind": "focus", "nozzle": self.nozzle, "z_ref_mm": f["z_ref_mm"], "z_ref_steps": f["z_ref_steps"],
                "z_ppm": ppm, "window_rel_mm": list(f["window_rel_mm"]), "window_abs_mm": list(f["window_abs_mm"]),
                "step_mm": f["step_mm"], "depths_mm": [r["z_mm"] for r in rows], "scores": [r["score"] for r in rows],
                "sigmas": [r["sigma"] for r in rows], "means": [r["mean"] for r in rows], "sats": [r["sat"] for r in rows],
                "spreads": [r["spread"] for r in rows], "tols": [r["tol"] for r in rows],
                "stopped": self.stopped, "best_mm": None if b < 0 else rows[b]["z_mm"],
                "peak_mm": None if peak_steps is None else _mm(peak_steps, ppm), "peak_steps": peak_steps,
                "method": self.scan_result.get("method") if ok else None,
                "verify": None if self.verify is None else {k: self.verify[k] for k in ("depth_mm", "score", "need", "ok")},
                "estimate_mm": None if self.est_steps is None else _mm(self.est_steps, ppm),
                "mean_drift_rel": vcore.focus_mean_drift([r["mean"] for r in rows]),
                "mean_jitter_rel": vcore.focus_mean_jitter([r["mean"] for r in rows]), "reason": self.reason,
                "left_at_mm": _mm(self.left_steps, ppm), "left_at_basis": "commanded", "moves": moves,
                "max_depths": f["max_depths"], "max_z_moves": f["max_z_moves"],
                "deepest_mm": None if not rows else max(r["z_mm"] for r in rows), "max_depth_allowed_mm": f["bottom_mm"],
                "raised": list(f["raised"]), "roi": self.roi, "image": {"w": W, "h": H}, "params": self.params}

    def finish(self):
        """The report: verdict ok or fail, the reason and detail of a fail, and the result. Nothing is
        stored. left_at_mm is where the nozzle was last SENT (the estimate after ok, the hand-set depth
        after a fail) - a belief; the head board acknowledges nothing, so nothing here knows where the
        nozzle is."""
        if self.ended:
            raise Refusal(409, "not_found", abort=True, why="session_over", ended=self.ended)
        if self.next_i is not None or self.verdict is None:
            raise Refusal(409, "session_incomplete", done=len(self.samples), total=self.n_measures(), next_i=self.next_i)
        result = _plain(self._result())
        detail = _plain(self.detail)
        self.ended = "finished"
        return {"kind": "focus", "disposition": "report", "verdict": self.verdict, "reason": self.reason,
                "detail": detail, "result": result, "evidence": None, "frames": [],
                "samples": {"schema": SCHEMA, "kind": "focus", "session_id": self.session_id,
                            "samples": _plain(self.samples)}}


_SESSION_KINDS = {"plate": PlateSession, "tipgrid": TipGridSession, "axes": AxesSession,
                  "part": PartSession, "part_turns": PartTurnsSession, "part_verify": PartVerifySession,
                  "focus": FocusSession}


def open_session(kind, params, status, calib=None, active=None, now=None):
    """plan0201's Session(kind, params, status, calib, active, now): a new session with its plan,
    or Refusal - bad_request, ref_focus_not_set / nozzle_unhomed (tipgrid, axes), no_bottom_map /
    nozzle_no_offset (axes, part kinds), z_unknown (plate: no head reset has homed the nozzles),
    nozzle_not_measured / r_cal_missing / part_move_too_large (part kinds), or
    plan_outside_limits when the plan would leave the soft limits (before any step runs).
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
      nozzle_axes per measured nozzle: circle rms <= 5 um (warn <= 10), >= 6 angles (else fail),
                  and r_turned_<n>: the tip moved AXES_TURN_FLOOR_UM (3 um) across its views and
                  its views describe a circle (_turned). A nozzle skipped for r_not_turned fails
                  its r_turned check and is not graded otherwise; other skips are not graded.
                  result {"nozzles": {"<n>": {"rms_um", "n_angles", "fit", "tip_spread_um"}
                  | {"skipped": reason}}}
      r_cal       angle rms <= 1 deg, |closure| <= 2 deg, 0.5 <= |k_R| / 17.778 <= 2, else warn;
                  r_not_turned fails; result = vision_core.r_scale_from_turns' fields
    Everything else is reported, not graded. A verdict grades a fit: it is not a safety
    function. The autofocus (kind focus) is not graded here: it stores no record, and its
    finish answer carries its own verdict, the string ok or fail, with the reason that blocked it
    (FocusSession.finish). Its checks are not listed because every check id in this function is
    one the page must be able to name (scripts/test_vcal_page.mjs reads them off this source)."""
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
            skipped = one.get("skipped")
            if skipped and skipped != "r_not_turned":
                continue
            label = fa_num(int(n) if str(n).isdigit() else 0)
            # R must have turned the nozzle: checked for every measured nozzle, and for every one
            # skipped because R did not turn it, which fails here (its offset is not proposed).
            spread = one.get("tip_spread_um")
            checks.append(_check("r_turned_%s" % n, "ok" if _turned(one.get("fit"), spread) else "fail", spread,
                                 AXES_TURN_FLOOR_UM, AXES_TURN_FLOOR_UM, "um",
                                 "جابه‌جایی نوک نازل %s در زاویه‌ها" % label))
            if skipped:
                continue
            measured += 1
            checks.append(_check("axis_rms_um_%s" % n, _grade(one.get("rms_um"), "le", 5.0), one.get("rms_um"), 5.0, 10.0,
                                 "um", "خطای دایره‌ی محور نازل %s" % label))
            na = _num(one.get("n_angles"))
            checks.append(_check("angles_%s" % n, "ok" if na is not None and na >= 6 else "fail", na, 6, 6, "count",
                                 "تعداد زاویه‌های نازل %s" % label))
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
        return c["unit"] in ("um", "px") and c["id"] not in _NOT_RESIDUAL and not c["id"].startswith("r_turned_")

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
        if kind == "focus":
            if r.get("reason"):
                return "نازل %s: فوکوس پیدا نشد (%s) · نازل روی %s mm برگردانده شد (دستور داده‌شده)" % (
                    fa_num(r.get("nozzle")), r.get("reason"), fa_num(r.get("left_at_mm"), 2))
            return "نازل %s: فوکوس روی %s mm (دستور داده‌شده، نه اندازه‌گیری‌شده) · %s عمق دیده شد" % (
                fa_num(r.get("nozzle")), fa_num(r.get("peak_mm"), 2), fa_num(len(r.get("depths_mm") or [])))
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
