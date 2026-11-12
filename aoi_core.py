"""
Automatic optical inspection (AOI) of placed chips, by the top camera, after the board is finished.

Nothing in this module touches a camera, a socket, a file or the machine. Every function takes
numbers or images and returns numbers, so every one of them can be - and is - tested on synthetic
boards (scripts/test_aoi.py). numpy only: no cv2 anywhere (the camera service decodes and encodes
the JPEGs). There is no RNG: the same two images give the same answer, every time.

What it answers, per part
-------------------------
Given the SAME site photographed twice - once before the part was placed (the reference) and once
after - is there a part now, where is it, and how is it turned? The question is asked of the
DIFFERENCE of the two images, never of the finished board alone: a bare pad pair looks like a chip's
terminals, and an inspection that cannot tell them apart passes an empty site. There is no
single-image mode on purpose.

  1. register   the reference is slid (translation) and re-scaled (gain, offset) onto the new image
                outside the part's zone - phase correlation, then robust Gauss-Newton - so a board
                that moved a fraction of a pixel, or a lamp that is 6 % brighter, leaves no ghost
                of the whole board in the difference.
  2. difference D = after - (gain . shifted reference + offset). Other parts' footprints (the
                caller lists them: their programmed places) are given no weight, so a neighbour
                placed 0.15 mm away does not leak into this part's fit.
  3. fit        a two-terminal chip is three slabs along its long axis (terminal, body, terminal),
                each with its OWN signed amplitude: a tinned terminal on a tinned pad barely
                changes the picture while the dark body does, and the fit must not need both.
                The centre (x, y) and the angle are found by Levenberg-Marquardt with the
                amplitudes solved exactly inside every step (variable projection).
  4. decoys     the identical fit is run on the same difference image at eight empty places round
                the site. A part is "there" only when the site's explained variance stands well
                above the best any empty place reaches: texture, JPEG blocks and a registration
                that is a little off all show up in the decoys too.
  5. judge      a measurement is compared with a tolerance with a guard band of two sigma: a part
                is passed only when its error PLUS two sigma is inside, failed only when its error
                MINUS two sigma is outside, and otherwise it is "unknown" - for a person to look at.

The verdict of a part is pass, fail or unknown. A board is accepted only when every expected part
passed; one failed part rejects it; anything else (an unknown, a part not inspected, a package this
module has no geometry for) is "review". Weak evidence is never a pass.

Conventions (the same as vision_core.py, stated again because the sign decides everything)
-----------------------------------------------------------------------------------------
Pixels   (u, v) = (column, row) of the crop; the crop's centre c = ((w-1)/2, (h-1)/2) is the point the
         camera was sent to - the part's PROGRAMMED place, fiducial correction included.
Machine  mm, X+ is the operator's right, Y+ is the front. A machine angle is atan2(y, x), which seen
         from above is CLOCKWISE. An object that stands q mm from the camera's axis appears at
         c + J.q, J = "px per machine mm" (2x2, mirror and rotation inside it). From the page's
         cam_* (preview px per +1 mm of gantry for a FIXED mark) J = -M_full: the mark moves the
         opposite way to the gantry.
Part     long axis at machine angle phi; s runs along it, t across. Terminal A is at s < 0.

WARNING What is NOT claimed here:
  * Synthetic boards prove the arithmetic and the logic, not the optics. A real board has solder
    paste, glare, shadows and a lamp that moves between the two shots; every threshold here
    (Z_PRESENT, RATIO_PRESENT, C_PRESENT_DN, K_GUARD, the tolerance defaults) is a decision made on
    synthetic scenes and is shown in the answer so it can be tuned on the first real board.
  * The position error is the part's place relative to the PROGRAMMED place. That place is the
    camera's own commanded pose, so the gantry's absolute accuracy at the moment of the photograph
    is in the error and not separated from it. The report carries the camera's commanded-minus-
    target residual when the page supplies it (cam_offset_mm), and nothing more.
  * Polarity, value (103 or 104), solder, bridges, lifted ends and bottom-side parts are NOT
    checked. A tombstone is caught only through the footprint (size_mismatch) and a part that is
    the right shape but the wrong chip is not caught at all. Two-terminal chips are 180-degree
    symmetric, so a chip turned 180 degrees is not an error here.
  * Nothing here is a safety function and nothing in it moves the machine. The standing residuals
    are unchanged: a single-channel E-stop that needs a person; no external device monitoring
    (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
    Y2) undetected; the vendor boards acknowledge nothing.
"""

import math

import numpy as np

SCHEMA = "smt-aoi/1"

# Nominal chip bodies, mm (EIA): L along the long axis, W across, term = a terminal's length along L.
# 0201 / 0402 / 0603 are vision_core.PACKAGES' figures (the test pins that); 0805 / 1206 are the EIA sizes.
CHIPS = {
    "0201": {"L": 0.60, "W": 0.30, "term": 0.15},
    "0402": {"L": 1.00, "W": 0.50, "term": 0.25},
    "0603": {"L": 1.60, "W": 0.80, "term": 0.30},
    "0805": {"L": 2.00, "W": 1.25, "term": 0.40},
    "1206": {"L": 3.20, "W": 1.60, "term": 0.50},
}
SYM_DEG = 180.0                  # a two-terminal chip looks the same turned 180 degrees

# --- what is looked for, and how far ---------------------------------------------------------------
SEARCH_MIN_MM = 0.6              # a part is looked for this far from its programmed place (more for a long one)
SEARCH_REL_L = 0.5               # ... or this fraction of its length, whichever is larger
DECOY_SEARCH_MM = 0.35           # the empty places are fitted with the same freedom, but smaller
DECOY_GAP_MM = 0.2               # clear space between the site's window and a decoy's
DECOY_ANGLES_DEG = (0, 45, 90, 135, 180, 225, 270, 315)
CROP_MIN_HALF_MM = 3.0           # the crop never gets smaller than this: the registration needs board round the part
REG_ZONE_GROW_MM = 0.4           # the part's window plus this is left out of the registration
NEIGHBOUR_GROW_MM = 0.15         # a neighbour's mask is its footprint plus this plus the tolerance
EDGE_SIGMA_PX = 1.0              # the optics' blur as a Gaussian's sigma, in pixels: what the presence fits assume (the refinement fits it)
EDGE_SIGMA_MIN_PX = 0.45         # ... and what the refinement may find
EDGE_SIGMA_MAX_PX = 2.6
GRID_PX = 2.6                    # the coarse grid that finds the difference's peak, in pixels
BIN_TARGET_MM = 0.03             # finer pictures than this are averaged down by a whole factor first (4x fewer pixels per
                                 # halving of the pixel, and the noise falls with them); sub-pixel positions do not need the pixels

# --- decisions (synthetic scenes; to be tuned on the first real board) -----------------------------------
Z_PRESENT = 100.0                # explained variance of the site, in noise sigmas squared, at least
RATIO_PRESENT = 2.0              # the site must explain this many times the best decoy
RATIO_ABSENT = 1.25              # ... and is "nothing there" when it explains less than this many times
C_PRESENT_DN = 6.0               # mean |amplitude| over the footprint (grey levels), at least ...
C_PRESENT_SIGMA = 3.0            # ... and this many noise sigmas
DECOYS_MIN = 4                   # fewer usable empty places than this and the evidence is weak
Z_DECOY_FLOOR = 25.0             # a decoy that explains less than this counts as this much
VALID_FRAC_MIN = 0.6             # a window with fewer valid pixels than this is not fitted
K_GUARD = 2.0                    # guard band, in sigmas
SIGMA_INFLATE = 1.0              # the white-noise sigma is multiplied by this (calibrated by the test, which prints it) ...
SIGMA_FLOOR_PX = 0.06            # ... and a sigma of this many pixels is added in quadrature: edges that the registration
                                 # leaves a little off bias a fit by a few hundredths of a pixel, whatever the noise
POS_TOL_REL_W = 0.25             # default position tolerance: this fraction of the part's width ...
POS_TOL_MIN_MM = 0.04            # ... and never under this
ANG_TOL_DEG = 5.0                # default angle tolerance
SIZE_L_REL = 0.12                # a fitted length this far (as a fraction) from nominal is a different footprint: 0603 against 0805 is 20 % ...
SIZE_W_REL_FACTOR = 1.6          # ... and the width gets this many times as much room (a chip's width is the less certain)
SIZE_SIGMA_L_REL = 0.08          # ... but only when the fit knows the length to this fraction of it
SIZE_SIGMA_W_REL = 0.12
WRONG_PART_RATIO = 4.0           # the site's change energy over the best empty place's, above which "not there" is "something else is there"
WRONG_PART_MIN_DN = 8.0          # ... and its rms change at least this many grey levels
SHAPE_RESIDUAL = 3.0             # the window's leftover variance over what the registration leaves elsewhere, above which the model does not explain it
REG_MAX_SHIFT_PX = 15.0          # the reference may be this far from the new picture
REG_PEAK_RATIO_MIN = 1.6         # a coarse shift is believed only when its correlation peak is this many times the next one
REG_NOISE_BLUR_PX = 2.0          # the residual's low-pass, whose difference from it is the noise
REG_STRUCTURE_MAX = 2.2          # the registered residual may be this many times its own noise, no more
REG_STEP_TOL_PX = 0.005          # the registration has converged when a step moves the picture less than this ...
REG_GAIN_TOL = 5e-4              # ... and the gain by less than this
REG_TEXTURE_BLUR_PX = 1.5        # the texture is judged on the reference smoothed this much
REG_SHIFT_SE_MAX_PX = 0.04       # a picture that leaves the shift this uncertain (one standard error) has no texture to register on


# =======================================================================================
# Small shared pieces
# =======================================================================================

def wrap(deg, period):
    """deg folded into (-period/2, +period/2]."""
    if not period:
        period = 360.0
    h = period / 2.0
    r = (float(deg) + h) % period - h
    if r <= -h:
        r += period
    return r


def _f(x, nd=6):
    """A JSON-safe float: None for NaN / inf, else rounded."""
    if x is None:
        return None
    x = float(x)
    if not math.isfinite(x):
        return None
    return round(x, nd)


def _inv2(M):
    M = np.asarray(M, dtype=np.float64).reshape(2, 2)
    det = float(M[0, 0] * M[1, 1] - M[0, 1] * M[1, 0])
    scale = float((M * M).sum())
    if not (math.isfinite(det) and math.isfinite(scale)) or scale == 0.0 or abs(det) <= 1e-12 * scale:
        raise ValueError("singular_system")
    return np.array([[M[1, 1], -M[0, 1]], [-M[1, 0], M[0, 0]]]) / det


def pixel_size_mm(J):
    """The geometric-mean size of one pixel in mm."""
    J = np.asarray(J, dtype=np.float64).reshape(2, 2)
    return 1.0 / math.sqrt(abs(float(J[0, 0] * J[1, 1] - J[0, 1] * J[1, 0])))


def search_mm(L):
    return max(SEARCH_MIN_MM, SEARCH_REL_L * float(L))


def window_half_mm(L):
    """Half-size of the square (machine axes) the part is fitted in."""
    return float(L) / 2.0 + search_mm(L)


def decoy_half_mm(L):
    return float(L) / 2.0 + DECOY_SEARCH_MM


def decoy_ring_mm(L):
    return window_half_mm(L) + decoy_half_mm(L) + DECOY_GAP_MM


def decoy_centre_mm(L, ang_deg):
    """Where the empty place at ang_deg is: on the square ring round the site, so its window clears the
    site's window in every direction (the diagonals are further out than the axes)."""
    a = math.radians(ang_deg)
    c, s = math.cos(a), math.sin(a)
    r = decoy_ring_mm(L) / max(abs(c), abs(s))
    return r * c, r * s


def crop_half_px(L, J):
    """Half-size in pixels of the square crop the camera service cuts round a part, for a camera whose
    px-per-mm matrix is J: the machine-axis square of half crop_half_mm(L) has to fit wherever the camera is
    turned, so the crop is as wide as that square's widest corner."""
    J = np.asarray(J, dtype=np.float64).reshape(2, 2)
    e = crop_half_mm(L)
    return int(math.ceil(e * max(abs(J[0, 0]) + abs(J[0, 1]), abs(J[1, 0]) + abs(J[1, 1]))))


def crop_half_mm(L):
    """Half-size of the square crop the camera service cuts round a part: the site's window, the ring of
    decoy windows round it, and a margin. Never under CROP_MIN_HALF_MM."""
    return round(max(CROP_MIN_HALF_MM, decoy_ring_mm(L) + decoy_half_mm(L) + 0.25), 3)


def resolve_part(part):
    """The geometry of a part, or None with a reason. part: {pkg, L, W, term (optional overrides)}.
    Returns ({L, W, term, pkg}, None) or (None, reason)."""
    if not isinstance(part, dict):
        return None, "package_unsupported"
    pkg = str(part.get("pkg") or "")
    base = CHIPS.get(pkg)
    L = part.get("L", None if base is None else base["L"])
    W = part.get("W", None if base is None else base["W"])
    T = part.get("term", None if base is None else base["term"])
    if T is None and L is not None:
        T = 0.25 * float(L)
    try:
        L, W, T = float(L), float(W), float(T)
    except (TypeError, ValueError):
        return None, "package_unsupported"
    if not (all(math.isfinite(v) for v in (L, W, T)) and L > 0 and W > 0 and L > W * 1.15 and 0 < T and 2 * T <= L * 0.9):
        return None, "package_unsupported"
    return {"pkg": pkg, "L": L, "W": W, "term": T}, None


def tolerances(spec, tol=None):
    """{pos_mm, ang_deg} the part is judged against: the caller's, else the defaults."""
    tol = tol if isinstance(tol, dict) else {}

    def pick(key, default):
        v = tol.get(key)
        try:
            v = float(v)
        except (TypeError, ValueError):
            return default
        return v if math.isfinite(v) and v > 0 else default
    return {"pos_mm": pick("pos_mm", max(POS_TOL_MIN_MM, POS_TOL_REL_W * spec["W"])),
            "ang_deg": pick("ang_deg", ANG_TOL_DEG),
            "size_rel": pick("size_rel", SIZE_L_REL)}


def _blur(a, sigma):
    """Separable Gaussian, edge-replicated. float32 in, float32 out."""
    a = np.asarray(a, dtype=np.float32)
    if not sigma or sigma <= 0:
        return a.copy()
    r = int(math.ceil(3.0 * sigma))
    x = np.arange(-r, r + 1, dtype=np.float64)
    k = np.exp(-0.5 * (x / sigma) ** 2)
    k = (k / k.sum()).astype(np.float32)
    for axis in (0, 1):
        pad = [(0, 0), (0, 0)]
        pad[axis] = (r, r)
        p = np.pad(a, pad, mode="edge")
        n = a.shape[axis]
        out = np.zeros_like(a)
        for i in range(2 * r + 1):
            out += k[i] * (p[i:i + n, :] if axis == 0 else p[:, i:i + n])
        a = out
    return a


def _bilinear(img, xs, ys):
    """img sampled at (xs, ys), both float arrays of one shape; (values, inside) - a sample whose 2x2
    neighbourhood is not wholly in the image is not inside."""
    h, w = img.shape
    x0 = np.floor(xs).astype(np.int64)
    y0 = np.floor(ys).astype(np.int64)
    fx = (xs - x0).astype(np.float32)
    fy = (ys - y0).astype(np.float32)
    ok = (x0 >= 0) & (x0 < w - 1) & (y0 >= 0) & (y0 < h - 1)
    x0 = np.clip(x0, 0, w - 2)
    y0 = np.clip(y0, 0, h - 2)
    a = img[y0, x0]
    b = img[y0, x0 + 1]
    c = img[y0 + 1, x0]
    d = img[y0 + 1, x0 + 1]
    v = (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    return v, ok


def _bicubic(img, xs, ys):
    """img sampled at (xs, ys) by cubic convolution (Catmull-Rom): (values, inside). Bilinear interpolation
    of a sharp edge at a half-pixel shift loses up to 40 % of its contrast and leaves a ghost in the
    difference; this keeps it to a few per cent. A sample whose 4x4 neighbourhood is not wholly in the
    image is not inside."""
    h, w = img.shape
    x0 = np.floor(xs).astype(np.int64)
    y0 = np.floor(ys).astype(np.int64)
    ok = (x0 >= 1) & (x0 < w - 2) & (y0 >= 1) & (y0 < h - 2)
    x0 = np.clip(x0, 1, w - 3)
    y0 = np.clip(y0, 1, h - 3)
    tx = (xs - x0).astype(np.float32)
    ty = (ys - y0).astype(np.float32)

    def wts(t):
        t2, t3 = t * t, t * t * t
        return (-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1.0, -1.5 * t3 + 2.0 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2)
    wx, wy = wts(tx), wts(ty)
    out = np.zeros(xs.shape, dtype=np.float32)
    for j in range(4):
        row = np.zeros(xs.shape, dtype=np.float32)
        for i in range(4):
            row += wx[i] * img[y0 + j - 1, x0 + i - 1]
        out += wy[j] * row
    return out, ok


def _hann(h, w):
    return (np.hanning(h)[:, None] * np.hanning(w)[None, :]).astype(np.float32)


# =======================================================================================
# Shift between two pictures
# =======================================================================================

def phase_shift(a, b, weight=None, max_shift=None):
    """(du, dv, peak, ratio): the translation s with b(x) ~ a(x - s), by phase correlation on Hann-windowed
    pictures. weight (0 = leave out) replaces the left-out pixels by the picture's mean. peak is the
    correlation peak (1 = a perfect shift), ratio the peak over the best value outside its 5x5
    neighbourhood (a lone peak is large; a picture with no texture gives ~1). Sub-pixel by a parabola on
    the peak: good to about 0.1 px, which is all the caller needs of it (register refines it)."""
    a = np.asarray(a, dtype=np.float32)
    b = np.asarray(b, dtype=np.float32)
    h, w = a.shape
    if weight is not None:
        ok = np.asarray(weight) > 0
        if not ok.any():
            return 0.0, 0.0, 0.0, 1.0
        ma, mb = float(a[ok].mean()), float(b[ok].mean())
        a = np.where(ok, a, ma)
        b = np.where(ok, b, mb)
    else:
        ma, mb = float(a.mean()), float(b.mean())
    win = _hann(h, w)
    A = np.fft.rfft2((a - ma) * win)
    B = np.fft.rfft2((b - mb) * win)
    R = B * np.conj(A)
    R /= np.abs(R) + 1e-9 * (np.abs(R).max() + 1e-12) + 1e-12
    r = np.fft.irfft2(R, s=(h, w))
    if max_shift is not None:
        m = int(math.ceil(max_shift))
        mask = np.zeros((h, w), dtype=bool)
        for dy in range(-m, m + 1):
            mask[dy % h, np.r_[0:m + 1, w - m:w]] = True
        rr = np.where(mask, r, -np.inf)
    else:
        rr = r
    iy, ix = np.unravel_index(int(np.argmax(rr)), rr.shape)
    peak = float(r[iy, ix])

    def para(m1, c0, p1):
        den = m1 - 2 * c0 + p1
        return 0.0 if abs(den) < 1e-12 else 0.5 * (m1 - p1) / den
    fx = para(r[iy, (ix - 1) % w], r[iy, ix], r[iy, (ix + 1) % w])
    fy = para(r[(iy - 1) % h, ix], r[iy, ix], r[(iy + 1) % h, ix])
    du = (ix if ix <= w // 2 else ix - w) + fx
    dv = (iy if iy <= h // 2 else iy - h) + fy
    other = r.copy()
    for dy in range(-2, 3):
        for dx in range(-2, 3):
            other[(iy + dy) % h, (ix + dx) % w] = -np.inf
    second = float(other.max())
    ratio = peak / second if second > 1e-9 else float("inf")
    return float(du), float(dv), peak, float(ratio)


def frame_shift(a, b, half=256):
    """How far the camera's picture moved between two frames, in pixels: phase correlation on the middle
    2*half square. Used to tell that the gantry has stopped ringing before a picture is kept."""
    a = np.asarray(a)
    b = np.asarray(b)
    h, w = a.shape
    cy, cx = h // 2, w // 2
    hh = int(min(half, cy, cx))
    sl = (slice(cy - hh, cy + hh), slice(cx - hh, cx + hh))
    du, dv, peak, ratio = phase_shift(a[sl], b[sl])
    return {"du": du, "dv": dv, "px": math.hypot(du, dv), "peak": peak, "ratio": ratio}


# =======================================================================================
# 1. Registration
# =======================================================================================

def _mad_sigma(x):
    if x.size == 0:
        return float("nan")
    med = float(np.median(x))
    return 1.4826 * float(np.median(np.abs(x - med)))


def register(ref, post, weight, max_shift_px=REG_MAX_SHIFT_PX, iters=25):
    """Slide the reference onto the new picture: post(x) ~ gain . ref(x - s) + offset over the pixels with
    weight > 0, robustly (Tukey).

    A coarse phase correlation, then Gauss-Newton on (s, gain, offset) with iteratively re-weighted
    residuals, so another part that is only in the new picture (a neighbour the caller did not list) is
    outvoted rather than fitted. A direction in which the picture has no texture cannot be registered:
    that component of s stays where the coarse step put it (a ridge on the normal matrix) and is
    reported through textured = False.

    Returns {ok, why, du, dv, gain, offset, sigma_dn, rms_dn, n_used, n_valid, peak, ratio, shift_se_px,
    textured, converged, iters}. ok is False, with `why`, for no_overlap (nothing to register on),
    shift_too_large, not_converged, untextured (the picture does not determine the shift: shift_se_px is
    above REG_SHIFT_SE_MAX_PX - a bare soldermask) or poor_fit (what the registration leaves is structure,
    not noise: structure above REG_STRUCTURE_MAX - the pictures are not of the same board, or it moved by
    more than a translation).
    """
    ref = np.asarray(ref, dtype=np.float32)
    post = np.asarray(post, dtype=np.float32)
    h, w = ref.shape
    wt0 = (np.asarray(weight) > 0)
    n_valid = int(wt0.sum())
    out = {"ok": False, "why": None, "du": 0.0, "dv": 0.0, "gain": 1.0, "offset": 0.0, "sigma_dn": None,
           "rms_dn": None, "n_used": 0, "n_valid": n_valid, "peak": None, "ratio": None, "textured": False, "shift_se_px": None, "noise_dn": None, "structure": None,
           "converged": False, "iters": 0}
    if n_valid < 0.1 * h * w or n_valid < 400:
        out["why"] = "no_overlap"
        return out
    du, dv, peak, ratio = phase_shift(ref, post, weight=wt0.astype(np.float32), max_shift=max_shift_px)
    out["peak"], out["ratio"] = _f(peak, 4), _f(ratio, 3)
    gy, gx = np.gradient(ref)
    gx = gx.astype(np.float32)
    gy = gy.astype(np.float32)
    ys, xs = np.mgrid[0:h, 0:w]
    xs = xs.astype(np.float32)
    ys = ys.astype(np.float32)
    if ratio < REG_PEAK_RATIO_MIN:
        # no clear correlation peak (a picture with little texture): do not start from a guess of noise
        du, dv = 0.0, 0.0
    s = np.array([du, dv], dtype=np.float64)
    gain, off = 1.0, 0.0
    converged = False
    for it in range(iters):
        xr, yr = xs - np.float32(s[0]), ys - np.float32(s[1])
        R, ok1 = _bicubic(ref, xr, yr)
        GX, _ = _bilinear(gx, xr, yr)
        GY, _ = _bilinear(gy, xr, yr)
        valid = ok1 & wt0
        if int(valid.sum()) < 400:
            out["why"] = "no_overlap"
            return out
        e = post - np.float32(gain) * R - np.float32(off)
        ev = e[valid]
        sig = _mad_sigma(ev)
        if not math.isfinite(sig) or sig < 1e-3:
            sig = 1e-3
        z = np.abs(e) / (4.685 * sig)
        wr = np.where(valid & (z < 1.0), (1.0 - z * z) ** 2, 0.0).astype(np.float64)
        sel = wr > 0
        # e(s, a, b) = post - a R(x - s) - b;  de/ds_u = a gx, de/ds_v = a gy, de/da = -R, de/db = -1
        Jc = np.stack([gain * GX[sel], gain * GY[sel], -R[sel], -np.ones(int(sel.sum()), dtype=np.float32)], axis=1).astype(np.float64)
        ww = wr[sel]
        e_s = e[sel].astype(np.float64)
        H = Jc.T @ (Jc * ww[:, None])
        g = Jc.T @ (ww * e_s)
        ridge = 1e-4 * (np.trace(H[:2, :2]) / 2.0 + 1e-6)
        H[0, 0] += ridge
        H[1, 1] += ridge
        H[2, 2] += 1e-9 * (H[2, 2] + 1.0)
        H[3, 3] += 1e-9 * (H[3, 3] + 1.0)
        try:
            delta = -np.linalg.solve(H, g)
        except np.linalg.LinAlgError:
            out["why"] = "not_converged"
            return out
        s = s + delta[:2]
        gain += float(delta[2])
        off += float(delta[3])
        out["iters"] = it + 1
        if abs(s[0]) > max_shift_px + 2 or abs(s[1]) > max_shift_px + 2:
            out["why"] = "shift_too_large"
            out["du"], out["dv"] = float(s[0]), float(s[1])
            return out
        last_step = float(np.hypot(delta[0], delta[1]))
        if last_step < REG_STEP_TOL_PX and abs(delta[2]) < REG_GAIN_TOL:
            converged = True
            break
    xr, yr = xs - np.float32(s[0]), ys - np.float32(s[1])
    R, ok1 = _bicubic(ref, xr, yr)
    valid = ok1 & wt0
    e = post - np.float32(gain) * R - np.float32(off)
    ev = e[valid]
    sig = _mad_sigma(ev)
    # Is what is left noise, or is it structure the registration did not remove? The noise is measured from the
    # residual's own high-pass (noise is what survives it; a misregistered board's texture does not), and the
    # residual's spread over it is ~1 for a registered pair and several for one that is not (a board 30 px
    # away that "converged" on a wrong shift, a different board, a picture of something else).
    mk = valid.astype(np.float32)
    den = _blur(mk, REG_NOISE_BLUR_PX)
    lp = _blur(e * mk, REG_NOISE_BLUR_PX) / np.maximum(den, 1e-3)
    sel_hp = valid & (den > 0.9)
    noise_est = _mad_sigma((e - lp)[sel_hp]) / 0.97 if int(sel_hp.sum()) > 200 else float("nan")
    structure = float(sig / noise_est) if math.isfinite(noise_est) and noise_est > 1e-3 and math.isfinite(sig) else float("inf")
    # Does the picture determine the shift at all? The shift's standard error from the picture's smoothed
    # gradient (the noise's own gradient says nothing about a shift between two pictures with different noise):
    # sigma_e / sqrt(smallest eigenvalue of sum grad.grad^T). A bare soldermask has none; a board with copper,
    # silkscreen or holes has a great deal.
    rs = _blur(ref, REG_TEXTURE_BLUR_PX)
    sgy, sgx = np.gradient(rs)
    sel = valid
    gxx = float((sgx[sel] ** 2).sum())
    gyy = float((sgy[sel] ** 2).sum())
    gxy = float((sgx[sel] * sgy[sel]).sum())
    lam_min = 0.5 * (gxx + gyy) - math.sqrt(max(0.25 * (gxx - gyy) ** 2 + gxy * gxy, 0.0))
    shift_se = float(sig / math.sqrt(lam_min)) if lam_min > 1e-9 and math.isfinite(sig) else float("inf")
    out.update(du=float(s[0]), dv=float(s[1]), gain=float(gain), offset=float(off), sigma_dn=_f(sig, 4),
               rms_dn=_f(float(np.sqrt(np.mean(ev * ev))) if ev.size else None, 4), n_used=int(valid.sum()),
               shift_se_px=_f(shift_se, 4), textured=bool(shift_se <= REG_SHIFT_SE_MAX_PX),
               noise_dn=_f(noise_est, 4), structure=_f(structure, 3),
               converged=bool(converged), ok=bool(converged))
    if not converged:
        out["why"] = "not_converged"
    elif not out["textured"]:
        out["ok"] = False
        out["why"] = "untextured"
    elif not structure <= REG_STRUCTURE_MAX:
        out["ok"] = False
        out["why"] = "poor_fit"
    return out


def difference(ref, post, reg):
    """(D, ok, Rg): Rg = gain . ref(x - s) + offset is the reference in the new picture's units, D = post - Rg
    is the difference, and ok marks the pixels they exist for (D and Rg are 0 elsewhere)."""
    ref = np.asarray(ref, dtype=np.float32)
    post = np.asarray(post, dtype=np.float32)
    h, w = ref.shape
    ys, xs = np.mgrid[0:h, 0:w]
    R, ok = _bicubic(ref, xs.astype(np.float32) - np.float32(reg["du"]), ys.astype(np.float32) - np.float32(reg["dv"]))
    Rg = np.float32(reg["gain"]) * R + np.float32(reg["offset"])
    D = post - Rg
    D[~ok] = 0.0
    Rg[~ok] = 0.0
    return D, ok, Rg


# =======================================================================================
# 2. The model and its fit
# =======================================================================================

def pixel_machine(shape, B, centre=None):
    """(mx, my): every pixel of a crop as machine mm from the camera's axis (B = J^-1, mm per px). centre is
    the axis's pixel (column, row), default the crop's middle ((w-1)/2, (h-1)/2)."""
    h, w = shape
    cu, cv = ((w - 1) / 2.0, (h - 1) / 2.0) if centre is None else centre
    ys, xs = np.mgrid[0:h, 0:w]
    du = xs.astype(np.float64) - cu
    dv = ys.astype(np.float64) - cv
    return B[0, 0] * du + B[0, 1] * dv, B[1, 0] * du + B[1, 1] * dv


def bin_down(a, f, centre):
    """a averaged in f x f blocks (the edges trimmed evenly), and where the axis pixel `centre` is in the
    result. Binned pixel i covers the original pixels f.i + left .. f.i + left + f - 1, so its middle is at
    original f.i + left + (f-1)/2."""
    h, w = a.shape
    h2, w2 = (h // f) * f, (w // f) * f
    top, left = (h - h2) // 2, (w - w2) // 2
    b = np.asarray(a, dtype=np.float32)[top:top + h2, left:left + w2].reshape(h2 // f, f, w2 // f, f).mean(axis=(1, 3))
    cu = (centre[0] - left - (f - 1) / 2.0) / f
    cv = (centre[1] - top - (f - 1) / 2.0) / f
    return b, (cu, cv)


def _neighbour_mask(mx, my, neighbours, grow):
    """True where a neighbour's footprint (programmed place, grown) covers the pixel."""
    m = np.zeros(mx.shape, dtype=bool)
    for nb in neighbours or ():
        try:
            cx, cy = float(nb["x"]), float(nb["y"])
            ang = math.radians(float(nb.get("ang", 0.0)))
            hl = float(nb.get("L", 1.0)) / 2.0 + grow
            hw = float(nb.get("W", 1.0)) / 2.0 + grow
        except (KeyError, TypeError, ValueError):
            continue
        if not all(math.isfinite(v) for v in (cx, cy, ang, hl, hw)):
            continue
        c, s = math.cos(ang), math.sin(ang)
        dx, dy = mx - cx, my - cy
        m |= (np.abs(c * dx + s * dy) <= hl) & (np.abs(-s * dx + c * dy) <= hw)
    return m


def _window(D, Rg, G, weight, mx, my, centre, half):
    """The pixels of D (and of the registered reference Rg and its two gradient images G = (gx, gy)) inside the
    machine-axis square [centre +- half] that have weight, as flat arrays."""
    inside = (np.abs(mx - centre[0]) <= half) & (np.abs(my - centre[1]) <= half)
    idx = np.flatnonzero(inside & (weight > 0))
    return {"mx": mx.ravel()[idx], "my": my.ravel()[idx], "d": D.ravel()[idx].astype(np.float64),
            "rg": Rg.ravel()[idx].astype(np.float64),
            "g": np.stack([G[0].ravel()[idx], G[1].ravel()[idx]], axis=1).astype(np.float64),
            "w": np.asarray(weight).ravel()[idx].astype(np.float64), "n": int(idx.size), "n_total": int(inside.sum()),
            "centre": (float(centre[0]), float(centre[1])), "half": float(half)}


def _ncdf(x):
    """The normal distribution's CDF by the tanh approximation (error under 5e-4): numpy has no erf."""
    return 0.5 * (1.0 + np.tanh(0.7978845608 * (x + 0.044715 * x * x * x)))


def _slab(u, a, b, sig):
    """Coverage of the interval [a, b] seen through a Gaussian blur of std sig: Phi((u-a)/sig) - Phi((u-b)/sig)."""
    return _ncdf((u - a) / sig) - _ncdf((u - b) / sig)


def _chip_masks(win, th, spec, sigma=None, free_size=False):
    """The three slabs of a chip (terminal, body, terminal) as the camera sees them: the exact coverage of
    each rectangle under a Gaussian blur, which is what a lens and a pixel's area do to an edge.

    th = [x, y, phi_s] then, unless `sigma` (mm) is given, [sigma]; then, with free_size, [L, W]. The long
    axis is at angle phi_s / (L0/2) rad (L0 the nominal length, so the angle's scale does not move when the
    size is fitted). The terminals keep their nominal length unless that is over a third of the chip's."""
    L, W, T = spec["L"], spec["W"], spec["term"]
    phi = th[2] / (L / 2.0)
    k = 3
    if sigma is None:
        sigma = float(th[3])
        k = 4
    if free_size:
        L, W = float(th[k]), float(th[k + 1])
        T = min(T, L / 3.0)
    c, s = math.cos(phi), math.sin(phi)
    dx = win["mx"] - th[0]
    dy = win["my"] - th[1]
    u = c * dx + s * dy
    t = -s * dx + c * dy
    ct = _slab(t, -W / 2.0, W / 2.0, sigma)
    return np.stack([_slab(u, -L / 2.0, -L / 2.0 + T, sigma) * ct,
                     _slab(u, -L / 2.0 + T, L / 2.0 - T, sigma) * ct,
                     _slab(u, L / 2.0 - T, L / 2.0, sigma) * ct])


def _vp(d, rg, w, M, g=None):
    """Variable projection. The picture after is the registered reference everywhere except under the part,
    where it is the part's own colour:  post = (1 - sum a_s) Rg + sum a_s v_s, so
        D = post - Rg = sum a_s (v_s - Rg)   and   D + Rg . sum a_s = sum a_s v_s  (+ a constant that takes
    the registration's leftover offset), and two more columns, the reference's own gradient (g, n x 2): the
    ghost that a registration a few hundredths of a pixel off leaves along every edge of the board is
    exactly eps . grad(Rg), so a small shift error is fitted away here rather than mistaken for a part (a pad
    pair's two bright edges look a great deal like a chip's terminals). The colours v_s (one per slab), the
    constant and the shift are linear, found exactly by weighted least squares inside every step. This is the model of a part that COVERS what was
    there, which is what it does: a dark body hides a pad and a silkscreen line alike, and a constant
    'amplitude' would not.
    M: slabs (k x n), the pixels' coverage. Returns (v (k) + constant, weighted residual vector)."""
    n = d.size
    y = d + rg * M.sum(axis=0)
    cols = [M.T, np.ones((n, 1))]
    if g is not None:
        cols.append(g)
    X = np.concatenate(cols, axis=1)
    Xw = X * w[:, None]
    A = X.T @ Xw
    A[np.diag_indices_from(A)] += 1e-9 * (np.trace(A) + 1.0)
    bb = Xw.T @ y
    try:
        a = np.linalg.solve(A, bb)
    except np.linalg.LinAlgError:
        a = np.linalg.lstsq(A, bb, rcond=None)[0]
    return a, (y - X @ a) * np.sqrt(w)


def _lm(win, mask_fn, th0, h, lo, hi, max_iter=30, tol=1.5e-3):
    """Levenberg-Marquardt on the geometry th with the amplitudes solved inside every residual. Forward
    differences with steps h; th is clipped into [lo, hi] each time. Returns {th, a, rss, r, iters, converged}."""
    d, rg, w, gcols = win["d"], win["rg"], win["w"], win["g"]
    th = np.minimum(np.maximum(np.asarray(th0, dtype=np.float64), lo), hi)
    npar = th.size

    def res(t):
        a, r = _vp(d, rg, w, mask_fn(t), gcols)
        return r, a
    r0, a0 = res(th)
    rss0 = float(r0 @ r0)
    lam = 1e-2
    converged = False
    it = 0
    for it in range(1, max_iter + 1):
        J = np.empty((r0.size, npar))
        for k in range(npar):
            t2 = th.copy()
            hk = h[k] if th[k] + h[k] <= hi[k] else -h[k]
            t2[k] += hk
            J[:, k] = (res(t2)[0] - r0) / hk
        g = J.T @ r0
        Hm = J.T @ J
        moved = False
        for _ in range(12):
            step = -np.linalg.solve(Hm + lam * np.diag(np.diag(Hm) + 1e-12), g)
            t2 = np.minimum(np.maximum(th + step, lo), hi)
            r1, a1 = res(t2)
            rss1 = float(r1 @ r1)
            if rss1 < rss0:
                th, r0, a0 = t2, r1, a1
                dnorm = float(np.linalg.norm(step))
                rel = (rss0 - rss1) / max(rss0, 1e-12)
                rss0 = rss1
                lam = max(lam / 3.0, 1e-9)
                moved = True
                break
            lam *= 4.0
        if not moved:
            converged = True
            break
        if dnorm < tol * float(np.mean(h)) * 10 or rel < 1e-9:
            converged = True
            break
    return {"th": th, "a": a0, "rss": rss0, "r": r0, "iters": it, "converged": converged}


def _jacobian_cov(win, mask_fn, th, h, sigma2):
    """Covariance of th: sigma2 (J^T J)^-1, J by central differences at the solution (amplitudes re-solved)."""
    d, rg, w, g = win["d"], win["rg"], win["w"], win["g"]
    npar = len(th)
    J = np.empty((d.size, npar))
    for k in range(npar):
        tp, tm = np.array(th, dtype=np.float64), np.array(th, dtype=np.float64)
        tp[k] += h[k]
        tm[k] -= h[k]
        J[:, k] = (_vp(d, rg, w, mask_fn(tp), g)[1] - _vp(d, rg, w, mask_fn(tm), g)[1]) / (2 * h[k])
    H = J.T @ J
    try:
        return sigma2 * np.linalg.inv(H + 1e-12 * np.eye(npar) * (np.trace(H) + 1.0))
    except np.linalg.LinAlgError:
        return np.full((npar, npar), np.inf)


def _fit_chip(win, spec, sigma, px, centre, phi0, r_max, max_iter=30):
    """The presence fit: x, y and angle with the edge blur FIXED at sigma (mm). The best of several starts:
    the programmed place and angle, the place where the smoothed difference peaks, and each turned 90
    degrees. Returns the fit of the lowest residual, or None when the window has too few usable pixels."""
    if win["n"] < 50 or win["n"] < VALID_FRAC_MIN * win["n_total"]:
        return None
    half_len = spec["L"] / 2.0
    lo = np.array([centre[0] - r_max, centre[1] - r_max, -math.pi * half_len])
    hi = np.array([centre[0] + r_max, centre[1] + r_max, math.pi * half_len])
    h = np.array([0.15 * px, 0.15 * px, 0.15 * px])
    starts = [np.array([centre[0], centre[1], phi0 * half_len])]
    pk = _peak_of(win, GRID_PX * px, r_max)
    if pk is not None:
        starts.append(np.array([pk[0], pk[1], phi0 * half_len]))
        starts.append(np.array([pk[0], pk[1], (phi0 + math.pi / 2.0) * half_len]))
    starts.append(np.array([centre[0], centre[1], (phi0 + math.pi / 2.0) * half_len]))

    def mfn(t):
        return _chip_masks(win, t, spec, sigma=sigma)
    best = None
    for st in starts:
        # angles wrap into (-pi, pi] of the scaled coordinate
        st = st.copy()
        st[2] = (wrap(math.degrees(st[2] / half_len), 360.0) * math.pi / 180.0) * half_len
        f = _lm(win, mfn, st, h, lo, hi, max_iter=max_iter)
        if best is None or f["rss"] < best["rss"]:
            best = f
    best["mask_fn"] = mfn
    best["h"] = h
    return best


def _refine(win, spec, th3, px, r_max):
    """The measurement fit: from a presence fit's place, x, y, angle AND the edge blur free. One start; the
    blur is bounded to what an optical system can plausibly do."""
    half_len = spec["L"] / 2.0
    c0 = win["centre"]
    lo = np.array([c0[0] - r_max, c0[1] - r_max, -math.pi * half_len, EDGE_SIGMA_MIN_PX * px])
    hi = np.array([c0[0] + r_max, c0[1] + r_max, math.pi * half_len, EDGE_SIGMA_MAX_PX * px])
    h = np.array([0.1 * px] * 4)
    th0 = np.array([th3[0], th3[1], th3[2], EDGE_SIGMA_PX * px], dtype=np.float64)

    def mfn(t):
        return _chip_masks(win, t, spec)
    f = _lm(win, mfn, th0, h, lo, hi, max_iter=40)
    f["mask_fn"] = mfn
    f["h"] = h
    return f


def _peak_of(win, step, r_max):
    """Where the smoothed |difference| peaks in the window (machine mm), within r_max of its centre, or None."""
    if win["n"] < 50:
        return None
    # a coarse grid of box means: cheap and enough for a start
    cx, cy = win["centre"]
    ex = np.floor((win["mx"] - (cx - win["half"])) / step).astype(np.int64)
    ey = np.floor((win["my"] - (cy - win["half"])) / step).astype(np.int64)
    nx = int(math.ceil(2 * win["half"] / step)) + 1
    key = ey * nx + ex
    ssum = np.bincount(key, weights=win["w"] * win["d"], minlength=nx * nx)
    cnt = np.bincount(key, weights=win["w"], minlength=nx * nx)
    with np.errstate(invalid="ignore", divide="ignore"):
        mean = np.where(cnt > 0, ssum / cnt, 0.0).reshape(nx, nx)
    med = float(np.median(win["d"]))
    # smooth with a 3x3 sum so a part's several slabs add up
    sm = np.zeros_like(mean)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            sm += np.abs(np.roll(np.roll(mean, dy, 0), dx, 1) - med)
    iy, ix = np.unravel_index(int(np.argmax(sm)), sm.shape)
    px_ = cx - win["half"] + (ix + 0.5) * step
    py_ = cy - win["half"] + (iy + 0.5) * step
    px_ = min(max(px_, cx - r_max), cx + r_max)
    py_ = min(max(py_, cy - r_max), cy + r_max)
    return px_, py_


def _contrast(win, fit):
    """The footprint's mean |colour of the part - colour of what was there|, in grey levels: how different
    from the bare board the part is, averaged over the area it covers. Also the fitted colours."""
    M = fit["mask_fn"](fit["th"])
    v = fit["a"][:M.shape[0]]
    wsum = 0.0
    tot = 0.0
    for s_i in range(M.shape[0]):
        ws = M[s_i] * win["w"]
        tot += float((ws * np.abs(v[s_i] - win["rg"])).sum())
        wsum += float(ws.sum())
    return tot / max(wsum, 1e-9), [float(x) for x in v]


def _change_energy(win):
    """rms of the difference over a window, about its median: how much the picture changed there, with no
    model of what changed (and none of the shift error: that is taken out as in the presence test). 0.0 for a
    window with too few pixels."""
    if win["n"] < 50:
        return 0.0
    return float(math.sqrt(_null_rss(win) / max(win["w"].sum(), 1e-9)))


def _null_rss(win):
    """The window's weighted residual with no part in it: a constant and a small shift of the reference."""
    w, d = win["w"], win["d"]
    X = np.concatenate([np.ones((d.size, 1)), win["g"]], axis=1)
    Xw = X * w[:, None]
    A = X.T @ Xw
    A[np.diag_indices_from(A)] += 1e-9 * (np.trace(A) + 1.0)
    try:
        a = np.linalg.solve(A, Xw.T @ d)
    except np.linalg.LinAlgError:
        a = np.linalg.lstsq(A, Xw.T @ d, rcond=None)[0]
    return float((w * (d - X @ a) ** 2).sum())


# =======================================================================================
# 3. Judgement
# =======================================================================================

def judge(m, tol, k=K_GUARD):
    """A measurement against its tolerances, with a guard band of k sigma.

    m: {present: True | False | None, pos_err_mm, pos_sigma_mm, ang_err_deg, ang_sigma_deg,
        size: 'ok' | 'bad' | 'undetermined' | None, shape_ok: bool | None}
    tol: {pos_mm, ang_deg}
    Returns (verdict, code, checks): checks is a dict of check -> 'ok' | 'bad' | 'uncertain' | 'na'.
    verdict is 'fail' when any check is bad, 'pass' when every check is ok, else 'unknown'. code is the
    first thing wrong (or 'ok')."""
    checks = {}
    present = m.get("present")
    if present is False:
        return "fail", "missing", {"presence": "bad"}
    if present is None:
        return "unknown", "weak_evidence", {"presence": "uncertain"}
    checks["presence"] = "ok"

    def band(err, sig, limit):
        if err is None or sig is None or not (math.isfinite(err) and math.isfinite(sig)):
            return "uncertain"
        if abs(err) - k * sig > limit:
            return "bad"
        if abs(err) + k * sig <= limit:
            return "ok"
        return "uncertain"
    checks["position"] = band(m.get("pos_err_mm"), m.get("pos_sigma_mm"), tol["pos_mm"])
    checks["angle"] = band(m.get("ang_err_deg"), m.get("ang_sigma_deg"), tol["ang_deg"])
    sz = m.get("size")
    checks["size"] = "bad" if sz == "bad" else ("ok" if sz == "ok" else "uncertain")
    shape = m.get("shape_ok")
    checks["shape"] = "ok" if shape is True else ("uncertain" if shape is None else "bad")
    # The position comes first: a part that is far from its place drags the size and angle fits with it (it
    # lies half on bare board), so "size_mismatch" for a part that is merely shifted would send the operator
    # looking for a wrong part. A wrong part is on its place, and then position is ok and size is next.
    order = (("position", "offset", "offset_uncertain"), ("size", "size_mismatch", "size_undetermined"),
             ("angle", "rotated", "rotated_uncertain"), ("shape", "shape_residual", "shape_residual"))
    # 'bad' on shape is a review, not a failure: the model not explaining the window is not a defect by itself
    if checks["shape"] == "bad":
        checks["shape"] = "uncertain"
    for key, bad_code, unc_code in order:
        if checks[key] == "bad":
            return "fail", bad_code, checks
    for key, bad_code, unc_code in order:
        if checks[key] == "uncertain":
            return "unknown", unc_code, checks
    return "pass", "ok", checks


# =======================================================================================
# 4. One part
# =======================================================================================

def _result(part, spec, tol, verdict, code, **extra):
    out = {"schema": SCHEMA, "ref": part.get("ref") if isinstance(part, dict) else None,
           "k": part.get("k") if isinstance(part, dict) else None, "pkg": (spec or {}).get("pkg") if spec else (part or {}).get("pkg"),
           "verdict": verdict, "code": code, "present": None, "offset_mm": None, "angle": None, "size": None,
           "evidence": None, "registration": None, "tol": tol, "checks": None, "notes": []}
    out.update(extra)
    return out


def inspect_part(ref, post, part, cam, tol=None, neighbours=(), cam_offset_mm=(0.0, 0.0)):
    """Is the part there, where, and turned how? ref and post: the same crop before and after (uint8 or
    float, 2-D, one shape, centred on the programmed place). part: {ref, k, pkg, [L, W, term], rot_deg,
    axis0_deg}. cam: {J_px_per_mm: 2x2}. neighbours: [{x, y, ang, L, W}] other parts' PROGRAMMED places
    in machine mm from this part's programmed place. cam_offset_mm: where the camera really was minus
    where it was sent (the page's status minus its target), added to the error.

    Returns the part's result (see _result): verdict pass / fail / unknown, a code, and every number the
    verdict rests on. It never raises for a bad picture - it answers unknown with the reason.
    """
    spec, why = resolve_part(part)
    if spec is None:
        return _result(part, None, None, "unknown", why or "package_unsupported")
    T = tolerances(spec, tol)
    try:
        ref = np.asarray(ref, dtype=np.float32)
        post = np.asarray(post, dtype=np.float32)
        J = np.asarray(cam["J_px_per_mm"], dtype=np.float64).reshape(2, 2)
        B = _inv2(J)
        co = (float(cam_offset_mm[0]), float(cam_offset_mm[1]))
        if not all(math.isfinite(v) for v in co):
            raise ValueError("cam_offset")
        axis0 = float(part.get("axis0_deg", 0.0) or 0.0)
        phi_exp = wrap(float(part.get("rot_deg", 0.0)) + axis0, SYM_DEG)
    except (KeyError, TypeError, ValueError, np.linalg.LinAlgError):
        return _result(part, spec, T, "unknown", "bad_input")
    if ref.ndim != 2 or ref.shape != post.shape:
        return _result(part, spec, T, "unknown", "bad_input", notes=["ref and post are not the same size"])
    if not (np.isfinite(ref).all() and np.isfinite(post).all()):
        return _result(part, spec, T, "unknown", "bad_input", notes=["a picture holds a NaN or an infinity"])
    h, w = ref.shape
    centre = ((w - 1) / 2.0, (h - 1) / 2.0)
    binf = max(1, int(round(BIN_TARGET_MM / pixel_size_mm(J))))
    if binf > 1:
        ref, c_binned = bin_down(ref, binf, centre)
        post, _ = bin_down(post, binf, centre)
        centre = c_binned
        J = J / binf
        B = _inv2(J)
        h, w = ref.shape
    px_mm = pixel_size_mm(J)
    sigma0 = EDGE_SIGMA_PX * px_mm
    L = spec["L"]
    Hw, Hd, ring = window_half_mm(L), decoy_half_mm(L), decoy_ring_mm(L)
    r_site, r_decoy = search_mm(L), DECOY_SEARCH_MM
    smax = float(np.linalg.svd(J, compute_uv=False)[0])
    if min(h, w) < 2 * math.ceil(Hw * smax) + 8:
        return _result(part, spec, T, "unknown", "crop_too_small")
    mx, my = pixel_machine((h, w), B, centre)

    # neighbours: their footprints get no weight anywhere
    nbs = []
    for nb in neighbours or ():
        try:
            if math.hypot(float(nb["x"]), float(nb["y"])) >= 0.25 * min(spec["W"], L):
                nbs.append(nb)
        except (KeyError, TypeError, ValueError):
            continue
    nb_mask = _neighbour_mask(mx, my, nbs, NEIGHBOUR_GROW_MM + T["pos_mm"])
    weight = (~nb_mask).astype(np.float32)

    # 1. register outside the site's window
    zone = (np.abs(mx) <= Hw + REG_ZONE_GROW_MM) & (np.abs(my) <= Hw + REG_ZONE_GROW_MM)
    reg_w = weight * (~zone)
    reg = register(ref, post, reg_w)
    reg_out = {k2: reg.get(k2) for k2 in ("ok", "why", "du", "dv", "gain", "offset", "sigma_dn", "rms_dn", "n_used",
                                         "peak", "ratio", "textured", "shift_se_px", "noise_dn", "structure", "converged")}
    if not reg["ok"]:
        return _result(part, spec, T, "unknown", "registration_failed", registration=reg_out,
                       notes=["the reference could not be registered onto the new picture: %s" % reg.get("why")])
    sigma_d = reg["sigma_dn"]
    if sigma_d is None or sigma_d <= 0:
        return _result(part, spec, T, "unknown", "registration_failed", registration=reg_out)
    sigma_d = max(float(sigma_d), 0.5)
    D, ok_d, Rg = difference(ref, post, reg)
    weight = weight * ok_d
    gy_, gx_ = np.gradient(Rg)
    G = (gx_.astype(np.float32), gy_.astype(np.float32))

    # 2. fit the site, then the decoys with the same machinery
    site_win = _window(D, Rg, G, weight, mx, my, (0.0, 0.0), Hw)
    fit = _fit_chip(site_win, spec, sigma0, px_mm, (0.0, 0.0), math.radians(phi_exp), r_site)
    if fit is None:
        return _result(part, spec, T, "unknown", "crop_too_small", registration=reg_out,
                       notes=["fewer than %d %% of the window's pixels are usable" % int(100 * VALID_FRAC_MIN)])
    rss0 = _null_rss(site_win)
    z_site = max(0.0, (rss0 - fit["rss"]) / (sigma_d * sigma_d))
    c_site, colours = _contrast(site_win, fit)

    z_decoys = []
    e_decoys = []
    for ang in DECOY_ANGLES_DEG:
        # on the square ring: far enough out in every direction that the decoy's window clears the site's
        cx, cy = decoy_centre_mm(L, ang)
        dw = _window(D, Rg, G, weight, mx, my, (cx, cy), Hd)
        # an empty place must be wholly in the picture, wholly weighted (a neighbour's footprint is not empty)
        if dw["n"] < 50 or dw["n"] < 0.8 * dw["n_total"] or dw["n_total"] < 0.8 * (2 * Hd / px_mm) ** 2:
            continue
        df = _fit_chip(dw, spec, sigma0, px_mm, (cx, cy), math.radians(phi_exp), r_decoy, max_iter=15)
        if df is None:
            continue
        z_decoys.append(max(0.0, (_null_rss(dw) - df["rss"]) / (sigma_d * sigma_d)))
        e_decoys.append(_change_energy(dw))
    z_dmax = max(z_decoys) if z_decoys else None
    ratio = None if z_dmax is None else z_site / max(z_dmax, Z_DECOY_FLOOR)

    evidence = {"z": _f(z_site, 1), "decoy_max": _f(z_dmax, 1), "decoys": len(z_decoys), "ratio": _f(ratio, 2),
                "contrast_dn": _f(c_site, 2), "sigma_d_dn": _f(sigma_d, 3),
                "thresholds": {"z": Z_PRESENT, "ratio": RATIO_PRESENT, "absent_ratio": RATIO_ABSENT,
                               "contrast_dn": max(C_PRESENT_DN, C_PRESENT_SIGMA * sigma_d)}}
    c_min = max(C_PRESENT_DN, C_PRESENT_SIGMA * sigma_d)
    if len(z_decoys) < DECOYS_MIN:
        present = None
    elif ratio < RATIO_ABSENT or z_site < 0.25 * Z_PRESENT:
        present = False
    elif ratio >= RATIO_PRESENT and z_site >= Z_PRESENT and c_site >= c_min:
        present = True
    else:
        present = None
    if present is not True:
        verdict, code, checks = judge({"present": present}, T)
        if present is False:
            # nothing of the programmed footprint is there. Is anything? The same window as an empty place's,
            # model-free: a different chip (the wrong reel), a tombstone or a lump of solder changes the picture
            # a great deal more than an empty place does. Still a failure - the reason differs.
            e_site = _change_energy(_window(D, Rg, G, weight, mx, my, (0.0, 0.0), Hd))
            e_dmax = max(e_decoys) if e_decoys else None
            evidence["change_rms_dn"] = _f(e_site, 2)
            evidence["decoy_change_rms_dn"] = _f(e_dmax, 2)
            if e_dmax is not None and e_site >= WRONG_PART_MIN_DN and e_site >= WRONG_PART_RATIO * max(e_dmax, 0.5 * sigma_d):
                code = "wrong_part"
                checks = {"presence": "bad"}
        return _result(part, spec, T, verdict, code, present=present, evidence=evidence, registration=reg_out, checks=checks)

    # 3. the geometry of the part that is there: refit with the edge blur free
    fit = _refine(site_win, spec, fit["th"], px_mm, r_site)
    th = fit["th"]
    half_len = L / 2.0
    cov = _jacobian_cov(site_win, fit["mask_fn"], th, fit["h"], fit["rss"] / max(site_win["n"] - 8, 1) * SIGMA_INFLATE ** 2)
    floor = SIGMA_FLOOR_PX * px_mm
    sx = math.sqrt(max(cov[0, 0], 0.0) + floor * floor)
    sy = math.sqrt(max(cov[1, 1], 0.0) + floor * floor)
    sphi = math.degrees(math.sqrt(max(cov[2, 2], 0.0) + floor * floor) / half_len)
    ex, ey = float(th[0]) + co[0], float(th[1]) + co[1]
    phi_m = wrap(math.degrees(th[2] / half_len), SYM_DEG)
    ang_err = wrap(phi_m - phi_exp, SYM_DEG)
    pos_err = math.hypot(ex, ey)
    # the error's length has the sigma of its larger-variance direction; keep the larger so the guard band is not optimistic
    pos_sigma = max(sx, sy)

    # 4. size: the whole footprint as one rectangle, length and width free
    size_state, size_info = _size_check(site_win, spec, px_mm, th, T["size_rel"])
    evidence["edge_sigma_px"] = _f(float(th[3]) / px_mm, 3)
    evidence["bin"] = binf
    # 5. shape: what the three-slab model leaves unexplained, against the noise
    rms_reg = float(reg["rms_dn"] or 0.0)
    resid_ratio = fit["rss"] / max(site_win["n"] * max(rms_reg, sigma_d) ** 2, 1e-9)
    shape_ok = bool(resid_ratio <= SHAPE_RESIDUAL)
    m = {"present": True, "pos_err_mm": pos_err, "pos_sigma_mm": pos_sigma, "ang_err_deg": ang_err, "ang_sigma_deg": sphi,
         "size": size_state, "shape_ok": shape_ok}
    verdict, code, checks = judge(m, T)
    evidence["residual_ratio"] = _f(resid_ratio, 2)
    return _result(
        part, spec, T, verdict, code, present=True, evidence=evidence, registration=reg_out, checks=checks,
        offset_mm={"x": _f(ex, 4), "y": _f(ey, 4), "r": _f(pos_err, 4), "sigma": _f(pos_sigma, 4),
                   "sigma_x": _f(sx, 4), "sigma_y": _f(sy, 4), "cam": [_f(co[0], 4), _f(co[1], 4)]},
        angle={"measured_deg": _f(phi_m, 3), "expected_deg": _f(phi_exp, 3), "error_deg": _f(ang_err, 3),
               "sigma_deg": _f(sphi, 3), "period_deg": SYM_DEG},
        size=size_info)


def _size_check(win, spec, px, th, size_rel=SIZE_L_REL):
    """Fit the footprint again with its length and width free (same three slabs, same covering model, same
    blur), from the refinement's solution. Returns (state, info): state 'ok' | 'bad' | 'undetermined'. A
    footprint is 'bad' only when the fit knows it well enough AND it is far from nominal; one it cannot size
    is undetermined, which is a review - never a pass."""
    L0, W0 = spec["L"], spec["W"]
    half = L0 / 2.0
    th0 = np.array([th[0], th[1], th[2], th[3], L0, W0], dtype=np.float64)
    lo = np.array([th[0] - 0.3, th[1] - 0.3, th[2] - 0.5 * half, EDGE_SIGMA_MIN_PX * px, 0.4 * L0, 0.4 * W0])
    hi = np.array([th[0] + 0.3, th[1] + 0.3, th[2] + 0.5 * half, EDGE_SIGMA_MAX_PX * px, 2.2 * L0, 2.2 * W0])
    h = np.array([0.1 * px] * 4 + [0.2 * px] * 2)

    def mfn(t):
        return _chip_masks(win, t, spec, free_size=True)
    try:
        f = _lm(win, mfn, th0, h, lo, hi, max_iter=40)
        cov = _jacobian_cov(win, mfn, f["th"], h, f["rss"] / max(win["n"] - 10, 1) * SIGMA_INFLATE ** 2)
    except np.linalg.LinAlgError:
        return "undetermined", None
    Lf, Wf = float(f["th"][4]), float(f["th"][5])
    sL, sW = math.sqrt(max(cov[4, 4], 0.0)), math.sqrt(max(cov[5, 5], 0.0))
    info = {"len_mm": _f(Lf, 4), "wid_mm": _f(Wf, 4), "sigma_len_mm": _f(sL, 4), "sigma_wid_mm": _f(sW, 4),
            "len_nominal_mm": L0, "wid_nominal_mm": W0}
    known_L = sL <= SIZE_SIGMA_L_REL * L0
    known_W = sW <= SIZE_SIGMA_W_REL * W0
    bad = (known_L and abs(Lf - L0) > size_rel * L0 + K_GUARD * sL) or \
          (known_W and abs(Wf - W0) > SIZE_W_REL_FACTOR * size_rel * W0 + K_GUARD * sW)
    if bad:
        return "bad", info
    if known_L and known_W:
        return "ok", info
    return "undetermined", info


# =======================================================================================
# 5. The board
# =======================================================================================

def convention_hint(results, min_n=5, frac=0.7, window_deg=20.0):
    """If most measured angles are ~90 degrees off the program, the long-axis convention (axis0_deg) is
    probably 90 rather than 0. Returns {suspect: bool, n, near90} - a hint to the operator, never a verdict."""
    errs = []
    for r in results or ():
        a = (r or {}).get("angle")
        if isinstance(a, dict) and a.get("error_deg") is not None:
            errs.append(abs(float(a["error_deg"])))
    n = len(errs)
    near = sum(1 for e in errs if abs(e - 90.0) <= window_deg)
    return {"suspect": bool(n >= min_n and near >= frac * n), "n": n, "near90": near}


def board_verdict(results, expected=None):
    """The board's verdict from its parts: 'accept' only when every expected part passed, 'reject' when any
    failed, otherwise 'review'.

    results: per-part results (verdict, ref, k). expected: [{ref, k}] every part that should have been
    inspected (None: the results themselves). A part that is expected and has no result, or whose
    result is not pass / fail, keeps the board from being accepted."""
    by = {}
    for r in results or ():
        if isinstance(r, dict):
            by[(r.get("ref"), r.get("k"))] = r
    exp = [(e.get("ref"), e.get("k")) for e in expected] if expected is not None else list(by)
    passed, failed, unknown, missing = [], [], [], []
    for key in exp:
        r = by.get(key)
        if r is None:
            missing.append({"ref": key[0], "k": key[1]})
            continue
        v = r.get("verdict")
        row = {"ref": key[0], "k": key[1], "code": r.get("code")}
        if v == "pass":
            passed.append(row)
        elif v == "fail":
            failed.append(row)
        else:
            unknown.append(row)
    extra = [{"ref": k2[0], "k": k2[1]} for k2 in by if expected is not None and k2 not in set(exp)]
    if failed:
        verdict = "reject"
    elif exp and not unknown and not missing:
        verdict = "accept"
    else:
        verdict = "review"
    return {"schema": SCHEMA, "verdict": verdict,
            "counts": {"expected": len(exp), "pass": len(passed), "fail": len(failed), "unknown": len(unknown),
                       "not_inspected": len(missing)},
            "failed": failed, "unknown": unknown, "not_inspected": missing, "unexpected": extra,
            "convention": convention_hint([by[k2] for k2 in exp if k2 in by])}
