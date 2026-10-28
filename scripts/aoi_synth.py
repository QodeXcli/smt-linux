"""
Synthetic boards for scripts/test_aoi.py. Test only - nothing on the machine imports it.

numpy only, seeded: a failing run replays. A scene is the SAME board photographed twice - before the
chips are placed (the reference) and after - with what changes between two real photographs also
changing here: the board is a fraction of a pixel elsewhere, the lamp is a little brighter or dimmer
(gain, offset), the sensor adds noise, and the grey levels are rounded to 8 bits.

  the board      a pixel-axis-aligned layer of copper, silkscreen, vias, solder mask and a fine
                 sinusoidal texture, all analytic (exact area coverage), so any sub-pixel shift is
                 exact and no resampling error can hide in the test
  pads, chips    rectangles at any machine angle, painted at 4 x 4 supersampling through the camera's
                 matrix J (px per machine mm: mirror, rotation, anisotropy are all in it)
  the camera     optical blur applied after everything is painted

Convention (aoi_core.py's): an object that stands q mm (machine) from the camera's axis is at pixel
c + J . q, c = ((w-1)/2, (h-1)/2); a machine angle is atan2(y, x). The chip's truth is its pose
relative to the camera's axis in the post picture; the board features (pads included) move by the
shift between the two pictures, the chip does not (the machine put it where it put it).
"""
import math

import numpy as np

import aoi_core as ac


def cam_J(um_per_px=29.0, rot_deg=0.0, mirror=False, aniso=1.0):
    """px per machine mm: the inverse of mm per px. rot_deg turns the camera, mirror flips one axis."""
    s = 1000.0 / um_per_px
    t = math.radians(rot_deg)
    R = np.array([[math.cos(t), -math.sin(t)], [math.sin(t), math.cos(t)]])
    J = R @ np.diag([s, s * aniso])
    if mirror:
        J = J @ np.diag([1.0, -1.0])
    return J


def _cov1d(n, a, b):
    """Coverage of [a, b] over the pixels 0..n-1 (pixel i spans [i-0.5, i+0.5])."""
    i = np.arange(n, dtype=np.float64)
    return np.clip(np.minimum(b, i + 0.5) - np.maximum(a, i - 0.5), 0.0, 1.0)


def make_layers(rng, shape, n_rects=70, n_vias=14, n_lines=10, n_sines=36, flat=False):
    """A random board, in pixel coordinates of the board's own frame. Returns a dict of lists. flat: a bare
    soldermask with nothing on it but a slow gradient - the only structure in the picture is the pads."""
    h, w = shape
    if flat:
        return {"rects": [], "vias": [], "sines": [], "base": float(rng.uniform(95, 125)),
                "grad": (float(rng.uniform(-0.04, 0.04)), float(rng.uniform(-0.04, 0.04)))}
    rects = []
    for _ in range(n_rects):
        x0, y0 = rng.uniform(-10, w), rng.uniform(-10, h)
        ww, hh = rng.uniform(3, 40), rng.uniform(3, 40)
        rects.append((x0, x0 + ww, y0, y0 + hh, rng.choice([70.0, 150.0, 165.0, 180.0, 95.0, 125.0])))
    for _ in range(n_lines):
        if rng.random() < 0.5:
            x0, y0, ln = rng.uniform(0, w), rng.uniform(0, h), rng.uniform(20, 120)
            rects.append((x0, x0 + ln, y0, y0 + rng.uniform(1.2, 2.5), 220.0))
        else:
            x0, y0, ln = rng.uniform(0, w), rng.uniform(0, h), rng.uniform(20, 120)
            rects.append((x0, x0 + rng.uniform(1.2, 2.5), y0, y0 + ln, 220.0))
    vias = [(rng.uniform(0, w), rng.uniform(0, h), rng.uniform(2.0, 5.0), rng.choice([40.0, 190.0])) for _ in range(n_vias)]
    sines = []
    for _ in range(n_sines):
        f = rng.uniform(0.03, 0.32)
        th = rng.uniform(0, 2 * math.pi)
        sines.append((f * math.cos(th), f * math.sin(th), rng.uniform(0, 2 * math.pi), rng.uniform(0.6, 2.2)))
    return {"rects": rects, "vias": vias, "sines": sines, "base": float(rng.uniform(95, 125)),
            "grad": (float(rng.uniform(-0.04, 0.04)), float(rng.uniform(-0.04, 0.04)))}


def paint_board(layers, shape, shift=(0.0, 0.0)):
    """The board's picture (float32, before noise and blur), the whole board moved by shift (px)."""
    h, w = shape
    sx, sy = float(shift[0]), float(shift[1])
    img = np.full((h, w), layers["base"], dtype=np.float64)
    yy, xx = np.mgrid[0:h, 0:w]
    gx, gy = layers["grad"]
    img += gx * (xx - w / 2.0 - sx) + gy * (yy - h / 2.0 - sy)
    for fx, fy, ph, amp in layers["sines"]:
        img += amp * np.cos(2 * math.pi * (fx * (xx - sx) + fy * (yy - sy)) + ph)
    for x0, x1, y0, y1, val in layers["rects"]:
        cx = _cov1d(w, x0 + sx, x1 + sx)
        cy = _cov1d(h, y0 + sy, y1 + sy)
        if cx.any() and cy.any():
            cov = cy[:, None] * cx[None, :]
            img = img * (1 - cov) + val * cov
    for vx, vy, r, val in layers["vias"]:
        d = np.hypot(xx - (vx + sx), yy - (vy + sy))
        cov = np.clip(r - d + 0.5, 0.0, 1.0)
        img = img * (1 - cov) + val * cov
    return img


def paint_slab(img, J, cx, cy, ang_deg, u0, u1, t0, t1, val, shift=(0.0, 0.0), ss=4):
    """Paint the oriented rectangle u in [u0, u1], t in [t0, t1] (machine mm, about the machine point
    (cx, cy), long axis at ang_deg) with value val, at ss x ss supersampling. shift (px) moves it."""
    h, w = img.shape
    c = np.array([(w - 1) / 2.0, (h - 1) / 2.0])
    a = math.radians(ang_deg)
    ca, sa = math.cos(a), math.sin(a)
    corners = []
    for u in (u0, u1):
        for t in (t0, t1):
            q = np.array([cx + ca * u - sa * t, cy + sa * u + ca * t])
            corners.append(c + J @ q + np.asarray(shift, dtype=np.float64))
    corners = np.array(corners)
    x_lo, x_hi = int(max(0, math.floor(corners[:, 0].min()) - 2)), int(min(w, math.ceil(corners[:, 0].max()) + 3))
    y_lo, y_hi = int(max(0, math.floor(corners[:, 1].min()) - 2)), int(min(h, math.ceil(corners[:, 1].max()) + 3))
    if x_hi <= x_lo or y_hi <= y_lo:
        return img
    Jinv = np.linalg.inv(J)
    sub = (np.arange(ss) + 0.5) / ss - 0.5
    ys = (np.arange(y_lo, y_hi)[:, None] + sub[None, :]).ravel()
    xs = (np.arange(x_lo, x_hi)[:, None] + sub[None, :]).ravel()
    X, Y = np.meshgrid(xs, ys)
    du, dv = X - c[0] - shift[0], Y - c[1] - shift[1]
    qx = Jinv[0, 0] * du + Jinv[0, 1] * dv - cx
    qy = Jinv[1, 0] * du + Jinv[1, 1] * dv - cy
    u = ca * qx + sa * qy
    t = -sa * qx + ca * qy
    inside = ((u >= u0) & (u <= u1) & (t >= t0) & (t <= t1)).astype(np.float64)
    cov = inside.reshape(y_hi - y_lo, ss, x_hi - x_lo, ss).mean(axis=(1, 3))
    reg = img[y_lo:y_hi, x_lo:x_hi]
    img[y_lo:y_hi, x_lo:x_hi] = reg * (1 - cov) + val * cov
    return img


def paint_chip(img, J, chip, shift=(0.0, 0.0)):
    """A two-terminal chip: terminal A (u < 0), body, terminal B. chip: {x, y, ang, L, W, term, v_term, v_body}."""
    L, W, T = chip["L"], chip["W"], chip["term"]
    x, y, ang = chip["x"], chip["y"], chip["ang"]
    paint_slab(img, J, x, y, ang, -L / 2, -L / 2 + T, -W / 2, W / 2, chip["v_term"], shift)
    paint_slab(img, J, x, y, ang, L / 2 - T, L / 2, -W / 2, W / 2, chip["v_term"], shift)
    paint_slab(img, J, x, y, ang, -L / 2 + T, L / 2 - T, -W / 2, W / 2, chip["v_body"], shift)
    return img


def pad_pair(site, margin=0.12):
    """The two pads under a chip at its PROGRAMMED place: each a little longer than the terminal."""
    L, W, T = site["L"], site["W"], site["term"]
    return [(-L / 2 - margin, -L / 2 + T + margin), (L / 2 - T - margin, L / 2 + margin)]


def _warped(img, shift, theta_deg, scale):
    """img (painted with no shift) as seen after the board moved by shift (px), turned by theta_deg and
    scaled by `scale` about the picture's centre: post(x) = img(A^-1 (x - c - shift) + c)."""
    h, w = img.shape
    c = np.array([(w - 1) / 2.0, (h - 1) / 2.0])
    t = math.radians(theta_deg)
    A = scale * np.array([[math.cos(t), -math.sin(t)], [math.sin(t), math.cos(t)]])
    Ai = np.linalg.inv(A)
    ys, xs = np.mgrid[0:h, 0:w]
    px = xs - c[0] - shift[0]
    py = ys - c[1] - shift[1]
    sx = Ai[0, 0] * px + Ai[0, 1] * py + c[0]
    sy = Ai[1, 0] * px + Ai[1, 1] * py + c[1]
    # edge-replicate padding so the border is defined
    pad = 6
    big = np.pad(img.astype(np.float32), pad, mode="edge")
    v, ok = ac._bicubic(big, (sx + pad).astype(np.float32), (sy + pad).astype(np.float32))
    return v.astype(np.float64)


def render(layers, shape, J, shift=(0.0, 0.0), gain=1.0, offset=0.0, pads=(), chips=(), noise=1.2,
           seed=0, blur=0.55, paste=150.0, warp=None, noise_corr=0.0):
    """One photograph. pads: [{x, y, ang, L, W, term}] sites whose pad pairs are on the board (they move
    with the board); chips: [chip dicts] placed on top, at their truth relative to the camera's axis.
    warp = (theta_deg, scale): the board also turned and scaled about the centre (resampled, so it carries
    the resampling's own error). noise_corr: sigma in px of a blur applied to the noise (a real sensor's
    noise is not white); the noise is rescaled to keep its standard deviation."""
    h, w = shape
    if warp is None:
        img = paint_board(layers, shape, shift)
        for p in pads:
            for u0, u1 in pad_pair(p):
                paint_slab(img, J, p["x"], p["y"], p["ang"], u0, u1, -p["W"] * 0.65, p["W"] * 0.65, 175.0, shift)
                paint_slab(img, J, p["x"], p["y"], p["ang"], u0 + 0.03, u1 - 0.03, -p["W"] * 0.55, p["W"] * 0.55, paste, shift)
    else:
        img = paint_board(layers, shape, (0.0, 0.0))
        for p in pads:
            for u0, u1 in pad_pair(p):
                paint_slab(img, J, p["x"], p["y"], p["ang"], u0, u1, -p["W"] * 0.65, p["W"] * 0.65, 175.0)
                paint_slab(img, J, p["x"], p["y"], p["ang"], u0 + 0.03, u1 - 0.03, -p["W"] * 0.55, p["W"] * 0.55, paste)
        img = _warped(ac._blur(img.astype(np.float32), blur), shift, warp[0], warp[1])
        withchips = img.copy()
        for c in chips:
            paint_chip(withchips, J, c)
        # the optics' blur of what the chips add (the board was blurred before it was resampled)
        img = img + ac._blur((withchips - img).astype(np.float32), blur).astype(np.float64)
        chips = ()
    for c in chips:
        paint_chip(img, J, c)          # the chip does not move with the board
    if warp is None:
        img = ac._blur(img.astype(np.float32), blur).astype(np.float64)
    img = img * gain + offset
    rng = np.random.default_rng(seed)
    nz = rng.normal(0.0, 1.0, size=img.shape)
    if noise_corr > 0:
        nz = ac._blur(nz.astype(np.float32), noise_corr).astype(np.float64)
        nz /= max(float(nz.std()), 1e-9)
    img = img + noise * nz
    return np.clip(np.round(img), 0, 255).astype(np.uint8)


def chip_dict(pkg, x=0.0, y=0.0, ang=0.0, v_term=205.0, v_body=45.0, **kw):
    base = dict(ac.CHIPS[pkg])
    base.update(kw)
    return dict(base, x=float(x), y=float(y), ang=float(ang), v_term=float(v_term), v_body=float(v_body), pkg=pkg)


def pair(seed, pkg, J, true=None, programmed_ang=0.0, shape=None, shift=(0.0, 0.0), gain=1.0, offset=0.0,
         noise=1.2, neighbours=(), absent=False, v_body=45.0, v_term=205.0, extra_post=(), pad_ang=None,
         board_pkg=None, fit_pkg=None, warp=None, noise_corr=0.0, blur=0.55, placed_pkg=None, flat=False,
         noise_stream=0):
    """(ref, post, part, nbs, truth): a site at the camera's axis with its pads, a ref picture and a post
    picture. true = (x, y, ang_deg) of the chip placed (None: derived from programmed_ang with zero error).
    neighbours: [{x, y, ang, pkg}] programmed places of other parts, which ARE placed (perfectly) in post."""
    rng = np.random.default_rng(seed)
    if shape is None:
        half = ac.crop_half_mm(ac.CHIPS[pkg]["L"])
        n = int(2 * half * float(np.sqrt(abs(np.linalg.det(J)))))
        shape = (n, n)
    layers = make_layers(rng, shape, flat=flat)
    spec_b = ac.CHIPS[board_pkg or pkg]
    site = dict(spec_b, x=0.0, y=0.0, ang=programmed_ang if pad_ang is None else pad_ang)
    pads = [site]
    for nb in neighbours:
        pads.append(dict(ac.CHIPS[nb["pkg"]], x=nb["x"], y=nb["y"], ang=nb["ang"]))
    placed = []
    for nb in neighbours:
        placed.append(chip_dict(nb["pkg"], nb["x"], nb["y"], nb["ang"], v_term=v_term, v_body=v_body))
    t = true if true is not None else (0.0, 0.0, programmed_ang)
    if not absent:
        placed.append(chip_dict(placed_pkg or board_pkg or pkg, t[0], t[1], t[2], v_term=v_term, v_body=v_body))
    # noise_stream > 0: the same scenes with another, independent draw of the sensor noise (a camera's next frame).
    nrng = rng if not noise_stream else np.random.default_rng([int(seed), int(noise_stream)])
    ref = render(layers, shape, J, pads=pads, noise=noise, seed=int(nrng.integers(1 << 30)), blur=blur, noise_corr=noise_corr)
    post = render(layers, shape, J, shift=shift, gain=gain, offset=offset, pads=pads, chips=placed + list(extra_post),
                  noise=noise, seed=int(nrng.integers(1 << 30)), blur=blur, warp=warp, noise_corr=noise_corr)
    part = {"ref": "R%d" % seed, "k": 1, "pkg": fit_pkg or pkg, "rot_deg": programmed_ang, "axis0_deg": 0.0}
    nbs = [{"x": nb["x"], "y": nb["y"], "ang": nb["ang"], "L": ac.CHIPS[nb["pkg"]]["L"], "W": ac.CHIPS[nb["pkg"]]["W"]}
           for nb in neighbours]
    return ref, post, part, nbs, t
