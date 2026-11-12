"""
Synthetic images for scripts/test_vision_core.py. Test only - nothing on the machine imports it.

numpy only. Every shape is rendered at ss x ss supersampling and reduced by a reshape-mean, so
a pixel's value is the shape's area coverage to 1/ss^2: no cv2.resize, no cv2.circle, nothing
whose own rounding could hide (or invent) a centroid bias. Defocus is a separable numpy
Gaussian. Noise comes from numpy's seeded generator, so a failing run can be replayed.

  dot plates   scale, rotation, mirror, k1 radial distortion, polarity, vignette, defocus,
               dust, noise, centroid noise, the plate's printed frame, dot-sized features
               round the plate                               -> render_dots, HC9_36_1_5
  nozzle tips  disc or ring (dark bore), either polarity      -> tip_shapes + render_scene
  chips        body, two terminals, the tip ring visible round them; tombstones; two parts
                                                             -> chip_shapes + render_scene
  the machine  gantry, Z, R, lamps, the plate and the nozzle tips, rendered into the two
               cameras for the calibration-session tests (scripts/test_camera_v2.py)
                                                             -> FakeRig
"""
import math
import threading
import time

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
# The plate hamed was told to buy (plan0201-steps, "Plate chosen", 2026-10-19): DEVision
# HC9-36-1.5, 9 x 9 chrome dots of 1.5 mm at a 3.0 mm pitch (centres over 24 x 24 mm) on 36 x 36
# mm clear glass, pitch accuracy +-0.5 um, inside a printed frame with one corner chamfered. The
# dots are the seller's figures. The frame's size, line width and chamfer are NOT: no drawing was
# supplied, so they are a guess (centreline +-15 mm, between the dots' edge at 12.75 mm and the
# glass edge at 18, a 0.3 mm line, 3 mm chamfer) - there to show that a frame in view is never
# taken for a dot, not to model this plate's frame.
HC9_36_1_5 = {"pitch": 3.0, "dot_mm": 1.5, "plate_half": 4, "frame": (15.0, 0.3, 3.0)}


def corner_k1(W, H, frac):
    """The k1 of dot_grid's radial model that moves the image's corners by frac of their radius
    (frac < 0: barrel, the corners pulled in)."""
    s = max(W, H) / 2.0
    return frac / ((W - 1) ** 2 / 4.0 + (H - 1) ** 2 / 4.0) * s * s


def plate_px(W, H, M_mm_per_px, T, k1, Q):
    """Where plate points Q (Nx2, plate mm) appear: px = c + d(M^-1 (Q - T)), d the radial
    distortion r(1 + k1 |r|^2 / s^2), s = max(W, H)/2, T the plate point on the image-centre ray."""
    Minv = np.linalg.inv(np.asarray(M_mm_per_px, dtype=np.float64))
    c = np.array([(W - 1) / 2.0, (H - 1) / 2.0])
    s = max(W, H) / 2.0
    r = (np.asarray(Q, dtype=np.float64).reshape(-1, 2) - np.asarray(T, dtype=np.float64)) @ Minv.T
    rr = (r ** 2).sum(axis=1, keepdims=True) / (s * s)
    return c + r * (1.0 + k1 * rr)


def dot_grid(W, H, M_mm_per_px, T, k1=0.0, pitch=1.0, plate_half=None, n=None, margin=20):
    """Dot centres in px. Plate point Q = (I, J).pitch maps to px = c + d(M^-1 (Q - T)), where d
    is radial distortion r(1 + k1 |r|^2 / s^2), s = max(W, H)/2, and T is the plate point on
    the image-centre ray. plate_half limits |I|, |J| (the physical plate). Returns (IJ, px)."""
    M = np.asarray(M_mm_per_px, dtype=np.float64)
    T = np.asarray(T, dtype=np.float64)
    if n is None:
        reach = (math.hypot(W, H) / 2.0 + margin) * float(np.linalg.svd(M, compute_uv=False)[0]) * (1 + abs(k1)) + 2 * pitch
        n = int(math.ceil((np.abs(T).max() + reach) / pitch))
    I, Jg = np.meshgrid(np.arange(-n, n + 1), np.arange(-n, n + 1), indexing="ij")
    IJ = np.column_stack([I.ravel(), Jg.ravel()])
    if plate_half is not None:
        IJ = IJ[(np.abs(IJ) <= plate_half).all(axis=1)]
    px = plate_px(W, H, M, T, k1, IJ * pitch)
    ok = (px[:, 0] > -margin) & (px[:, 0] < W + margin) & (px[:, 1] > -margin) & (px[:, 1] < H + margin)
    return IJ[ok], px[ok]


def frame_line(half, width, chamfer):
    """Plate-mm centreline samples of a square frame of half-size `half` whose (+I, +J) corner is
    cut by `chamfer`, a third of the line width apart: drawn as overlapping discs of the line's
    width, it is a solid band."""
    corners = [(-half, -half), (half, -half), (half, half - chamfer), (half - chamfer, half), (-half, half)]
    step = width / 3.0
    pts = []
    for a, b in zip(corners, corners[1:] + corners[:1]):
        a, b = np.asarray(a, dtype=np.float64), np.asarray(b, dtype=np.float64)
        n = max(1, int(math.ceil(float(np.hypot(*(b - a))) / step)))
        pts.append(a + (np.arange(n) / float(n))[:, None] * (b - a))
    return np.vstack(pts)


def clutter_points(n, reach_mm, keep_out_mm, seed=12345):
    """Plate-mm centres of n dot-sized features scattered over +-reach_mm of the surface a plate
    rests on, none within keep_out_mm of the plate's middle in either axis (the glass): tapped
    holes, screw heads or a board's pads round a plate smaller than the field. Seeded, and fixed
    to the plate (they move with it, as the glass does)."""
    q = np.random.default_rng(seed).uniform(-reach_mm, reach_mm, (int(n), 2))
    return q[np.abs(q).max(axis=1) > keep_out_mm]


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
                vignette=0.0, defocus=1.0, dust=0, noise=3.0, plate_half=None, ss=4, seed=0, centroid_noise_px=0.0,
                frame=None, clutter=None):
    """A glass dot plate as the top camera sees it. Returns (uint8 image, IJ, px of every
    rendered dot centre). polarity "dark" swaps the levels (dark dots on a bright field).

    centroid_noise_px: each dot is drawn that far (Gaussian, per axis, seeded) from where the
    plate puts it - the centroid scatter a real sensor and a real chrome edge add, which this
    renderer's pixel noise alone leaves at about 0.01 px rms on a dot 94 px across (noise 2,
    ss 2, measured). The px returned are where the dots were drawn.
    frame: (half_mm, width_mm, chamfer_mm), the plate's printed frame (frame_line), drawn in the
    dots' level.
    clutter: (n, reach_mm, keep_out_mm, dot_mm), dot-sized features round the plate
    (clutter_points), drawn in the dots' level and not returned: what the session must not take
    for plate dots."""
    IJ, px = dot_grid(W, H, M_mm_per_px, T, k1, pitch, plate_half)
    if centroid_noise_px:
        px = px + np.random.default_rng(seed + 2).normal(0.0, float(centroid_noise_px), px.shape)
    s_mm = float(math.sqrt(abs(np.linalg.det(np.asarray(M_mm_per_px)))))
    rad = dot_mm / 2.0 / s_mm
    lo, hi = (bg, fg) if polarity == "bright" else (fg, bg)
    img = disc_coverage(W, H, px, rad, ss)
    if frame is not None:
        half, width, chamfer = (float(v) for v in frame)
        fpx = plate_px(W, H, M_mm_per_px, T, k1, frame_line(half, width, chamfer))
        fr = width / 2.0 / s_mm
        on = (fpx[:, 0] > -fr - 2) & (fpx[:, 0] < W + fr + 2) & (fpx[:, 1] > -fr - 2) & (fpx[:, 1] < H + fr + 2)
        disc_coverage(W, H, fpx[on], fr, ss, cov=img)
    if clutter is not None:
        n, reach, keep_out, c_mm = clutter
        cpx = plate_px(W, H, M_mm_per_px, T, k1, clutter_points(n, reach, keep_out))
        cr = float(c_mm) / 2.0 / s_mm
        on = (cpx[:, 0] > -cr - 2) & (cpx[:, 0] < W + cr + 2) & (cpx[:, 1] > -cr - 2) & (cpx[:, 1] < H + cr + 2)
        disc_coverage(W, H, cpx[on], cr, ss, cov=img)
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


def render_scene(W, H, J_px_per_mm, ref_px, shapes, bg=25.0, noise=3.0, blur=0.8, ss=4, seed=0, raw=False):
    """Machine-mm shapes, drawn in order (later ones occlude earlier ones), seen by a camera
    whose image moves by J px per mm: px = ref_px + J . m. Returns uint8 - or, with raw, the
    float image before noise and rounding (for composing shapes rendered at different blurs)."""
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
    return img if raw else to_u8(img, noise, seed)


# ---------------------------------------------------------------- a simulated machine
class FakeRig:
    """A simulated machine for the calibration-session tests (scripts/test_camera_v2.py, plan0201
    commit C4). Test only: it opens nothing and sends nothing.

    It plays the PS server and the two cameras. apply(op) executes one op of a session plan the
    way the console page does through the server: a moveto is refused outside the soft limits
    and otherwise quantised to whole pulses (status() reports the commanded pulses / ppm to 1 um,
    as /api/status does); z and r are recorded as commanded; light switches a lamp; wait and ask
    are only logged. The PHYSICAL gantry is the commanded one plus pose_noise_mm of seeded
    scatter per move, and every frame is rendered from the physical state:

      top     the glass dot plate, lit by the upper lamp. The plate point on the image-centre ray
              is T = t0 + A (g - g_ref): A = plate mm per commanded mm (the plate's rotation and
              the gantry's scale and squareness), g_ref the pose the rig was set up at. Drawn
              through Mcam (plate mm per px at the centre) with radial distortion k1.
      bottom  the nozzle tips, lit by the lower lamp. Nozzle n's tip sits at machine mm
              m = (g - g_ref) + off_n + runout_n (turned by R at k_r steps per degree) and is seen
              at px = p_ref + J m; it is drawn while its Z is within depth_mm of its focus, blurred
              by blur + defocus_px_per_mm x |Z - focus| px (0 by default: sharp at any Z in the
              depth, as before commit C6). Z is the commanded height, unless freeze_z() has
              made the head board stop executing Z: the status keeps reporting what was sent.
              R is the commanded angle, unless freeze_r() has made it stop turning a nozzle (a
              dead or ignored R command): the frozen nozzle keeps the angle it had, and r_steps
              keeps reporting what was sent.
      part    (C7, set_part) a two-terminal chip held on nozzle n: its centre is the nozzle's axis
              (the tip without runout) plus rot(turned) . v, where v is its offset at the R angle it
              was set at and turned = (steps - base) / k_r; its angle is the set one plus turned.
              It is drawn while |Z - (focus - T)| <= its depth, at the bottom camera's blur, and
              occludes the tip. set_part(..., slip=(k, dv)) moves the part by dv (machine mm) once
              the k-th R datagram to that nozzle has been applied - a part that slid on the tip.

    start(publish) runs one producer per camera that hands the frame on show to
    publish(cam, img, frame_num) at fps. apply() re-renders before it returns, so a frame handed
    over after that shows the new state - which frames count is the slot's business
    (FrameSlot.fresh drops the one in flight). log lists every op applied, with its outcome."""

    def __init__(self, x=300.0, y=250.0, ppm=500.0, limits=None, pose_noise_mm=0.0, seed=0, datum_id="rigdatum0001",
                 nozzle_count=12, z_ppm=100.0, datum_event_id=None):
        self.ppm = float(ppm)
        self.pulses = [int(round(x * self.ppm)), int(round(y * self.ppm))]
        self.g_ref = np.array([self.pulses[0] / self.ppm, self.pulses[1] / self.ppm])
        self.phys = self.g_ref.copy()
        self.pose_noise_mm = float(pose_noise_mm)
        self.rng = np.random.default_rng(seed)
        self.limits = dict(limits or {"x_min_safe_mm": 20.0, "x_max_safe_mm": 660.0, "y_min_safe_mm": 20.0,
                                      "y_max_safe_mm": 500.0, "pulses_per_mm_x": self.ppm, "pulses_per_mm_y": self.ppm})
        self.datum_id = datum_id
        # P1: the server's datum_event_id (new for every datum taken, even when a home-switch datum keeps its frame id). None (the default)
        # leaves it out of status(), as an older server does: a session then judges continuity by datum_id.
        self.datum_event_id = datum_event_id
        self.nozzle_count = int(nozzle_count)
        self.z_ppm = float(z_ppm)
        self.z = {n: 0.0 for n in range(1, self.nozzle_count + 1)}      # commanded mm down
        self.z_phys = None          # freeze_z(): the heights the nozzles really stay at
        self.r_frozen = {}          # freeze_r(): {nozzle: the R steps it stays at}
        self.r = {n: 0 for n in range(1, self.nozzle_count + 1)}        # commanded steps, cumulative
        self.r_ops = {n: 0 for n in range(1, self.nozzle_count + 1)}    # R datagrams applied (slip trigger)
        self.part = {}              # set_part(): {nozzle: the held part's model}
        self.z_homed = True
        self.z_unhomed = []
        self.lights = {"upper": 0, "lower": 0}
        self.drop = set()           # op indices (i) the rig loses, like a datagram that never arrives
        self.log = []
        self.top = self.bottom = None
        self.frames = {"top": None, "bottom": None}
        self.renders = {"top": 0, "bottom": 0}
        self.lock = threading.Lock()
        self._threads, self._stop = [], [False]

    # --- the cameras -------------------------------------------------------------------
    def set_top(self, W, H, um_per_px=16.0, rot_deg=181.3, mirror=False, A=None, t0=(0.237, -0.411), k1=2e-3,
                pitch=1.0, dot_mm=0.5, plate_half=25, noise=2.0, defocus=1.0, ss=2, polarity="bright", fps=30.0,
                centroid_noise_px=0.0, frame=None, clutter=None):
        """The top camera and the plate under it. The defaults are a dense plate (1 mm pitch, 51 x
        51 dots); **HC9_36_1_5 gives the plate bought for the machine. centroid_noise_px, frame and
        clutter (what the plate rests on): render_dots."""
        self.top = {"W": int(W), "H": int(H), "M": cam_matrix(um_per_px, rot_deg, mirror),
                    "A": np.eye(2) if A is None else np.asarray(A, dtype=np.float64), "t0": np.asarray(t0, dtype=np.float64),
                    "k1": float(k1), "pitch": float(pitch), "dot_mm": float(dot_mm), "plate_half": plate_half,
                    "noise": float(noise), "defocus": float(defocus), "ss": int(ss), "polarity": polarity, "fps": float(fps),
                    "centroid_noise_px": float(centroid_noise_px), "frame": frame, "clutter": clutter}
        self._render("top")

    def set_bottom(self, W, H, J, p_ref, offsets=None, focus_mm=6.0, depth_mm=0.15, runout_mm=None, k_r=17.778,
                   od=0.40, bore=0.15, level=180.0, bg=30.0, noise=2.0, blur=0.8, ss=2, fps=30.0, defocus_px_per_mm=0.0):
        """The bottom camera and the nozzle tips over it. offsets {n: machine mm of nozzle n's
        axis}; focus_mm one depth for all, or {n: depth}; runout_mm {n: the tip's offset from its
        axis at R = 0}; defocus_px_per_mm the blur a tip gains per mm away from its focus."""
        offsets = offsets or {1: (0.0, 0.0)}
        self.bottom = {"W": int(W), "H": int(H), "J": np.asarray(J, dtype=np.float64),
                       "p_ref": np.asarray(p_ref, dtype=np.float64),
                       "off": {int(n): np.asarray(v, dtype=np.float64) for n, v in offsets.items()},
                       "focus": {int(n): float(focus_mm) for n in offsets} if not isinstance(focus_mm, dict)
                       else {int(n): float(v) for n, v in focus_mm.items()},
                       "runout": {int(n): np.asarray(v, dtype=np.float64) for n, v in (runout_mm or {}).items()},
                       "depth": float(depth_mm), "k_r": float(k_r), "od": float(od), "bore": float(bore),
                       "level": float(level), "bg": float(bg), "noise": float(noise), "blur": float(blur),
                       "ss": int(ss), "fps": float(fps), "defocus": float(defocus_px_per_mm)}
        self._render("bottom")

    def freeze_z(self):
        """The head board stops executing Z (a lost datagram, a board that hangs): every nozzle
        stays where it is now, while z - what the status reports - keeps following the commands."""
        with self.lock:
            self.z_phys = dict(self.z)
        self._render("bottom")

    def freeze_r(self, nozzles=None):
        """The head board stops turning R for the listed nozzles (all of them when none is given):
        each keeps the angle it has now, while r - what the status reports - keeps following the
        commands. A nozzle that does not turn its tip describes no circle about its axis."""
        with self.lock:
            for n in (sorted(self.r) if nozzles is None else nozzles):
                self.r_frozen[int(n)] = self.r[int(n)]
        self._render("bottom")

    def set_part(self, n, v0_mm=(0.0, 0.0), theta0_deg=0.0, T_mm=0.23, L=0.60, W=0.30, term=0.15, body=120.0,
                 term_level=235.0, depth_mm=0.15, tombstone=False, slip=None):
        """A two-terminal chip (0201 by default) held on nozzle n, set at the R angle the nozzle has
        now. v0_mm: its centre's offset from the nozzle axis at that angle; theta0_deg its machine
        angle there; T_mm the part's thickness (the nozzle's focus less T is where it sits in focus);
        depth_mm how far from that height it still reads sharp. tombstone: the chip on one end (the
        camera sees one terminal). slip: None, or (k, (dx, dy)) - after the k-th R datagram to this
        nozzle, the part moves by (dx, dy) mm on the tip."""
        with self.lock:
            self.part[int(n)] = {"v0": np.asarray(v0_mm, dtype=np.float64), "theta0": float(theta0_deg),
                                 "base": int(self.r[int(n)]), "T": float(T_mm), "L": float(L), "W": float(W),
                                 "term": float(term), "body": float(body), "term_level": float(term_level),
                                 "depth": float(depth_mm), "tombstone": bool(tombstone),
                                 "slip": None if slip is None else (int(slip[0]), np.asarray(slip[1], dtype=np.float64))}
        self._render("bottom")

    def clear_part(self, n):
        """The nozzle lets go: nothing is held."""
        with self.lock:
            self.part.pop(int(n), None)
        self._render("bottom")

    def part_pose(self, n):
        """The held part's machine state now: (centre mm, angle deg), or None when nothing is held.
        The centre is the nozzle axis with the gantry physically where it is, plus rot(turned) . v."""
        pt = self.part.get(int(n))
        if pt is None:
            return None
        steps = self.r_frozen[n] if n in self.r_frozen else self.r[n]
        turned = (steps - pt["base"]) / self.bottom["k_r"]
        axis = np.asarray(self.phys, dtype=np.float64) - self.g_ref + self.bottom["off"][n]
        return axis + rot(turned) @ pt["v0"], pt["theta0"] + turned

    def move_plate(self, dx, dy):
        """The plate slides on the table by (dx, dy) plate mm (a knock; nothing commanded it)."""
        with self.lock:
            self.top["t0"] = self.top["t0"] - np.array([dx, dy], dtype=np.float64)
        self._render("top")

    def top_T(self, g):
        """The plate point on the image-centre ray with the gantry PHYSICALLY at g."""
        return self.top["t0"] + self.top["A"] @ (np.asarray(g, dtype=np.float64) - self.g_ref)

    def top_point_px(self, Q, g):
        """Where plate point Q (plate mm) appears in the top image with the gantry at g (full-res px)."""
        t = self.top
        c = np.array([(t["W"] - 1) / 2.0, (t["H"] - 1) / 2.0])
        s = max(t["W"], t["H"]) / 2.0
        r = np.linalg.solve(t["M"], np.asarray(Q, dtype=np.float64) - self.top_T(g))
        return c + r * (1.0 + t["k1"] * float(r @ r) / (s * s))

    def tip_mm(self, n, g):
        """Nozzle n's tip in the bottom camera's machine mm with the gantry at g."""
        b = self.bottom
        m = np.asarray(g, dtype=np.float64) - self.g_ref + b["off"][n]
        ro = b["runout"].get(n)
        if ro is not None:
            steps = self.r_frozen[n] if n in self.r_frozen else self.r[n]
            m = m + rot(steps / b["k_r"]) @ ro
        return m

    def tip_px(self, n, g):
        """Where nozzle n's tip centre appears in the bottom image with the gantry at g (full-res px)."""
        return self.bottom["p_ref"] + self.bottom["J"] @ self.tip_mm(n, g)

    def _render(self, cam):
        if cam == "top" and self.top is not None:
            t = self.top
            seed = 1000 + self.renders["top"]
            if self.lights["upper"]:
                img, _ij, _px = render_dots(t["W"], t["H"], t["M"], self.top_T(self.phys), k1=t["k1"], pitch=t["pitch"],
                                            dot_mm=t["dot_mm"], polarity=t["polarity"], defocus=t["defocus"],
                                            noise=t["noise"], plate_half=t["plate_half"], ss=t["ss"], seed=seed,
                                            centroid_noise_px=t["centroid_noise_px"], frame=t["frame"],
                                            clutter=t["clutter"])
            else:
                img = to_u8(np.full((t["H"], t["W"]), 12.0, dtype=np.float32), t["noise"], seed)
        elif cam == "bottom" and self.bottom is not None:
            b = self.bottom
            seed = 2000 + self.renders["bottom"]
            groups = {}         # blur -> the tips drawn at it
            zs = self.z if self.z_phys is None else self.z_phys
            if self.lights["lower"]:
                for n in sorted(b["off"]):
                    dz = abs(zs.get(n, 0.0) - b["focus"].get(n, 0.0))
                    if dz <= b["depth"]:
                        blur = round(b["blur"] + b["defocus"] * dz, 6)
                        groups.setdefault(blur, []).extend(
                            tip_shapes(self.tip_mm(n, self.phys), od=b["od"], bore=b["bore"], level=b["level"]))
                for n in sorted(self.part):
                    pt = self.part[n]
                    if n not in b["focus"] or n not in b["off"]:
                        continue
                    dz = abs(zs.get(n, 0.0) - (b["focus"][n] - pt["T"]))
                    if dz > pt["depth"]:
                        continue
                    centre, ang = self.part_pose(n)
                    if pt["tombstone"]:
                        shapes = tombstone_shapes(centre, ang, W=pt["W"], T=pt["T"], level=pt["term_level"])
                    else:
                        shapes = chip_shapes(centre, ang, L=pt["L"], W=pt["W"], term=pt["term"], body=pt["body"],
                                             term_level=pt["term_level"])
                    groups.setdefault(round(b["blur"], 6), []).extend(shapes)
            if len(groups) <= 1:
                blur, shapes = next(iter(groups.items())) if groups else (b["blur"], [])
                img = render_scene(b["W"], b["H"], b["J"], b["p_ref"], shapes, bg=b["bg"], noise=b["noise"], blur=blur,
                                   ss=b["ss"], seed=seed)
            else:
                acc = np.full((b["H"], b["W"]), b["bg"])
                for blur, shapes in groups.items():
                    acc += render_scene(b["W"], b["H"], b["J"], b["p_ref"], shapes, bg=b["bg"], noise=0.0, blur=blur,
                                        ss=b["ss"], seed=seed, raw=True) - b["bg"]
                img = to_u8(acc, b["noise"], seed)
        else:
            return
        with self.lock:
            self.frames[cam] = img
            self.renders[cam] += 1

    # --- the PS server -----------------------------------------------------------------
    def status(self):
        """The /api/status subset a session is sent (plan0201 section 5.1)."""
        st = {"x": round(self.pulses[0] / self.ppm, 3), "y": round(self.pulses[1] / self.ppm, 3),
                "datum_id": self.datum_id, "datum_source": "home",
                "z_homed": self.z_homed, "z_unhomed": list(self.z_unhomed),
                "z_heights": {"z_%d" % n: int(round(mm * self.z_ppm)) for n, mm in self.z.items()},
                "r_steps": {"r_%d" % n: s for n, s in self.r.items()},
                "rotations": {"r_%d" % n: s / 17.778 for n, s in self.r.items()},
                "limits": dict(self.limits), "nozzle_count": self.nozzle_count,
                "z_cfg": {"z_pulses_per_mm": self.z_ppm}, "armed": True}
        if self.datum_event_id is not None:
            st["datum_event_id"] = self.datum_event_id
        return st

    def apply(self, op):
        """Execute one plan op. Returns {ok} or {error} the way the server answers; a measure op
        is the camera's, not the server's, and is refused here."""
        kind, i = op.get("op"), op.get("i")
        if i in self.drop:
            self.log.append((i, kind, "dropped"))
            return {"ok": True}
        if kind == "moveto":
            x, y = float(op["x"]), float(op["y"])
            L = self.limits
            if not (L["x_min_safe_mm"] <= x <= L["x_max_safe_mm"] and L["y_min_safe_mm"] <= y <= L["y_max_safe_mm"]):
                self.log.append((i, kind, "refused"))
                return {"error": "Target outside the soft limits"}
            self.pulses = [int(round(x * self.ppm)), int(round(y * self.ppm))]
            cmd = np.array([self.pulses[0] / self.ppm, self.pulses[1] / self.ppm])
            noise = self.rng.normal(0.0, self.pose_noise_mm, 2) if self.pose_noise_mm else np.zeros(2)
            self.phys = cmd + noise
            self._render("top")
            self._render("bottom")
        elif kind == "z":
            self.z[int(op["nozzle"])] = float(op["mm"])
            self._render("bottom")
        elif kind == "r":
            n = int(op["nozzle"])
            self.r[n] += int(op["steps"])
            self.r_ops[n] += 1
            pt = self.part.get(n)
            if pt is not None and pt["slip"] is not None and self.r_ops[n] == pt["slip"][0]:
                pt["v0"] = pt["v0"] + pt["slip"][1]
            self._render("bottom")
        elif kind == "light":
            self.lights[op["cam"]] = 1 if op.get("state") else 0
            self._render("top" if op["cam"] == "upper" else "bottom")
        elif kind in ("wait", "ask"):
            pass
        else:
            self.log.append((i, kind, "refused"))
            return {"error": "not a server op: %r" % (kind,)}
        self.log.append((i, kind, "ok"))
        return {"ok": True}

    def jog(self, dx, dy):
        """The operator's jog buttons: a relative move through the server, under the same limits."""
        return self.apply({"op": "moveto", "x": self.pulses[0] / self.ppm + dx, "y": self.pulses[1] / self.ppm + dy,
                           "i": "jog"})

    # --- the frame producers -----------------------------------------------------------
    def start(self, publish):
        """One thread per configured camera: publish(cam, img, frame_num) at the camera's fps."""
        self._stop = stop = [False]

        def run(cam, fps):
            k = 0
            while not stop[0]:
                time.sleep(1.0 / fps)
                with self.lock:
                    img = self.frames[cam]
                if img is None:
                    continue
                k += 1
                publish(cam, img, k)

        for cam, cfg in (("top", self.top), ("bottom", self.bottom)):
            if cfg is not None:
                th = threading.Thread(target=run, args=(cam, cfg["fps"]), daemon=True)
                th.start()
                self._threads.append(th)

    def stop(self):
        self._stop[0] = True
        for th in self._threads:
            th.join(2.0)
        self._threads = []
