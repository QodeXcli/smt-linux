"""Tests of vision_core's focus score and Z scan rule (the nozzle-tip autofocus): numpy and cv2 only, Python 3.8
syntax, no camera, no machine, no network.

    python3 -I scripts/test_focus_metric.py            # run the tests
    python3 -I scripts/test_focus_metric.py --mutants  # also break the module on purpose, one defect at a time,
                                                       # and demand that the tests notice each defect

What this proves and does not: the tests exercise vision_core on SYNTHETIC frames made here (a mini scene rendered
with an FFT Gaussian blur: dark face disc, bright bore ring with a dark dot, a fixed outer ring and dust that do not
change with Z, hot pixels, shot-scaled noise) and on analytic curves. They do not exercise a real camera, a real
nozzle or a real Z lift. A passing run says the code does what its docstrings claim on these inputs; it says nothing
about the machine. Run it on every interpreter the repo uses (python3 and the project's OpenCV 4.x one).
"""
import ast
import inspect
import math
import os
import sys
import textwrap
import traceback

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)

import vision_core as fm


# ---------------------------------------------------------------------------------------------
# a mini scene (640 x 512), numpy only
# ---------------------------------------------------------------------------------------------
class MiniScene(object):
    """Fixed layer + tip layer.  tip blur sigma(z) = sqrt(s0^2 + (k (z - z0))^2); the fixed layer
    (field, soft outer ring, dust) keeps its own constant blur, as in a real picture."""

    def __init__(self, seed=0, w=640, h=512, field=200.0, tip=True, ring=1.0, hot=40, dead=20,
                 r_face=34.0, cx=None, cy=None):
        rs = np.random.RandomState(seed)
        self.w, self.h = w, h
        yy, xx = np.mgrid[0:h, 0:w].astype(np.float64)
        cx = w / 2.0 if cx is None else cx
        cy = h / 2.0 if cy is None else cy
        fixed = np.full((h, w), field)
        # soft elliptical ring, not concentric with the tip, darker than the field
        u, v = xx - (w / 2.0 - 12.0), yy - (h / 2.0 + 18.0)
        rho = np.sqrt((u / 150.0) ** 2 + (v / 112.0) ** 2)
        fixed = fixed - 55.0 * ring * np.clip(1.0 - np.abs(rho - 1.0) * 112.0 / 7.0, 0.0, 1.0)
        for _ in range(12):                         # dust
            px, py, r = rs.uniform(30, w - 30), rs.uniform(30, h - 30), rs.uniform(1.5, 5.0)
            cov = np.clip(r - np.hypot(xx - px, yy - py) + 0.5, 0.0, 1.0)
            fixed = fixed * (1 - cov) + (field - rs.uniform(15, 40)) * cov
        self._fixed = self._blur(fixed, 4.0)
        self._has_tip = tip
        if tip:
            d = np.hypot(xx - cx, yy - cy)
            A = np.clip(r_face - d + 0.5, 0.0, 1.0)
            T = np.full((h, w), 85.0)
            bore = np.clip(12.0 - d + 0.5, 0.0, 1.0)
            dot = np.clip(4.0 - d + 0.5, 0.0, 1.0)
            T = T * (1 - bore) + 245.0 * bore
            T = T * (1 - dot) + 45.0 * dot
            self._A = np.fft.rfft2(A)
            self._P = np.fft.rfft2(A * T)
        fy = np.fft.fftfreq(h)[:, None]
        fx = np.fft.rfftfreq(w)[None, :]
        self._f2 = fx * fx + fy * fy
        self.hot = (rs.randint(0, w, hot), rs.randint(0, h, hot), rs.randint(0, w, dead), rs.randint(0, h, dead))

    def _blur(self, a, s):
        fy = np.fft.fftfreq(a.shape[0])[:, None]
        fx = np.fft.rfftfreq(a.shape[1])[None, :]
        return np.fft.irfft2(np.fft.rfft2(a) * np.exp(-2.0 * math.pi ** 2 * s * s * (fx * fx + fy * fy)), a.shape)

    def frame(self, z, z0, k, rng, s0=1.0, gain=1.0, noise=2.0, hot=True, extra_blur=0.0):
        """One Mono8 frame.  rng is a numpy RandomState."""
        img = self._fixed.copy()
        if self._has_tip:
            s = math.sqrt(s0 * s0 + (k * (z - z0)) ** 2 + extra_blur ** 2)
            g = np.exp(-2.0 * math.pi ** 2 * s * s * self._f2)
            A = np.fft.irfft2(self._A * g, (self.h, self.w))
            P = np.fft.irfft2(self._P * g, (self.h, self.w))
            img = img * (1.0 - A) + P
        a = img * gain
        if noise:
            a = a + rng.standard_normal(a.shape) * noise * np.sqrt(np.maximum(a, 1.0) / 128.0)
        out = np.clip(np.rint(a), 0, 255).astype(np.uint8)
        if hot:
            hx, hy, dx, dy = self.hot
            out[hy, hx] = 255
            out[dy, dx] = 0
        return out


def depth_score(scene, z, z0, k, rng, n=3, **kw):
    """What the caller does at one depth: n frames -> (median V, max sigma_v, max sat, frames' V)."""
    sts = [fm.focus_stats(scene.frame(z, z0, k, rng, **kw)) for _ in range(n)]
    vs = [s["v"] for s in sts]
    return float(np.median(vs)), max(s["sigma_v"] for s in sts), max(s["sat"] for s in sts), vs, sts


def run_scan(scene, t, k, rng, z_top=-2.0, z_bottom=1.0, params=None, **kw):
    """Drive FocusScan on synthetic frames; the tip's best focus is at t (mm from the hand-set depth).
    Returns (kind, payload, visited z list)."""
    scan = fm.FocusScan(z_top, z_bottom, params)
    z = scan.first_z()
    visited = []
    while True:
        visited.append(z)
        s, sg, sat, _, sts = depth_score(scene, z, t, k, rng, **kw)
        if any(fm.frame_problem(st) for st in sts):
            return ("fail", fm.frame_problem([st for st in sts if fm.frame_problem(st)][0]), visited)
        r = scan.feed(z, s, sg, sat, float(np.mean([st["mean"] for st in sts])))
        if r[0] == "move":
            z = r[1]
            continue
        if r[0] == "done":
            return ("done", r[1], visited)
        return ("fail", r[1], visited)


# ---------------------------------------------------------------------------------------------
# analytic curves
# ---------------------------------------------------------------------------------------------
def edge_curve(z, t, k, plateau=0.08, s0=1.0, peak=1.0):
    """Score of a tip whose edge energy goes as 1/sigma: S = plateau + (peak - plateau) * s0 / sigma(z)."""
    sig = math.sqrt(s0 * s0 + (k * (z - t)) ** 2)
    return plateau + (peak - plateau) * s0 / sig


def pure_curve(z, t, k, s0=1.0):
    return s0 / math.sqrt(s0 * s0 + (k * (z - t)) ** 2)


def drive(curve, z_top=-2.0, z_bottom=1.0, params=None, noise_rel=0.0, rng=None, sigma_rel=None, noise_abs=0.0):
    """Run FocusScan on a callable curve(z).  Noise: multiplicative noise_rel (sigma reported = sigma_rel, default
    noise_rel, x the true value) and/or additive noise_abs (sigma reported = noise_abs)."""
    scan = fm.FocusScan(z_top, z_bottom, params)
    z = scan.first_z()
    visited = []
    sr = noise_rel if sigma_rel is None else sigma_rel
    while True:
        visited.append(z)
        v = curve(z)
        sg = sr * abs(v) + noise_abs + 1e-12
        if noise_rel:
            v = v * (1.0 + noise_rel * rng.standard_normal())
        if noise_abs:
            v = v + noise_abs * rng.standard_normal()
        r = scan.feed(z, v, sg)
        if r[0] == "move":
            z = r[1]
            continue
        return r, visited


# ---------------------------------------------------------------------------------------------
# tests
# ---------------------------------------------------------------------------------------------
TESTS = []


def test(f):
    TESTS.append(f)
    return f


def check(cond, msg):
    if not cond:
        raise AssertionError(msg)


@test
def t01_formula_matches_bruteforce():
    """V equals the textbook definition computed with explicit loops on a small random image."""
    rs = np.random.RandomState(1)
    img = rs.randint(10, 250, size=(40, 36)).astype(np.uint8)
    h, w = img.shape
    L = 4

    def D(lag):
        sx = sy = 0.0
        nx = ny = 0
        for y in range(h):
            for x in range(w - L):
                d = float(img[y, x + lag]) - float(img[y, x])
                sx += d * d
                nx += 1
        for y in range(h - L):
            for x in range(w):
                d = float(img[y + lag, x]) - float(img[y, x])
                sy += d * d
                ny += 1
        return 0.5 * (sx / nx + sy / ny)

    m = float(img.astype(np.float64).mean())
    want = (D(4) - D(1)) / (2.0 * m * m)
    got = fm.focus_stats(img, roi=(0, 0, w, h))["v"]
    check(abs(got - want) <= 1e-9 * abs(want), "V %r != brute force %r" % (got, want))


@test
def t02_gain_invariance():
    """Multiplying the picture by a gain (a noise-free, unclipped, 12-bit-ish render quantised to 8 bit) must not change V."""
    sc = MiniScene(seed=3, hot=0, dead=0)
    base = None
    for g in (0.5, 0.75, 1.0):                  # the scene tops out at 245, so no gain above 1.04 is unclipped
        v = fm.focus_score(sc.frame(0.0, 0.0, 12.0, np.random.RandomState(0), gain=g, noise=0.0, hot=False))
        if base is None:
            base = v
        check(abs(v / base - 1.0) < 0.012, "gain %.2f moved V by %.2f %%" % (g, 100 * (v / base - 1.0)))
    # and a flat gain change on a real-noise frame stays within the noise
    r0, r1 = np.random.RandomState(5), np.random.RandomState(5)
    v0 = fm.focus_score(sc.frame(0.0, 0.0, 12.0, r0, gain=0.8))
    v1 = fm.focus_score(sc.frame(0.0, 0.0, 12.0, r1, gain=0.88))
    check(abs(v1 / v0 - 1.0) < 0.03, "a 10 %% gain change with noise moved V by %.1f %%" % (100 * (v1 / v0 - 1.0)))


@test
def t03_white_noise_immunity():
    """A frame of nothing but noise scores ~0 (the baseline, a gradient energy, scores ~sigma^2/mean^2)."""
    rs = np.random.RandomState(7)
    sd = 8.0
    vs, base = [], []
    for _ in range(8):
        f = np.clip(np.rint(100.0 + sd * rs.standard_normal((512, 640))), 0, 255).astype(np.uint8)
        st = fm.focus_stats(f)
        vs.append(st["v"])
        x = f[102:410, 128:512].astype(np.float64)
        dx = x[:, 2:] - x[:, :-2]
        base.append(float(np.mean(dx * dx)) / 4.0 / np.mean(x) ** 2)       # central-difference energy / mean^2
    vs, base = np.array(vs), np.array(base)
    pred = st["sigma_v"]
    check(np.all(np.abs(vs) < 6.0 * pred), "noise-only V %r not within 6 x predicted sd %.2e" % (vs, pred))
    check(abs(np.mean(vs)) < 3.0 * pred / math.sqrt(8) + 1e-12, "noise-only V has a bias")
    check(np.mean(base) > 100.0 * np.max(np.abs(vs)), "baseline not >100x the noise-only score")
    check(0.4 < np.std(vs, ddof=1) / pred < 2.5, "noise model off: sd %.2e vs predicted %.2e" % (np.std(vs, ddof=1), pred))


@test
def t04_hot_pixels_and_shading():
    """At a normal exposure, 60 hot/dead pixels and a +-5 % shading ramp change V by < 2 %."""
    clean = MiniScene(seed=2, hot=0, dead=0)
    hotsc = MiniScene(seed=2, hot=40, dead=20)
    a = fm.focus_score(clean.frame(0.0, 0.0, 12.0, np.random.RandomState(4), hot=False))
    b = fm.focus_score(hotsc.frame(0.0, 0.0, 12.0, np.random.RandomState(4), hot=True))
    check(abs(b / a - 1.0) < 0.02, "hot pixels moved V by %.2f %%" % (100 * (b / a - 1.0)))
    img = clean.frame(0.0, 0.0, 12.0, np.random.RandomState(4), hot=False).astype(np.float64)
    ramp = 1.0 + 0.05 * (np.arange(img.shape[1])[None, :] - img.shape[1] / 2.0) / (img.shape[1] / 2.0)
    c = fm.focus_score(np.clip(np.rint(img * ramp), 0, 255).astype(np.uint8))
    check(abs(c / a - 1.0) < 0.02, "a shading ramp moved V by %.2f %%" % (100 * (c / a - 1.0)))


@test
def t05_unimodal_and_peaked_on_images():
    """V over a Z sweep of the synthetic tip: single maximum at the true depth; far field a small fraction of it."""
    sc = MiniScene(seed=1)
    rs = np.random.RandomState(11)
    zs = np.arange(-2.0, 1.0001, 0.25)
    vs = np.array([fm.focus_score(sc.frame(z, -0.5, 12.0, rs)) for z in zs])
    b = int(np.argmax(vs))
    check(abs(zs[b] - (-0.5)) <= 0.125 + 1e-9, "argmax at %.2f, true peak at -0.50" % zs[b])
    check(vs[0] < 0.2 * vs[b] and vs[-1] < 0.3 * vs[b], "far field %.3f / %.3f of the peak" % (vs[0] / vs[b], vs[-1] / vs[b]))
    wrong = sum(max(0.0, vs[i] - vs[i + 1]) for i in range(b)) + sum(max(0.0, vs[i + 1] - vs[i]) for i in range(b, len(vs) - 1))
    check(wrong < 0.02 * vs[b], "curve not unimodal: %.3f of the peak in wrong-way steps" % (wrong / vs[b]))


@test
def t06_peak_estimator():
    """inv2 is exact on the model it is derived from; a parabola on S is not; edges are refused; the vertex is clamped."""
    zs = np.arange(-1.0, 1.0001, 0.25)
    for k in (6.0, 25.0, 60.0):
        for t in (-0.06, 0.0, 0.05, 0.11):
            ss = [pure_curve(z, t, k) for z in zs]
            zh, meth = fm.focus_peak(zs, ss)
            check(meth == "inv2" and abs(zh - t) < 1e-9, "inv2 not exact: k=%g t=%g got %r (%s)" % (k, t, zh, meth))
    # a parabola on S itself is clearly worse on the same data
    zs3 = zs[3:6]
    ss3 = [pure_curve(z, 0.11, 25.0) for z in zs3]
    q = np.polyfit(zs3, ss3, 2)
    check(abs(-q[1] / (2 * q[0]) - 0.11) > 0.02, "test premise broken: the plain parabola is as good as inv2")
    check(math.isnan(fm.focus_peak([0, 1, 2], [3.0, 2.0, 1.0])[0]), "a monotone triple must give no peak")
    zh, meth = fm.focus_peak([0.0, 0.25, 0.5], [1.0, 1.0001, 1.0])
    check(0.0 <= zh <= 0.5 and meth == "inv2", "flat top")
    zh, meth = fm.focus_peak([0.0, 0.25, 0.5], [0.0, 1.0, 0.5])
    check(meth == "par", "a non-positive neighbour must fall back to the plain parabola")
    zh, _ = fm.focus_peak([0.0, 0.25, 0.5], [1.0, 1.01, 0.02])
    check(0.25 - 0.125 - 1e-9 <= zh <= 0.25 + 0.125 + 1e-9, "vertex not clamped to half a step")


@test
def t07_path_properties():
    """Over random curves, noise levels and windows: z stays inside the window, the first move is the
    top, every later move is exactly one step deeper, nothing is asked beyond z_bottom, the estimate lies inside what was visited."""
    rs = np.random.RandomState(21)
    for trial in range(400):
        k = float(np.exp(rs.uniform(np.log(0.5), np.log(80.0))))
        t = rs.uniform(-3.0, 2.0)
        z_top = -float(rs.choice([1.0, 1.5, 2.0]))
        z_bot = float(rs.choice([0.5, 0.75, 1.0]))
        noise = float(rs.choice([0.0, 0.02, 0.1, 0.3]))
        r, vis = drive(lambda z: edge_curve(z, t, k), z_top, z_bot, noise_rel=noise, rng=rs)
        check(vis[0] == z_top, "first depth is not z_top")
        for a, b in zip(vis[:-1], vis[1:]):
            check(abs((b - a) - 0.25) < 1e-9, "step %r -> %r is not one step deeper" % (a, b))
        check(max(vis) <= z_bot + 1e-9 and min(vis) >= z_top - 1e-9, "left the window: %r in [%g, %g]" % (vis, z_top, z_bot))
        check(len(vis) <= int(math.floor((z_bot - z_top) / 0.25 + 1e-9)) + 1, "more depths than the window holds")
        if r[0] == "done":
            check(min(vis) <= r[1]["z"] <= max(vis), "estimate outside the visited depths")
            check(r[1]["deepest"] == max(vis), "deepest bookkeeping")
            check(r[1]["moves"] == len(vis) + 1, "moves bookkeeping")


@test
def t08_outcomes_on_analytic_curves():
    p = fm.FocusParams()
    # peak inside the window: found, small error, and the scan stopped within (n_fall + 1) steps of it
    for k in (6.0, 25.0, 60.0):
        for t in (-1.6, -0.9, -0.33, 0.0, 0.41, 0.7):
            r, vis = drive(lambda z: edge_curve(z, t, k))
            check(r[0] == "done", "peak at %+.2f k=%g: %r" % (t, k, r[:2]))
            check(abs(r[1]["z"] - t) < 0.03, "error %.3f at t=%+.2f k=%g" % (r[1]["z"] - t, t, k))
            check(max(vis) - t <= (p.n_fall + 1) * p.step + 1e-9, "went %.2f mm past the peak" % (max(vis) - t))
    # peak above the window: score falls from the first depth -> stops early, and says so
    r, vis = drive(lambda z: edge_curve(z, -2.8, 12.0))
    check(r[0] == "fail" and r[1] == "peak_above_window", "peak above: %r" % (r[:2],))
    check(max(vis) <= -2.0 + (p.n_fall + 1) * p.step + 1e-9, "kept descending after the score fell: %r" % (vis,))
    # peak below the window: rises to the last depth, never goes past z_bottom
    r, vis = drive(lambda z: edge_curve(z, 1.6, 12.0))
    check(r[0] == "fail" and r[1] == "peak_below_window", "peak below: %r" % (r[:2],))
    check(max(vis) <= 1.0 + 1e-9, "went past z_bottom")
    # nothing varies: flat (constant, and constant + small noise)
    r, _ = drive(lambda z: 0.05)
    check(r[0] == "fail" and r[1] == "flat", "constant: %r" % (r[:2],))
    r, _ = drive(lambda z: 0.05, noise_rel=0.01, rng=np.random.RandomState(1), sigma_rel=0.01)
    check(r[0] == "fail" and r[1] == "flat", "constant + noise: %r" % (r[:2],))
    # varies, but no peak stands clear of the far field
    r, _ = drive(lambda z: 1.0 + 0.04 * math.exp(-((z + 0.2) / 0.5) ** 2))
    check(r[0] == "fail" and r[1] == "low_prominence", "weak bump: %r" % (r[:2],))
    # a non-finite score
    scan = fm.FocusScan(-2.0, 1.0)
    check(scan.feed(-2.0, float("nan"), 0.0)[:2] == ("fail", "no_signal"), "nan score")
    # contract: out-of-order feed is refused
    scan = fm.FocusScan(-2.0, 1.0)
    try:
        scan.feed(-1.0, 1.0, 0.0)
        check(False, "a depth the scan did not ask for was accepted")
    except ValueError:
        pass


@test
def t09_noise_guard():
    """A strong peak (10 : 1 over a far-field plateau) with additive noise of 2 % of the peak on every sample, reported
    honestly as sigma: the plateau is then 20 % noisy, 100x the far-field noise measured on the simulated frames (0.02 %
    of the peak at 2 DN).  Found in >= 97 % of 300 sweeps, never at a wrong place.  The guard (a fall must exceed
    noise_k sigma) is what keeps that plateau, where a 10 % drop is only half a sigma, from ending the scan before the peak."""
    rs = np.random.RandomState(31)
    found = wrong = 0
    n = 300
    for i in range(n):
        t = rs.uniform(-1.5, 0.5)
        r, _ = drive(lambda z: edge_curve(z, t, 25.0, plateau=0.1), noise_abs=0.02, rng=rs)
        if r[0] == "done":
            if abs(r[1]["z"] - t) < 0.15:
                found += 1
            else:
                wrong += 1
    check(wrong == 0, "%d of %d noisy sweeps returned a WRONG peak" % (wrong, n))
    check(found >= 0.97 * n, "only %d of %d noisy sweeps found the peak" % (found, n))


@test
def t10_end_to_end_images():
    rs = np.random.RandomState(41)
    for k, tol in ((12.0, 0.05), (50.0, 0.08)):
        sc = MiniScene(seed=5)
        t = -0.6
        kind, res, vis = run_scan(sc, t, k, rs, gain=1.0)
        check(kind == "done", "k=%g: %r" % (k, res))
        check(abs(res["z"] - t) < tol, "k=%g error %.3f mm" % (k, res["z"] - t))
        check(max(vis) <= t + 0.75 + 1e-9 and max(vis) <= 1.0, "k=%g went to %.2f (peak %.2f)" % (k, max(vis), t))
        # the return move: score at the estimate is not worse than the best sample
        s, sg, _, _, _ = depth_score(sc, res["z"], t, k, rs)
        check(fm.focus_verify(res, s, sg), "verify refused a good estimate (%.3e vs %.3e)" % (s, res["s_peak"]))
        # a score measured half a millimetre away must be refused (the belief about Z is wrong)
        s2, sg2, _, _, _ = depth_score(sc, res["z"] + 0.5, t, k, rs)
        check(not fm.focus_verify(res, s2, sg2), "verify accepted a depth 0.5 mm off the peak")
    # exposure drift +-5 % between depths, noise 3 DN
    sc = MiniScene(seed=6)
    for i in range(3):
        t = [-1.2, -0.3, 0.45][i]
        scan = fm.FocusScan(-2.0, 1.0)
        z = scan.first_z()
        while True:
            vs, sgs = [], []
            for _ in range(3):
                g = 1.0 + 0.05 * rs.uniform(-1, 1)
                st = fm.focus_stats(sc.frame(z, t, 12.0, rs, gain=g, noise=3.0))
                vs.append(st["v"]); sgs.append(st["sigma_v"])
            r = scan.feed(z, float(np.median(vs)), max(sgs))
            if r[0] == "move":
                z = r[1]
                continue
            break
        check(r[0] == "done" and abs(r[1]["z"] - t) < 0.06, "drift 5 %%: peak %+.2f -> %r" % (t, r[:2] if r[0] != "done" else r[1]["z"]))
    # no tip at all: the fixed ring and dust only
    empty = MiniScene(seed=5, tip=False)
    kind, res, _ = run_scan(empty, 0.0, 12.0, rs)
    check(kind == "fail" and res in ("flat", "low_prominence"), "empty scene gave %r %r" % (kind, res))
    # the lift does not move (every depth is the same picture): flat, never a peak
    sc = MiniScene(seed=5)
    scan = fm.FocusScan(-2.0, 1.0)
    z = scan.first_z()
    while True:
        s, sg, sat, _, _ = depth_score(sc, 0.0, 0.0, 12.0, rs)              # the nozzle stays in focus
        r = scan.feed(z, s, sg, sat)
        if r[0] == "move":
            z = r[1]
            continue
        break
    check(r[0] == "fail" and r[1] == "flat", "Z not moved: %r" % (r[:2],))
    s_far, sg_far, _, _, _ = depth_score(sc, 2.5, 0.0, 12.0, rs)             # ... or stays far out of focus
    scan = fm.FocusScan(-2.0, 1.0)
    z = scan.first_z()
    while True:
        r = scan.feed(z, *depth_score(sc, 2.5, 0.0, 12.0, rs)[:2])
        if r[0] == "move":
            z = r[1]
            continue
        break
    check(r[0] == "fail" and r[1] == "flat", "Z not moved, out of focus: %r" % (r[:2],))
    # dark: below MEAN_MIN
    dark = fm.focus_stats(sc.frame(0.0, 0.0, 12.0, rs, gain=0.02))
    check(fm.frame_problem(dark) == "dark", "a 4 DN picture was not called dark")
    check(fm.frame_problem(fm.focus_stats(sc.frame(0.0, 0.0, 12.0, rs))) is None, "a normal picture was refused")
    # saturated at the best depth: no contrast left
    kind, res, _ = run_scan(sc, -0.3, 12.0, rs, gain=4.0)
    check(kind == "fail" and res == "saturated", "all-white at the best depth gave %r %r" % (kind, res))


@test
def t11_settle_rule():
    rs = np.random.RandomState(51)
    sc = MiniScene(seed=7)
    # a still nozzle far from focus with 4 DN of noise: the noise-aware tolerance accepts it, a plain 3 % would not (most of the time)
    plain = aware = 0
    n = 40
    for _ in range(n):
        sts = [fm.focus_stats(sc.frame(2.0, 0.0, 12.0, rs, noise=4.0)) for _ in range(3)]
        vs = [s["v"] for s in sts]
        sp = fm.focus_spread(vs)
        tol = fm.focus_settle_tol(max(s["sigma_v"] for s in sts), sum(vs) / 3.0)
        plain += sp > 0.03
        aware += sp > tol
    check(aware <= 1, "noise-aware tolerance rejected %d of %d still triples" % (aware, n))
    check(plain >= 5, "premise: plain 3 %% should reject some of these (%d)" % plain)
    # at the peak the tolerance is the 3 % floor, and a nozzle still swinging (0.7 px extra blur on one frame) is caught
    vs, sg = [], []
    for j in range(3):
        st = fm.focus_stats(sc.frame(0.0, 0.0, 12.0, rs, extra_blur=0.7 if j == 1 else 0.0))
        vs.append(st["v"]); sg.append(st["sigma_v"])
    tol = fm.focus_settle_tol(max(sg), sum(vs) / 3.0)
    check(abs(tol - 0.03) < 1e-9, "tolerance at the peak is %.4f, not the 3 %% floor" % tol)
    check(fm.focus_spread(vs) > tol, "0.7 px of motion blur at the peak was not caught (spread %.3f)" % fm.focus_spread(vs))
    check(fm.focus_spread([1.0, 1.0, 1.0]) == 0.0 and fm.focus_spread([0.0, 0.0]) == float("inf")
          and fm.focus_spread([1.0, float("nan")]) == float("inf"), "focus_spread edge cases")


@test
def t12_roi_and_inputs():
    check(fm.focus_roi((1024, 1280)) == (256, 204, 1024, 819), "roi of 1280x1024: %r" % (fm.focus_roi((1024, 1280)),))
    x0, y0, x1, y1 = fm.focus_roi((512, 640))
    check(x0 > 0 and y0 > 0 and x1 < 640 and y1 < 512, "roi must be inside")
    try:
        fm.focus_stats(np.zeros((8, 8, 3), np.uint8))
        check(False, "a colour frame was accepted")
    except ValueError:
        pass
    try:
        fm.focus_stats(np.zeros((16, 16), np.uint8), roi=(0, 0, 12, 12))
        check(False, "a ROI too small for the lag was accepted")
    except ValueError:
        pass
    check(math.isnan(fm.focus_score(np.zeros((300, 300), np.uint8))), "black frame must score nan, not 0")


@test
def t13_syntax_is_py38():
    """The files this feature changes keep the Python 3.8 syntax the machine PC's interpreter needs. A GRAMMAR check
    only (ast.parse with feature_version (3, 8)): it cannot see a 3.9+ library call such as str.removeprefix, and it
    is not a run on a 3.8 interpreter (which has no OpenCV here)."""
    names = ("vision_core.py", "vision_session.py", "camera_service.py",
             os.path.join("scripts", "test_focus_metric.py"), os.path.join("scripts", "test_camera_v2.py"),
             os.path.join("scripts", "test_vision_core.py"))
    for name in names:
        with open(os.path.join(ROOT, name), "rb") as fh:
            src = fh.read().decode("utf-8")
        try:
            ast.parse(src, filename=name, feature_version=(3, 8))
        except TypeError:                 # interpreter older than 3.8: parse only
            ast.parse(src, filename=name)


@test
def t14_exposure_drift_is_judged():
    """The ROI mean of the depths of one scan may differ by at most FOCUS_MEAN_DRIFT_MAX of its average, else the scan is
    refused as exposure_unstable.  V is invariant to gain, so a scan whose exposure RAMPS still finds the peak: the refusal
    is a DECISION (a conservative one, the real drift is unknown), and this test is what makes it exist."""
    check(fm.focus_mean_drift([100.0, 100.0, 100.0]) == 0.0, "no drift")
    check(abs(fm.focus_mean_drift([90.0, 110.0]) - 0.2) < 1e-12, "(max - min) / average")
    for bad in ([], [100.0], [100.0, float("nan")], [100.0, 0.0], [100.0, float("inf")]):
        check(fm.focus_mean_drift(bad) is None, "drift of %r must be None" % (bad,))
    check(fm.FOCUS_MEAN_DRIFT_MAX == 0.15, "the limit is a decision of 0.15")
    rs = np.random.RandomState(61)
    sc = MiniScene(seed=8, hot=0, dead=0)
    t = -0.6

    def scan_with_ramp(g0, g1, feed_mean=True):
        scan = fm.FocusScan(-2.0, 1.0)
        z, i = scan.first_z(), 0
        while True:
            g = g0 + (g1 - g0) * min(i, 10) / 10.0
            s, sg, sat, _, sts = depth_score(sc, z, t, 12.0, rs, gain=g)
            mean = float(np.mean([st["mean"] for st in sts])) if feed_mean else None
            r = scan.feed(z, s, sg, sat, mean)
            i += 1
            if r[0] == "move":
                z = r[1]
                continue
            return r

    # a 30 % ramp (0.70 .. 0.91 of the scene, nothing clipped): refused, and the report carries the drift
    r = scan_with_ramp(0.70, 0.91)
    check(r[0] == "fail" and r[1] == "exposure_unstable", "a 30 %% exposure ramp gave %r" % (r[:2],))
    check(r[2]["mean_drift_rel"] is not None and r[2]["mean_drift_rel"] > fm.FOCUS_MEAN_DRIFT_MAX, "drift in the report")
    check(len(r[2]["means"]) == len(r[2]["zs"]) and all(m > 8.0 for m in r[2]["means"]), "the means are reported per depth")
    # the same scan with the mean not fed is not judged on exposure and finds the peak (V ignores gain)
    r = scan_with_ramp(0.70, 0.91, feed_mean=False)
    check(r[0] == "done" and abs(r[1]["z"] - t) < 0.06 and r[1]["mean_drift_rel"] is None,
          "without the mean the exposure is not judged: %r" % (r[:2] if r[0] != "done" else r[1]["z"],))
    # a 10 % ramp is inside the limit: found, within the error of the clean runs, and the drift is reported
    r = scan_with_ramp(0.80, 0.88)
    check(r[0] == "done" and abs(r[1]["z"] - t) < 0.06, "a 10 %% ramp must still find the peak: %r" % (r[:2],))
    check(0.0 < r[1]["mean_drift_rel"] < fm.FOCUS_MEAN_DRIFT_MAX, "drift %r" % r[1]["mean_drift_rel"])
    # saturation is judged before exposure: both at once is reported as the saturated best depth
    scan = fm.FocusScan(-2.0, 1.0)
    z = scan.first_z()
    r = None
    for k, mean in enumerate((100.0, 140.0, 100.0, 100.0, 100.0)):
        r = scan.feed(z, [0.1, 0.5, 1.0, 0.2, 0.1][k], 0.001, 1.0 if k == 2 else 0.0, mean)
        if r[0] != "move":
            break
        z = r[1]
    check(r[0] == "fail" and r[1] == "saturated", "saturated and unstable at once: %r" % (r[:2],))


@test
def t14b_exposure_drift_is_a_trend_and_jitter_has_its_own_limit():
    """The statistic is the TREND of the per-depth means (a least-squares line, first depth to last, as a fraction of the
    average), not the max - min: a brightness that merely jitters from depth to depth (mains flicker, an LED's PWM beating
    against the exposure) is not drift and must not refuse a scan whose peak is right, while a light that jumps by half
    its own value from depth to depth is refused by the separate, looser jitter limit.  Measured here on SIMULATED means
    and frames; the real lamp's flicker is unknown."""
    check(abs(fm.focus_mean_drift([90.0, 100.0, 110.0]) - 0.2) < 1e-12 and fm.focus_mean_jitter([90.0, 100.0, 110.0]) < 1e-12,
          "a straight ramp is all trend and no jitter")
    check(abs(fm.focus_mean_drift([90.0, 110.0]) - 0.2) < 1e-12 and fm.focus_mean_jitter([90.0, 110.0]) == 0.0,
          "two means fit a line exactly: |difference| / average, no jitter")
    saw = [100.0, 112.0, 92.0, 110.0, 91.0, 108.0, 94.0, 107.0]
    check(fm.focus_mean_drift(saw) < 0.02, "a saw-tooth round a level has a small trend: %r" % fm.focus_mean_drift(saw))
    check(0.15 < (max(saw) - min(saw)) / (sum(saw) / len(saw)), "... although its max - min is over the old limit")
    check(abs(fm.focus_mean_jitter(saw) - 0.2022) < 1e-3, "jitter of the saw-tooth: %r" % fm.focus_mean_jitter(saw))
    check(fm.focus_mean_jitter([100.0, 100.0, 100.0]) == 0.0, "no jitter in a constant")
    for bad in ([], [100.0], [100.0, float("nan")], [100.0, 0.0]):
        check(fm.focus_mean_jitter(bad) is None, "jitter of %r must be None" % (bad,))
    check(fm.FOCUS_MEAN_JITTER_MAX == 0.5, "the jitter limit is a decision of 0.5")
    # statistics of white per-depth jitter (8 depths, 2000 sets, a fixed seed): sd 5 % per depth is the 8.7 % per frame of a
    # lamp that flickers visibly, averaged over the three frames of a depth
    rs = np.random.RandomState(71)
    n_set = 2000
    old = trend = jit = 0
    for _ in range(n_set):
        m = [float(100.0 * (1.0 + 0.05 * x)) for x in rs.standard_normal(8)]
        old += (max(m) - min(m)) / (sum(m) / len(m)) > fm.FOCUS_MEAN_DRIFT_MAX
        trend += fm.focus_mean_drift(m) > fm.FOCUS_MEAN_DRIFT_MAX
        jit += fm.focus_mean_jitter(m) > fm.FOCUS_MEAN_JITTER_MAX
    check(old >= 0.30 * n_set, "the max - min rule would refuse %d of %d jitter-only scans (measured 41 %%)" % (old, n_set))
    check(trend <= 0.02 * n_set and jit == 0, "the trend refuses %d and the jitter limit %d of %d jitter-only scans" % (trend, jit, n_set))
    hi = sum(fm.focus_mean_jitter([max(5.0, float(100.0 * (1.0 + 0.25 * x))) for x in rs.standard_normal(8)]) > fm.FOCUS_MEAN_JITTER_MAX
             for _ in range(400))
    check(hi >= 0.5 * 400, "a light that varies by 25 %% from depth to depth is mostly refused by the jitter limit (%d of 400)" % hi)

    # the same on frames: gains that jitter by +-12 % round 0.8 from depth to depth (nothing clipped); the peak is found, the
    # report carries both numbers, and the old rule would have refused this very scan
    sc = MiniScene(seed=8, hot=0, dead=0)
    t = -0.6

    def scan_with_gains(rel):
        rs2 = np.random.RandomState(61)
        scan = fm.FocusScan(-2.0, 1.0)
        z, i = scan.first_z(), 0
        while True:
            s, sg, sat, _, sts = depth_score(sc, z, t, 12.0, rs2, gain=0.8 * (1.0 + rel[min(i, len(rel) - 1)]))
            r = scan.feed(z, s, sg, sat, float(np.mean([st["mean"] for st in sts])))
            i += 1
            if r[0] == "move":
                z = r[1]
                continue
            return r
    r = scan_with_gains([0.0, 0.12, -0.08, 0.11, -0.10, 0.09, -0.07, 0.10, -0.09, 0.08, -0.06, 0.07])
    check(r[0] == "done" and abs(r[1]["z"] - t) < 0.06, "a +-12 %% flicker must not refuse the scan: %r" % (r[:2] if r[0] == "fail" else r[1]["z"],))
    m = r[1]["means"]
    check((max(m) - min(m)) / (sum(m) / len(m)) > fm.FOCUS_MEAN_DRIFT_MAX, "the scenario is one the max - min rule refused")
    check(r[1]["mean_drift_rel"] < 0.08 and 0.1 < r[1]["mean_jitter_rel"] < fm.FOCUS_MEAN_JITTER_MAX,
          "trend %r and jitter %r are in the report" % (r[1]["mean_drift_rel"], r[1]["mean_jitter_rel"]))
    r = scan_with_gains([0.30, -0.30, 0.30, -0.30, 0.30, -0.30, 0.30, -0.30, 0.30, -0.30, 0.30, -0.30])
    check(r[0] == "fail" and r[1] == "exposure_unstable", "a +-30 %% flicker is refused: %r" % (r[:2],))
    check(r[2]["mean_jitter_rel"] > fm.FOCUS_MEAN_JITTER_MAX and r[2]["mean_drift_rel"] < fm.FOCUS_MEAN_DRIFT_MAX,
          "refused by the jitter limit, not the trend: %r %r" % (r[2]["mean_jitter_rel"], r[2]["mean_drift_rel"]))


@test
def t15_constants_are_the_ported_ones():
    """A port, not a redesign: the constants and the scan's defaults are the reference's.  A retuned value fails here and
    has to be argued in the test, not slipped in."""
    want = dict(FOCUS_LAG_A=1, FOCUS_LAG_B=4, FOCUS_ROI_FRAC=0.60, FOCUS_SAT_LEVEL=254, FOCUS_SAT_MAX=0.995,
                FOCUS_MEAN_MIN=8.0, FOCUS_NOISE_CA=1.2, FOCUS_NOISE_CB=0.9, FOCUS_SIG_N_MIN=0.29,
                FOCUS_SETTLE_REL=0.03, FOCUS_MEAN_DRIFT_MAX=0.15, FOCUS_MEAN_JITTER_MAX=0.50)
    for k, v in want.items():
        check(getattr(fm, k) == v, "%s is %r, the port says %r" % (k, getattr(fm, k), v))
    defaults = dict(step=0.25, frames=3, fall_rel=0.10, n_fall=2, noise_k=4.0, flat_k=10.0,
                    prom_rel=1.15, prom_k=8.0, verify_rel=0.10, settle_rel=0.03, settle_k=5.0)
    check(dict(fm.FocusParams._DEFAULTS) == defaults, "FocusParams defaults changed: %r" % (dict(fm.FocusParams._DEFAULTS),))
    p = fm.FocusParams()
    check(all(getattr(p, k) == v for k, v in defaults.items()), "FocusParams() does not carry its defaults")
    check(p.with_(n_fall=3).n_fall == 3 and p.n_fall == 2, "with_ must copy, not mutate")
    for bad in (dict(step=0), dict(frames=0), dict(n_fall=0), dict(fall_rel=1.0), dict(fall_rel=0.0)):
        try:
            fm.FocusParams(**bad)
            check(False, "FocusParams accepted %r" % (bad,))
        except ValueError:
            pass
    try:
        fm.FocusParams(nonsense=1)
        check(False, "an unknown field was accepted")
    except TypeError:
        pass


@test
def t16_scan_protocol():
    """The state machine's contract: the first depth is z_top, every later depth is asked for exactly once and exactly one
    step deeper, a depth it did not ask for is refused, a finished scan refuses more, and a window that cannot hold a scan
    is refused at construction."""
    scan = fm.FocusScan(-1.0, 0.5)
    check(scan.first_z() == -1.0 and scan.falls == 0 and scan.best_index == -1, "fresh scan")
    check(scan.feed(-1.0, 1.0, 0.001, 0.0, 100.0) == ("move", -0.75), "second depth is one step deeper")
    check(scan.best_index == 0 and scan.falls == 0, "best so far is the first depth")
    check(scan.feed(-0.75, 2.0, 0.001, 0.0, 100.0) == ("move", -0.5) and scan.best_index == 1, "a larger score is the new best")
    check(scan.feed(-0.5, 0.5, 0.001, 0.0, 100.0) == ("move", -0.25) and scan.falls == 1, "a fall counts")
    for bad_z in (-0.5, 0.0, -0.1, 3.0):
        try:
            scan.feed(bad_z, 1.0, 0.001, 0.0, 100.0)
            check(False, "a depth the scan did not ask for (%r) was accepted" % bad_z)
        except ValueError:
            pass
    check(scan.falls == 1, "a refused depth must not change the scan")
    r = scan.feed(-0.25, 0.4, 0.001, 0.0, 100.0)
    check(r[0] == "done" and r[1]["stopped"] == "fell" and r[1]["best_i"] == 1, "two falls end it: %r" % (r[:2],))
    try:
        scan.feed(0.0, 1.0, 0.001)
        check(False, "a finished scan accepted a depth")
    except RuntimeError:
        pass
    for z_top, z_bot in ((-0.25, 0.2), (0.1, 1.0), (-1.0, -0.1), (-0.2, 0.2)):
        try:
            fm.FocusScan(z_top, z_bot)
            check(False, "window [%g, %g] was accepted" % (z_top, z_bot))
        except ValueError:
            pass
    fm.FocusScan(-0.25, 0.25)                                    # exactly two steps: allowed
    # ... and ends at the window's end when the score never falls: peak below the window
    scan = fm.FocusScan(-0.5, 0.0)
    out = [scan.feed(-0.5, 1.0, 1e-4, 0.0, 100.0), scan.feed(-0.25, 2.0, 1e-4, 0.0, 100.0), scan.feed(0.0, 3.0, 1e-4, 0.0, 100.0)]
    check(out[0][0] == "move" and out[1][0] == "move" and out[2][:2] == ("fail", "peak_below_window"), "never fell: %r" % (out,))
    check(out[2][2]["stopped"] == "window_end" and out[2][2]["deepest"] == 0.0, "window_end bookkeeping")


def _visit(ss, sg=1e-6, z_top=-2.0, z_bottom=1.0, n_fall=None):
    """Feed a list of scores; n_fall None means the DEFAULT parameters, so that a test that does not name n_fall reads
    FocusParams' own default (a test that passes n_fall explicitly cannot catch a changed default)."""
    scan = fm.FocusScan(z_top, z_bottom, fm.FocusParams() if n_fall is None else fm.FocusParams(n_fall=n_fall))
    z, vis, r = scan.first_z(), [], None
    for s in ss:
        vis.append(z)
        r = scan.feed(z, s, sg)
        if r[0] != "move":
            break
        z = r[1]
    return r, vis


@test
def t17_descent_stops_after_exactly_two_consecutive_falls():
    """The descent is monotone and stops after n_fall = 2 CONSECUTIVE fallen depths: not after one, not after three, and a
    recovery in between starts the count again."""
    r, vis = _visit([0.1, 0.3, 0.9, 1.0, 0.5, 0.2, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1])
    check(r[0] == "done" and len(vis) == 6, "two falls after the best: asked for %d depths, wanted 6 (%r)" % (len(vis), r[:2]))
    check(all(abs((b - a) - 0.25) < 1e-9 for a, b in zip(vis[:-1], vis[1:])), "monotone single steps down")
    r, vis = _visit([0.1, 0.3, 0.9, 1.0, 0.5, 0.95, 0.4, 0.3, 0.1, 0.1, 0.1, 0.1])
    check(r[0] == "done" and len(vis) == 8, "a recovery must reset the count: %d depths (%r)" % (len(vis), r[:2]))
    r, vis = _visit([0.1, 0.3, 0.9, 1.0, 0.5, 0.2, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1], n_fall=1)
    check(len(vis) == 5, "with n_fall = 1 the premise of this test changes (%d depths)" % len(vis))
    # a fall inside the noise is not a fall: sigma 0.1 makes 4 sigma = 0.4 the smallest fall that counts
    r, vis = _visit([0.1, 0.3, 0.9, 1.0, 0.8, 0.7, 0.75, 0.6, 0.55, 0.2, 0.1, 0.1], sg=0.1)
    check(len(vis) > 6, "falls inside 4 sigma must not end the scan (%d depths)" % len(vis))


@test
def t18_verify_rule():
    """focus_verify accepts a score not below s_peak - max(verify_rel x s_peak, noise_k x the larger noise)."""
    res = {"s_peak": 1.0, "sigma_peak": 0.01}
    check(abs(fm.focus_verify_need(res, 0.005) - 0.9) < 1e-12, "need with the 10 %% term governing: %r" % fm.focus_verify_need(res, 0.005))
    check(fm.focus_verify(res, 0.9, 0.005) and not fm.focus_verify(res, 0.8999, 0.005), "boundary of the 10 % term")
    res2 = {"s_peak": 1.0, "sigma_peak": 0.05}
    check(abs(fm.focus_verify_need(res2, 0.001) - 0.8) < 1e-12, "need with the peak's noise governing")
    check(abs(fm.focus_verify_need(res2, 0.1) - 0.6) < 1e-12, "need with the return depth's noise governing")
    check(fm.focus_verify(res2, 0.6, 0.1) and not fm.focus_verify(res2, 0.59, 0.1), "boundary of the noise terms")
    check(fm.focus_verify(res, 5.0, 0.0), "a higher score at the return depth is accepted")
    check(not fm.focus_verify(res, float("nan"), 0.0), "a NaN score must never verify")


@test
def t19_focus_depth_is_one_depth_for_the_session_and_the_route():
    """focus_depth: the median score, the largest sigma, the largest clipped fraction, the average mean, the spread and the
    noise-aware tolerance of one depth's frames - the numbers the session and the live route both act on."""
    def fr(v, sg=1e-6, sat=0.0, mean=100.0):
        return {"v": v, "sigma_v": sg, "sat": sat, "mean": mean}
    d = fm.focus_depth([fr(1.0, 1e-6, 0.0, 90.0), fr(6.0, 4e-6, 0.2, 100.0), fr(2.0, 2e-6, 0.1, 110.0)])
    check(d["score"] == 2.0, "score is the median (2.0), not the mean (3.0) or a middle by position: %r" % d["score"])
    check(d["sigma"] == 4e-6, "sigma is the LARGEST of the frames' sigma_v (the pessimistic one): %r" % d["sigma"])
    check(d["sat"] == 0.2, "sat is the largest clipped fraction: %r" % d["sat"])
    check(abs(d["mean"] - 100.0) < 1e-9, "mean is the average of the frames' means: %r" % d["mean"])
    check(d["n"] == 3 and d["spread"] == fm.focus_spread([1.0, 6.0, 2.0]), "n and spread: %r" % d)
    check(d["tol"] == fm.focus_settle_tol(4e-6, 2.0), "tol is the noise-aware tolerance of (largest sigma, median score): %r" % d["tol"])
    check(d["settled"] is False, "frames 1, 6 and 2 are far apart: not settled")
    still = fm.focus_depth([fr(2.0), fr(2.0), fr(2.0)])
    check(still["settled"] is True and still["spread"] == 0.0 and still["score"] == 2.0, "three equal frames settle: %r" % still)
    # an even count takes the middle two; the tolerance follows the SIGMA, so a noisy depth is allowed a wider spread than a quiet one
    ev = fm.focus_depth([fr(1.0), fr(2.0), fr(3.0), fr(4.0)])
    check(ev["score"] == 2.5 and ev["n"] == 4, "median of four frames is the mean of the middle two: %r" % ev["score"])
    quiet = fm.focus_depth([fr(1.00), fr(1.06), fr(1.00)], None)
    noisy = fm.focus_depth([fr(1.00, 0.05), fr(1.06, 0.05), fr(1.00, 0.05)], None)
    check(not quiet["settled"] and noisy["settled"] and noisy["tol"] > quiet["tol"] and quiet["spread"] == noisy["spread"],
          "a 6 %% spread at sigma 1e-6 is not settled but at sigma 0.05 it is: %r %r" % (quiet, noisy))
    # a frame with no finite score: score and sigma are nan, the depth is never settled, and it is for the caller to look at frame_problem first
    bad = fm.focus_depth([fr(2.0), fr(float("nan")), fr(2.0)])
    check(bad["score"] != bad["score"] and bad["settled"] is False and bad["spread"] == float("inf"), "a nan frame is never settled: %r" % bad)
    bad2 = fm.focus_depth([fr(2.0), fr(2.0, float("nan")), fr(2.0)])
    check(bad2["sigma"] != bad2["sigma"] and bad2["tol"] != bad2["tol"] and bad2["settled"] is False, "a nan sigma is never settled: %r" % bad2)
    try:
        fm.focus_depth([])
    except ValueError:
        pass
    else:
        check(False, "no frames must raise ValueError")
    # resolved: the score stands clear of its own noise (score >= noise_k x sigma, noise_k 4).  Where it does not, settled is
    # true of a number that means nothing (the tolerance is infinite for a score of 0 or less, on purpose), so the live route
    # reports settled only where resolved
    for v, sg, want in ((2.0, 1e-6, True), (2.0, 0.5, True), (2.0, 0.51, False), (1e-7, 3.3e-7, False), (0.0, 1e-6, False),
                        (-0.01, 1e-6, False), (1e-3, 0.0, True)):
        d = fm.focus_depth([fr(v, sg), fr(v, sg), fr(v, sg)])
        check(d["resolved"] is want, "resolved for score %g sigma %g must be %r: %r" % (v, sg, want, d))
    flat = fm.focus_depth([fr(0.0, 1e-6), fr(0.0, 1e-6), fr(0.0, 1e-6)])
    check(flat["settled"] is True and flat["resolved"] is False, "the case the flag was wrong about: settled but not resolved: %r" % flat)
    check(bad["resolved"] is False and bad2["resolved"] is False, "a nan score or sigma is never resolved")


def _scan_ss(ss, sg, z_top=-2.0, z_bottom=1.0):
    """FocusScan.feed on a list of scores with a sigma PER DEPTH (the other helpers give every depth one sigma, which cannot
    tell WHICH depth's sigma a guard takes).  Returns (the first non-move answer, the number of depths fed)."""
    scan = fm.FocusScan(z_top, z_bottom)
    z = scan.first_z()
    for i, s in enumerate(ss):
        r = scan.feed(z, s, sg[i], 0.0, 100.0)
        if r[0] != "move":
            return r, i + 1
        z = r[1]
    raise AssertionError("the scan asked for more depths than the %d scores given" % len(ss))


def _outcome(r):
    return (r[0], r[1]) if r[0] == "fail" else ("done", round(r[1]["z"], 3), r[1]["best_i"])


@test
def t20_each_guard_takes_the_sigma_of_the_right_depths():
    """The fall guard, the flat test and the prominence test each name WHICH depth's noise they take (the larger of the two
    compared depths; the largest of the whole scan; the larger of the first and the best).  Every other test gives all depths
    one sigma, so a guard that took another depth's would pass them all.  Here the sigma differs between depths, with a
    quiet control for each sequence that shows the sequence is sensitive to it."""
    ss = [0.1, 0.3, 0.8, 1.5, 2.0, 1.6, 1.55, 2.6, 2.8, 2.6, 1.5, 0.8]
    quiet = [0.01] * 12
    r, n = _scan_ss(ss, quiet)
    check(_outcome(r) == ("done", -0.98, 4) and n == 7, "control: with a quiet sigma the dip IS a fall: %r after %d depths" % (_outcome(r), n))
    # (a) the two dips (depths 5 and 6) are noisy: 4 x 0.12 = 0.48 > the 0.4 dip, so no fall; the scan goes on to the real peak
    sg = list(quiet)
    sg[5] = sg[6] = 0.12
    r, n = _scan_ss(ss, sg)
    check(_outcome(r) == ("done", 0.0, 8) and n == 12, "(a) a dip with the noise of ITS depth taken for a fall: %r after %d" % (_outcome(r), n))
    # (b) the noisy depth is the best so far (depth 4): the guard takes the larger of the compared depths' sigmas
    sg = list(quiet)
    sg[4] = 0.12
    r, n = _scan_ss(ss, sg)
    check(_outcome(r) == ("done", 0.0, 8), "(b) the best depth's noise is ignored by the fall guard: %r" % (_outcome(r),))
    # (c) flat is judged on the LARGEST sigma of the scan, wherever that depth is (last, then first; the best is neither)
    ssf = [0.2, 0.4, 0.8, 1.0, 0.6, 0.5]
    r, _ = _scan_ss(ssf, [0.01] * 6)
    check(_outcome(r) == ("done", -1.315, 3), "control: a range of 0.8 over a quiet sigma is not flat: %r" % (_outcome(r),))
    for noisy in (5, 0):
        sg = [0.01] * 6
        sg[noisy] = 0.12
        r, _ = _scan_ss(ssf, sg)
        check(_outcome(r) == ("fail", "flat"), "(c) the noisy depth %d is not the scan's largest sigma: %r" % (noisy, _outcome(r)))
    # (d) prominence takes the larger of the FIRST depth's and the BEST depth's sigma
    ssp = [0.40, 0.36, 0.42, 0.47, 0.36, 0.28]
    r, _ = _scan_ss(ssp, [0.001] * 6)
    check(_outcome(r) == ("done", -1.309, 3), "control: 0.07 over the first depth is prominent at a quiet sigma: %r" % (_outcome(r),))
    for sg in ([0.001] + [0.01] * 5, [0.01] + [0.001] * 5):
        r, _ = _scan_ss(ssp, sg)
        check(_outcome(r) == ("fail", "low_prominence"), "(d) sigma %r: prominence ignores one of the two depths: %r" % (sg[:2], _outcome(r)))


@test
def t21_the_noise_multiples_are_tested_at_their_boundary():
    """flat_k = 10 and prom_k = 8 are pinned as constants (t15); here their USE is pinned on both sides of the boundary, with
    the other conditions held satisfied: a range of 9 sigma is flat and 11 is not; a peak 7 sigma over the first depth is not
    prominent and 9 is (the ratio term, 1.15, is satisfied in all four)."""
    sg = [0.01] * 5
    r, _ = _scan_ss([0.50, 0.56, 0.59, 0.52, 0.50], sg)
    check(_outcome(r) == ("fail", "flat"), "a range of 9 sigma is flat: %r" % (_outcome(r),))
    r, _ = _scan_ss([0.50, 0.56, 0.61, 0.54, 0.50], sg)
    check(_outcome(r) == ("done", -1.524, 2), "a range of 11 sigma is not flat: %r" % (_outcome(r),))
    sg = [0.01] * 6
    r, _ = _scan_ss([0.40, 0.36, 0.42, 0.47, 0.36, 0.28], sg)
    check(_outcome(r) == ("fail", "low_prominence"), "7 sigma over the first depth (ratio 1.175) is not prominent: %r" % (_outcome(r),))
    r, _ = _scan_ss([0.40, 0.36, 0.42, 0.49, 0.36, 0.28], sg)
    check(_outcome(r) == ("done", -1.301, 3), "9 sigma over the first depth (ratio 1.225) is prominent: %r" % (_outcome(r),))


# ---------------------------------------------------------------------------------------------
# mutants: break the module on purpose; the tests named for each must fail
# ---------------------------------------------------------------------------------------------
class Mutant(object):
    def __init__(self, name, expect, apply):
        self.name, self.expect, self.apply = name, expect, apply


def _m_no_norm(fm_):
    orig = fm_.focus_stats

    def patched(img, roi=None, lag_a=None, lag_b=None, sat_level=fm_.FOCUS_SAT_LEVEL):
        st = orig(img, roi, lag_a, lag_b, sat_level)
        if st["v"] == st["v"]:
            st = dict(st)
            st["v"] = st["v"] * st["mean"] ** 2 / 1.0e4        # un-normalised (scaled so magnitudes stay sane)
        return st
    fm_.focus_stats = patched
    return lambda: setattr(fm_, "focus_stats", orig)


def _m_single_lag(fm_):
    orig = fm_.focus_stats

    def patched(img, roi=None, lag_a=None, lag_b=None, sat_level=fm_.FOCUS_SAT_LEVEL):
        # a gradient-energy score: D_1 only (no second lag to cancel the noise)
        a = np.asarray(img)
        r0 = fm_.focus_roi(a.shape) if roi is None else roi
        x0, y0, x1, y1 = r0
        r = np.ascontiguousarray(a[y0:y1, x0:x1], dtype=np.float32)
        m = float(np.mean(r, dtype=np.float64))
        st = orig(img, roi, lag_a, lag_b, sat_level)
        st = dict(st)
        st["v"] = fm_._focus_sqdiff(r, 1, 4) / (2.0 * m * m)
        return st
    fm_.focus_stats = patched
    return lambda: setattr(fm_, "focus_stats", orig)


def _m_plain_parabola(fm_):
    orig = fm_.focus_peak

    def patched(zs, ss):
        zs = [float(z) for z in zs]
        ss = [float(s) for s in ss]
        b = max(range(len(ss)), key=lambda i: ss[i])
        if b == 0 or b == len(ss) - 1:
            return (float("nan"), "edge")
        y0, y1, y2 = ss[b - 1], ss[b], ss[b + 1]
        den = y0 - 2 * y1 + y2
        x = 0.0 if den == 0 else max(-0.5, min(0.5, 0.5 * (y0 - y2) / den))
        return (zs[b] + x * (zs[b] - zs[b - 1]), "par")
    fm_.focus_peak = patched
    return lambda: setattr(fm_, "focus_peak", orig)


def _m_never_falls(fm_):
    orig = fm_.FocusScan._fell_from
    fm_.FocusScan._fell_from = lambda self, b, j: False
    return lambda: setattr(fm_.FocusScan, "_fell_from", orig)


def _m_no_noise_guard(fm_):
    orig = fm_.FocusScan._fell_from

    def patched(self, b, j):
        return self.ss[j] < self.ss[b] * (1.0 - self.p.fall_rel)
    fm_.FocusScan._fell_from = patched
    return lambda: setattr(fm_.FocusScan, "_fell_from", orig)


def _m_ignores_bottom(fm_):
    orig = fm_.FocusScan.feed

    def patched(self, z, s, sigma, sat=0.0, mean=None):
        self.z_bottom = self.z_bottom + 1.0                      # lets the scan ask for one more millimetre
        return orig(self, z, s, sigma, sat, mean)
    fm_.FocusScan.feed = patched
    return lambda: setattr(fm_.FocusScan, "feed", orig)


def _m_one_step_up_is_two(fm_):
    orig = fm_.FocusScan.feed

    def patched(self, z, s, sigma, sat=0.0, mean=None):
        r = orig(self, z, s, sigma, sat, mean)
        if r[0] == "move":
            self._expect = r[1] + 0.25
            return ("move", r[1] + 0.25)                         # skips every other depth
        return r
    fm_.FocusScan.feed = patched
    return lambda: setattr(fm_.FocusScan, "feed", orig)


def _m_fixed_settle(fm_):
    orig = fm_.focus_settle_tol
    fm_.focus_settle_tol = lambda sigma_v, v, p=None: 0.03
    return lambda: setattr(fm_, "focus_settle_tol", orig)


def _m_verify_always(fm_):
    orig = fm_.focus_verify
    fm_.focus_verify = lambda result, s_v, sigma_v, p=None: True
    return lambda: setattr(fm_, "focus_verify", orig)


def _m_no_dark(fm_):
    orig = fm_.frame_problem
    fm_.frame_problem = lambda st: None
    return lambda: setattr(fm_, "frame_problem", orig)


def _m_no_sat(fm_):
    old = fm_.FOCUS_SAT_MAX
    fm_.FOCUS_SAT_MAX = 2.0
    return lambda: setattr(fm_, "FOCUS_SAT_MAX", old)


def _m_no_flat(fm_):
    saved = dict(fm_.FocusParams._DEFAULTS)
    fm_.FocusParams._DEFAULTS["flat_k"] = 0.0
    fm_.FocusParams._DEFAULTS["prom_rel"] = 1.0
    fm_.FocusParams._DEFAULTS["prom_k"] = 0.0
    return lambda: (fm_.FocusParams._DEFAULTS.clear(), fm_.FocusParams._DEFAULTS.update(saved))


def _m_roi_frac(fm_):
    orig = fm_.focus_roi
    fm_.focus_roi = lambda shape, frac=0.9: orig(shape, frac)
    return lambda: setattr(fm_, "focus_roi", orig)


def _m_default(name, value):
    def apply(fm_):
        saved = dict(fm_.FocusParams._DEFAULTS)
        fm_.FocusParams._DEFAULTS[name] = value
        return lambda: (fm_.FocusParams._DEFAULTS.clear(), fm_.FocusParams._DEFAULTS.update(saved))
    return apply


def _m_source(owner, name, old, new):
    """A mutant made by editing one expression in the SOURCE of a method of `owner` (a class or the module) and
    recompiling it: the edit must apply exactly once, so a refactor that moves the expression fails loudly here instead of
    silently turning the mutant into a no-op."""
    def apply(fm_):
        target = fm_ if owner is None else getattr(fm_, owner)
        orig = getattr(target, name)
        src = textwrap.dedent(inspect.getsource(orig))
        if src.count(old) != 1:
            raise AssertionError("mutant source edit %r applies %d times in %s" % (old, src.count(old), name))
        ns = {}
        exec(compile(src.replace(old, new), "<mutant %s>" % name, "exec"), fm_.__dict__, ns)
        setattr(target, name, ns[name])
        return lambda: setattr(target, name, orig)
    return apply


def _m_const(name, value):
    def apply(fm_):
        old = getattr(fm_, name)
        setattr(fm_, name, value)
        return lambda: setattr(fm_, name, old)
    return apply


def _m_no_exposure_check(fm_):
    old = fm_.focus_mean_drift
    fm_.focus_mean_drift = lambda means: None                       # the drift is never computed, so never judged
    return lambda: setattr(fm_, "focus_mean_drift", old)


def _m_drift_is_range(fm_):
    old = fm_.focus_mean_drift

    def patched(means):
        vals = [float(m) for m in means] if means else []
        if len(vals) < 2 or not all(math.isfinite(m) and m > 0.0 for m in vals):
            return None
        return (max(vals) - min(vals)) / (sum(vals) / len(vals))           # the old max - min: flicker counts as drift
    fm_.focus_mean_drift = patched
    return lambda: setattr(fm_, "focus_mean_drift", old)


def _m_no_jitter_check(fm_):
    old = fm_.focus_mean_jitter
    fm_.focus_mean_jitter = lambda means: None                              # the jitter is never computed, so never judged
    return lambda: setattr(fm_, "focus_mean_jitter", old)


def _m_depth_always_resolved(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["resolved"] = True
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


def _m_first_z_bottom(fm_):
    orig = fm_.FocusScan.first_z
    fm_.FocusScan.first_z = lambda self: self.z_bottom              # the first move DOWN to the bottom
    return lambda: setattr(fm_.FocusScan, "first_z", orig)


def _m_falls_not_reset(fm_):
    orig = fm_.FocusScan.feed

    def patched(self, z, s, sigma, sat=0.0, mean=None):
        before = self._falls
        r = orig(self, z, s, sigma, sat, mean)
        if r[0] == "move" and before > 0 and self._falls == 0 and self._best != len(self.ss) - 1:
            self._falls = before                                     # a recovery does not start the count again
        return r
    fm_.FocusScan.feed = patched
    return lambda: setattr(fm_.FocusScan, "feed", orig)


def _m_verify_ignores_sigma(fm_):
    orig = fm_.focus_verify_need
    fm_.focus_verify_need = lambda result, sigma_v, p=None: orig(result, 0.0, p)
    return lambda: setattr(fm_, "focus_verify_need", orig)


def _m_depth_mean_score(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["score"] = sum(float(r["v"]) for r in results) / len(results)         # the mean of V, which one hot frame drags
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


def _m_depth_min_sigma(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["sigma"] = min(float(r["sigma_v"]) for r in results)                  # the most optimistic frame's noise
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


def _m_depth_min_sat(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["sat"] = min(float(r["sat"]) for r in results)                        # a clipped frame hidden by a clean one
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


def _m_depth_always_settled(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["settled"] = True
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


def _m_depth_tol_from_first_sigma(fm_):
    orig = fm_.focus_depth

    def patched(results, p=None):
        d = dict(orig(results, p))
        d["tol"] = fm_.focus_settle_tol(float(results[0]["sigma_v"]), d["score"], p)   # the first frame's noise, not the largest
        d["settled"] = bool(d["spread"] <= d["tol"])
        return d
    fm_.focus_depth = patched
    return lambda: setattr(fm_, "focus_depth", orig)


MUTANTS = [
    Mutant("V not divided by mean^2", ["t02_gain_invariance"], _m_no_norm),
    Mutant("single lag (gradient energy, noise does not cancel)", ["t03_white_noise_immunity", "t10_end_to_end_images"], _m_single_lag),
    Mutant("plain parabola instead of 1/S^2", ["t06_peak_estimator", "t08_outcomes_on_analytic_curves"], _m_plain_parabola),
    Mutant("scan never recognises a fall", ["t08_outcomes_on_analytic_curves", "t10_end_to_end_images"], _m_never_falls),
    Mutant("fall test without the noise guard", ["t09_noise_guard"], _m_no_noise_guard),
    Mutant("scan may go 1 mm below z_bottom", ["t07_path_properties", "t08_outcomes_on_analytic_curves"], _m_ignores_bottom),
    Mutant("scan skips every other depth", ["t07_path_properties"], _m_one_step_up_is_two),
    Mutant("settle tolerance fixed at 3 %", ["t11_settle_rule"], _m_fixed_settle),
    Mutant("verify always accepts", ["t10_end_to_end_images"], _m_verify_always),
    Mutant("dark frames not refused", ["t10_end_to_end_images"], _m_no_dark),
    Mutant("saturated best depth not refused", ["t10_end_to_end_images"], _m_no_sat),
    Mutant("no flat / prominence test", ["t08_outcomes_on_analytic_curves", "t10_end_to_end_images"], _m_no_flat),
    Mutant("ROI of 90 % instead of 60 %", ["t12_roi_and_inputs"], _m_roi_frac),
    Mutant("exposure drift never judged", ["t14_exposure_drift_is_judged"], _m_no_exposure_check),
    Mutant("exposure limit of 0.5 instead of 0.15", ["t14_exposure_drift_is_judged", "t15_constants_are_the_ported_ones"], _m_const("FOCUS_MEAN_DRIFT_MAX", 0.5)),
    Mutant("lag B of 3 instead of 4", ["t15_constants_are_the_ported_ones", "t01_formula_matches_bruteforce"], _m_const("FOCUS_LAG_B", 3)),
    Mutant("n_fall of 3 instead of 2", ["t15_constants_are_the_ported_ones", "t16_scan_protocol", "t17_descent_stops_after_exactly_two_consecutive_falls"], _m_default("n_fall", 3)),
    Mutant("the scan's first depth is the BOTTOM of the window", ["t07_path_properties", "t16_scan_protocol"], _m_first_z_bottom),
    Mutant("a recovery does not reset the fall count", ["t17_descent_stops_after_exactly_two_consecutive_falls"], _m_falls_not_reset),
    Mutant("verify ignores the noise at the return depth", ["t18_verify_rule"], _m_verify_ignores_sigma),
    Mutant("focus_depth scores a depth by the MEAN of its frames' V", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_mean_score),
    Mutant("focus_depth takes the SMALLEST sigma of the frames", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_min_sigma),
    Mutant("focus_depth takes the SMALLEST clipped fraction of the frames", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_min_sat),
    Mutant("focus_depth always says settled", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_always_settled),
    Mutant("focus_depth's tolerance from the first frame's sigma", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_tol_from_first_sigma),
    # the review round: which sigma each guard takes, and the noise multiples at their boundary
    Mutant("fall guard takes the sigma of the best depth only", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_fell_from", "max(self.sg[j], self.sg[b])", "self.sg[b]")),
    Mutant("fall guard takes the sigma of the compared depth only", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_fell_from", "max(self.sg[j], self.sg[b])", "self.sg[j]")),
    Mutant("flat test takes the sigma of the best depth", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_judge", "sig = max(sg) if sg else 0.0", "sig = sg[b] if sg else 0.0")),
    Mutant("flat test takes the smallest sigma of the scan", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_judge", "sig = max(sg) if sg else 0.0", "sig = min(sg) if sg else 0.0")),
    Mutant("prominence takes the sigma of the first depth only", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_judge", "p.prom_k * max(sg[0], sg[b])", "p.prom_k * sg[0]")),
    Mutant("prominence takes the sigma of the best depth only", ["t20_each_guard_takes_the_sigma_of_the_right_depths"],
           _m_source("FocusScan", "_judge", "p.prom_k * max(sg[0], sg[b])", "p.prom_k * sg[b]")),
    Mutant("flat test at half its multiple (5 sigma)", ["t21_the_noise_multiples_are_tested_at_their_boundary"],
           _m_source("FocusScan", "_judge", "p.flat_k * sig", "0.5 * p.flat_k * sig")),
    Mutant("flat test at twice its multiple (20 sigma)", ["t21_the_noise_multiples_are_tested_at_their_boundary"],
           _m_source("FocusScan", "_judge", "p.flat_k * sig", "2.0 * p.flat_k * sig")),
    Mutant("prominence at half its multiple (4 sigma)", ["t21_the_noise_multiples_are_tested_at_their_boundary"],
           _m_source("FocusScan", "_judge", "p.prom_k * max(sg[0], sg[b])", "0.5 * p.prom_k * max(sg[0], sg[b])")),
    Mutant("prominence at twice its multiple (16 sigma)", ["t21_the_noise_multiples_are_tested_at_their_boundary"],
           _m_source("FocusScan", "_judge", "p.prom_k * max(sg[0], sg[b])", "2.0 * p.prom_k * max(sg[0], sg[b])")),
    # exposure: a trend and a jitter limit, and resolved
    Mutant("exposure drift is the max - min of the means (flicker counts as drift)", ["t14b_exposure_drift_is_a_trend_and_jitter_has_its_own_limit"], _m_drift_is_range),
    Mutant("exposure jitter never judged", ["t14b_exposure_drift_is_a_trend_and_jitter_has_its_own_limit"], _m_no_jitter_check),
    Mutant("exposure jitter limit of 5 instead of 0.5", ["t14b_exposure_drift_is_a_trend_and_jitter_has_its_own_limit", "t15_constants_are_the_ported_ones"], _m_const("FOCUS_MEAN_JITTER_MAX", 5.0)),
    Mutant("focus_depth says resolved of a number that is noise", ["t19_focus_depth_is_one_depth_for_the_session_and_the_route"], _m_depth_always_resolved),
]


def run_tests(selected=None, quiet=False):
    results = {}
    for f in TESTS:
        if selected is not None and f.__name__ not in selected:
            continue
        try:
            f()
            results[f.__name__] = None
            if not quiet:
                print("  ok    %s" % f.__name__)
        except Exception as e:                      # noqa: B902 - a test may fail by any exception
            results[f.__name__] = "%s: %s" % (type(e).__name__, e)
            if not quiet:
                print("  FAIL  %s: %s" % (f.__name__, results[f.__name__].splitlines()[0][:200]))
                if not isinstance(e, AssertionError):
                    traceback.print_exc()
    return results


def main(argv):
    print("vision_core focus score and scan self-test (numpy %s)" % np.__version__)
    res = run_tests()
    bad = [k for k, v in res.items() if v]
    if bad:
        print("%d of %d tests FAILED" % (len(bad), len(res)))
        return 1
    print("all %d tests passed" % len(res))
    if "--mutants" not in argv:
        return 0
    print("mutation check: each defect below must make at least one of the named tests fail")
    survived, overstated = [], []
    for m in MUTANTS:
        undo = m.apply(fm)
        try:
            out = run_tests(selected=m.expect, quiet=True)
        finally:
            undo()
        failed = [k for k, v in out.items() if v]
        print("  %-60s %s" % (m.name, "caught by " + ", ".join(failed) if failed else "NOT CAUGHT"))
        if not failed:
            survived.append(m.name)
        idle = [k for k in m.expect if k not in failed]
        if idle:
            print("      ^ names %s, which did NOT fail: the list says more than the tests do" % ", ".join(idle))
            overstated.append(m.name)
    # the module must be whole again
    again = run_tests(quiet=True)
    check(not any(again.values()), "module not restored after the mutants: %r" % again)
    if survived:
        print("%d mutants SURVIVED: %s" % (len(survived), "; ".join(survived)))
        return 2
    if overstated:
        print("%d mutants name a test that does not catch them: %s" % (len(overstated), "; ".join(overstated)))
        return 3
    print("all %d mutants caught, and every test named for each one fails on it" % len(MUTANTS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
