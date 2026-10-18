"""
Synthetic images for scripts/test_vision_core.py. Test only - nothing on the machine imports it.

numpy only. Every shape is rendered at ss x ss supersampling and reduced by a reshape-mean, so
a pixel's value is the shape's area coverage to 1/ss^2: no cv2.resize, no cv2.circle, nothing
whose own rounding could hide (or invent) a centroid bias. Defocus is a separable numpy
Gaussian. Noise comes from numpy's seeded generator, so a failing run can be replayed.

  dot plates   scale, rotation, mirror, k1 radial distortion, polarity, vignette, defocus,
               dust, noise                                   -> render_dots
  nozzle tips  disc or ring (dark bore), either polarity      -> tip_shapes + render_scene
  chips        body, two terminals, the tip ring visible round them; tombstones; two parts
                                                             -> chip_shapes + render_scene
"""
import math

import numpy as np


def rot(deg):
    t = math.radians(deg)
    return np.array([[math.cos(t), -math.sin(t)], [math.sin(t), math.cos(t)]])


def cam_matrix(um_per_px, rot_deg=0.0, mirror=False, aniso=1.0):
    """Plate mm per image px at the centre: R(rot) . diag(s, s.aniso) [. diag(1, -1)]."""
    s = um_per_px / 1000.0
    M = rot(rot_deg) @ np.diag([s, s * aniso])
    if mirror:
        M = M @ np.diag([1.0, -1.0])
    return M


def gaussian_blur(img, sigma):
    """Separable Gaussian, edge-replicated. float32 in, float32 out; anything else in, float64
    out. (Large frames stay float32 so a 3072x2048 render does not allocate 50 MB per step.)"""
    a = np.asarray(img)
    if a.dtype != np.float32:
        a = a.astype(np.float64)
    if not sigma or sigma <= 0:
        return a.copy()
    r = int(math.ceil(3.5 * sigma))
    x = np.arange(-r, r + 1, dtype=np.float64)
    k = np.exp(-0.5 * (x / sigma) ** 2)
    k /= k.sum()
    tmp = np.empty_like(a)
    for axis in (0, 1):
        pad = [(0, 0), (0, 0)]
        pad[axis] = (r, r)
        p = np.pad(a, pad, mode="edge")
        out = np.zeros_like(a)
        n = a.shape[axis]
        for i, w in enumerate(k):
            sl = p[i:i + n, :] if axis == 0 else p[:, i:i + n]
            np.multiply(sl, a.dtype.type(w), out=tmp)
            out += tmp
        del p
        a = out
    return a


def downscale(img, f):
    """Integer downscale by block mean - how a preview of the frame is made."""
    a = np.asarray(img, dtype=np.float64)
    H, W = a.shape
    a = a[:H - H % f, :W - W % f]
    return a.reshape(H // f, f, W // f, f).mean(axis=(1, 3))


def to_u8(img, noise=0.0, seed=0):
    """Add seeded Gaussian noise (DN), round, clip to 0..255."""
    a = np.array(img, dtype=np.float32)
    if noise:
        n = np.random.default_rng(seed).standard_normal(a.shape, dtype=np.float32)
        n *= np.float32(noise)
        a += n
        del n
    np.rint(a, out=a)
    np.clip(a, 0, 255, out=a)
    return a.astype(np.uint8)


# ---------------------------------------------------------------- dot plates
def dot_grid(W, H, M_mm_per_px, T, k1=0.0, pitch=1.0, plate_half=None, n=None, margin=20):
    """Dot centres in px. Plate point Q = (I, J).pitch maps to px = c + d(M^-1 (Q - T)), where d
    is radial distortion r(1 + k1 |r|^2 / s^2), s = max(W, H)/2, and T is the plate point on
    the image-centre ray. plate_half limits |I|, |J| (the physical plate). Returns (IJ, px)."""
    M = np.asarray(M_mm_per_px, dtype=np.float64)
    Minv = np.linalg.inv(M)
    c = np.array([(W - 1) / 2.0, (H - 1) / 2.0])
    s = max(W, H) / 2.0
    T = np.asarray(T, dtype=np.float64)
    if n is None:
        reach = (math.hypot(W, H) / 2.0 + margin) * float(np.linalg.svd(M, compute_uv=False)[0]) * (1 + abs(k1)) + 2 * pitch
        n = int(math.ceil((np.abs(T).max() + reach) / pitch))
    I, Jg = np.meshgrid(np.arange(-n, n + 1), np.arange(-n, n + 1), indexing="ij")
    IJ = np.column_stack([I.ravel(), Jg.ravel()])
    if plate_half is not None:
        IJ = IJ[(np.abs(IJ) <= plate_half).all(axis=1)]
    r = (IJ * pitch - T) @ Minv.T
    rr = (r ** 2).sum(axis=1, keepdims=True) / (s * s)
    px = c + r * (1.0 + k1 * rr)
    ok = (px[:, 0] > -margin) & (px[:, 0] < W + margin) & (px[:, 1] > -margin) & (px[:, 1] < H + margin)
    return IJ[ok], px[ok]


def disc_coverage(W, H, px, rad_px, ss=4, cov=None):
    """Area coverage (0..1) of discs of radius rad_px centred at px (Nx2), by ss x ss
    supersampling of each disc's own stencil, added into cov (float32 H x W). Overlaps add
    (clip afterwards if they can)."""
    P = np.asarray(px, dtype=np.float64).reshape(-1, 2)
    if cov is None:
        cov = np.zeros((H, W), dtype=np.float32)
    R = int(math.ceil(rad_px)) + 1
    m = 2 * R + 1
    off = (np.arange(m * ss) + 0.5) / ss - 0.5 - R
    chunk = max(1, int(3e6 // (m * ss) ** 2))
    flat = cov.reshape(-1)
    lin = np.arange(m) - R
    for i0 in range(0, len(P), chunk):
        Q = P[i0:i0 + chunk]
        iu = np.rint(Q[:, 0]).astype(np.int64)
        iv = np.rint(Q[:, 1]).astype(np.int64)
        ax = off[None, :] + (iu - Q[:, 0])[:, None]
        ay = off[None, :] + (iv - Q[:, 1])[:, None]
        inside = (ax[:, None, :] ** 2 + ay[:, :, None] ** 2) <= rad_px * rad_px
        c = inside.reshape(len(Q), m, ss, m, ss).mean(axis=(2, 4))
        rows = iv[:, None] + lin[None, :]
        cols = iu[:, None] + lin[None, :]
        ok = ((rows >= 0) & (rows < H))[:, :, None] & ((cols >= 0) & (cols < W))[:, None, :]
        idx = rows[:, :, None] * W + cols[:, None, :]
        np.add.at(flat, idx[ok], c[ok].astype(np.float32))
    return cov


def render_dots(W, H, M_mm_per_px, T, k1=0.0, pitch=1.0, dot_mm=0.5, polarity="bright", fg=210.0, bg=35.0,
                vignette=0.0, defocus=1.0, dust=0, noise=3.0, plate_half=None, ss=4, seed=0):
    """A glass dot plate as the top camera sees it. Returns (uint8 image, IJ, px of every
    rendered dot centre). polarity "dark" swaps the levels (dark dots on a bright field)."""
    IJ, px = dot_grid(W, H, M_mm_per_px, T, k1, pitch, plate_half)
    s_mm = float(math.sqrt(abs(np.linalg.det(np.asarray(M_mm_per_px)))))
    rad = dot_mm / 2.0 / s_mm
    lo, hi = (bg, fg) if polarity == "bright" else (fg, bg)
    img = disc_coverage(W, H, px, rad, ss)
    np.clip(img, 0.0, 1.0, out=img)
    img *= np.float32(hi - lo)
    img += np.float32(lo)
    rng = np.random.default_rng(seed + 1)
    for _ in range(int(dust)):
        p = np.array([rng.uniform(0, W), rng.uniform(0, H)])
        r = rng.uniform(2.0, 9.0)
        # composite the speck over whatever is under it, inside its own small window
        x0, y0 = max(0, int(p[0] - r) - 2), max(0, int(p[1] - r) - 2)
        x1, y1 = min(W, int(p[0] + r) + 3), min(H, int(p[1] + r) + 3)
        if x1 <= x0 or y1 <= y0:
            continue
        c = np.clip(disc_coverage(x1 - x0, y1 - y0, (p - (x0, y0))[None, :], r, ss), 0.0, 1.0)
        img[y0:y1, x0:x1] = img[y0:y1, x0:x1] * (1.0 - c) + np.float32(220.0) * c
    if defocus:
        img = gaussian_blur(img, defocus)
    if vignette:
        xx = np.arange(W, dtype=np.float32)[None, :]
        yy = np.arange(H, dtype=np.float32)[:, None]
        r2 = ((xx - W / 2.0) ** 2 + (yy - H / 2.0) ** 2) / np.float32((W / 2.0) ** 2)
        r2 *= np.float32(-vignette)
        r2 += np.float32(1.0)
        img *= r2
        del r2
        img += np.float32(20.0 * vignette) * (xx / np.float32(W))
    return to_u8(img, noise, seed), IJ, px


# ---------------------------------------------------------------- tips and chips
def tip_shapes(centre_mm, od=0.40, bore=0.15, level=80.0):
    """A nozzle tip end-on: a disc of diameter od, with a dark bore of diameter `bore` (0 for a
    plain disc). The bore is drawn at the background level by render_scene."""
    return [("disc", float(centre_mm[0]), float(centre_mm[1]), od / 2.0, bore / 2.0, float(level))]


def chip_shapes(centre_mm, ang_deg, L=0.60, W=0.30, term=0.15, body=120.0, term_level=235.0):
    """A two-terminal chip from below: the body, then the two terminal bands over it."""
    cx, cy = float(centre_mm[0]), float(centre_mm[1])
    return [("rect", cx, cy, float(ang_deg), L, W, 0.0, L / 2.0, float(body)),
            ("rect", cx, cy, float(ang_deg), L, W, L / 2.0 - term, L / 2.0, float(term_level))]


def tombstone_shapes(centre_mm, ang_deg, W=0.30, T=0.23, level=235.0):
    """A chip standing on one end: the camera sees one terminal's end face, W x T."""
    return [("rect", float(centre_mm[0]), float(centre_mm[1]), float(ang_deg), W, T, 0.0, W / 2.0, float(level))]


def _extent(sh):
    if sh[0] == "disc":
        return sh[1], sh[2], sh[3]
    return sh[1], sh[2], 0.5 * math.hypot(sh[4], sh[5])


def render_scene(W, H, J_px_per_mm, ref_px, shapes, bg=25.0, noise=3.0, blur=0.8, ss=4, seed=0):
    """Machine-mm shapes, drawn in order (later ones occlude earlier ones), seen by a camera
    whose image moves by J px per mm: px = ref_px + J . m. Returns uint8."""
    J = np.asarray(J_px_per_mm, dtype=np.float64)
    Ji = np.linalg.inv(J)
    ref = np.asarray(ref_px, dtype=np.float64)
    smax = float(np.linalg.svd(J, compute_uv=False)[0])
    pad = int(math.ceil(4 * blur)) + 3
    x0, y0, x1, y1 = W, H, 0, 0
    for sh in shapes:
        cx, cy, r = _extent(sh)
        p = ref + J @ np.array([cx, cy])
        rp = r * smax
        x0, y0 = min(x0, int(math.floor(p[0] - rp)) - pad), min(y0, int(math.floor(p[1] - rp)) - pad)
        x1, y1 = max(x1, int(math.ceil(p[0] + rp)) + pad + 1), max(y1, int(math.ceil(p[1] + rp)) + pad + 1)
    img = np.full((H, W), float(bg))
    x0, y0, x1, y1 = max(0, x0), max(0, y0), min(W, x1), min(H, y1)
    if shapes and x1 > x0 and y1 > y0:
        bw, bh = x1 - x0, y1 - y0
        du = (x0 + (np.arange(bw * ss) + 0.5) / ss - 0.5 - ref[0])[None, :]
        dv = (y0 + (np.arange(bh * ss) + 0.5) / ss - 0.5 - ref[1])[:, None]
        mx = Ji[0, 0] * du + Ji[0, 1] * dv
        my = Ji[1, 0] * du + Ji[1, 1] * dv
        val = np.full(mx.shape, float(bg))
        for sh in shapes:
            if sh[0] == "disc":
                _, cx, cy, ro, ri, lev = sh
                d2 = (mx - cx) ** 2 + (my - cy) ** 2
                val[d2 <= ro * ro] = lev
                if ri > 0:
                    val[d2 < ri * ri] = bg
            else:
                _, cx, cy, ang, L, Wd, a_lo, a_hi, lev = sh
                t = math.radians(ang)
                dx, dy = mx - cx, my - cy
                a = np.abs(math.cos(t) * dx + math.sin(t) * dy)
                b = np.abs(-math.sin(t) * dx + math.cos(t) * dy)
                val[(a <= L / 2.0) & (b <= Wd / 2.0) & (a >= a_lo) & (a <= a_hi)] = lev
        patch = val.reshape(bh, ss, bw, ss).mean(axis=(1, 3))
        img[y0:y1, x0:x1] = gaussian_blur(patch, blur) if blur else patch
    return to_u8(img, noise, seed)
