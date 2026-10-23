"""
Pure vision for the 0201 accuracy work: dot plates, nozzle tips, chips on the nozzle, and
the algebra that turns them into a place correction; and the detection-free focus score and Z scan
rule of the nozzle-tip autofocus (focus_stats, FocusScan).

Nothing in this module touches a camera, a socket, a file or the machine. Every function
takes numbers or an image and returns numbers, so every one of them can be - and is -
tested on synthetic images (scripts/test_vision_core.py), on OpenCV 4.x and 5.x alike.

Conventions (one definition, used everywhere; plan0201 section 2)
-----------------------------------------------------------------
Pixels   (u, v) = (column, row) of the FULL-RESOLUTION RAW frame: top 3072x2048, bottom
         1280x1024. Frames are taken before convertScaleAbs, so the operator's contrast and
         brightness never touch a measurement. Pixel centres are integers and the image
         centre is c = ((w-1)/2, (h-1)/2). Every stored pixel quantity carries image:{w,h}.
Machine  commanded gantry mm as /api/status reports them after a stop. X+ is the operator's
         right, Y+ is the front. A machine angle is atan2(y, x), which seen from above is
         CLOCKWISE - stated here so nobody "fixes" it. rot(phi) = [[cos, -sin], [sin, cos]].
         Angles are never added across frames: a direction is mapped through the same
         linear map as positions, and its angle is taken once, at the end.
Plate    integer lattice (i, j) x pitch. i is the lattice direction nearest image +u; j is i
         turned +90 deg in IMAGE coordinates, so the plate frame is never mirrored relative to
         the image. A mirror therefore shows up in the gantry relation A, where it is reported.
Bottom   J_b = image px per commanded mm of tip motion, at the tip focus plane: p = J_b.g + p0.
         The camera's mirror and rotation live in J_b; nothing assumes either.
Nozzle   off_n is relative to nozzle 1's AXIS (off_1 = 0). The correction for a part on the
         nozzle is gantry_add = -R(delta).v - the rotation coupling is part of it.

What this module may use from cv2
---------------------------------
GaussianBlur, threshold (with THRESH_* flags, Otsu included) and connectedComponentsWithStats
(with CC_STAT_* indices). Those four behave the same on OpenCV 3.x, 4.x and 5.x; the machine
PC and this repo's CI need not agree on anything else. Fits are numpy least squares. The test
parses this file and fails on any other cv2 attribute.

Nothing runs at import time except the constants below: camera_service.py imports this module,
and scripts/test_evidence_archive.py loads camera_service with cv2 and numpy stubbed out, so
a module-level numpy or cv2 call here would break that test. There is no RNG anywhere: the
same image gives the same numbers, every time.

WARNING What is NOT claimed here:
  * A synthetic test proves the arithmetic, not the optics. Real terminals are specular and
    real lenses are not the renderer's; the floors measured in the tests are idealised.
  * These functions bound a CORRECTION; they bound no motion. Whatever moves the machine with
    their output does so with the standing residuals: a single-channel E-stop that needs a
    person, no external device monitoring, no guard interlock, nothing that detects Y1/Y2
    racking, and travel limits that exist only as a host-side check.
"""

import hashlib
import json
import math
import sys

import cv2
import numpy as np

SCHEMA = "smt-vcal/1"

# The serials the cameras were documented with (docs/camera-integration.md). A calibration
# belongs to one camera; the service compares the serial it reads at open against these and
# against the serial stored in the record.
EXPECTED_SERIALS = {"top": "DA6699970", "bottom": "DA5607758"}

# R steps per machine degree as the factory software assumes it (6400 steps / 360 deg), sign +.
# Unmeasured: wherever a result uses it instead of an active r_cal record it is flagged
# k_r_assumed. r_scale_from_turns measures the real, signed figure.
K_R_DEFAULT = 17.778

# part_from_views: the largest 1-sigma (per axis, um) of the part's offset v that it accepts, and
# the factor that calibrates its sigma. Three views of a part that did not move on the tip agree
# to about a micron on the synthetic 0201 at 29.2 um/px; a part that slid between views does not
# fit one rotation about one axis, and its sigma grows with the slide: about 23 um for a 0.1 mm
# slide and 11 um for 0.05 mm, both refused; 0.03 mm reads 7 um and is not. Above the limit the
# pick is refused (views_disagree), not corrected.
#
# SIGMA_V_SCALE: on T13's scene (900 rendered parts over 6 seeds) the true error's variance was
# 1.5 to 2.6 x the fit's (mean 2.1), so sigma is scaled by sqrt(2.1) ~ 1.5. Part of every
# view's error is the SAME error turned with the part - the tip under it sits identically in all
# three - and three views cannot see what they all share, so only a calibration can carry it.
# It holds for that scene only. A lit tip (0.74 of the terminals' contrast) beside a part picked
# 60 um off-centre makes that shared error larger, and sigma still reads 1.7 x low there; at
# 3.75 um/px it reads 1.2 to 2.8 x high. A figure to read and a slip gate, not a certificate.
SIGMA_V_MAX_UM = 8.0
SIGMA_V_SCALE = 1.5

# Nominal chip packages, mm. term = terminal length along L. sym = rotational symmetry of the
# part (a two-terminal chip looks the same turned 180 deg). d_max = farthest the part centre may
# sit from the nozzle axis before it counts as an edge pick; dtheta_max = largest correction.
PACKAGES = {
    "0201": {"L": 0.60, "W": 0.30, "T": 0.23, "term": 0.15, "sym": 180, "d_max": 0.25, "dtheta_max": 20},
    "0402": {"L": 1.00, "W": 0.50, "T": 0.35, "term": 0.25, "sym": 180, "d_max": 0.35, "dtheta_max": 20},
    "0603": {"L": 1.60, "W": 0.80, "T": 0.45, "term": 0.30, "sym": 180, "d_max": 0.50, "dtheta_max": 20},
}


# =======================================================================================
# Small shared pieces
# =======================================================================================

def wrap(deg, period):
    """deg folded into (-period/2, +period/2]. period 180 is a two-terminal chip's angle."""
    if not period:
        period = 360.0
    h = period / 2.0
    r = (float(deg) + h) % period - h
    if r <= -h:
        r += period
    return r


def rot(deg):
    """R(phi) = [[cos, -sin], [sin, cos]], phi in degrees."""
    t = math.radians(deg)
    c, s = math.cos(t), math.sin(t)
    return np.array([[c, -s], [s, c]])


def _centre(w, h):
    return np.array([(w - 1) / 2.0, (h - 1) / 2.0])


def _inv2(M):
    """Inverse of a 2x2 linear map. A map with no inverse (a frozen camera, an all-zero record)
    raises ValueError("singular_system") - the name fit_affine uses - rather than numpy's
    LinAlgError or a division by zero, so a caller catches one exception type."""
    M = np.asarray(M, dtype=np.float64).reshape(2, 2)
    det = float(M[0, 0] * M[1, 1] - M[0, 1] * M[1, 0])
    scale = float((M * M).sum())
    if not (math.isfinite(det) and math.isfinite(scale)) or scale == 0.0 or abs(det) <= 1e-12 * scale:
        raise ValueError("singular_system")
    return np.array([[M[1, 1], -M[0, 1]], [-M[1, 0], M[0, 0]]]) / det


def _finite(*xs):
    """True when every number given (scalars or arrays) is finite."""
    for x in xs:
        if x is None or not np.isfinite(np.asarray(x, dtype=np.float64)).all():
            return False
    return True


def _as_u8(gray):
    g = np.asarray(gray)
    if g.ndim != 2:
        raise ValueError("expected a single-channel image")
    if g.dtype != np.uint8:
        g = np.clip(g, 0, 255).astype(np.uint8)
    return np.ascontiguousarray(g)


def _clip_roi(roi, W, H):
    x0, y0, x1, y1 = [int(round(float(t))) for t in roi]
    return max(0, x0), max(0, y0), min(W, x1), min(H, y1)


def _noise_sigma(sub):
    """Image noise (DN, 1 sigma) from horizontal first differences: robust to edges, because
    the median ignores the few differences that straddle one."""
    d = np.abs(np.diff(sub.astype(np.float64), axis=1))
    if d.size == 0:
        return 0.0
    return float(1.4826 * np.median(d) / math.sqrt(2.0))


def _weighted_centroid(g, lab, k, box, lo, hi, bright, pad):
    """Grey-weighted centroid of label k, w = clip((I-lo)/(hi-lo), 0, 1) (inverted for a dark
    blob), inside its bounding box padded by `pad` px, with every OTHER label masked out.

    Returns (u, v, sum_w, ku, kv) in g's coordinates, or None. ku, kv turn image noise into
    centroid noise: var(u) = sigma_I^2 * ku. Only pixels whose weight is not clipped move the
    centroid when their grey value changes, so only they count.
    """
    H, W = g.shape
    x0, y0, w, h = [int(t) for t in box]
    xa, ya = max(0, x0 - pad), max(0, y0 - pad)
    xb, yb = min(W, x0 + w + pad), min(H, y0 + h + pad)
    span = float(hi - lo)
    if span <= 0:
        return None
    sub = g[ya:yb, xa:xb].astype(np.float64)
    wgt = (sub - lo) / span if bright else (hi - sub) / span
    lin = (wgt > 0.0) & (wgt < 1.0)
    wgt = np.clip(wgt, 0.0, 1.0)
    lb = lab[ya:yb, xa:xb]
    other = (lb != k) & (lb != 0)
    wgt[other] = 0.0
    lin &= ~other
    s = float(wgt.sum())
    if s <= 0.0:
        return None
    xs = np.arange(xa, xb, dtype=np.float64)
    ys = np.arange(ya, yb, dtype=np.float64)
    u = float(wgt.sum(axis=0) @ xs) / s
    v = float(wgt.sum(axis=1) @ ys) / s
    norm = (s * span) ** 2
    ku = float((lin * (xs[None, :] - u) ** 2).sum()) / norm
    kv = float((lin * (ys[:, None] - v) ** 2).sum()) / norm
    return u, v, s, ku, kv


# =======================================================================================
# Dots (glass plate) - detection and lattice indexing
# =======================================================================================

def detect_blobs(gray, polarity="auto", min_area=12, max_area_frac=0.05, roi=None, area_band=(0.6, 1.6)):
    """Every compact blob, sub-pixel. For the dot plate on the top camera.

    1. GaussianBlur 5x5, Otsu in each polarity, connectedComponentsWithStats.
    2. Keep components that do not touch the border (a cut-off dot has a biased centroid),
       fill at least half their bounding box (lines, rings and clutter do not), and have an
       area within area_band x the median.
    3. Keep the polarity with the better score: consistent - 0.5 x outliers.
    4. Centroid: grey-weighted, w = clip((I-lo)/(hi-lo), 0, 1) with lo/hi the class medians,
       inside the box padded by 2 px, other labels masked out.

    Returns {points Nx2, areas N, polarity, lo, hi, n_outliers} or None.
    """
    g0 = _as_u8(gray)
    if roi is None:
        g, ox, oy = g0, 0, 0
    else:
        x0, y0, x1, y1 = _clip_roi(roi, g0.shape[1], g0.shape[0])
        g, ox, oy = g0[y0:y1, x0:x1], x0, y0
    H, W = g.shape
    if H < 8 or W < 8:
        return None
    blur = cv2.GaussianBlur(g, (5, 5), 0)
    cands = []
    for pol in (("bright", "dark") if polarity == "auto" else (polarity,)):
        flag = cv2.THRESH_BINARY if pol == "bright" else cv2.THRESH_BINARY_INV
        _, th = cv2.threshold(blur, 0, 255, flag | cv2.THRESH_OTSU)
        n, lab, st, _ = cv2.connectedComponentsWithStats(th, connectivity=8)
        if n < 2:
            continue
        fgv, bgv = g[th > 0], g[th == 0]
        if fgv.size == 0 or bgv.size == 0:
            continue
        fg_med, bg_med = float(np.median(fgv)), float(np.median(bgv))
        lo, hi = (bg_med, fg_med) if pol == "bright" else (fg_med, bg_med)
        if hi - lo < 10:
            continue
        pts, areas = [], []
        for k in range(1, n):
            bx, by, bw, bh = (int(st[k, cv2.CC_STAT_LEFT]), int(st[k, cv2.CC_STAT_TOP]),
                              int(st[k, cv2.CC_STAT_WIDTH]), int(st[k, cv2.CC_STAT_HEIGHT]))
            a = int(st[k, cv2.CC_STAT_AREA])
            if a < min_area or a > max_area_frac * W * H:
                continue
            if bx <= 1 or by <= 1 or bx + bw >= W - 1 or by + bh >= H - 1:
                continue
            if a < 0.5 * bw * bh:
                continue
            cen = _weighted_centroid(g, lab, k, (bx, by, bw, bh), lo, hi, pol == "bright", 2)
            if cen is None:
                continue
            pts.append((cen[0] + ox, cen[1] + oy))
            areas.append(a)
        if not pts:
            continue
        areas = np.asarray(areas, dtype=np.float64)
        med = float(np.median(areas))
        ok = (areas >= area_band[0] * med) & (areas <= area_band[1] * med)
        score = float(ok.sum()) - 0.5 * float((~ok).sum())
        cands.append((score, np.asarray(pts, dtype=np.float64)[ok], areas[ok], pol, lo, hi, int((~ok).sum())))
    if not cands:
        return None
    cands.sort(key=lambda t: -t[0])
    score, P, A, pol, lo, hi, n_out = cands[0]
    return {"points": P, "areas": A, "polarity": pol, "lo": lo, "hi": hi, "n_outliers": n_out}


def index_lattice(points, w, h):
    """Integer (i, j) for the dots of a square-pitch plate seen in one image.

    Pitch = median nearest-neighbour distance (over a deterministic stride sample, not a random
    one). Lattice direction = arg(mean e^{4i.theta})/4 over the nearest-neighbour vectors.
    Origin = the dot nearest the image centre; i runs along the lattice direction nearest image
    +u, j is i turned +90 deg in image coordinates. The index grows outward by x1.6 in radius
    per pass, each pass refitting the px -> ij polynomial on the dots already indexed; a dot is
    accepted only when its fractional error is under 0.3, and two dots on one index are both
    dropped.

    Returns (ij Nx2 int64, mask N bool) or None when there is no lattice to index.
    """
    P = np.asarray(points, dtype=np.float64).reshape(-1, 2)
    n = len(P)
    if n < 9:
        return None
    c = _centre(w, h)
    s = max(w, h) / 2.0
    o = int(np.argmin(((P - c) ** 2).sum(axis=1)))
    stride = max(1, int(math.ceil(n / 600.0)))
    samp = np.arange(0, n, stride)
    d2 = ((P[samp][:, None, :] - P[None, :, :]) ** 2).sum(axis=2)
    d2[np.arange(len(samp)), samp] = np.inf
    nn = np.sqrt(d2.min(axis=1))
    pitch = float(np.median(nn))
    if not np.isfinite(pitch) or pitch <= 0:
        return None
    dd = np.sqrt(d2)
    sa, sb = np.nonzero((dd > 0.75 * pitch) & (dd < 1.25 * pitch))
    if len(sa) == 0:
        return None
    V = P[sb] - P[samp[sa]]
    ang = np.arctan2(V[:, 1], V[:, 0])
    z = np.exp(4j * ang).mean()
    a4 = float(np.angle(z)) / 4.0
    e1 = pitch * np.array([math.cos(a4), math.sin(a4)])
    e2 = np.array([-e1[1], e1[0]])
    Binv = np.linalg.inv(np.column_stack([e1, e2]))

    invalid = np.iinfo(np.int64).min
    ij = np.full((n, 2), invalid, dtype=np.int64)
    dist = np.sqrt(((P - P[o]) ** 2).sum(axis=1))
    order = np.argsort(dist, kind="mergesort")
    model = None
    radius = 3.5 * pitch
    dmax = float(dist.max())
    while True:
        sel = order[dist[order] <= radius]
        q = (P[sel] - P[o]) @ Binv.T if model is None else apply_poly(model, P[sel])
        r = np.round(q)
        good = np.abs(q - r).max(axis=1) < 0.3
        ij[sel] = invalid
        ij[sel[good]] = r[good].astype(np.int64)
        idx = np.nonzero(ij[:, 0] != invalid)[0]
        if len(idx) >= 9:
            model = fit_poly_map(P[idx], ij[idx].astype(np.float64), c, s, 2 if len(idx) > 30 else 1)
        if radius >= dmax:
            break
        radius *= 1.6
    mask = ij[:, 0] != invalid
    if mask.sum() < 9:
        return None
    rows = np.nonzero(mask)[0]
    keys = [(int(a), int(b)) for a, b in ij[rows]]
    seen = {}
    for kk in keys:
        seen[kk] = seen.get(kk, 0) + 1
    for t, kk in zip(rows, keys):
        if seen[kk] > 1:
            mask[t] = False
    return ij, mask


# =======================================================================================
# Hull, polynomial maps, plate fit
# =======================================================================================

def hull(points):
    """Convex hull, counter-clockwise in (u, v) as plain x/y (Andrew's monotone chain). Kx2."""
    P = np.asarray(points, dtype=np.float64).reshape(-1, 2)
    if len(P) < 3:
        return P.copy()
    P = np.unique(P, axis=0)
    if len(P) < 3:
        return P

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])

    pts = [tuple(p) for p in P]
    lower, upper = [], []
    for p in pts:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    for p in reversed(pts):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    return np.asarray(lower[:-1] + upper[:-1], dtype=np.float64)


def _polygon_area(Hl):
    if len(Hl) < 3:
        return 0.0
    x, y = Hl[:, 0], Hl[:, 1]
    return 0.5 * abs(float(np.dot(x, np.roll(y, -1)) - np.dot(y, np.roll(x, -1))))


def hull_fraction(points, w, h):
    """Area of the points' convex hull as a fraction of the w x h frame."""
    return _polygon_area(hull(points)) / float(w * h)


def in_hull(pts, hull_pts, tol=1e-6):
    """bool per point: inside or on the convex hull (counter-clockwise, as hull() returns it)."""
    Q = np.asarray(pts, dtype=np.float64).reshape(-1, 2)
    Hl = np.asarray(hull_pts, dtype=np.float64).reshape(-1, 2)
    if len(Hl) < 3:
        return np.zeros(len(Q), dtype=bool)
    a = Hl
    b = np.roll(Hl, -1, axis=0)
    ex, ey = (b - a)[:, 0], (b - a)[:, 1]
    cr = ex[:, None] * (Q[None, :, 1] - a[:, None, 1]) - ey[:, None] * (Q[None, :, 0] - a[:, None, 0])
    scale = np.hypot(ex, ey)[:, None]
    return (cr >= -tol * scale).all(axis=0)


def choose_degree(n, hull_frac):
    """Polynomial degree the data can carry: 3 needs >= 100 dots covering >= 40 % of the frame
    (a cubic fitted to one corner extrapolates wildly); 2 needs >= 40 dots; else affine.

    n and hull_frac are what pins the model: for one image (fit_plate) its dots and their hull;
    for a plate session (solve_plate_session) the dots of every pose less one per extra pose, and
    the hull of all of them together."""
    if n >= 100 and hull_frac >= 0.40:
        return 3
    if n >= 40:
        return 2
    return 1


def _n_terms(deg):
    return (deg + 1) * (deg + 2) // 2


def _terms(uv, deg):
    """Monomials ordered [1, u, v, u^2, uv, v^2, u^3, ...]."""
    u, v = uv[:, 0], uv[:, 1]
    cols = []
    for tot in range(deg + 1):
        for a in range(tot, -1, -1):
            cols.append(u ** a * v ** (tot - a))
    return np.column_stack(cols)


def fit_poly_map(src, dst, c, s, deg):
    """dst = sum c_ab . u~^a . v~^b (a+b <= deg), u~ = (u - c_u)/s. Least squares
    (np.linalg.lstsq, rcond=None). The model keeps the hull of its source points, so a caller
    can tell a value inside the data from an extrapolation."""
    S = np.asarray(src, dtype=np.float64).reshape(-1, 2)
    D = np.asarray(dst, dtype=np.float64).reshape(-1, 2)
    cc = np.asarray(c, dtype=np.float64)
    X = _terms((S - cc) / float(s), int(deg))
    coef = np.linalg.lstsq(X, D, rcond=None)[0]
    return {"c": cc, "s": float(s), "deg": int(deg), "coef": coef, "hull": hull(S)}


def apply_poly(model, pts, flag=False):
    """Evaluate a fit_poly_map model. With flag=True also returns, per point, whether it lies
    inside the hull of the points the model was fitted on - outside is an extrapolation."""
    Q = np.asarray(pts, dtype=np.float64).reshape(-1, 2)
    cc = np.asarray(model["c"], dtype=np.float64)
    out = _terms((Q - cc) / float(model["s"]), int(model["deg"])) @ np.asarray(model["coef"], dtype=np.float64)
    if not flag:
        return out
    hl = model.get("hull")
    inside = in_hull(Q, hl) if hl is not None else np.zeros(len(Q), dtype=bool)
    return out, inside


def _linear_J(coef, s):
    """d(out)/d(px) at the image centre from a coefficient table [1, u, v, ...] rows."""
    coef = np.asarray(coef, dtype=np.float64)
    return coef[1:3].T / float(s)


def _robust_keep(resid_fn, n, n_min, passes=4):
    """The plate fits' outlier rule: drop points whose residual exceeds
    max(4 x 1.4826 x median residual, 2 um), refitting up to `passes` times."""
    keep = np.ones(n, dtype=bool)
    for _ in range(passes):
        e = resid_fn(keep)
        mad = 1.4826 * float(np.median(e[keep]))
        new = e < max(4.0 * mad, 0.002)
        if new.sum() < n_min or (new == keep).all():
            break
        keep = new
    return keep


def fit_plate(points, ij, pitch_mm, w, h, deg=None):
    """px -> plate mm for one image of the dot plate.

    Degree from choose_degree unless given; 4 robust passes (a speck of dust on a dot pulls its
    centroid; that dot is dropped, not averaged in). J_mm_per_px is the linear part at the
    image centre. distortion_max_um = max |poly - its tangent at the centre| over the dot hull.

    Returns {model, J_mm_per_px, rms_um, max_um, n, rejected, deg, distortion_max_um, hull,
    hull_frac} or None when there are too few dots for the degree.
    """
    P = np.asarray(points, dtype=np.float64).reshape(-1, 2)
    IJ = np.asarray(ij, dtype=np.float64).reshape(-1, 2)
    n = len(P)
    if n < 4:
        return None
    hf = hull_fraction(P, w, h)
    if deg is None:
        deg = choose_degree(n, hf)
    nt = _n_terms(deg)
    if n < nt + 1:
        return None
    c = _centre(w, h)
    s = max(w, h) / 2.0
    q = IJ * float(pitch_mm)

    def resid(keep):
        m = fit_poly_map(P[keep], q[keep], c, s, deg)
        return np.sqrt(((apply_poly(m, P) - q) ** 2).sum(axis=1))

    keep = _robust_keep(resid, n, nt + 1)
    m = fit_poly_map(P[keep], q[keep], c, s, deg)
    e = np.sqrt(((apply_poly(m, P[keep]) - q[keep]) ** 2).sum(axis=1))
    Hl = m["hull"]
    # Distortion: the polynomial minus its own tangent at the centre, sampled over the hull.
    x0, y0 = Hl.min(axis=0)
    x1, y1 = Hl.max(axis=0)
    gx, gy = np.meshgrid(np.linspace(x0, x1, 33), np.linspace(y0, y1, 33))
    grid = np.column_stack([gx.ravel(), gy.ravel()])
    grid = np.vstack([grid[in_hull(grid, Hl)], Hl])
    full = apply_poly(m, grid)
    t = (grid - c) / s
    tangent = m["coef"][0][None, :] + t @ m["coef"][1:3]
    dist = float(np.sqrt(((full - tangent) ** 2).sum(axis=1)).max()) * 1000.0 if deg > 1 else 0.0
    return {"model": m, "J_mm_per_px": _linear_J(m["coef"], s),
            "rms_um": float(np.sqrt((e ** 2).mean())) * 1000.0, "max_um": float(e.max()) * 1000.0,
            "n": int(keep.sum()), "rejected": int((~keep).sum()), "deg": int(deg),
            "distortion_max_um": dist, "hull": Hl, "hull_frac": float(hf)}


def decompose_2x2(M):
    """M = R(rot) . [[sx, k], [0, sy]]-style reading of a 2x2 linear map: column lengths, the
    direction of the first column, the departure of the columns from 90 deg, and the mirror."""
    M = np.asarray(M, dtype=np.float64).reshape(2, 2)
    a, b = M[:, 0], M[:, 1]
    sx, sy = float(np.hypot(a[0], a[1])), float(np.hypot(b[0], b[1]))
    det = float(M[0, 0] * M[1, 1] - M[0, 1] * M[1, 0])
    cosang = float(np.dot(a, b)) / (sx * sy) if sx > 0 and sy > 0 else 0.0
    return {"sx": sx, "sy": sy, "rot_deg": math.degrees(math.atan2(a[1], a[0])),
            "nonortho_deg": math.degrees(math.asin(max(-1.0, min(1.0, cosang)))),
            "mirrored": det < 0, "det": det}


# =======================================================================================
# Plate session: many gantry poses over one plate -> camera model, gantry scale, squareness
# =======================================================================================

def assign_to_session(points, model0, c, T_pred, pitch_mm):
    """Index a later pose's dots in pose 0's plate frame.

    q = P0(p) - P0(c) with P0 = pose 0's px -> plate mm map. The sub-pitch part of this pose's
    offset T comes from the circular mean of e^{2 pi i q / pitch}; the integer part from the
    prediction T_pred. Valid while |T_pred - T_true| < pitch / 2 - the planner's bootstrap
    moves of 0.3 pitch guarantee it at any plate rotation or mirror.

    Returns (ij Nx2 int64, T (2,), frac_err N): frac_err is each dot's distance from an
    integer index, in pitch units.
    """
    P = np.asarray(points, dtype=np.float64).reshape(-1, 2)
    pitch = float(pitch_mm)
    q = apply_poly(model0, P) - apply_poly(model0, np.asarray(c, dtype=np.float64).reshape(1, 2))[0]
    ph = np.angle(np.exp(2j * math.pi * q / pitch).mean(axis=0))
    T_mod = -ph / (2.0 * math.pi) * pitch
    T = T_mod + pitch * np.round((np.asarray(T_pred, dtype=np.float64) - T_mod) / pitch)
    f = (q + T) / pitch
    ij = np.round(f).astype(np.int64)
    err = np.abs(f - ij).max(axis=1)
    return ij, T, err


def check_assignment(T, T_pred, frac_err, pitch_mm, moved_mm=None, max_bad=0.20, max_shift=0.30, moved_tol=0.10):
    """The index_ambiguous rule: more than 20 % of the dots off their integer index by more than
    0.3 pitch, or a pose offset more than 0.3 pitch from its prediction. Either means the plate
    moved or the gantry lost steps - and a guessed index would be off by a whole pitch.

    A bootstrap pose is predicted as T_pred = T_0 because the direction the plate moves in the
    image is not known yet, so its offset from the prediction IS the commanded move (0.3 pitch
    by plan) and the 0.3-pitch rule would refuse it by construction. For those poses pass
    moved_mm = the commanded distance: the offset's LENGTH must then match it to 0.1 pitch (a
    rigid plate moves as far as the gantry, give or take the gantry's scale error, and the
    wrong integer would put it 0.7 pitch away or more). Only the direction goes unchecked.

    Every comparison is written to fail closed: a NaN anywhere (a prediction read back as null,
    a lost status field) refuses with index_ambiguous instead of passing.

    Returns (ok, reason, detail)."""
    pitch = float(pitch_mm)
    fe = np.asarray(frac_err, dtype=np.float64)
    bad = float((~(fe <= 0.3)).mean()) if fe.size else 1.0
    shift = float(np.hypot(*(np.asarray(T, dtype=np.float64) - np.asarray(T_pred, dtype=np.float64))))
    if moved_mm:
        off = abs(shift - float(moved_mm))
        lim = moved_tol * pitch
    else:
        off, lim = shift, max_shift * pitch
    detail = {"bad_frac": bad, "shift_mm": shift, "moved_mm": moved_mm, "e": round(off / pitch, 2)}
    if not (bad <= max_bad) or not (off <= lim):
        return False, "index_ambiguous", detail
    return True, None, detail


def solve_plate_session(obs, pitch_mm, w, h, deg=None):
    """Joint fit over every pose of a plate session.

    obs: [{g: (gx, gy) commanded mm, P: Nx2 px, ij: Nx2 in ONE session frame}, ...]

      ij_k . pitch = P0(p) + T_k        P0 shared, no constant term; T_k per pose
      T_k = A . g_k + t                 A = plate mm per commanded mm (6 parameters)

    T_k is the plate point on the image-centre ray at pose k, so A does not depend on plate
    height or magnification. sigma(A) = sqrt(diag(s^2 (G^T G)^-1)) from the second fit.
    Fewer than 4 poses return None; a pose left with fewer than 3 dots (nothing found, or all
    rejected) raises ValueError("too_few_samples") rather than entering the fit as T_k = 0;
    poses that all lie on one line (A unobservable across it) raise ValueError("singular_system").

    Degree (unless given): choose_degree over what pins P0, which is every pose at once - not
    what one pose sees. Each pose's T_k is free and P0 is shared, so a pose's dots constrain P0
    through their differences: n = lens_dots = sum over poses of (n_k - 1), plus 1 - every dot,
    less one per pose for its offset, which for a single pose is exactly fit_plate's n - and
    hull_frac = the hull of every pose's dots together, the region P0 is fitted over (and whose
    hull it keeps, so apply_poly flags anything outside it as an extrapolation, as before). A
    sparse plate (9 x 9 dots: at most 81 a pose, under the cubic's 100) gives about 2100 lens
    dots over 87 % of the frame in a 31-stop session at 16 um/px, and so the cubic a lens's
    radial r^3 term needs; the median a pose sees would give it a quadratic, which has no such
    term and leaks the distortion into the T_k (21 um rms, and a gantry scale 4e-4 off, at 1 %
    barrel - simulated, T6b). The degree is chosen on every dot handed in; lens_dots and
    hull_frac are reported over the dots kept.

    Yaw indicator: each pose's small rotation that best explains its residuals after the joint
    fit (so the shared lens model does not leak into it), and its slope against g_y. Report
    only - it is not a racking monitor, and nothing on this machine detects racking.
    repeat_um: |T_last - T_0| when the last pose returns to the first one's g, else None.
    """
    K = len(obs)
    if K < 4:
        return None
    pitch = float(pitch_mm)
    c = _centre(w, h)
    s = max(w, h) / 2.0
    Ps = [np.asarray(o["P"], dtype=np.float64).reshape(-1, 2) for o in obs]
    IJs = [np.asarray(o["ij"], dtype=np.float64).reshape(-1, 2) for o in obs]
    allP = np.vstack(Ps)
    if deg is None:
        deg = choose_degree(_lens_dots([len(p) for p in Ps]), hull_fraction(allP, w, h))
    nt = _n_terms(deg) - 1
    pose = np.concatenate([np.full(len(p), k) for k, p in enumerate(Ps)])
    X = np.zeros((len(allP), nt + K))
    X[:, :nt] = _terms((allP - c) / s, deg)[:, 1:]
    X[np.arange(len(allP)), nt + pose] = 1.0
    Y = np.vstack(IJs) * pitch

    def resid(keep):
        sol = np.linalg.lstsq(X[keep], Y[keep], rcond=None)[0]
        return np.sqrt(((X @ sol - Y) ** 2).sum(axis=1))

    keep = _robust_keep(resid, len(allP), nt + K + 1)
    if int(np.bincount(pose[keep], minlength=K).min()) < 3:
        raise ValueError("too_few_samples")
    sol = np.linalg.lstsq(X[keep], Y[keep], rcond=None)[0]
    poly, Tk = sol[:nt], sol[nt:]
    res = X @ sol - Y
    ek = np.sqrt((res[keep] ** 2).sum(axis=1))

    G = np.array([np.asarray(o["g"], dtype=np.float64) for o in obs])
    Ga = np.column_stack([G, np.ones(K)])
    if not np.isfinite(Ga).all() or np.linalg.matrix_rank(Ga) < 3:
        raise ValueError("singular_system")
    fit = np.linalg.lstsq(Ga, Tk, rcond=None)[0]
    A, t = fit[:2].T, fit[2]
    gres = Ga @ fit - Tk
    dof = 2 * K - 6
    A_sigma = None
    if dof > 0:
        s2 = float((gres ** 2).sum()) / dof
        cov = s2 * np.linalg.inv(Ga.T @ Ga)
        sd = np.sqrt(np.diag(cov))
        A_sigma = np.array([[sd[0], sd[1]], [sd[0], sd[1]]])

    # Yaw: per pose, psi_k = sum(x.d_y - y.d_x) / sum(x^2 + y^2) with d = measured - fitted and
    # (x, y) = P0(p) taken about THIS pose's own dot centroid: T_k has already absorbed the shift
    # a rotation makes at that centroid, and a pose that sees only part of the plate would
    # otherwise read low.
    x0 = X[:, :nt] @ poly
    yaw = []
    for k in range(K):
        sel = keep & (pose == k)
        xy, d = x0[sel], -res[sel]
        xy = xy - xy.mean(axis=0)
        den = float((xy ** 2).sum())
        psi = float((xy[:, 0] * d[:, 1] - xy[:, 1] * d[:, 0]).sum()) / den if den > 0 else 0.0
        yaw.append(psi * 1e6)
    yaw = np.asarray(yaw)
    gy = G[:, 1]
    slope = None
    if float(np.ptp(gy)) > 0:
        gc = gy - gy.mean()
        slope = float((gc * (yaw - yaw.mean())).sum() / (gc ** 2).sum())

    # Repeat figure: when the session ends where it began, how far the plate seems to have moved.
    repeat = None
    if float(np.hypot(*(G[-1] - G[0]))) < 1e-9:
        repeat = float(np.hypot(*(Tk[-1] - Tk[0]))) * 1000.0
    n_kept = np.bincount(pose[keep], minlength=K)
    model = {"c": c, "s": float(s), "deg": int(deg),
             "coef": np.vstack([np.zeros((1, 2)), poly]), "hull": hull(allP[keep])}
    return {"A": A, "A_sigma": A_sigma, "t": t, "J_mm_per_px": _linear_J(model["coef"], s),
            "poly": model, "intrinsic_rms_um": float(np.sqrt((ek ** 2).mean())) * 1000.0,
            "intrinsic_max_um": float(ek.max()) * 1000.0,
            "gantry_rms_um": float(np.sqrt((gres ** 2).sum(axis=1).mean())) * 1000.0,
            "Tk": Tk, "yaw_urad": yaw, "yaw_slope_urad_per_mm_y": slope, "repeat_um": repeat,
            "deg": int(deg), "n_poses": K, "n_dots": int(keep.sum()), "rejected": int((~keep).sum()),
            "dots_per_pose": [int(v) for v in n_kept], "lens_dots": _lens_dots(n_kept),
            "hull_frac": _polygon_area(model["hull"]) / float(w * h)}


def _lens_dots(counts):
    """The dots that pin a plate session's shared lens model P0: every pose's dots less the one
    its own offset T_k takes, plus the one a single image spends on its constant term - so one
    pose counts exactly as fit_plate counts it (solve_plate_session)."""
    return int(sum(max(int(n) - 1, 0) for n in counts)) + 1


def gantry_scale_report(A, A_sigma, ppm_now):
    """What the plate says about the gantry. scale = true mm per commanded mm per axis.

    ppm_suggested = ppm_now / scale is REPORT ONLY: applying it moves every taught position and
    the soft limits, and is the owner's decision (stop, edit machine-state.json, restart,
    re-home, re-run the calibrations)."""
    A = np.asarray(A, dtype=np.float64).reshape(2, 2)
    a, b = A[:, 0], A[:, 1]
    sx, sy = float(np.hypot(*a)), float(np.hypot(*b))
    if not (sx > 0.0 and sy > 0.0 and math.isfinite(sx) and math.isfinite(sy)):
        raise ValueError("singular_system")
    sig_x = sig_y = None
    if A_sigma is not None:
        S = np.asarray(A_sigma, dtype=np.float64).reshape(2, 2)
        sig_x = float(math.sqrt((a[0] * S[0, 0]) ** 2 + (a[1] * S[1, 0]) ** 2) / sx)
        sig_y = float(math.sqrt((b[0] * S[0, 1]) ** 2 + (b[1] * S[1, 1]) ** 2) / sy)
    cosang = float(np.dot(a, b)) / (sx * sy)
    try:
        px, py = float(ppm_now[0]), float(ppm_now[1])
    except TypeError:
        px = py = float(ppm_now)
    return {"scale_x": sx, "scale_y": sy, "sigma_x": sig_x, "sigma_y": sig_y,
            "nonortho_mrad": math.asin(max(-1.0, min(1.0, cosang))) * 1000.0,
            "mirrored": bool(np.linalg.det(A) < 0), "ppm_suggested": [px / sx, py / sy]}


def _preview(M, div):
    M = np.asarray(M, dtype=np.float64).reshape(2, 2) / float(div)
    return {"xx": float(M[0, 0]), "xy": float(M[1, 0]), "yx": float(M[0, 1]), "yy": float(M[1, 1])}


def cam_preview_matrix(J_mm_per_px, A, div=3.2):
    """Top camera -> the page's existing cam_* (960x640 preview px per +1 mm of gantry) for a
    fixed mark: d(px)/d(g) = -J_t^-1 . A, divided by 3.2. xx = du/dX, xy = dv/dX, yx = du/dY,
    yy = dv/dY - the order /api/topcam/cal already uses."""
    return _preview(-_inv2(J_mm_per_px) @ np.asarray(A, dtype=np.float64), div)


def bcam_preview_matrix(J_px_per_mm, div=2.0):
    """Bottom camera -> bcam_* (640x512 preview px per +1 mm of tip motion): +J_b / 2. The sign
    is +J because the camera is fixed and the tip moves with the gantry."""
    return _preview(J_px_per_mm, div)


# =======================================================================================
# Affine fit (the numpy twin of smt_vision::nine_point::fit_affine)
# =======================================================================================

def fit_affine(src, dst):
    """dst = M . src + t by least squares.

    The same model and the same refusals as smt-vision/src/nine_point.rs: fewer than 3 samples
    (too_few_samples), a non-finite sample (non_finite_sample), and collinear or coincident
    source points (singular_system) raise ValueError with that name. The singular rule is the
    Rust one, term for term: the normal matrix N = X^T X of X = [src, 1] is refused when
    |det N| <= EPS . scale^3 with scale = max(sum u^2 + sum v^2 + n, 1), or when the solution is
    not finite. Only the solve differs (least squares here, Cramer there), at rounding level.

    cov is s^2 (X^T X)^-1 for X = [src, 1], s^2 pooled over both output rows; it applies to
    each row's (m_r0, m_r1, t_r). None when there is no redundancy (exactly 3 samples).
    """
    S = np.asarray(src, dtype=np.float64).reshape(-1, 2)
    D = np.asarray(dst, dtype=np.float64).reshape(-1, 2)
    if len(S) != len(D):
        raise ValueError("length_mismatch")
    n = len(S)
    if n < 3:
        raise ValueError("too_few_samples")
    if not (np.isfinite(S).all() and np.isfinite(D).all()):
        raise ValueError("non_finite_sample")
    X = np.column_stack([S, np.ones(n)])
    N = X.T @ X
    det = float(np.linalg.det(N))
    scale = max(abs(float(N[0, 0])) + abs(float(N[1, 1])) + float(n), 1.0)
    if not math.isfinite(det) or abs(det) <= sys.float_info.epsilon * scale ** 3:
        raise ValueError("singular_system")
    sol = np.linalg.lstsq(X, D, rcond=None)[0]
    if not np.isfinite(sol).all():
        raise ValueError("singular_system")
    r = X @ sol - D
    e = np.sqrt((r ** 2).sum(axis=1))
    dof = 2 * n - 6
    cov = None
    if dof > 0:
        cov = float((r ** 2).sum()) / dof * np.linalg.inv(X.T @ X)
    return {"M": sol[:2].T, "t": sol[2], "rms": float(np.sqrt((e ** 2).mean())), "max": float(e.max()), "cov": cov}


# =======================================================================================
# Nozzle tip, circles, axes, the bottom-camera map
# =======================================================================================

def sharpness(gray, roi=None):
    """Mean squared numpy gradient inside roi = (x0, y0, x1, y1). Higher is sharper; only
    comparable between frames of the same scene (a focus sweep)."""
    g = np.asarray(gray)
    if roi is not None:
        x0, y0, x1, y1 = _clip_roi(roi, g.shape[1], g.shape[0])
        g = g[y0:y1, x0:x1]
    if g.shape[0] < 2 or g.shape[1] < 2:
        return 0.0
    gy, gx = np.gradient(g.astype(np.float64))
    return float((gx ** 2 + gy ** 2).mean())


def _circle_once(x, y):
    A = np.column_stack([x, y, np.ones_like(x)])
    sol, _, rank, _ = np.linalg.lstsq(A, x * x + y * y, rcond=None)
    if rank < 3:
        raise ValueError("degenerate_points")
    cx, cy = sol[0] / 2.0, sol[1] / 2.0
    r = math.sqrt(max(sol[2] + cx * cx + cy * cy, 0.0))
    for _ in range(10):
        dx, dy = x - cx, y - cy
        d = np.hypot(dx, dy)
        d[d == 0] = 1e-12
        Jm = np.column_stack([-dx / d, -dy / d, -np.ones_like(d)])
        step = np.linalg.lstsq(Jm, -(d - r), rcond=None)[0]
        cx, cy, r = cx + step[0], cy + step[1], r + step[2]
    return float(cx), float(cy), float(abs(r))


def fit_circle(pts):
    """Kasa (algebraic), then 10 Gauss-Newton steps of the geometric fit, then 3-sigma rejection
    (refitting while it removes points; never below 5 points). pts Nx2, N >= 3.

    The sigma is robust - 1.4826 x the median absolute residual, floored at a quarter of the rms
    so an exact fit does not reject points for rounding. A plain rms cannot do the job with few
    points: a lone outlier among N sits inside its own rms (|e| / rms <= sqrt(N)), so 3 x rms
    never rejects it below 10 points - and the 8-angle axis fit has 8. Nor can the median alone
    there: with 3 parameters on 8 points the outlier bends the circle toward itself and spreads
    its error over the others. So for 6..12 points each point is first judged against the
    circle through all the OTHERS, and the worst one is dropped when it sits more than 8 sigma
    off it (that circle's own sigma, N - 4 degrees of freedom). On 8 views of a 12 um runout
    with 0.3 um of noise, one view pulled 10 um out cost the centre 3.0 um before this; 0.6 um
    (p99) after. Returns ((cx, cy), r, rms)."""
    p = np.asarray(pts, dtype=np.float64).reshape(-1, 2)
    n = len(p)
    if n < 3:
        raise ValueError("too_few_points")
    keep = np.ones(n, dtype=bool)
    if 6 <= n <= 12:
        floor = 1e-6 * float(np.ptp(p, axis=0).max())
        worst = None
        for i in range(n):
            others = np.arange(n) != i
            try:
                cx, cy, r = _circle_once(p[others, 0], p[others, 1])
            except ValueError:
                continue
            ro = np.hypot(p[others, 0] - cx, p[others, 1] - cy) - r
            s = math.sqrt(float((ro ** 2).sum()) / (n - 4))
            e = abs(math.hypot(p[i, 0] - cx, p[i, 1] - cy) - r)
            if e > 8.0 * s and e > floor and (worst is None or e > worst[0] * max(s, 1e-300)):
                worst = (e / max(s, 1e-300), i)
        if worst is not None:
            keep[worst[1]] = False
    for _ in range(4):
        cx, cy, r = _circle_once(p[keep, 0], p[keep, 1])
        res = np.hypot(p[:, 0] - cx, p[:, 1] - cy) - r
        rms = float(np.sqrt((res[keep] ** 2).mean()))
        if keep.sum() <= 5 or rms == 0.0:
            break
        sig = max(1.4826 * float(np.median(np.abs(res[keep]))), 0.25 * rms)
        new = keep & (np.abs(res) <= 3.0 * sig)
        if new.sum() < 5 or (new == keep).all():
            break
        keep = new
    return (cx, cy), r, rms


def _axis_mean(P):
    m = P.mean(axis=0)
    return m, 0.0, float(np.sqrt(((P - m) ** 2).sum(axis=1).mean()))


def axis_from_points(pts_mm, min_spread_mm=0.006):
    """The rotation axis from a tip (or part) seen at several R angles. Needs no commanded angle,
    so an R scale error cannot bias it.

    Two estimates, and a rule for which one holds:
      * the mean of the points - exact when the angles are equally spaced, and well conditioned
        at any runout, but a dropped R step (a duplicated angle) moves it by up to r/4;
      * the centre of the circle through them - unbiased by a dropped step, but ill conditioned
        when the runout is not well above the noise: a circle through noise can land millimetres
        away (8 views, 2 um runout, 3 um noise put it 82 mm off in 1 trial of 1000).
    The circle is used only when the runout is significant (r >= 3 x the circle's own rms) AND the
    points surround its centre (no gap wider than 180 deg between them, seen from the centre);
    otherwise the mean, with r = 0. Over 1000 trials per case - runout 0..100 um, 0.3..3 um of
    noise per point, up to two dropped steps - this keeps the axis within 3.7 x the per-point
    noise (p99; 6.7 um at the worst, 3 um of noise), where the circle alone reached 387 mm.
    Below min_spread_mm of spread there is nothing to fit and the mean is used outright.
    Returns (axis, r, rms)."""
    P = np.asarray(pts_mm, dtype=np.float64).reshape(-1, 2)
    if len(P) == 0:
        raise ValueError("too_few_points")
    spread = float(np.sqrt(((P[:, None, :] - P[None, :, :]) ** 2).sum(axis=2)).max())
    if len(P) < 3 or spread < float(min_spread_mm):
        return _axis_mean(P)
    try:
        (cx, cy), r, rms = fit_circle(P)
    except ValueError:
        return _axis_mean(P)
    if not (math.isfinite(cx) and math.isfinite(cy) and r >= 3.0 * rms):
        return _axis_mean(P)
    ang = np.sort(np.arctan2(P[:, 1] - cy, P[:, 0] - cx))
    if float(np.diff(np.concatenate([ang, ang[:1] + 2.0 * math.pi])).max()) > math.pi:
        return _axis_mean(P)
    return np.array([cx, cy]), r, rms


def _bilinear(img, xs, ys):
    H, W = img.shape
    xs = np.clip(xs, 0.0, W - 1.000001)
    ys = np.clip(ys, 0.0, H - 1.000001)
    x0 = np.floor(xs).astype(np.int64)
    y0 = np.floor(ys).astype(np.int64)
    fx, fy = xs - x0, ys - y0
    a = img[y0, x0]
    b = img[y0, x0 + 1]
    c = img[y0 + 1, x0]
    d = img[y0 + 1, x0 + 1]
    return a * (1 - fx) * (1 - fy) + b * fx * (1 - fy) + c * (1 - fx) * fy + d * fx * fy


def _tip_edges(gf, cx, cy, r0, bright, n_rays=180, step=0.25, tip_level=None):
    """Edge points along n_rays radial rays between 0.6 r0 and 1.4 r0 + 2 px.

    On each ray the strongest outward fall (bright tip) or rise (dark tip) of the profile,
    refined by a parabola, says WHERE the outer edge is - which also keeps a ring's inner edge
    (rising the other way) from being taken. The sub-pixel position is then the crossing of
    the half level (tip + background) / 2 next to that peak: on the synthetic tips it is 3x
    less noisy than the parabola vertex itself (0.028 vs 0.088 px rms at 55 DN contrast, 3 DN
    noise), because it reads the profile where it is steepest instead of where it bends.

    tip_level is the tip's own grey level (detect_tip passes the median of its Otsu component).
    Without it the level is read at the rays' inner ends, 0.6 r0 out - which on a thin-walled
    ring (bore/OD 0.7 and up) is the dark bore, and the half level then misses the edge."""
    r_lo = max(1.0, 0.6 * r0)
    r_hi = 1.4 * r0 + 2.0
    radii = np.arange(r_lo, r_hi, step)
    nr = len(radii)
    if nr < 9:
        return None
    th = np.arange(n_rays) * (2.0 * math.pi / n_rays)
    ct, st = np.cos(th), np.sin(th)
    prof = _bilinear(gf, cx + ct[:, None] * radii[None, :], cy + st[:, None] * radii[None, :])
    d = np.gradient(prof, axis=1)
    strength = -d if bright else d
    k = np.argmax(strength[:, 1:-1], axis=1) + 1
    rows = np.arange(n_rays)
    y0, y1, y2 = strength[rows, k - 1], strength[rows, k], strength[rows, k + 1]
    den = y0 - 2.0 * y1 + y2
    off = np.where(den < 0, 0.5 * (y0 - y2) / np.where(den == 0, -1.0, den), 0.0)
    rr = radii[k] + np.clip(off, -0.5, 0.5) * step
    good = y1 > 0.3 * float(np.median(y1))
    # Half-level crossing within 2 px of the peak.
    n_end = max(2, int(round(1.0 / step)))
    inner = float(np.median(prof[:, :n_end])) if tip_level is None else float(tip_level)
    outer = float(np.median(prof[:, -n_end:]))
    q = (prof - 0.5 * (inner + outer)) * (1.0 if inner > outer else -1.0)
    reach = int(round(2.0 / step))
    for i in np.nonzero(good)[0]:
        a = int(k[i])
        lo_i, hi_i = max(0, a - reach), min(nr - 2, a + reach)
        while a > lo_i and q[i, a] < 0:
            a -= 1
        while a < hi_i and q[i, a + 1] >= 0:
            a += 1
        fa, fb = q[i, a], q[i, a + 1]
        if fa >= 0 > fb:
            rr[i] = radii[a] + step * fa / (fa - fb)
        else:
            good[i] = False
    if good.sum() < 8:
        return None
    return np.column_stack([cx + ct * rr, cy + st * rr])[good]


# A nozzle tip is a closed, ROUND edge with a STEP across it. detect_tip keeps a coarse candidate only when
# the circle fitted to its edge points is round - the rms of those points about the circle, as a fraction of its
# radius, at most TIP_ROUND_REL (never under TIP_ROUND_FLOOR_PX: a small tip's own pixelisation is a few tenths
# of a px) - and the grey level just inside the circle differs from the one just outside by the contrast gate
# below. WHY: the coarse stage keeps every circle-like Otsu component, and the old rule then dismissed a
# candidate lying inside another one's box as "a hole". A big soft ring or arc round the tip (a feature at
# another depth, a lamp reflection) is such a component; it dismissed the tip and was fitted instead, with edge
# points taken half from the tip and half from the ring, and the circle moved 15-60 px from frame to frame.
# The numbers are SIMULATED (the diag-A study that preceded this work, not kept in this repository), a DECISION and not a measurement of this machine:
# over 265 true-tip fits roundness was at most 0.021 of the radius at blur sigma 0.8-14 px, and over 180
# ring-like fits at least 0.020 (median 0.081). Only a qualified candidate may swallow another, only a
# qualified one may win, and two qualified circles of ONE polarity, one inside the other, are ambiguous: the
# answer is "ambiguous", not a guess.
# WARNING detect_tip is image analysis and moves nothing, but sessions that plan Z moves and decide depths (B2, B3's focus
# sweep) read what it finds, and a wrong or missing tip changes what they do. It is not a safety function. The standing
# residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
# interlock; no controller- or drive-enforced travel limit; Y1/Y2 racking undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
TIP_ROUND_REL = 0.03
TIP_ROUND_FLOOR_PX = 0.5
TIP_MAX_FITS = 8                 # coarse candidates fitted per call, best prior first
TIP_MIN_CONTRAST_SIGMA = 8.0     # metal against background, in noise sigmas ...
TIP_MIN_CONTRAST_DN = 10.0       # ... and in grey levels, for a frame with almost no noise
TIP_FLAT_DN = 10.0               # a window whose blurred grey range is below this (or 8 noise sigmas) has no structure at all
TIP_SAT_FRAC = 0.5               # a window that is more than half at the sensor's ceiling has no edges left
TIP_SOFT_REL = 0.2               # an edge wider than this fraction of the radius (and than the floor below) is out of focus
TIP_SOFT_MIN_PX = 8.0            # ... never under this many px: a sharp edge of a small tip is already a fifth of its radius
TIP_SHARP_MIN_PX = 4.0           # an edge narrower than this is sharp whatever the radius (a sharp edge is 2-3 px)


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


def _fit_tip(g, c, rmin, rmax):
    """The fine stage for ONE coarse candidate c: 180 radial rays (_tip_edges) and a circle fit (fit_circle),
    twice, the second time from the first fit's centre. Returns {cx, cy, r, rms, n_edge} in g's pixels, or
    None (too few usable rays, a degenerate fit, a radius far outside r_px_range)."""
    H, W = g.shape
    pad = int(math.ceil(2.0 * c["r"])) + 10
    ox, oy = max(0, int(c["cx"]) - pad), max(0, int(c["cy"]) - pad)
    gf = g[oy:min(H, int(c["cy"]) + pad + 1), ox:min(W, int(c["cx"]) + pad + 1)].astype(np.float64)
    bright = c["pol"] == "bright"
    cx, cy, r = c["cx"] - ox, c["cy"] - oy, c["r"]
    rms, n_edge = None, 0
    for _ in range(2):
        pts = _tip_edges(gf, cx, cy, r, bright, tip_level=c["level"])
        if pts is None:
            return None
        try:
            (cx, cy), r, rms = fit_circle(pts)
        except ValueError:
            return None
        n_edge = len(pts)
    cx, cy = cx + ox, cy + oy
    if not (math.isfinite(cx) and math.isfinite(cy)) or r < rmin * 0.5 or r > rmax * 1.5:
        return None
    return {"cx": float(cx), "cy": float(cy), "r": float(r), "rms": float(rms), "n_edge": int(n_edge)}


def _edge_width(g, cx, cy, r, step=0.5, n_rays=90):
    """The 10-90 % width (px) of a tip's edge: the mean radial profile over n_rays rays about the fitted circle,
    from 0.4 r to 1.6 r, between its inner and its outer plateau. A sharp edge reads 2-3 px; an edge blurred by
    sigma px would be 2.56 sigma, and this reads 0.8-0.9 of that (simulated: 2.05 px at sigma 0.8, 4.4 at 2,
    10.7 at 5, 29.7 at 14 - a profile that never reaches its plateaus within 0.4-1.6 r under-reads). It is an
    ORDER measure for "soft or not", not a calibrated blur. None when the profile holds no clean step."""
    radii = np.arange(max(1.0, 0.4 * r), 1.6 * r, step)
    n = len(radii)
    if n < 12:
        return None
    th = np.arange(n_rays) * (2.0 * math.pi / n_rays)
    P = _bilinear(g.astype(np.float64), cx + np.cos(th)[:, None] * radii[None, :],
                  cy + np.sin(th)[:, None] * radii[None, :]).mean(axis=0)
    m = max(2, n // 8)
    a, b = float(np.median(P[:m])), float(np.median(P[-m:]))
    if abs(b - a) < 4.0:
        return None
    q = (P - a) / (b - a)
    k = int(np.argmax(np.abs(np.gradient(q))))
    lo = k
    while lo > 0 and q[lo] > 0.1:
        lo -= 1
    hi = k
    while hi < n - 1 and q[hi] < 0.9:
        hi += 1
    if q[lo] > 0.1 or q[hi] < 0.9:
        return None
    r10 = radii[lo] + step * (0.1 - q[lo]) / max(q[lo + 1] - q[lo], 1e-9)
    r90 = radii[hi - 1] + step * (0.9 - q[hi - 1]) / max(q[hi] - q[hi - 1], 1e-9)
    w = float(r90 - r10)
    return w if w > 0.0 else None


def _box_in(b, a):
    """True when box a lies inside box b (equal boxes: only the larger radius contains)."""
    return (b["box"][0] <= a["box"][0] and b["box"][1] <= a["box"][1] and b["box"][2] >= a["box"][2]
            and b["box"][3] >= a["box"][3] and (b["box"] != a["box"] or b["r"] > a["r"]))


def detect_tip_why(gray, near_px=None, search_px=None, r_px_range=(3, 300)):
    """The nozzle tip seen from below, sub-pixel, and WHY not when it is not found: (tip, why).

    tip is detect_tip's dict or None; why is {"code": ..., ...} of plain numbers, machine readable. code:
      ok            found. n_cands, n_ok (candidates that qualified), edge_w_px (10-90 % width of the edge,
                    None without a clean step), soft (that width >= max(TIP_SOFT_REL * r_px, TIP_SOFT_MIN_PX): out of focus)
      saturated     no circle, and more than TIP_SAT_FRAC of the window is at 253 or above
      flat          no tip, and the blurred window's grey range is under TIP_FLAT_DN (or 8 noise sigmas): nothing in
                    it could pass the contrast gate - no tip in view, or the lamp is off
      touches_edge  no circle, and what there is of one touches the edge of the window or of the frame
      no_circle     no circle-like component of a plausible size
      no_edge       components exist but no usable edge on any of them (too soft, or no step)
      not_round     components exist but the edge of none is round (a ring, an arc, a blob); best = the roundest
      contrast      a round edge exists but no step across it: contrast, noise, min as measure_tip reports them
      ambiguous     two qualified circles of one polarity, one inside the other (a tip and a ring round it):
                    r_in, r_out. Which is the tip is not decided here.
    cands lists what was fitted (pol, box, r, rel, contrast, ok) so a reader can see what the detector saw.

    Coarse: Otsu in both polarities; circle-like components (bounding-box aspect <= 1.3; NO fill test, so a ring
    with a dark bore passes) with a radius in r_px_range, not touching the search window. Fine: each of the best
    TIP_MAX_FITS by prior (round, near `near_px`) is fitted - 180 radial rays with bilinear sampling, the gradient
    peak on each, parabolic refinement, then the half-level crossing beside it (_tip_edges), a circle fit with
    3-sigma rejection, twice - and QUALIFIES when its edge is round (TIP_ROUND_REL) and has a step across it
    (tip_contrast against TIP_MIN_CONTRAST_*). Of the qualified, a candidate lying inside another's box is a
    hole (the bore), not a tip. A non-finite near_px raises ValueError("non_finite_sample").
    """
    g = _as_u8(gray)
    H, W = g.shape
    near = _centre(W, H) if near_px is None else np.asarray(near_px, dtype=np.float64)
    if not np.isfinite(near).all():
        raise ValueError("non_finite_sample")
    if search_px is None:
        xa, ya, xb, yb = 0, 0, W, H
    else:
        sp = float(search_px)
        xa, ya, xb, yb = _clip_roi((near[0] - sp, near[1] - sp, near[0] + sp + 1, near[1] + sp + 1), W, H)
    sub = g[ya:yb, xa:xb]
    sh, sw = sub.shape
    if sh < 8 or sw < 8:
        return None, {"code": "no_circle", "n_cands": 0, "w": int(sw), "h": int(sh)}
    blur = cv2.GaussianBlur(sub, (5, 5), 0)
    rmin, rmax = float(r_px_range[0]), float(r_px_range[1])
    cands = []
    n_border = 0
    for pol in ("bright", "dark"):
        flag = cv2.THRESH_BINARY if pol == "bright" else cv2.THRESH_BINARY_INV
        _, th = cv2.threshold(blur, 0, 255, flag | cv2.THRESH_OTSU)
        n, lab, st, _ = cv2.connectedComponentsWithStats(th, connectivity=8)
        for k in range(1, n):
            bx, by = int(st[k, cv2.CC_STAT_LEFT]), int(st[k, cv2.CC_STAT_TOP])
            bw, bh = int(st[k, cv2.CC_STAT_WIDTH]), int(st[k, cv2.CC_STAT_HEIGHT])
            if bx <= 0 or by <= 0 or bx + bw >= sw or by + bh >= sh:
                if int(st[k, cv2.CC_STAT_AREA]) >= 30:
                    n_border += 1
                continue
            r_eq = (bw + bh) / 4.0
            if r_eq < rmin or r_eq > rmax:
                continue
            asp = max(bw, bh) / float(max(1, min(bw, bh)))
            if asp > 1.3:
                continue
            # The tip's own grey level: the median of the component's pixels (a ring's metal,
            # never its bore - the bore is not part of the component).
            level = float(np.median(sub[by:by + bh, bx:bx + bw][lab[by:by + bh, bx:bx + bw] == k]))
            cands.append({"pol": pol, "box": (bx, by, bx + bw, by + bh), "r": r_eq, "asp": asp, "level": level,
                          "cx": xa + bx + (bw - 1) / 2.0, "cy": ya + by + (bh - 1) / 2.0})
    why = {"code": "no_circle", "n_cands": len(cands), "n_border": n_border}

    def no_structure():
        """saturated | flat when the window itself explains the failure (and the numbers), else None. flat: the blurred
        window's grey range (its 0.005-99.995 % span, so a hot pixel or two do not count and a 7 px tip still does) is
        under the contrast gate's own limit - nothing in it could pass that gate."""
        sat = float((sub >= 253).mean())
        lo_g, hi_g = (float(t) for t in np.percentile(blur, (0.005, 99.995)))
        why.update(sat_frac=round(sat, 3), range_dn=round(hi_g - lo_g, 1))
        if sat >= TIP_SAT_FRAC:
            return "saturated"
        return "flat" if hi_g - lo_g < max(TIP_FLAT_DN, TIP_MIN_CONTRAST_SIGMA * _noise_sigma(sub)) else None

    if not cands:
        why["code"] = no_structure() or ("touches_edge" if n_border else "no_circle")
        return None, why
    scale = float(search_px) if search_px is not None else float(max(W, H))

    def prior(t):
        return abs(t["asp"] - 1.0) + 0.5 * math.hypot(t["cx"] - near[0], t["cy"] - near[1]) / scale

    ok, seen, worst = [], [], {}
    for c in sorted(cands, key=prior)[:TIP_MAX_FITS]:
        f = _fit_tip(g, c, rmin, rmax)
        if f is None:
            continue
        rel = f["rms"] / f["r"]
        con, noise = tip_contrast(g, f["cx"], f["cy"], f["r"])
        lim = None if noise is None else max(TIP_MIN_CONTRAST_DN, TIP_MIN_CONTRAST_SIGMA * noise)
        rnd = f["rms"] <= max(TIP_ROUND_FLOOR_PX, TIP_ROUND_REL * f["r"])
        step = con is not None and lim is not None and con >= lim
        seen.append({"pol": c["pol"], "box": list(c["box"]), "r": round(f["r"], 1), "rel": round(rel, 3),
                     "contrast": None if con is None else round(con, 1), "ok": bool(rnd and step)})
        if rnd and step:
            ok.append((c, f))
        elif rnd:
            worst["contrast"] = {"contrast": None if con is None else round(con, 1),
                                 "noise": None if noise is None else round(noise, 2), "min": None if lim is None else round(lim, 1)}
    why["cands"] = seen
    if not ok:
        # Lamp off, a washed-out field or a pure-noise frame fill the coarse stage with specks: the window's own
        # grey range says so before any fit's roundness does (and the specks are not worth listing).
        why["code"] = no_structure() or ("no_edge" if not seen else "contrast" if "contrast" in worst else "not_round")
        if why["code"] in ("flat", "saturated"):
            del why["cands"]
        if why["code"] == "contrast":
            why.update(worst["contrast"])
        elif why["code"] == "not_round":
            why["best"] = min(seen, key=lambda t: t["rel"])
        return None, why
    outer = [(a, fa) for a, fa in ok if not any(b is not a and _box_in(b, a) for b, _ in ok)]
    c, f = min(outer, key=lambda t: prior(t[0]))
    for n, fn in ok:
        # A qualified circle of the winner's own polarity inside it, with no qualified circle of the other polarity
        # between them, is a second reading (a tip inside a ring), not a hole: refuse to choose.
        if n is c or not _box_in(c, n) or n["pol"] != c["pol"]:
            continue
        if any(m is not n and m is not c and _box_in(c, m) and _box_in(m, n) and m["pol"] != c["pol"] for m, _ in ok):
            continue
        why.update(code="ambiguous", r_in=round(fn["r"], 1), r_out=round(f["r"], 1))
        return None, why
    cx, cy, r = f["cx"], f["cy"], f["r"]
    pad = int(math.ceil(r)) + 4
    w = _edge_width(g, cx, cy, r)
    tip = {"u": cx, "v": cy, "r_px": r, "edge_rms_px": f["rms"], "polarity": c["pol"],
           "sharpness": sharpness(g, (cx - pad, cy - pad, cx + pad + 1, cy + pad + 1)),
           "n_edge": f["n_edge"], "edge_w_px": w, "soft": bool(w is not None and w >= max(TIP_SOFT_REL * r, TIP_SOFT_MIN_PX))}
    why.update(code="ok", n_ok=len(ok), edge_w_px=None if w is None else round(w, 2), soft=tip["soft"])
    return tip, why


def detect_tip(gray, near_px=None, search_px=None, r_px_range=(3, 300)):
    """The nozzle tip seen from below, sub-pixel: detect_tip_why's first answer. Returns {u, v, r_px,
    edge_rms_px, polarity, sharpness, n_edge, edge_w_px, soft} or None; a non-finite near_px raises
    ValueError("non_finite_sample"). Callers that must say WHY a frame has no tip use detect_tip_why."""
    return detect_tip_why(gray, near_px, search_px, r_px_range)[0]


def fit_tip_grid(g_list, px_list):
    """The bottom-camera map from the bare tip moved over a grid: px = J_b . g + p0.

    Returns {J, p0, rms_px, max_px, J_sigma, um_per_px, rot_deg, mirrored}; um_per_px is per mm
    of COMMANDED gantry motion (1000 / sqrt|det J|), not a certified optical scale.

    fit_affine only checks the gantry poses. The image side is checked here: a map whose
    smaller singular value is not 10 sigma clear of its own noise is a camera that did not see
    the tip move (a frozen frame gives J ~ 1e-13 and a "perfect" fit), and raises
    ValueError("singular_system") instead of reporting 3.8e16 um/px."""
    f = fit_affine(g_list, px_list)
    J = f["M"]
    J_sigma = None
    if f["cov"] is not None:
        sd = np.sqrt(np.diag(f["cov"]))
        J_sigma = np.array([[sd[0], sd[1]], [sd[0], sd[1]]])
    s_min = float(np.linalg.svd(J, compute_uv=False)[-1])
    noise = 0.0 if J_sigma is None else float(J_sigma.max())
    if not (np.isfinite(J).all() and s_min > 0.0 and s_min > 10.0 * noise):
        raise ValueError("singular_system")
    dec = decompose_2x2(J)
    return {"J": J, "p0": f["t"], "rms_px": f["rms"], "max_px": f["max"], "J_sigma": J_sigma,
            "um_per_px": 1000.0 / math.sqrt(abs(dec["det"])), "rot_deg": dec["rot_deg"],
            "mirrored": dec["mirrored"]}


# =======================================================================================
# A chip on the nozzle, seen from below
# =======================================================================================

def _pkg(pkg):
    if isinstance(pkg, str):
        return pkg, PACKAGES[pkg]
    for name, p in PACKAGES.items():
        if p is pkg:
            return name, p
    return str(pkg.get("name", "custom")), pkg


def px_to_mm(J_px_per_mm, dpx):
    """An image displacement (px) as machine mm: J^-1 . dpx. A singular J raises
    ValueError("singular_system")."""
    return _inv2(J_px_per_mm) @ np.asarray(dpx, dtype=np.float64)


def image_angle_to_machine(theta_img_deg, J_px_per_mm):
    """An image direction as a machine angle: the direction vector goes through J^-1 (mirror and
    shear included) and its angle is taken once, at the end."""
    t = math.radians(theta_img_deg)
    m = px_to_mm(J_px_per_mm, (math.cos(t), math.sin(t)))
    return math.degrees(math.atan2(m[1], m[0]))


def _chip_fail(reason, W, H, detail=None, **extra):
    out = {"ok": False, "reason": reason, "detail": detail or {}, "u": None, "v": None,
           "theta_img_deg": None, "len_mm": None, "wid_mm": None, "sep_mm": None, "area_ratio": None,
           "n_pairs": 0, "sigma_px": None, "image": {"w": int(W), "h": int(H)}}
    out.update(extra)
    return out


def _chip_pair(sub, blur, xa, ya, t, top, term_area, Ji, expect):
    """One threshold's try at the terminal pair: components of 0.3-3x the expected terminal area,
    each centroid weighted above t, and the pairs whose spacing is within +-25 % of L - term.

    Returns (reason, detail, best): reason None when exactly one pair qualifies, else
    terminals_not_found, terminal_spacing or extra_material. best = (a, b, n_pairs, n_cand, lab,
    sep) for the pair nearest the expected spacing, whenever there were two candidates."""
    _, th = cv2.threshold(blur, t, 255, cv2.THRESH_BINARY)
    n, lab, st, _ = cv2.connectedComponentsWithStats(th, connectivity=8)
    cand = []
    for k in range(1, n):
        a = int(st[k, cv2.CC_STAT_AREA])
        if a < 0.3 * term_area or a > 3.0 * term_area:
            continue
        box = (st[k, cv2.CC_STAT_LEFT], st[k, cv2.CC_STAT_TOP], st[k, cv2.CC_STAT_WIDTH], st[k, cv2.CC_STAT_HEIGHT])
        cen = _weighted_centroid(sub, lab, k, box, t, top, True, 1)
        if cen is None:
            continue
        cand.append({"k": k, "u": cen[0] + xa, "v": cen[1] + ya, "area": a})
    if len(cand) < 2:
        return "terminals_not_found", {"n": len(cand)}, None
    pairs = []
    for i in range(len(cand)):
        for j in range(i + 1, len(cand)):
            d = np.array([cand[j]["u"] - cand[i]["u"], cand[j]["v"] - cand[i]["v"]])
            sep = float(np.hypot(*(Ji @ d)))
            pairs.append((abs(sep - expect) / expect, i, j, sep))
    pairs.sort(key=lambda q: q[0])
    n_pairs = sum(1 for q in pairs if q[0] <= 0.25)
    _, i, j, sep = pairs[0]
    best = (cand[i], cand[j], n_pairs, len(cand), lab, sep)
    if n_pairs == 0:
        return "terminal_spacing", {"n": len(cand)}, best
    if n_pairs > 1:
        return "extra_material", {"n_pairs": n_pairs, "n": len(cand)}, best
    return None, None, best


def _blob_size(lab, k, Ji, e):
    """Length along e and width across it (mm) of label k's pixels, from their second moments."""
    ys, xs = np.nonzero(lab == k)
    if len(xs) < 2:
        return None, None
    C = np.cov(np.column_stack([xs, ys]).astype(np.float64).T, bias=True) + np.eye(2) / 12.0
    Cm = Ji @ C @ Ji.T
    n = np.array([-e[1], e[0]])
    return math.sqrt(12.0 * max(float(e @ Cm @ e), 0.0)), math.sqrt(12.0 * max(float(n @ Cm @ n), 0.0))


def _edge_beyond(f, x, i0, P, drop, reach):
    """Where profile f leaves the terminal on its + side (x ascending, x[i0] = 0 inside), or None.

    The first sample more than `drop` below the plateau P marks the edge. O, the level beyond it,
    is the median 0.6..1.0 reach further out: background, the part's body, or a lit nozzle tip -
    whatever is actually there. The edge is the step's own centre, x_a + the integral of
    (f - O) / (P - O) from x_a = `reach` inside the drop to where O was read: each edge is placed
    against its OWN neighbour, so a lit tip beside one side of a terminal does not pull the
    terminal's centre toward it the way one threshold for the whole image did."""
    nx = len(x)
    j = i0
    while j < nx and f[j] > P - drop:
        j += 1
    dx = float(x[1] - x[0])
    k0 = j + int(round(0.6 * reach / dx))
    k1 = j + int(round(reach / dx)) + 1
    if j == i0 or k1 > nx:
        return None
    O = float(np.median(f[k0:k1]))
    if not (P - O >= 0.5 * drop):
        return None
    a = max(i0, j - int(round(reach / dx)))
    w = (f[a:k0 + 1] - O) / (P - O)
    return float(x[a]) + float((w[:-1] + w[1:]).sum()) * 0.5 * dx


def _profile_edges(F, x, i0, core_half, drop, reach):
    """(minus-side edge, plus-side edge) of each row of F, profiles along x; NaN where either
    side has no edge. P per row = the median over |x| <= core_half."""
    out = np.full((F.shape[0], 2), np.nan)
    core = np.abs(x) <= core_half
    xr = -x[::-1]
    i0r = len(x) - 1 - i0
    for r in range(F.shape[0]):
        f = F[r]
        P = float(np.median(f[core]))
        hi = _edge_beyond(f, x, i0, P, drop, reach)
        lo = _edge_beyond(f[::-1], xr, i0r, P, drop, reach)
        if hi is not None and lo is not None:
            out[r] = (-lo, hi)
    return out


def _terminal_box(gf, c_px, e, J, term, wid, sig_n, contrast, passes=2):
    """One terminal's centre (gf px), length and width (mm) from its four edges (_edge_beyond).
    e: unit vector (machine mm) along the pair, pointing out of the part.

    Profiles 0.25 px apart (bilinear) run across the terminal at stations along it, then along it
    at stations across it; the stations cover the middle 60 % so the corners' blur stays out.
    Each direction moves the centre by the median over its stations, and at least half of the
    stations must find both edges. Returns {c, len, wid, se_mm} or None. se_mm is the stations'
    scatter / sqrt(n): a figure to read (neighbouring stations share pixels)."""
    n = np.array([-e[1], e[0]])
    px = 1.0 / float(np.linalg.svd(J, compute_uv=False)[-1])
    dx = 0.25 * px
    reach = 2.5 * px
    drop = max(5.0 * sig_n, 0.10 * contrast)
    c = np.asarray(c_px, dtype=np.float64).copy()
    out = {}
    for _ in range(passes):
        for key, half_len, half_wid, ax, ay in (("wid", wid / 2.0, term / 2.0, n, e), ("len", term / 2.0, wid / 2.0, e, n)):
            m = int(math.ceil((1.5 * half_len + 2.0 * reach + 2.0 * px) / dx))
            x = dx * np.arange(-m, m + 1)
            st_hi = max(min(half_wid - 1.5 * px, 0.6 * half_wid), 0.0)
            ns = int(min(15, 2 * int(st_hi / (0.5 * px)) + 1))
            stations = np.linspace(-st_hi, st_hi, ns) if ns > 1 else np.zeros(1)
            mm = stations[:, None, None] * ay[None, None, :] + x[None, :, None] * ax[None, None, :]
            pts = c[None, None, :] + mm @ J.T
            E = _profile_edges(_bilinear(gf, pts[..., 0], pts[..., 1]), x, m, max(half_len / 2.0, dx), drop, reach)
            ok = np.isfinite(E[:, 0])
            if ok.sum() < max(1, (ns + 1) // 2):
                return None
            mid = 0.5 * (E[ok, 0] + E[ok, 1])
            out[key] = (float(np.median(E[ok, 1] - E[ok, 0])), float(np.std(mid)) / math.sqrt(float(ok.sum())))
            c = c + J @ (float(np.median(mid)) * ax)
    return {"c": c, "len": out["len"][0], "wid": out["wid"][0], "se_mm": math.hypot(out["len"][1], out["wid"][1])}


def measure_chip(gray, near_px, J_px_per_mm, pkg):
    """A two-terminal chip on the nozzle: centre, image angle, size, from one bottom frame.

    1. ROI = near_px +- max(0.8 mm, 1.5 L), converted through J.
    2. The pair. Threshold t = bg + 0.6 (p99.7 - bg), bg = p30: the tinned terminals are the
       brightest thing in view (Otsu would split the body from the background instead).
       Components of 0.3-3x the expected terminal area, (term x W) |det J|, centroids weighted
       above t; the pair whose spacing is nearest L - term, within +-25 %. More than one such
       pair is extra material; none is a wrong part. When nothing pairs at 0.6 (a lit tip
       fused with the terminals) the threshold is raised to 0.75, then 0.9 - but never after
       extra_material, which a higher threshold could only hide.
    3. The terminals. The pair's centroids only seed this: each terminal's four edges are found
       on profiles, each against its own neighbour (_terminal_box), so a nozzle tip lit beside
       a terminal does not pull it. Centre = midpoint; image angle = the direction between them,
       mod 180; L = spacing + terminal length, W = terminal width - both from the terminals, so
       a dark body or a wide tip changes neither.
    4. Anything else as bright as 0.8 of the terminals (above the background) outside the two
       measured terminals, grown by 2 px, is extra material.

    The tip-brightness assumption, measured on the synthetic 0201 (tip 0.40 mm, terminals 210 DN
    over the background, 100 parts at 29.2 um/px and 50 at 3.75): a tip at 0.26 of the
    terminals' contrast gives a p99 centre error of 3.3 / 0.25 um, at 0.74 (T8's lit tip) 5.6 /
    0.49 um; a dark body (50 DN) moves either by under 0.5 um, and a 0.50 mm tip at 0.45 gives
    4.3 / 0.29 um. Before this rule a tip at 0.74 left 9 parts in 100 unmeasured and put the
    rest at a p99 of 30 um.
    Limit: above about 0.8 the tip is too close to the terminals' level to tell apart. At 3.75 um/px
    every such part is refused (extra_material). At 29.2 um/px the tip barely clears the
    part's outline and only some are: at 0.83, 15 in 100 refused and the rest at a p99 of 9 um;
    as bright as the terminals, half refused and the rest at 20 um. A tip lit that brightly is
    a lighting fault to fix, not a case this check covers.

    Returns {ok, reason, detail, u, v, theta_img_deg, len_mm, wid_mm, sep_mm, area_ratio,
    n_pairs, sigma_px, image}. sigma_px is the centre's 1-sigma per axis from the edge stations'
    scatter: a figure to read, not a certificate. area_ratio = smaller / larger terminal area.
    """
    name, p = _pkg(pkg)
    g = _as_u8(gray)
    H, W = g.shape
    J = np.asarray(J_px_per_mm, dtype=np.float64).reshape(2, 2)
    Ji = _inv2(J)
    det = abs(float(J[0, 0] * J[1, 1] - J[0, 1] * J[1, 0]))
    smax = float(np.linalg.svd(J, compute_uv=False)[0])
    half = int(math.ceil(max(0.8, 1.5 * p["L"]) * smax))
    near = np.asarray(near_px, dtype=np.float64)
    if not np.isfinite(near).all():
        raise ValueError("non_finite_sample")
    xa, ya, xb, yb = _clip_roi((near[0] - half, near[1] - half, near[0] + half + 1, near[1] + half + 1), W, H)
    sub = g[ya:yb, xa:xb]
    if sub.shape[0] < 8 or sub.shape[1] < 8:
        return _chip_fail("terminals_not_found", W, H, {"n": 0})
    blur = cv2.GaussianBlur(sub, (3, 3), 0)
    bg = float(np.percentile(blur, 30))
    top = float(np.percentile(blur, 99.7))
    if top - bg < 10:
        return _chip_fail("terminals_not_found", W, H, {"n": 0})
    term_area = p["term"] * p["W"] * det
    expect = p["L"] - p["term"]

    first = None
    for frac in (0.6, 0.75, 0.9):
        reason, detail, best = _chip_pair(sub, blur, xa, ya, bg + frac * (top - bg), top, term_area, Ji, expect)
        if first is None:
            first = (reason, detail, best)
        if reason is None or reason == "extra_material":
            break
    if reason is not None:
        reason, detail, best = first
        extra = {"n_terminals": detail.get("n", 0)}
        if best is not None:
            a, b, n_pairs, n_cand, lab, sep = best
            e = Ji @ np.array([b["u"] - a["u"], b["v"] - a["v"]])
            e = e / float(np.hypot(*e))
            sa, sb = _blob_size(lab, a["k"], Ji, e), _blob_size(lab, b["k"], Ji, e)
            L = sep + 0.5 * (sa[0] + sb[0]) if sa[0] is not None and sb[0] is not None else None
            Wd = 0.5 * (sa[1] + sb[1]) if sa[1] is not None and sb[1] is not None else None
            detail = dict(detail, L=L, W=Wd, pL=p["L"], pW=p["W"], pkg=name, sep_mm=sep, expected_sep_mm=expect)
            extra.update(len_mm=L, wid_mm=Wd, sep_mm=sep, n_pairs=n_pairs if reason == "extra_material" else 0)
        return _chip_fail(reason, W, H, detail, **extra)
    a, b, n_pairs, n_cand, lab, _ = best

    gf = sub.astype(np.float64)
    off = np.array([float(xa), float(ya)])
    ca, cb = np.array([a["u"], a["v"]]) - off, np.array([b["u"], b["v"]]) - off
    e = Ji @ (cb - ca)
    e = e / float(np.hypot(*e))
    sig_i = _noise_sigma(sub)
    ra = _terminal_box(gf, ca, -e, J, p["term"], p["W"], sig_i, top - bg)
    rb = _terminal_box(gf, cb, e, J, p["term"], p["W"], sig_i, top - bg)
    if ra is None or rb is None:
        # No clean edges. A blob far wider than one terminal is two parts side by side (they fuse
        # terminal for terminal and pair like one wide part): a size failure. Otherwise the pair
        # was not two terminals.
        sa, sb = _blob_size(lab, a["k"], Ji, e), _blob_size(lab, b["k"], Ji, e)
        wide = max(sa[1] or 0.0, sb[1] or 0.0)
        if wide > 1.3 * p["W"]:
            L = best[5] + 0.5 * ((sa[0] or 0.0) + (sb[0] or 0.0))
            return _chip_fail("size_mismatch", W, H, {"L": L, "W": wide, "pL": p["L"], "pW": p["W"], "pkg": name},
                              len_mm=L, wid_mm=wide, n_terminals=n_cand)
        return _chip_fail("terminals_not_found", W, H, {"n": n_cand, "edges": "a" if ra is None else "b"},
                          n_terminals=n_cand)
    ca, cb = ra["c"], rb["c"]
    e = Ji @ (cb - ca)
    e = e / float(np.hypot(*e))
    nrm = np.array([-e[1], e[0]])

    # Bright material that is not the two terminals.
    t_stray = bg + 0.8 * (top - bg)
    grow = 2.0 / float(np.linalg.svd(J, compute_uv=False)[-1])
    yy, xx = np.mgrid[0:sub.shape[0], 0:sub.shape[1]]
    inside = np.zeros(sub.shape, dtype=bool)
    for r_, c_ in ((ra, ca), (rb, cb)):
        mx = Ji[0, 0] * (xx - c_[0]) + Ji[0, 1] * (yy - c_[1])
        my = Ji[1, 0] * (xx - c_[0]) + Ji[1, 1] * (yy - c_[1])
        inside |= ((np.abs(mx * e[0] + my * e[1]) <= r_["len"] / 2.0 + grow)
                   & (np.abs(mx * nrm[0] + my * nrm[1]) <= r_["wid"] / 2.0 + grow))
    stray = int(((blur >= t_stray) & ~inside).sum())
    if stray > max(3.0, 0.05 * term_area):
        return _chip_fail("extra_material", W, H, {"n_pairs": n_pairs, "n": n_cand, "stray_px": stray},
                          n_pairs=n_pairs, n_terminals=n_cand)

    sep = float(np.hypot(*(Ji @ (cb - ca))))
    L = sep + 0.5 * (ra["len"] + rb["len"])
    Wd = 0.5 * (ra["wid"] + rb["wid"])
    area_a, area_b = ra["len"] * ra["wid"], rb["len"] * rb["wid"]
    ang = wrap(math.degrees(math.atan2(cb[1] - ca[1], cb[0] - ca[0])), 180.0)
    se = 0.5 * math.hypot(ra["se_mm"], rb["se_mm"]) / math.sqrt(2.0)
    size = {"L": L, "W": Wd, "pL": p["L"], "pW": p["W"], "pkg": name, "sep_mm": sep, "expected_sep_mm": expect}
    return {"ok": True, "reason": None, "detail": size,
            "u": (ca[0] + cb[0]) / 2.0 + xa, "v": (ca[1] + cb[1]) / 2.0 + ya,
            "theta_img_deg": ang, "len_mm": L, "wid_mm": Wd, "sep_mm": sep,
            "area_ratio": min(area_a, area_b) / max(area_a, area_b),
            "n_pairs": n_pairs, "sigma_px": se * math.sqrt(det), "image": {"w": int(W), "h": int(H)},
            "n_terminals": n_cand}


# =======================================================================================
# The part on the nozzle in 3 views, and the correction
# =======================================================================================

def _views_fit(M, rots, s):
    """Least squares for m_k = a + R(phi_k - phi_2) . v over the three views, unknowns a and v.

    phi_k are the MEASURED turns between views. A two-terminal chip's angle is known mod 180, so
    a turn near 90 deg could be +90 or -90; s picks the direction (+1 or -1) for both steps.
    Both steps share it, so view 0 sits at R(-180) either way and only view 1's term flips.
    Returns (rss, solution [a_x, a_y, v_x, v_y], design matrix)."""
    steps = [d if d * s > 0 else d + s * 180.0 for d in rots]
    phi = [0.0, steps[0], steps[0] + steps[1]]
    X = np.zeros((6, 4))
    for k in range(3):
        X[2 * k:2 * k + 2, 0:2] = np.eye(2)
        X[2 * k:2 * k + 2, 2:4] = rot(phi[k] - phi[2])
    y = M.reshape(6)
    sol = np.linalg.lstsq(X, y, rcond=None)[0]
    r = X @ sol - y
    return float(r @ r), sol, X


def part_from_views(views, J, pkg, max_sigma_um=None, k_r=None):
    """The part's offset from the nozzle axis and its angle, from 3 views at R, R+90, R+180.

    views: measure_chip results, in R order. The axis comes from the part itself, so no stored
    axis and no datum repeatability enter.
      * |wrap(theta_k+1 - theta_k, 180)| < 15 deg: the nozzle did not turn (a dropped R
        datagram) -> r_not_turned. 15..75 deg: it turned by something else -> views_disagree.
        The 90 deg steps are what make a dropped datagram visible on a 180-deg-symmetric chip.
      * terminal spacing must agree across the views to 10 % of their mean (max - min), or the
        part slipped on the tip -> views_disagree.
      * a and v by linear least squares, m_k = a + R(phi_k - phi_2) . v, with phi_k the turns
        the part was SEEN to make (so no R scale enters): 6 equations, 4 unknowns. A 90 deg turn
        of a 180-deg-symmetric chip looks the same either way round; k_r - a MEASURED signed
        k_R (r_scale_from_turns), views taken at +S90 steps - fixes the direction as sign(k_r).
        Without it both directions are fitted and the better fit taken, and that choice has a
        blind spot: a slide of about 2.8 |v| in one particular direction is exactly what the
        other direction predicts, so it fits and is corrected wrongly (2 % of 0.1 mm slides in
        random directions with v ~ 60 um per axis, about 50 um off). With k_r none of 4000 slides
        of 0.05 mm or more got through. An ASSUMED k_R (K_R_DEFAULT) must not be passed: a wrong
        sign refuses every part 20 um or more off-centre (views_disagree) and costs up to 9 um on
        the better-centred ones.
        This replaces the circle through the three centres, which a well-centred pick - the
        normal case - makes ill conditioned: with |v| = 3 um and 2 um of noise per axis per view
        the circle's p99 was 114 um and its worst of 2000 3.0 mm off; this fit's p99 is 3.7 to
        4.5 um at any |v|, zero included.
      * The current state is view 2: v = the fitted offset there, theta = theta_2 (machine frame).
    sigma_um: 1-sigma per axis of v. The per-view sigma pools the fit's own misfit (2 degrees of
    freedom) with the views' disagreement in terminal spacing (2 more), floored at the image
    noise, and goes through the fit's covariance, times SIGMA_V_SCALE (see there for what that
    calibration does and does not cover). A sigma above max_sigma_um (SIGMA_V_MAX_UM
    unless given) means the three views do not describe one part turning about one axis - it
    moved on the tip - and is refused as views_disagree rather than corrected.

    Non-finite numbers in an 'ok' view raise ValueError("non_finite_sample").
    """
    name, _ = _pkg(pkg)
    if len(views) != 3:
        raise ValueError("part_from_views needs exactly 3 views")
    if k_r is not None and not (math.isfinite(float(k_r)) and float(k_r) != 0.0):
        raise ValueError("k_r must be a finite, non-zero signed steps-per-degree")
    for k, vw in enumerate(views):
        if not vw.get("ok"):
            return {"ok": False, "reason": vw.get("reason") or "terminals_not_found",
                    "detail": dict(vw.get("detail") or {}, view=k)}
    for vw in views:
        if not _finite(vw.get("u"), vw.get("v"), vw.get("theta_img_deg"), vw.get("sep_mm")):
            raise ValueError("non_finite_sample")
    J = np.asarray(J, dtype=np.float64).reshape(2, 2)
    Ji = _inv2(J)
    M, th = [], []
    for vw in views:
        im = vw["image"]
        c = _centre(im["w"], im["h"])
        M.append(Ji @ (np.array([vw["u"], vw["v"]]) - c))
        th.append(image_angle_to_machine(vw["theta_img_deg"], J))
    M = np.asarray(M)
    rots = [wrap(th[k + 1] - th[k], 180.0) for k in range(2)]
    seps = [float(vw["sep_mm"]) for vw in views]
    for k, d in enumerate(rots):
        if not (abs(d) >= 15.0):
            return {"ok": False, "reason": "r_not_turned", "detail": {"k": k, "d": round(abs(d), 1), "e": 90},
                    "rotations_deg": rots}
        if not (abs(d) >= 75.0):
            return {"ok": False, "reason": "views_disagree",
                    "detail": {"k": k, "d": round(abs(d), 1), "a": round(seps[k], 3), "b": round(seps[k + 1], 3)},
                    "rotations_deg": rots}
    if not ((max(seps) - min(seps)) <= 0.10 * (sum(seps) / 3.0)):
        return {"ok": False, "reason": "views_disagree",
                "detail": {"a": round(min(seps), 3), "b": round(max(seps), 3)}, "rotations_deg": rots}
    dirs = (1.0, -1.0) if k_r is None else (math.copysign(1.0, float(k_r)),)
    rss, sol, X = min((_views_fit(M, rots, s) for s in dirs), key=lambda f: f[0])
    a, v = sol[:2], sol[2:]
    # Uncertainty. The fit's misfit (rss, 2 dof) sees every error that differs between views;
    # the terminal spacings see the per-terminal errors along the part (a spacing error is the
    # difference of two terminal errors, the centre their mean: var(centre) = var(spacing) / 4,
    # 2 dof). Pooled to 4 dof, floored at the image-noise figure measure_chip reports.
    px_mm = math.sqrt(float(np.trace(Ji @ Ji.T)) / 2.0)
    s2_img = float(np.mean([(float(vw.get("sigma_px") or 0.0) * px_mm) ** 2 for vw in views]))
    s2_sep = float(np.var(seps, ddof=1)) / 4.0
    s2 = max((rss + 2.0 * s2_sep) / 4.0, s2_img)
    cov = s2 * np.linalg.inv(X.T @ X)[2:4, 2:4]
    sigma_um = SIGMA_V_SCALE * 1000.0 * math.sqrt(max(float(np.trace(cov)), 0.0) / 2.0)
    lim = SIGMA_V_MAX_UM if max_sigma_um is None else float(max_sigma_um)
    if not (sigma_um <= lim):
        return {"ok": False, "reason": "views_disagree",
                "detail": {"a": round(min(seps), 3), "b": round(max(seps), 3), "sigma_um": round(sigma_um, 1),
                           "lim": lim}, "rotations_deg": rots, "sigma_um": sigma_um}
    return {"ok": True, "reason": None, "axis_mm": a, "v_mm": v, "theta_meas_deg": th[2],
            "rotations_deg": rots, "sigma_um": sigma_um, "fit_rms_um": 1000.0 * math.sqrt(rss / 6.0),
            "axis_method": "views_ls", "m_mm": M, "theta_views_deg": th, "pkg": name,
            "len_mm": float(np.mean([vw["len_mm"] for vw in views])) if all(vw.get("len_mm") is not None for vw in views) else None,
            "wid_mm": float(np.mean([vw["wid_mm"] for vw in views])) if all(vw.get("wid_mm") is not None for vw in views) else None,
            "sep_mm": float(np.mean(seps)), "area_ratio": min(float(vw["area_ratio"]) for vw in views),
            "n_pairs": max(int(vw["n_pairs"]) for vw in views)}


def place_correction(v_mm, theta_meas_deg, target_deg, k_r, sym=180):
    """Rotation and gantry offset that put the part on target, everything in machine mm/deg.

      delta  = wrap(target - theta_meas, sym)     in (-90, 90] for a two-terminal chip
      r_steps = round(delta . k_R)                  k_R signed steps per machine degree
      delta' = r_steps / k_R                        the rotation actually commanded
      gantry_add = -R(delta') . v                   the rotation coupling INCLUDED

    After R turns by delta' the part centre sits at axis + R(delta').v; adding gantry_add
    brings it back over the axis's target. Ignoring the coupling (-v) costs 2|v| sin(delta/2).
    Future place target: G = T - (top_link + off_n) + gantry_add.

    WARNING: this is a correction, not a motion check. Whatever applies it moves the gantry
    under the standing residuals (single-channel E-stop that needs a person, no EDM, no guard
    interlock, racking undetected, travel limits host-side only); correction_bounds_ok is a
    part-quality gate, not a safety function.
    """
    k = float(k_r)
    if not math.isfinite(k) or k == 0.0:
        raise ValueError("k_r must be a finite, non-zero signed steps-per-degree")
    v = np.asarray(v_mm, dtype=np.float64).reshape(2)
    if not (_finite(target_deg, theta_meas_deg) and np.isfinite(v).all()):
        raise ValueError("non_finite_sample")
    delta = wrap(float(target_deg) - float(theta_meas_deg), sym)
    steps = int(round(delta * k))
    actual = steps / k
    return {"rotate_deg": delta, "r_steps": steps, "rotate_deg_actual": actual,
            "gantry_add_mm": -(rot(actual) @ v)}


def correction_bounds_ok(corr, part, pkg, d_max=None, dtheta_max=None, expected_deg=None):
    """Whether this part may be placed at all. Wrong part first (its offset means nothing),
    then the edge pick, then a wild correction. Returns (ok, reason, detail).

    Every comparison is written so that a NaN fails it: a number that is not a number never
    passes a gate here.

    The angle bound. With expected_deg (the angle the part was picked at, from its feeder or
    the placement program) it bounds the part's SKEW: |wrap(theta_meas - expected_deg, 180)|
    must be within dtheta_max. The correction's own rotation, corr["rotate_deg"], is not bounded
    then: a target turned 90 deg from the pick is an ordinary placement, and refusing it for its
    rotation would refuse every such part. A skew that is not finite raises ValueError
    ("non_finite_sample"), so a bad reference is never read as a passing one.
    Without expected_deg the old rule stands: |corr["rotate_deg"]| within dtheta_max. That rule
    is the part's skew only when the target is the angle the part was picked at, so a caller
    that has no pick angle gets the rotation bound and nothing more.
    """
    name, p = _pkg(pkg)
    d_lim = float(p["d_max"] if d_max is None else d_max)
    a_lim = float(p["dtheta_max"] if dtheta_max is None else dtheta_max)
    if int(part.get("n_pairs") or 0) > 1:
        return False, "extra_material", {"n_pairs": int(part["n_pairs"])}
    L, Wd = part.get("len_mm"), part.get("wid_mm")
    size = {"L": None if L is None else round(L, 2), "W": None if Wd is None else round(Wd, 2),
            "pL": p["L"], "pW": p["W"], "pkg": name}
    if (L is None or Wd is None or not (abs(float(L) / p["L"] - 1.0) <= 0.30)
            or not (abs(float(Wd) / p["W"] - 1.0) <= 0.30)):
        return False, "size_mismatch", size
    ar = part.get("area_ratio")
    if ar is not None and not (float(ar) >= 0.5):
        return False, "size_mismatch", dict(size, area_ratio=round(float(ar), 2))
    d = float(np.hypot(*np.asarray(part["v_mm"], dtype=np.float64).reshape(2)))
    if not (d <= d_lim):
        return False, "off_axis", {"d": round(d, 3), "lim": d_lim}
    if expected_deg is None:
        a = float(corr["rotate_deg"])
        if not (abs(a) <= a_lim):
            return False, "angle_too_large", {"a": round(a, 1), "lim": a_lim}
        return True, None, {"d": d, "a": a}
    if not (_finite(expected_deg, part.get("theta_meas_deg"))):
        raise ValueError("non_finite_sample")
    skew = wrap(float(part["theta_meas_deg"]) - float(expected_deg), 180.0)
    if not (abs(skew) <= a_lim):
        return False, "angle_too_large", {"a": round(skew, 1), "lim": a_lim, "basis": "skew",
                                          "expected_deg": round(float(expected_deg), 2)}
    return True, None, {"d": d, "a": skew, "basis": "skew"}


def r_scale_from_turns(steps_cum, theta_deg, sym=180):
    """R's signed scale from a part turned in steps: steps_cum[k] cumulative R steps at view k,
    theta_deg[k] the part's machine angle there (mod sym).

    The forward moves (same direction as the first) must each turn the part by 10 deg or more
    in a consistent direction, else r_not_turned. With 45-deg steps the wrapped deltas are
    unambiguous, so the sign is known: k_R = sum(steps) / sum(delta) over the forward moves.
    angle_rms is the forward views' scatter about that line; closure = wrap(theta_last -
    theta_first) once the steps are back where they started; backlash is the last view's
    departure from the forward line, i.e. the return approaching from the other side (lost
    steps on the way back land here too - one return cannot separate them).
    A closure beyond 10 deg is not backlash: the return move did not happen, or only part of
    it did (a dropped or truncated datagram), and the result is r_not_turned on the return
    move rather than a k_R that looks fine beside a nozzle that is not where the host thinks.
    """
    S = [float(x) for x in steps_cum]
    T = [float(x) for x in theta_deg]
    if len(S) != len(T) or len(S) < 3:
        raise ValueError("need at least 3 views with steps and angles")
    ds = [S[k + 1] - S[k] for k in range(len(S) - 1)]
    dt = [wrap(T[k + 1] - T[k], sym) for k in range(len(S) - 1)]
    moves = [k for k in range(len(ds)) if ds[k] != 0]
    if not moves:
        raise ValueError("no R move between the views")
    sign = 1.0 if ds[moves[0]] > 0 else -1.0
    fwd = [k for k in moves if ds[k] * sign > 0]
    # The opening run of forward moves defines the line the angles are unwrapped along.
    first = moves[0]
    last_fwd = first
    while last_fwd + 1 < len(ds) and ds[last_fwd + 1] * sign > 0:
        last_fwd += 1
    run = list(range(first, last_fwd + 1))
    for k in fwd:
        if not (abs(dt[k]) >= 10.0):
            return {"ok": False, "reason": "r_not_turned",
                    "detail": {"k": k, "d": round(abs(dt[k]), 1), "e": int(round(abs(ds[k]) / K_R_DEFAULT))},
                    "k_r": None, "angle_rms_deg": None, "closure_deg": None, "backlash_deg": None, "deltas_deg": dt}
    dsign = [1 if dt[k] > 0 else -1 for k in fwd]
    if len(set(dsign)) > 1:
        kb = fwd[dsign.index(-dsign[0])]
        return {"ok": False, "reason": "r_not_turned",
                "detail": {"k": kb, "d": round(abs(dt[kb]), 1), "e": int(round(abs(ds[kb]) / K_R_DEFAULT))},
                "k_r": None, "angle_rms_deg": None, "closure_deg": None, "backlash_deg": None, "deltas_deg": dt}
    k_r = sum(ds[k] for k in fwd) / sum(dt[k] for k in fwd)
    phi = [T[first]]
    for k in run:
        phi.append(phi[-1] + dt[k])
    s_run = S[first: first + len(phi)]
    alpha = sum(ph - s / k_r for ph, s in zip(phi, s_run)) / len(phi)
    res = [ph - (alpha + s / k_r) for ph, s in zip(phi, s_run)]
    rms = math.sqrt(sum(r * r for r in res) / len(res))
    closure = wrap(T[-1] - T[0] - (S[-1] - S[0]) / k_r, sym)
    backlash = wrap(T[-1] - (alpha + S[-1] / k_r), sym)
    if not (abs(closure) <= 10.0):
        kr = moves[-1]
        return {"ok": False, "reason": "r_not_turned",
                "detail": {"k": kr, "d": round(abs(dt[kr]), 1), "e": int(round(abs(wrap(ds[kr] / k_r, sym))))},
                "k_r": k_r, "angle_rms_deg": rms, "closure_deg": closure, "backlash_deg": backlash,
                "deltas_deg": dt}
    return {"ok": True, "reason": None, "detail": {}, "k_r": k_r, "angle_rms_deg": rms,
            "closure_deg": closure, "backlash_deg": backlash, "deltas_deg": dt}


# =======================================================================================
# Settling, records
# =======================================================================================

def settle(values, tol):
    """Whether repeated measurements of one feature agree: (mean, spread, ok). spread is the
    largest distance between any two (peak to peak), for scalars or for (u, v) points."""
    if len(values) == 0:
        return None, float("inf"), False
    V = np.asarray(values, dtype=np.float64)
    if V.ndim == 1:
        V = V[:, None]
    spread = float(np.sqrt(((V[:, None, :] - V[None, :, :]) ** 2).sum(axis=2)).max())
    mean = V.mean(axis=0)
    mean = float(mean[0]) if mean.size == 1 else mean
    return mean, spread, spread <= float(tol)


# settle_cause: tip results of one attempt whose circles differ in radius by more than this fraction of it
# (or in polarity) came from different candidates, not from one tip that moved. A DECISION; simulated tips
# of one scene varied by under 0.03 between frames at blur sigma up to 14 px, a tip against its bore by 0.7.
TIP_FLIP_DR = 0.1
# One thing seen steadily whose edge is sharp (narrower than max(TIP_SHARP_REL * r, TIP_SHARP_MIN_PX)) is not moved
# past the settle tolerance by sensor noise alone: a spread then is a movement. A DECISION; in the simulation
# (noise 2 DN, 3 frames, +-0.05 px of jitter, r 59 px) 0 of 40 triples at an edge 0.04 r wide and 0 of 40 at 0.11 r
# were unsettled with nothing moving, 12 of 40 at 0.18 r and 34 of 40 at 0.28 r.
TIP_SHARP_REL = 0.5 * TIP_SOFT_REL


def settle_cause(res):
    """Why tip results that should agree do not, from the results alone: None when they are not tip results
    (no u, v and r_px), else {"cause", "dr_rel", "soft_rel", "frames"}.
      candidate  the circles differ in radius by more than TIP_FLIP_DR, or in polarity, or one fit is not round:
                 the detector took different things for the tip in different frames. Nothing vibrates.
      soft_edge  one thing, steadily, but its edge is wider than detect_tip_why's `soft` bound: out of focus, so
                 sensor noise alone moves the centre by more than the settle tolerance. Whether anything ALSO
                 moves cannot be told on such an edge; focus first.
      moving     one thing, a sharp edge, and still a spread: the tip (or the camera) moved between the frames.
      undecided  one thing, an edge between the two (or none measurable): noise alone may account for it.
    soft_rel: the mean edge width over the mean radius. frames: u, v, r_px, edge_rms_px, polarity and edge_w_px
    of each result, in order."""
    if not res or any(not isinstance(r, dict) or "u" not in r or "v" not in r or "r_px" not in r for r in res):
        return None
    rs = [float(r["r_px"]) for r in res]
    rmean = sum(rs) / len(rs)
    d_r = (max(rs) - min(rs)) / rmean if rmean > 0 else float("inf")
    pols = {r.get("polarity") for r in res}
    not_round = any(float(r.get("edge_rms_px", 0.0)) > max(TIP_ROUND_FLOOR_PX, TIP_ROUND_REL * float(r["r_px"])) for r in res)
    widths = [float(r["edge_w_px"]) for r in res if r.get("edge_w_px") is not None]
    w = sum(widths) / len(widths) if widths else None
    if d_r > TIP_FLIP_DR or len(pols) > 1 or not_round:
        cause = "candidate"
    elif w is None:
        cause = "undecided"
    elif w >= max(TIP_SOFT_REL * rmean, TIP_SOFT_MIN_PX):
        cause = "soft_edge"
    elif w < max(TIP_SHARP_REL * rmean, TIP_SHARP_MIN_PX):
        cause = "moving"
    else:
        cause = "undecided"
    return {"cause": cause, "dr_rel": round(d_r, 3),
            "soft_rel": None if w is None or rmean <= 0 else round(w / rmean, 3),
            "frames": [{"u": round(float(r["u"]), 2), "v": round(float(r["v"]), 2), "r_px": round(float(r["r_px"]), 2),
                        "edge_rms_px": round(float(r.get("edge_rms_px", 0.0)), 3), "polarity": r.get("polarity"),
                        "edge_w_px": None if r.get("edge_w_px") is None else round(float(r["edge_w_px"]), 2)} for r in res]}


# =======================================================================================
# Focus: a detection-free score of how sharp the picture is, and the rule that scans a nozzle's Z with it
# =======================================================================================
#
# What it answers
#   1. focus_stats / focus_score: one number per frame, "how sharp is the picture", that needs NO tip
#      detection, no bottom map and no threshold - so it works exactly where detect_tip() does not (the tip is out
#      of focus, or a fixed ring or arc round it swallows the detector).
#   2. FocusScan: given those numbers at a series of Z depths, where to measure next, when to stop and where the
#      best depth is. A pure state machine: the caller moves Z and takes the frames. This module has no clock, no
#      I/O and no motion; it decides a number, and whoever sends it carries the residuals below.
#   3. focus_peak / focus_verify / focus_settle_tol: the peak estimate, the check after the return move, the
#      settle tolerance for the frames of one depth.
#
# Every figure below called "measured" was measured on SIMULATED through-focus series (a synthetic bottom-camera
# scene rendered for the study this code was ported from; the study's scripts are not part of this repository).
# Nothing here has been run on the machine, on a real camera or on a real nozzle. A constant called a DECISION
# is a decision, not a measurement.
#
# The score (a DECISION; the evidence is in docs/camera-integration.md, section "فوکوس خودکار نوک نازل")
#     D_l = 1/2 * ( mean (I(x+l, y) - I(x, y))^2  +  mean (I(x, y+l) - I(x, y))^2 )
#           over the common support x < w-4, y < h-4 of the ROI,
#     V   = (D_4 - D_1) / (2 * mean(I)^2)          ROI = the central 60 % of each side of the RAW Mono8 frame.
# D_l is a structure function; (D_4 - D_1) / 2 equals the autocovariance difference C_1 - C_4 (Vollath family,
# 0.09 % apart on simulated frames: boundary terms only). What follows from the form (each is also asserted by
# scripts/test_focus_metric.py, not just claimed):
#   * white noise cancels exactly in the mean: E[(n(x+l) - n(x))^2] = 2 sigma^2 for every l != 0, so D_4 - D_1
#     has no noise term in its mean. Hot and dead pixels cancel in the MEAN for the same reason, NOT in the
#     variance: measured (16 frames per cell, 40 hot and 20 dead pixels per 1.3 Mpx) at a ROI mean of 221 DN the sd
#     of V was 0.91 x that of the same frames without them; at 13 DN it was 2.8 x and the mean of V was 2.8 %
#     lower, so the cancellation in the mean is not exact there.
#   * a slowly varying shading or a constant cancels (differences); the fixed outer ring and the dust are
#     structure that does not change with Z and leave a floor of 0.08 .. 0.10 of the in-focus score (measured far
#     from focus, |z| = 2.5 mm, k >= 12 px/mm; 0.097 in the 60 % window), and the peak is biased by <= 0.05 mm
#     even when the ring is made 3 x stronger;
#   * dividing by mean^2 makes it invariant to gain and exposure (a blur does not change the mean) as long as
#     nothing CLIPS differently: with the owner-photo-like scene (bore at 250, a specular spot at 255) a uniform
#     +-10 % gain between frames still moved V by 1.4 % rms because the highlights clip at +10 %, against 0.08 %
#     for a scene with nothing near 255. NOT invariant to a black-level offset b (V scales as (m / (m + b))^2):
#     pin the exposure for a sweep rather than rely on this.
# Against sharpness() (central-difference gradient energy, the baseline), measured on the same simulated series:
# the baseline keeps 0.74 / 0.53 / 0.35 of its peak far from focus (full / 60 % / 40 % window) while this score
# keeps 0.098 / 0.097 / 0.097; under +-10 % gain between frames the baseline moved 7.9 % rms (photo-like scene)
# against 1.4 % / 0.08 % for this score; with the field clipped by +-10 % drift the baseline's peak was off by
# 0.19 .. 0.42 mm, this score's by 0.004 .. 0.015 mm.
#
# WARNING (the residuals that apply to ANY code that decides a Z depth; stated, not softened). FocusScan decides
# depths for a nozzle lift. The machine has: a single-channel hardware E-stop that needs a person (nothing stops
# the machine automatically except software that may itself have failed); no external device monitoring (EDM); no
# guard interlock; NO controller- or drive-enforced travel limit (a PS100 drive ships with its own limits disabled,
# PA20 = 1); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so every Z height here is
# a BELIEF, commanded and never measured; and the effect of 106r on a Z lift is unproven (no software stop is
# known to reach it). What this code does and does not do about that is in FocusScan's docstring.

FOCUS_LAG_A = 1               # DECISION. Lag pairs compared on simulated replicates (frame noise at the peak, as % of
FOCUS_LAG_B = 4               #   the in-focus score at 4 DN / far-field floor): (1,2) 0.42 / 0.084, (1,3) 0.22 / 0.093,
                              #   (1,4) 0.14 / 0.103, (2,4) 0.17 / 0.110. (1,2) also breaks unimodality (wrong-way steps
                              #   of up to 17 % of the peak in the full frame, 6.8 % in the 60 % window); (1,3) and (2,4)
                              #   are acceptable alternatives.
FOCUS_ROI_FRAC = 0.60         # DECISION: the central 60 % of each side (a fixed window; a per-frame blob is unstable)
FOCUS_SAT_LEVEL = 254         # a Mono8 pixel at or above this counts as clipped
FOCUS_SAT_MAX = 0.995         # DECISION: more of the ROI clipped than this leaves no contrast to measure (simulated:
                              #   98.5 % clipped still found the peak to 0.014 mm; 100 % failed 'flat' in 8 of 9 runs
                              #   and once returned a peak 0.025 mm off)
FOCUS_MEAN_MIN = 8.0          # DECISION: a ROI mean below this (DN) is no picture (dark, or the light is off)
FOCUS_SETTLE_REL = 0.03       # the existing sharpness settle floor (camera_service.SHARP_SETTLE_REL): the frames of
                              #   one depth agree when (max - min) / mean of their scores is at most this, or more
                              #   where the noise says so (focus_settle_tol)
FOCUS_MEAN_DRIFT_MAX = 0.15   # DECISION: the TREND of the ROI mean over the depths of one scan - the change of the straight
                              #   line fitted through the per-depth means, first depth to last, as a fraction of their
                              #   average (focus_mean_drift) - may be at most this (focus_exposure_unstable). The study
                              #   simulated +-10 % drift between frames and the peak moved 0.004 .. 0.015 mm; nothing
                              #   larger was simulated, and how much a real nozzle's reflection of the ring lamp changes
                              #   the mean between depths, or how the camera's exposure behaves, is unknown. A scan
                              #   refused for this fails SAFE (the nozzle goes back to the depth the operator set).
                              #   It is a trend, not the max - min of the means: that range counts frame-to-frame
                              #   brightness jitter (mains flicker, an LED's PWM beating against the exposure) as drift,
                              #   and refused scans whose peak was right (scripts/test_focus_metric.py t14, measured).
FOCUS_MEAN_JITTER_MAX = 0.50  # DECISION: what is left of the means after the trend is taken out - the range of the residuals
                              #   from the fitted line, as a fraction of the average (focus_mean_jitter) - may be at most
                              #   this. V divides by the mean squared, so a brightness that jumps from depth to depth
                              #   does not move the score much (t14 measures it), but a light that unstable is not a
                              #   light the score can be read under, and the limit is looser than the trend's on purpose.
                              #   Nothing larger than the t14 sweep was simulated; the real lamp's flicker is unknown.

# var(V) = (NOISE_CA * x^2 * V + NOISE_CB * x^4) / n_px,  x = sigma_n / mean. FITTED on simulated replicates of one
# scene (24 frames x 4 depths x 3 noise levels) and checked on three held-out scenes (16 frames each): predicted /
# measured sd = 0.73 .. 1.65 (the sd of an sd from 16 frames is itself +-18 %). The real camera's noise is not
# white and not Gaussian: treat it as a prior.
FOCUS_NOISE_CA = 1.2
FOCUS_NOISE_CB = 0.9
FOCUS_SIG_N_MIN = 0.29        # 8-bit quantisation sd, 1/sqrt(12) DN: no noise estimate below it is believable


class FocusParams(object):
    """Tunable constants of the scan. All are DECISIONS; the ranges they were tried over are in
    docs/camera-integration.md.

    step         mm between depths (the existing vision_session.AXES_SWEEP_STEP_MM)
    frames       fresh frames per depth; the score of a depth is their MEDIAN
    fall_rel     a depth "fell" when its score is below (1 - fall_rel) x the best so far
    n_fall       consecutive fallen depths that end the scan (the peak is "passed")
    noise_k      a fall must also exceed noise_k x the frame noise (sigma of V)
    flat_k       the sweep is "flat" when max - min < flat_k x the largest sigma of V
    prom_rel     the peak must exceed the first (far) depth by this factor ...
    prom_k       ... and by this many sigma
    verify_rel   after the return move, the score must be >= (1 - verify_rel) x the best sample
    settle_rel   the existing sharpness settle floor (peak-to-peak / mean of the frames of one depth)
    settle_k     settle tolerance floor in sigma of V: tol = max(settle_rel, settle_k x rel. noise)
    """
    _DEFAULTS = dict(step=0.25, frames=3, fall_rel=0.10, n_fall=2, noise_k=4.0, flat_k=10.0,
                     prom_rel=1.15, prom_k=8.0, verify_rel=0.10, settle_rel=FOCUS_SETTLE_REL, settle_k=5.0)

    def __init__(self, **kw):
        for k, v in self._DEFAULTS.items():
            setattr(self, k, v)
        for k, v in kw.items():
            if k not in self._DEFAULTS:
                raise TypeError("unknown FocusParams field %r" % k)
            setattr(self, k, v)
        if not (self.step > 0 and self.frames >= 1 and self.n_fall >= 1 and 0 < self.fall_rel < 1):
            raise ValueError("bad FocusParams")

    def with_(self, **kw):
        d = dict((k, getattr(self, k)) for k in self._DEFAULTS)
        d.update(kw)
        return FocusParams(**d)


def focus_roi(shape, frac=FOCUS_ROI_FRAC):
    """(x0, y0, x1, y1) of the central window, `frac` of each side (the rounding the study used; for a 1280 x 1024
    frame it is (256, 204, 1024, 819))."""
    h, w = int(shape[0]), int(shape[1])
    if not (0.05 < frac <= 1.0):
        raise ValueError("frac")
    cx, cy = (w - 1) / 2.0, (h - 1) / 2.0
    hw, hh = frac * w / 2.0, frac * h / 2.0
    x0, x1 = max(0, int(round(cx - hw))), min(w, int(round(cx + hw)))
    y0, y1 = max(0, int(round(cy - hh))), min(h, int(round(cy + hh)))
    return (x0, y0, x1, y1)


def _focus_sqdiff(r, lag, span):
    """D_lag of a float32 2-D array on the common support (see the comment above)."""
    h, w = r.shape
    dx = r[:, lag:w - span + lag] - r[:, :w - span]
    dy = r[lag:h - span + lag, :] - r[:h - span, :]
    return 0.5 * (float(np.mean(dx * dx, dtype=np.float64)) + float(np.mean(dy * dy, dtype=np.float64)))


def _focus_noise_sigma(r, sat_level):
    """White-noise sigma of a float32 ROI and the number of pixels it rests on: Immerkaer's 3x3 mask,
    median-absolute-deviation (robust to edges), on every second pixel, over the 3x3 neighbourhoods that contain no
    clipped pixel (a clipped pixel carries neither noise nor information; counting them would report 0 noise for a
    mostly white picture). Includes the 8-bit quantisation (~0.29 DN).
    When fewer than 2000 usable neighbourhoods remain (a picture that is almost all clipped) the MAD is not worth
    computing: returns (FOCUS_SIG_N_MIN, number of unclipped pixels) - a clipped pixel is deterministic, so the
    quantisation floor on the few pixels that are free is the honest figure. That branch is an extrapolation of the
    noise model; the simulated series it was exercised on (98 % clipped) had no noise in the clipped part by
    construction."""
    t = (r[:-2, :-2] + r[:-2, 2:] + r[2:, :-2] + r[2:, 2:]
         - 2.0 * (r[:-2, 1:-1] + r[1:-1, :-2] + r[1:-1, 2:] + r[2:, 1:-1]) + 4.0 * r[1:-1, 1:-1])
    c = r >= sat_level
    cc = (c[:-2, :-2] | c[:-2, 1:-1] | c[:-2, 2:] | c[1:-1, :-2] | c[1:-1, 1:-1] | c[1:-1, 2:]
          | c[2:, :-2] | c[2:, 1:-1] | c[2:, 2:])
    t = t[::2, ::2]
    ok = ~cc[::2, ::2]
    n_ok = int(np.count_nonzero(ok))
    if n_ok < 2000:
        return (FOCUS_SIG_N_MIN, max(1, int(np.count_nonzero(~c))))
    t = t[ok]
    med = float(np.median(t))
    mad = float(np.median(np.abs(t - med)))
    return (1.4826 * mad / 6.0, 4 * n_ok)


def focus_stats(img, roi=None, lag_a=None, lag_b=None, sat_level=FOCUS_SAT_LEVEL):
    """Everything the decisions need from ONE frame (a 2-D Mono8 array; a colour frame must be reduced to its luma
    plane first). Returns a dict:
        v        the score V (nan when the picture is unusable)
        mean     ROI mean (DN)         sat      fraction of ROI pixels >= sat_level
        sig_n    white-noise sigma (DN)         n_px    pixels the noise estimate rests on (ROI pixels not next to
                                                        a clipped one)
        sigma_v  predicted sd of V from frame to frame (absolute, V units; see FOCUS_NOISE_CA)
        roi      the window used
    Cost on a rendered 1280 x 1024 frame: 7.5 ms (numpy 2.5.3), one core, in the study's sandbox."""
    a = np.asarray(img)
    if a.ndim != 2:
        raise ValueError("focus_stats wants a 2-D (Mono8) frame, got shape %r" % (a.shape,))
    la = FOCUS_LAG_A if lag_a is None else int(lag_a)
    lb = FOCUS_LAG_B if lag_b is None else int(lag_b)
    if not (0 < la < lb):
        raise ValueError("lags")
    if roi is None:
        roi = focus_roi(a.shape)
    x0, y0, x1, y1 = roi
    r = np.ascontiguousarray(a[y0:y1, x0:x1], dtype=np.float32)
    h, w = r.shape
    if h <= 2 * lb + 4 or w <= 2 * lb + 4:
        raise ValueError("ROI too small for lag %d" % lb)
    m = float(np.mean(r, dtype=np.float64))
    out = {"v": float("nan"), "mean": m, "sat": float(np.mean(r >= sat_level)), "sig_n": float("nan"),
           "n_px": int(h * w), "sigma_v": float("nan"), "roi": tuple(roi)}
    if not (m >= FOCUS_MEAN_MIN and math.isfinite(m)):
        return out
    v = (_focus_sqdiff(r, lb, lb) - _focus_sqdiff(r, la, lb)) / (2.0 * m * m)
    out["v"] = v
    sig, n_eff = _focus_noise_sigma(r, sat_level)
    if n_eff > 0:
        out["sig_n"], out["n_px"] = sig, n_eff
        out["sigma_v"] = focus_noise_abs(max(v, 0.0), m, max(sig, FOCUS_SIG_N_MIN), n_eff)
    return out


def focus_score(img, roi=None):
    """V of one frame (nan when unusable)."""
    return focus_stats(img, roi)["v"]


def focus_noise_abs(v, mean, sig_n, n_px):
    """Predicted frame-to-frame sd of V (absolute): sqrt((CA x^2 V + CB x^4) / n), x = sig_n / mean."""
    x = sig_n / mean
    return math.sqrt((FOCUS_NOISE_CA * x * x * max(v, 0.0) + FOCUS_NOISE_CB * x ** 4) / float(n_px))


def frame_problem(st):
    """None when the frame may be used, else 'dark' | 'no_signal'.
    Clipping is NOT judged per frame. A far-from-focus frame of a clipped scene is legitimately 100 % clipped (the
    tip's blur has vanished into the white field); what must not be clipped away is the contrast at the BEST depth,
    and FocusScan checks exactly that with the `sat` it is fed (FOCUS_SAT_MAX). Measured on the simulated series
    (gate disabled on purpose): 98 % of the ROI at 255 at the best depth still found the peak to 0.007 .. 0.014 mm;
    at 100 % the sweep failed 'flat' in 8 of 9 runs and once returned a peak 0.025 mm off. The FOCUS_SAT_MAX gate
    is therefore a conservative DECISION (it refuses a result of unknown quality), not a protection against a
    measured large error.
    'dark': below FOCUS_MEAN_MIN. At ROI means of 11 .. 44 DN (gain 0.05 .. 0.20 of the study scene, 6 seeds each)
    the scan found the peak on 36 of 36 simulated sweeps without hot pixels (worst error 0.007 mm) and on 35 of 36
    with 60 hot/dead pixels per 1.3 Mpx (the one miss failed safe, 'low_prominence', at 15.5 DN; worst error 0.037
    mm at 11 DN). A separate single-seed exposure sweep failed safe ('flat') at 13.3 DN, so below ~20 DN a scan may
    fail; it was never wrong.
    'no_signal': the score or its predicted noise is not a finite number (a degenerate picture)."""
    if not (math.isfinite(st["mean"]) and st["mean"] >= FOCUS_MEAN_MIN):
        return "dark"
    if not math.isfinite(st["v"]) or not math.isfinite(st["sigma_v"]):
        return "no_signal"
    return None


def focus_spread(values):
    """(max - min) / mean of the frames' scores; inf for a mean that is not positive (the same shape as
    camera_service._sharp_spread)."""
    vals = [float(v) for v in values]
    if not vals or not all(math.isfinite(v) for v in vals):
        return float("inf")
    m = sum(vals) / len(vals)
    if not m > 0.0:
        return float("inf")
    return (max(vals) - min(vals)) / m


def focus_settle_tol(sigma_v, v, p=None):
    """Tolerance of focus_spread: max(settle_rel, settle_k x sigma_v / v). With a tip in focus the relative noise
    is 0.03 .. 0.5 % and the 3 % floor governs; far from focus (V ~ 10 % of the peak) the relative noise is 0.2 ..
    2.2 % at 1 .. 4 DN of noise and the second term governs, so a still nozzle in a blurred picture is not reported
    as 'not settled'."""
    p = p or FocusParams()
    rel = sigma_v / v if v > 0 else float("inf")
    return max(p.settle_rel, p.settle_k * rel)


def focus_peak(zs, ss):
    """Sub-step peak of a sampled score: a parabola through 1/S^2 at the three samples around the largest. Why
    1/S^2: the gradient energy of a blurred edge goes as 1/sigma and sigma(z)^2 is a parabola in z, so 1/S^2 IS a
    parabola in z for the tip's contribution. Measured (simulated): peak error 0.001 .. 0.005 mm mean (k 3 .. 25
    px/mm; max 0.015) against 0.005 .. 0.036 mm for a parabola on S (max 0.053); 0.014 / 0.023 mm at k = 50 / 80
    (the peak is then narrower than the 0.25 mm step) against 0.040 / 0.042.
    Returns (z_hat, method). The offset is clamped to +-half a step. Needs an interior maximum: (nan, 'edge')
    otherwise."""
    zs = [float(z) for z in zs]
    ss = [float(s) for s in ss]
    n = len(ss)
    if n < 3 or len(zs) != n:
        return (float("nan"), "edge")
    b = max(range(n), key=lambda i: ss[i])
    if b == 0 or b == n - 1:
        return (float("nan"), "edge")
    h0, h1 = zs[b] - zs[b - 1], zs[b + 1] - zs[b]
    if not (h0 > 0 and h1 > 0 and abs(h0 - h1) <= 1e-6 * max(h0, h1) + 1e-9):
        return (zs[b], "argmax")          # unequal spacing: no vertex formula claimed
    y0, y1, y2 = ss[b - 1], ss[b], ss[b + 1]
    if min(y0, y1, y2) > 0.0:
        method = "inv2"
        y0, y1, y2 = 1.0 / (y0 * y0), 1.0 / (y1 * y1), 1.0 / (y2 * y2)     # a parabola with a MINIMUM
    else:
        method = "par"                                                      # not positive: parabola on S
    den = y0 - 2.0 * y1 + y2
    x = 0.0 if den == 0.0 else 0.5 * (y0 - y2) / den                        # vertex, same formula for max or min
    if not math.isfinite(x):
        return (zs[b], "argmax")
    x = max(-0.5, min(0.5, x))
    return (zs[b] + x * h0, method)


def focus_verify(result, s_v, sigma_v, p=None):
    """After the return move to result['z']: is the score there not worse than the best SAMPLE of the scan? s_v is
    the median of the frames at the return depth. A sample was seen at the best depth, so the vertex must score at
    least about that; a lower score means the belief about Z is wrong (the lift does not acknowledge a move) or a
    transient made the scan's peak (a dip taken for a fall)."""
    return bool(s_v >= focus_verify_need(result, sigma_v, p))


def focus_verify_need(result, sigma_v, p=None):
    """The lowest score focus_verify accepts at the return depth: s_peak less the larger of verify_rel x s_peak and
    noise_k x the larger of the two noises. The report states it next to the score that was read."""
    p = p or FocusParams()
    sp = result["s_peak"]
    return sp - max(p.verify_rel * sp, p.noise_k * max(sigma_v, result["sigma_peak"]))


def _mean_fit(means):
    """(trend, jitter) of the ROI means of the depths of one scan, or None when there are fewer than two means or one
    is not a positive finite number. Least-squares line through (depth index, mean): trend = |slope| x (n - 1) /
    average (the fitted change from the first depth to the last, as a fraction of the average); jitter = (largest -
    smallest residual from that line) / average. Two means fit exactly, so their jitter is 0 and their trend is
    |difference| / average."""
    vals = [float(m) for m in means] if means is not None else []
    if len(vals) < 2 or not all(math.isfinite(m) and m > 0.0 for m in vals):
        return None
    n = len(vals)
    avg = sum(vals) / n
    xs = [i - (n - 1) / 2.0 for i in range(n)]
    sxx = sum(x * x for x in xs)
    slope = sum(x * (m - avg) for x, m in zip(xs, vals)) / sxx
    res = [m - (avg + slope * x) for x, m in zip(xs, vals)]
    return abs(slope) * (n - 1) / avg, (max(res) - min(res)) / avg


def focus_mean_drift(means):
    """The TREND of the ROI means of the depths of one scan (see _mean_fit): the fitted change from the first depth to the
    last as a fraction of the average, or None when there are fewer than two means or one is not a positive finite
    number. The score divides by mean^2, so a drift of the mean moves it; FOCUS_MEAN_DRIFT_MAX is the limit. A brightness
    that merely jitters from depth to depth has a trend near 0 (focus_mean_jitter judges that, with a looser limit)."""
    fit = _mean_fit(means)
    return None if fit is None else fit[0]


def focus_mean_jitter(means):
    """What the trend does not explain: the range of the means' residuals from the fitted line as a fraction of the
    average (see _mean_fit), or None under the same conditions as focus_mean_drift. FOCUS_MEAN_JITTER_MAX is the limit."""
    fit = _mean_fit(means)
    return None if fit is None else fit[1]


def _median(vals):
    s = sorted(vals)
    n = len(s)
    return s[n // 2] if n % 2 else 0.5 * (s[n // 2 - 1] + s[n // 2])


def focus_depth(results, p=None):
    """One depth from the focus_stats() dicts of its frames (each with v, sigma_v, sat and mean): the numbers the scan
    and the live route act on, in one place so that the session and the service cannot disagree about them.
        score    the MEDIAN of the frames' V          sigma   the largest sigma_v of them (the pessimistic frame)
        sat      the largest clipped fraction         mean    the average ROI mean
        spread   focus_spread(the frames' V)          tol     focus_settle_tol(sigma, score)   n   frames used
        settled  spread <= tol (a spread that is not a number is never settled)
        resolved score > 0 and score >= noise_k x sigma: the score stands clear of its own noise. A score that does not (a textureless
                 field, a tip out of view, V <= 0) is a number that means nothing, and `settled` of it means nothing
                 either: tol is infinite there on purpose (the session must not call a still nozzle in a very blurred
                 picture 'not settled'), so spread <= tol is true. The live route reports settled only where resolved.
    A frame whose V or sigma_v is not a finite number makes score or sigma nan; the caller judges that with
    frame_problem() on each frame BEFORE asking for a depth."""
    if not results:
        raise ValueError("focus_depth needs at least one frame")
    v = [float(r["v"]) for r in results]
    sg = [float(r["sigma_v"]) for r in results]
    score = _median(v) if all(math.isfinite(x) for x in v) else float("nan")
    sigma = max(sg) if all(math.isfinite(x) for x in sg) else float("nan")
    spread = focus_spread(v)
    tol = focus_settle_tol(sigma, score, p) if math.isfinite(score) and math.isfinite(sigma) else float("nan")
    p = p or FocusParams()
    resolved = bool(math.isfinite(score) and math.isfinite(sigma) and score > 0.0 and score >= p.noise_k * sigma)
    return {"score": score, "sigma": sigma, "sat": max(float(r["sat"]) for r in results),
            "mean": sum(float(r["mean"]) for r in results) / len(results), "spread": spread, "tol": tol,
            "settled": bool(spread <= tol), "resolved": resolved, "n": len(results)}


class FocusScan(object):
    """Top-down search for the peak of the score, as a pure state machine.

    Coordinates: mm relative to the operator's hand-set depth, + is deeper (as vision_session's AXES windows). The
    caller passes z_top (<= 0, the highest depth, e.g. -AXES_WINDOW_UP_MAX_MM) and z_bottom (>= 0, the deepest, e.g.
    +AXES_WINDOW_DOWN_MAX_MM); this class never asks for a depth outside [z_top, z_bottom] and never asks for one
    deeper than z_bottom (asserted by scripts/test_focus_metric.py on random curves).

    Protocol:   scan = FocusScan(z_top, z_bottom)
                z = scan.first_z()                       # ONE move up (the direction with room)
                loop: move to z, take frames, s = median score, sigma = max sigma_v of the frames
                      r = scan.feed(z, s, sigma, sat, mean)
                      r[0] == 'move' -> z = r[1]  (always exactly one step deeper than the last)
                      r[0] == 'done' -> r[1] is the result dict; move to r[1]['z'] (up or level),
                                        take frames, then focus_verify()
                      r[0] == 'fail' -> r[1] is the reason, r[2] the (partial) result dict
    Reasons: 'flat' (no variation beyond noise: Z not moving, no tip, or the window is all far field),
    'peak_above_window' (the score falls from the first depth: the peak is above z_top), 'peak_below_window' (rises
    to the last depth, or never fell by fall_rel before z_bottom: the peak is at or below z_bottom),
    'low_prominence' (varies but has no peak standing clear of the far field), 'saturated' (more than
    FOCUS_SAT_MAX of the ROI is clipped at the best depth: no contrast left to trust), 'exposure_unstable' (the ROI
    mean TRENDS over the depths by more than FOCUS_MEAN_DRIFT_MAX of its average, or jitters round its trend by
    more than FOCUS_MEAN_JITTER_MAX: the scores are not comparable; judged only when the caller feeds the mean) and 'no_signal' (the caller fed a non-finite score).

    The path is: one move up to z_top, then monotone down in steps, stopping after `n_fall` consecutive depths that
    fell, then (the caller) one move back up to the estimate. Deepest point reached = the n_fall-th fallen depth.
    Measured on simulated series (n_fall = 2, step 0.25, window -2.0 .. +1.0, 51 alignments x 5 scenes per k), mean
    / max mm past the true peak: 0.49 / 0.60 for k >= 12 px/mm, 0.53 / 0.65 at k = 6, 0.60 / 0.75 at k = 3, 0.82 /
    1.0 at k = 1.6, 1.25 / 1.45 at k = 0.8 (a broad peak falls late); never past z_bottom. Moves, return included:
    9.9 on average, 14 at most (window -2.0 .. +1.0); 6.9 / 8 for the narrower -1.0 .. +0.5. It goes UP whenever it
    has a choice (the first move) and stops descending as soon as n_fall depths in a row have fallen.

    WARNING This is a decision rule, not a protection. The E-stop is single-channel and needs a person; there is no
    external device monitoring (EDM) and no guard interlock (there is no EDM and no guard interlock); Y1/Y2 racking is
    undetected; no controller or drive enforces a travel limit; the boards acknowledge nothing, so every z here is a
    belief, commanded and never measured; no software stop is proven to reach the head board's Z lifts; the effect of
    106r on a Z lift is unproven. The only bound on depth is the z_bottom the CALLER passes, and it holds only if the
    caller enforces it on every move it sends. How far below the focus depth the tip meets the camera's window has
    never been measured.
    """

    def __init__(self, z_top, z_bottom, params=None):
        self.p = params or FocusParams()
        z_top, z_bottom = float(z_top), float(z_bottom)
        if not (z_top <= 0.0 <= z_bottom) or z_bottom - z_top < 2.0 * self.p.step - 1e-9:
            raise ValueError("window must contain the hand-set depth and span at least two steps")
        self.z_top, self.z_bottom = z_top, z_bottom
        self.zs, self.ss, self.sg, self.st, self.mn = [], [], [], [], []
        self._expect = z_top
        self._best = -1
        self._falls = 0
        self.finished = False

    def first_z(self):
        """The first depth to be sent: the TOP of the window (one move up, the direction with room). WARNING this
        decides a Z move under the standing residuals: the E-stop is single-channel and needs a person; there is no
        EDM and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit; the
        boards acknowledge nothing, so this depth is a belief, what was sent and never what was reached; no software
        stop is proven to reach the head board's Z lifts; the effect of 106r on a Z lift is unproven."""
        return self.z_top

    @property
    def falls(self):
        """Consecutive fallen depths so far (what ends the scan at n_fall)."""
        return self._falls

    @property
    def best_index(self):
        """Index of the depth with the largest score so far (-1 before the first)."""
        return self._best

    # -- one depth in
    def feed(self, z, s, sigma, sat=0.0, mean=None):
        """One depth: s = median score of its frames, sigma = the largest focus_stats()['sigma_v'] of them, sat = the
        largest clipped fraction of them, mean = the average ROI mean of them (None: the exposure is not judged).
        Returns ('move', z) - exactly one step deeper, never past z_bottom -, ('done', result) or ('fail', reason,
        partial result). WARNING this decides the next Z move under the standing residuals: the E-stop is
        single-channel and needs a person; there is no EDM and no guard interlock; Y1/Y2 racking is undetected; no
        controller or drive enforces a travel limit; the boards acknowledge nothing, so the z fed in is a belief,
        what was sent and never what was reached; no software stop is proven to reach the head board's Z lifts; the
        effect of 106r on a Z lift is unproven."""
        if self.finished:
            raise RuntimeError("scan already finished")
        if abs(float(z) - self._expect) > 1e-6:
            raise ValueError("fed z=%r but the scan asked for %r" % (z, self._expect))
        if not (math.isfinite(s) and math.isfinite(sigma)):
            return self._fail("no_signal")
        self.zs.append(float(z))
        self.ss.append(float(s))
        self.sg.append(float(max(sigma, 0.0)))
        self.st.append(float(sat))
        self.mn.append(None if mean is None else float(mean))
        i = len(self.ss) - 1
        p = self.p
        if self._best < 0 or s > self.ss[self._best]:
            self._best, self._falls = i, 0
        elif self._fell(i):
            self._falls += 1
        else:
            self._falls = 0
        if self._falls >= p.n_fall:
            return self._judge("fell")
        z_next = self.zs[-1] + p.step
        if z_next > self.z_bottom + 1e-9:
            return self._judge("window_end")
        self._expect = z_next
        return ("move", z_next)

    # -- verdict
    def _judge(self, stopped):
        p, zs, ss, sg = self.p, self.zs, self.ss, self.sg
        n, b = len(ss), self._best
        sig = max(sg) if sg else 0.0
        fed = all(m is not None for m in self.mn)
        drift = focus_mean_drift(self.mn) if fed else None
        jitter = focus_mean_jitter(self.mn) if fed else None
        res = {"zs": list(zs), "ss": list(ss), "sg": list(sg), "best_i": b, "z": float("nan"),
               "method": None, "s_peak": ss[b], "sigma_peak": sg[b], "sat_peak": self.st[b], "stopped": stopped,
               "moves": n + 1, "deepest": max(zs), "sats": list(self.st), "means": list(self.mn), "mean_drift_rel": drift,
               "mean_jitter_rel": jitter}
        if self.st[b] > FOCUS_SAT_MAX:
            return self._fail("saturated", res)
        if (drift is not None and drift > FOCUS_MEAN_DRIFT_MAX) or (jitter is not None and jitter > FOCUS_MEAN_JITTER_MAX):
            return self._fail("exposure_unstable", res)
        if max(ss) - min(ss) < p.flat_k * sig:
            return self._fail("flat", res)
        if b == 0:
            return self._fail("peak_above_window", res)
        if b == n - 1:
            return self._fail("peak_below_window", res)
        # the peak must stand clear of the far (first) depth, in ratio and in noise units
        if not (ss[b] >= p.prom_rel * ss[0] and ss[b] - ss[0] >= p.prom_k * max(sg[0], sg[b])):
            return self._fail("low_prominence", res)
        # ... and the score must have come down after it by more than the fall guard; a plateau that never
        # fell is not a passed peak (it may be a broad one, or a deeper one: the window ends before we know)
        if not any(self._fell_from(b, j) for j in range(b + 1, n)):
            return self._fail("peak_below_window", res)
        z_hat, method = focus_peak(zs[b - 1:b + 2], ss[b - 1:b + 2])
        if not math.isfinite(z_hat):
            return self._fail("low_prominence", res)
        res["z"], res["method"] = z_hat, method
        self.finished = True
        return ("done", res)

    def _fell(self, i):
        return self._fell_from(self._best, i)

    def _fell_from(self, b, j):
        sb = self.ss[b]
        drop = max(self.p.fall_rel * sb, self.p.noise_k * max(self.sg[j], self.sg[b]))
        return self.ss[j] < sb - drop

    def _fail(self, reason, res=None):
        self.finished = True
        if res is None:
            res = {"zs": list(self.zs), "ss": list(self.ss), "sg": list(self.sg), "sats": list(self.st),
                   "means": list(self.mn)}
        return ("fail", reason, res)


def _plain(o):
    """numpy-free, JSON-safe copy. JSON has no NaN or infinity: a non-finite number becomes null,
    so a reader sees 'no value' rather than a file it cannot parse."""
    if isinstance(o, dict):
        return {str(k): _plain(v) for k, v in o.items()}
    if isinstance(o, (list, tuple)):
        return [_plain(v) for v in o]
    if hasattr(o, "tolist") and not isinstance(o, (str, bytes)):
        return _plain(o.tolist())
    if isinstance(o, bool) or o is None or isinstance(o, str):
        return o
    if isinstance(o, int):
        return int(o)
    if isinstance(o, float):
        return o if math.isfinite(o) else None
    if hasattr(o, "item"):
        return _plain(o.item())
    return o


def canonical_json(obj):
    """One byte string per value: sorted keys, no whitespace, UTF-8, numpy types plain."""
    return json.dumps(_plain(obj), sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                      allow_nan=False).encode("utf-8")


def record_id(kind, body):
    """Content address of a record: kind + "-" + the first 16 hex of sha256(canonical body)."""
    return "%s-%s" % (kind, hashlib.sha256(canonical_json(body)).hexdigest()[:16])
