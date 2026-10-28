"""Synthetic tests for aoi_core.py (the top camera's inspection of placed parts after the board is finished).

Run:
    python3 -I scripts/test_aoi.py

Every picture is synthetic (scripts/aoi_synth.py) with a known truth - the same board photographed
before and after a part is placed, with the board a fraction of a pixel elsewhere, the lamp brighter or
dimmer, noise and 8-bit rounding in between - so every number here is an error against that truth. What
this proves is the arithmetic and the logic: that a part the program placed is measured to a few microns
on these pictures, that an empty site, a wrong part, a part turned 90 degrees or a part 0.3 mm off is NEVER
passed, and that a doubtful measurement is "unknown" rather than "pass". It does NOT prove the optics: a
real board has solder paste, glare and shadows, and every threshold in aoi_core.py is a decision made on
these scenes (see its header). Nothing here opens a camera, a socket or a file.
"""
import json
import math
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, HERE)

import numpy as np

import aoi_core as ac
import aoi_synth as sy

print("python %s | numpy %s" % (sys.version.split()[0], np.__version__))

fails = []
T_START = time.time()


def check(name, cond, info=""):
    print(("PASS  " if cond else "FAIL  ") + name + ("   [" + info + "]" if info else ""))
    if not cond:
        fails.append(name)


def inspect(seed, pkg, J=None, tol=None, nbs_override=None, cam_offset=(0.0, 0.0), **kw):
    J = sy.cam_J(29.0) if J is None else J
    ref, post, part, nbs, truth = sy.pair(seed, pkg, J, **kw)
    r = ac.inspect_part(ref, post, part, {"J_px_per_mm": J}, tol=tol,
                        neighbours=nbs if nbs_override is None else nbs_override, cam_offset_mm=cam_offset)
    json.dumps(r)     # every answer is JSON, no numpy scalar anywhere
    return r, truth


def pos_err_um(r, truth):
    return math.hypot(r["offset_mm"]["x"] - truth[0], r["offset_mm"]["y"] - truth[1]) * 1000.0


def ang_err_deg(r, truth):
    return abs(ac.wrap(r["angle"]["measured_deg"] - truth[2], 180.0))


# ---------------------------------------------------------------------------------------------
# 1. small shared pieces
# ---------------------------------------------------------------------------------------------
check("wrap folds into (-p/2, p/2]", ac.wrap(190, 180) == 10 and ac.wrap(-90, 180) == 90 and ac.wrap(90, 180) == 90
      and abs(ac.wrap(-270, 360) - 90) < 1e-12 and ac.wrap(0, 180) == 0)
xs = np.linspace(-6, 6, 241)
import math as _m
err = max(abs(float(ac._ncdf(x)) - 0.5 * (1 + _m.erf(x / _m.sqrt(2)))) for x in xs)
check("_ncdf (tanh form) is within 1e-3 of the normal CDF", err < 1e-3, "max error %.2e" % err)
try:
    ac._inv2([[1.0, 2.0], [2.0, 4.0]])
    singular_ok = False
except ValueError:
    singular_ok = True
check("a singular camera matrix is refused, not inverted", singular_ok)
J0 = sy.cam_J(29.0, rot_deg=17.0, mirror=True, aniso=1.02)
check("_inv2 is the inverse", np.allclose(ac._inv2(J0) @ J0, np.eye(2), atol=1e-9))

import vision_core as vc
mism = [k for k in ("0201", "0402", "0603") if (abs(vc.PACKAGES[k]["L"] - ac.CHIPS[k]["L"]) > 1e-9
                                              or abs(vc.PACKAGES[k]["W"] - ac.CHIPS[k]["W"]) > 1e-9
                                              or abs(vc.PACKAGES[k]["term"] - ac.CHIPS[k]["term"]) > 1e-9)]
check("the chip bodies are vision_core.PACKAGES' for 0201 / 0402 / 0603 (one source of dimensions)", not mism, str(mism))

spec, why = ac.resolve_part({"pkg": "0402"})
check("resolve_part: a known package gives its nominal body", spec == {"pkg": "0402", "L": 1.0, "W": 0.5, "term": 0.25} and why is None)
spec, why = ac.resolve_part({"pkg": "custom", "L": 2.5, "W": 1.0, "term": 0.5})
check("resolve_part: explicit dimensions define a footprint with no package name", spec and spec["L"] == 2.5 and why is None)
check("resolve_part: an unknown package with no dimensions is package_unsupported",
      ac.resolve_part({"pkg": "SOT-23"}) == (None, "package_unsupported"))
check("resolve_part: a square or inverted body is package_unsupported (it has no long axis to measure)",
      ac.resolve_part({"pkg": "x", "L": 1.0, "W": 1.0, "term": 0.2})[1] == "package_unsupported"
      and ac.resolve_part({"pkg": "x", "L": 1.0, "W": 2.0, "term": 0.2})[1] == "package_unsupported")
check("resolve_part: terminals that fill the body are package_unsupported",
      ac.resolve_part({"pkg": "x", "L": 1.0, "W": 0.4, "term": 0.5})[1] == "package_unsupported")
check("resolve_part: NaN / non-dict are package_unsupported",
      ac.resolve_part({"pkg": "x", "L": float("nan"), "W": 0.4, "term": 0.1})[1] == "package_unsupported"
      and ac.resolve_part(None)[1] == "package_unsupported")

T402 = ac.tolerances(ac.CHIPS["0402"] | {"pkg": "0402"} if hasattr(dict, "__or__") else dict(ac.CHIPS["0402"], pkg="0402"))
check("tolerances: the defaults are a quarter of the width and five degrees",
      abs(T402["pos_mm"] - 0.125) < 1e-9 and T402["ang_deg"] == 5.0)
T201 = ac.tolerances(dict(ac.CHIPS["0201"], pkg="0201"))
check("tolerances: a 0201's default is a quarter of 0.3 mm", abs(T201["pos_mm"] - 0.075) < 1e-9, str(T201))
Ttiny = ac.tolerances({"pkg": "x", "L": 0.4, "W": 0.1, "term": 0.1})
check("tolerances: a part narrower than 0.16 mm never gets under POS_TOL_MIN_MM", Ttiny["pos_mm"] == ac.POS_TOL_MIN_MM, str(Ttiny))
Tov = ac.tolerances(dict(ac.CHIPS["0402"], pkg="0402"), {"pos_mm": 0.05, "ang_deg": 2, "size_rel": 0.2})
check("tolerances: the caller's numbers replace the defaults", Tov == {"pos_mm": 0.05, "ang_deg": 2.0, "size_rel": 0.2}, str(Tov))
Tbad = ac.tolerances(dict(ac.CHIPS["0402"], pkg="0402"), {"pos_mm": -1, "ang_deg": "x", "size_rel": float("nan")})
check("tolerances: a negative, non-numeric or NaN tolerance falls back to the default", Tbad == T402, str(Tbad))

# the camera service cuts crops of this size; the ring of empty places has to fit in them
for pkg in ("0201", "0402", "0603", "0805", "1206"):
    L = ac.CHIPS[pkg]["L"]
    ext = []
    for ang in ac.DECOY_ANGLES_DEG:
        cx, cy = ac.decoy_centre_mm(L, ang)
        # the decoy's window must clear the site's window in max-norm, and lie inside the crop
        ext.append((max(abs(cx), abs(cy)) - ac.decoy_half_mm(L) - ac.window_half_mm(L), max(abs(cx), abs(cy)) + ac.decoy_half_mm(L)))
    clear = min(e[0] for e in ext)
    within = max(e[1] for e in ext) <= ac.crop_half_mm(L) + 1e-9
    check("decoy ring %s: every empty place clears the site's window (by %.2f mm) and fits the crop (%.2f mm)"
          % (pkg, clear, ac.crop_half_mm(L)), clear >= ac.DECOY_GAP_MM - 1e-9 and within)
check("crop_half_mm never goes under CROP_MIN_HALF_MM", ac.crop_half_mm(0.3) >= ac.CROP_MIN_HALF_MM)
Jr = sy.cam_J(29.0, rot_deg=45.0)
check("crop_half_px: a camera turned 45 degrees needs a crop sqrt(2) wider than an aligned one",
      abs(ac.crop_half_px(1.0, Jr) / ac.crop_half_px(1.0, sy.cam_J(29.0)) - math.sqrt(2)) < 0.02,
      "%d vs %d" % (ac.crop_half_px(1.0, Jr), ac.crop_half_px(1.0, sy.cam_J(29.0))))

# binning keeps the axis where it was
a = np.arange(10 * 12, dtype=np.float32).reshape(10, 12)
b, cb = ac.bin_down(a, 3, ((12 - 1) / 2.0, (10 - 1) / 2.0))
# 10 rows -> 9 used (trim 1 off the top edge: top = 0, bottom = 1 since (10 - 9) // 2 = 0), 12 cols -> 12
check("bin_down: shape and the axis pixel (a binned pixel's middle is f.i + left + (f-1)/2)",
      b.shape == (3, 4) and abs(cb[0] - ((11 / 2.0) - 0 - 1.0) / 3.0) < 1e-9 and abs(cb[1] - ((9 / 2.0) - 0 - 1.0) / 3.0) < 1e-9, str((b.shape, cb)))
# an object at a known machine offset stays at that offset through binning
J1 = sy.cam_J(12.0)
ref1, post1, part1, nbs1, tr1 = sy.pair(5, "0402", J1, true=(0.05, -0.03, 4.0), programmed_ang=0.0, shift=(0.4, 0.2))
r1 = ac.inspect_part(ref1, post1, part1, {"J_px_per_mm": J1})
check("a 12 um/px picture is binned (to 0.03 mm) and the part still measured to a few microns",
      r1["evidence"]["bin"] == 2 and r1["verdict"] == "pass" and pos_err_um(r1, tr1) < 5.0, "bin %s, err %.2f um" % (r1["evidence"].get("bin"), pos_err_um(r1, tr1)))

# ---------------------------------------------------------------------------------------------
# 2. shift between two pictures
# ---------------------------------------------------------------------------------------------
rng = np.random.default_rng(1)
shape = (200, 200)
lay = sy.make_layers(rng, shape)
base = sy.paint_board(lay, shape)
for sh in ((3.0, -2.0), (0.0, 0.0), (-4.0, 5.0)):
    a1 = ac._blur(sy.paint_board(lay, shape).astype(np.float32), 0.8)
    b1 = ac._blur(sy.paint_board(lay, shape, sh).astype(np.float32), 0.8)
    du, dv, peak, ratio = ac.phase_shift(a1, b1)
    check("phase_shift %s: the whole-pixel part is right (to 0.3 px), peak %.2f" % (str(sh), peak),
          abs(du - sh[0]) < 0.3 and abs(dv - sh[1]) < 0.3 and peak > 0.2, "du %.3f dv %.3f" % (du, dv))
fs = ac.frame_shift(np.rint(a1), np.rint(a1))
check("frame_shift of a frame against itself is zero", fs["px"] < 1e-6 and fs["peak"] > 0.9, str(fs))
fs = ac.frame_shift(np.rint(ac._blur(sy.paint_board(lay, shape).astype(np.float32), 0.8)),
                    np.rint(ac._blur(sy.paint_board(lay, shape, (1.0, 0.0)).astype(np.float32), 0.8)), half=90)
check("frame_shift sees a one pixel move (the 'has the gantry stopped ringing' test)", abs(fs["du"] - 1.0) < 0.15 and abs(fs["dv"]) < 0.15, str(fs))

# registration recovers shift, gain and offset to a few hundredths of a pixel
errs = []
for k in range(6):
    sh = tuple(np.random.default_rng(40 + k).uniform(-2.5, 2.5, 2))
    gain, offs = 0.93 + 0.03 * k, -9.0 + 3.0 * k
    ra = sy.render(lay, shape, sy.cam_J(29.0), noise=1.5, seed=k, noise_corr=0.8)
    rb = sy.render(lay, shape, sy.cam_J(29.0), shift=sh, gain=gain, offset=offs, noise=1.5, seed=100 + k, noise_corr=0.8)
    reg = ac.register(ra, rb, np.ones(shape, np.float32))
    errs.append((math.hypot(reg["du"] - sh[0], reg["dv"] - sh[1]), abs(reg["gain"] - gain), reg["ok"]))
check("register: shift to 0.03 px and gain to 0.01 on six boards with noise, shift 0..2.5 px, gain 0.93..1.08",
      all(e[2] for e in errs) and max(e[0] for e in errs) < 0.03 and max(e[1] for e in errs) < 0.01, str([(round(e[0], 3), round(e[1], 4)) for e in errs]))
flat = sy.render(sy.make_layers(np.random.default_rng(3), shape, flat=True), shape, sy.cam_J(29.0), noise=1.5, seed=7)
flat2 = sy.render(sy.make_layers(np.random.default_rng(3), shape, flat=True), shape, sy.cam_J(29.0), shift=(0.7, 0.4), noise=1.5, seed=8)
reg = ac.register(flat, flat2, np.ones(shape, np.float32))
check("register: a bare soldermask (no texture) is refused, never guessed", (not reg["ok"]) and reg["why"] in ("untextured", "not_converged", "poor_fit"), str((reg["why"], reg["shift_se_px"])))
reg = ac.register(ra, rb, np.zeros(shape, np.float32))
check("register: no pixels to register on is no_overlap", not reg["ok"] and reg["why"] == "no_overlap")
big = sy.render(lay, shape, sy.cam_J(29.0), shift=(30.0, 0.0), noise=1.0, seed=3)
reg = ac.register(ra, big, np.ones(shape, np.float32))
check("register: a board 30 px away is not registered as if it were close (not ok, or at least right)",
      (not reg["ok"]) or abs(reg["du"] - 30.0) < 0.5, str((reg["ok"], reg["why"], round(reg["du"], 2))))
other = sy.render(sy.make_layers(np.random.default_rng(99), shape), shape, sy.cam_J(29.0), noise=1.5, seed=5, noise_corr=0.8)
reg = ac.register(ra, other, np.ones(shape, np.float32))
check("register: a different board entirely is refused (the residual is structure, not noise)", not reg["ok"], str((reg["why"], reg["structure"])))
goodstruct = []
for k in range(4):
    a2 = sy.render(lay, shape, sy.cam_J(29.0), noise=1.5, seed=200 + k, noise_corr=1.2)
    b2 = sy.render(lay, shape, sy.cam_J(29.0), shift=(0.3 * k, -0.2 * k), gain=1.03, offset=2.0, noise=1.5, seed=300 + k, noise_corr=1.2)
    goodstruct.append(ac.register(a2, b2, np.ones(shape, np.float32)))
check("register: a registered pair's leftover is ~noise (structure %.2f..%.2f, limit %.1f)" % (min(g["structure"] for g in goodstruct), max(g["structure"] for g in goodstruct), ac.REG_STRUCTURE_MAX),
      all(g["ok"] for g in goodstruct) and max(g["structure"] for g in goodstruct) < 0.8 * ac.REG_STRUCTURE_MAX)

# ---------------------------------------------------------------------------------------------
# 3. accuracy of the measurement over many boards, cameras and chips
# ---------------------------------------------------------------------------------------------
rng = np.random.default_rng(11)
rows = []
t_sweep = time.time()
for i in range(24):
    pkg = ["0201", "0402", "0603", "0805"][i % 4]
    um = float(rng.uniform(18, 40))
    Jv = sy.cam_J(um, rot_deg=float(rng.choice([0, 90, 180, 270])) + float(rng.uniform(-2, 2)), mirror=bool(rng.random() < 0.5),
                  aniso=float(rng.uniform(0.98, 1.02)))
    ang = float(rng.uniform(0, 180))
    tx, ty = rng.uniform(-0.04, 0.04, 2)
    td = ang + float(rng.uniform(-2.5, 2.5))
    r, truth = inspect(int(rng.integers(1 << 30)), pkg, J=Jv, true=(tx, ty, td), programmed_ang=ang,
                       shift=tuple(rng.uniform(-2, 2, 2)), gain=float(rng.uniform(0.92, 1.08)), offset=float(rng.uniform(-8, 8)),
                       noise=float(rng.uniform(0.8, 2.5)), noise_corr=float(rng.choice([0.0, 0.8])),
                       blur=float(rng.choice([0.55, 0.8, 1.1])), v_body=float(rng.choice([45.0, 70.0, 150.0])),
                       v_term=float(rng.choice([205.0, 180.0, 230.0])))
    rows.append((pkg, r, truth))
good = [x for x in rows if x[1]["present"] is True]
check("accuracy sweep (24 boards): the part is found on every one", len(good) == len(rows), "%d of %d" % (len(good), len(rows)))
pe = np.array([pos_err_um(r, t) for _, r, t in good])
ae = np.array([ang_err_deg(r, t) for _, r, t in good])
ps = np.array([r["offset_mm"]["sigma"] * 1000.0 for _, r, _t in good])
as_ = np.array([r["angle"]["sigma_deg"] for _, r, _t in good])
check("accuracy sweep: position error median %.2f um, 90th %.2f, worst %.2f (limit 4 / 8 / 15)" % (np.median(pe), np.percentile(pe, 90), pe.max()),
      np.median(pe) < 4.0 and np.percentile(pe, 90) < 8.0 and pe.max() < 15.0)
check("accuracy sweep: angle error median %.3f deg, 90th %.3f, worst %.3f (limit 0.3 / 0.8 / 2.0)" % (np.median(ae), np.percentile(ae, 90), ae.max()),
      np.median(ae) < 0.3 and np.percentile(ae, 90) < 0.8 and ae.max() < 2.0)
zp, za = pe / ps, ae / as_
check("sigma calibration: position error / sigma - median %.2f, 90th %.2f, worst %.2f (the guard band is 2 sigma; limit worst < 3)"
      % (np.median(zp), np.percentile(zp, 90), zp.max()), zp.max() < 3.0)
check("sigma calibration: angle error / sigma - median %.2f, 90th %.2f, worst %.2f (limit worst < 3)"
      % (np.median(za), np.percentile(za, 90), za.max()), za.max() < 3.0)
check("the part's colours do not matter: dark, grey and bright bodies, silver and bright terminals, all measured",
      all(r["verdict"] == "pass" for _, r, _t in good), str([(p, r["code"]) for p, r, _t in good if r["verdict"] != "pass"]))
res_ratio = [r["evidence"]["residual_ratio"] for _, r, _t in good]
check("a good part's leftover is within the shape limit with room to spare (max %.2f of limit %.1f)" % (max(res_ratio), ac.SHAPE_RESIDUAL),
      max(res_ratio) < 0.7 * ac.SHAPE_RESIDUAL)
check("the edge blur is fitted: sigma in the 0.4..1.4 px range for blur 0.55..1.1 pictures",
      all(0.4 <= r["evidence"]["edge_sigma_px"] <= 1.4 for _, r, _t in good), str(sorted(set(round(r["evidence"]["edge_sigma_px"], 2) for _, r, _t in good))[:6]))
print("      (sweep took %.0f s, %.2f s per part)" % (time.time() - t_sweep, (time.time() - t_sweep) / len(rows)))

# ---------------------------------------------------------------------------------------------
# 4. the convention: signs, mirrors, the camera's own offset
# ---------------------------------------------------------------------------------------------
Jm = sy.cam_J(29.0, rot_deg=90.0, mirror=True)
r, truth = inspect(21, "0402", J=Jm, true=(0.10, -0.06, 0.0), programmed_ang=0.0, shift=(0.5, 0.2))
check("a mirrored, 90-degree camera: the part is where the machine axes say (+0.100, -0.060), error %.1f um" % pos_err_um(r, truth),
      r["present"] and pos_err_um(r, truth) < 4.0)
ref, post, part, nbs, truth = sy.pair(21, "0402", Jm, true=(0.10, -0.06, 0.0), programmed_ang=0.0, shift=(0.5, 0.2))
Jwrong = Jm * np.array([[-1.0, 1.0]])             # the machine-x column negated: a wrong sign in the page's calibration
rw = ac.inspect_part(ref, post, part, {"J_px_per_mm": Jwrong})
check("the sign of J decides the sign of the answer: with machine x negated in J the part reports x = -0.100, not +0.100",
      rw["present"] and abs(rw["offset_mm"]["x"] + 0.10) < 0.01 and abs(rw["offset_mm"]["y"] + 0.06) < 0.01, str(rw["offset_mm"]))
rc = ac.inspect_part(ref, post, part, {"J_px_per_mm": Jm}, cam_offset_mm=(0.012, -0.007))
r0 = ac.inspect_part(ref, post, part, {"J_px_per_mm": Jm})
check("cam_offset_mm (where the camera really was minus where it was sent) is added to the part's error",
      abs(rc["offset_mm"]["x"] - r0["offset_mm"]["x"] - 0.012) < 1e-4 and abs(rc["offset_mm"]["y"] - r0["offset_mm"]["y"] + 0.007) < 1e-4
      and rc["offset_mm"]["cam"] == [0.012, -0.007])
r, truth = inspect(22, "0402", true=(0.0, 0.0, 180.0), programmed_ang=0.0, shift=(0.7, 0.3))
check("a chip turned 180 degrees is the same chip: pass (two-terminal parts are symmetric)", r["verdict"] == "pass", "%s %s" % (r["verdict"], r["code"]))
r, truth = inspect(23, "0603", true=(0.0, 0.0, 33.0 + 2.0), programmed_ang=33.0, shift=(-0.4, 0.9))
check("a programmed angle of 33 degrees (the program's R) is measured as 2 degrees of error, not 35",
      abs(r["angle"]["error_deg"] - 2.0) < 0.4 and abs(r["angle"]["expected_deg"] - 33.0) < 1e-9, str(r["angle"]))
ref, post, part, nbs, truth = sy.pair(24, "0402", sy.cam_J(29.0), true=(0.0, 0.0, 90.0), programmed_ang=0.0, shift=(0.3, 0.3))
part2 = dict(part, axis0_deg=90.0)
r90 = ac.inspect_part(ref, post, part2, {"J_px_per_mm": sy.cam_J(29.0)})
check("axis0_deg (the long-axis convention): a part at 90 degrees is on-program when the convention says the long axis starts at 90",
      r90["verdict"] == "pass" and abs(r90["angle"]["error_deg"]) < 0.5, "%s %s" % (r90["verdict"], r90["angle"]))

# ---------------------------------------------------------------------------------------------
# 5. the verdict logic on its own
# ---------------------------------------------------------------------------------------------
T = {"pos_mm": 0.125, "ang_deg": 5.0, "size_rel": 0.12}
good_m = {"present": True, "pos_err_mm": 0.02, "pos_sigma_mm": 0.002, "ang_err_deg": 1.0, "ang_sigma_deg": 0.2, "size": "ok", "shape_ok": True}
check("judge: a good measurement passes", ac.judge(good_m, T)[:2] == ("pass", "ok"))
check("judge: not present is a failure, 'missing'", ac.judge({"present": False}, T)[:2] == ("fail", "missing"))
check("judge: presence undecided is unknown, never pass", ac.judge({"present": None}, T)[:2] == ("unknown", "weak_evidence"))
check("judge: offset beyond the tolerance by more than 2 sigma fails", ac.judge(dict(good_m, pos_err_mm=0.14), T)[:2] == ("fail", "offset"))
check("judge: offset at the tolerance (inside the 2 sigma band) is unknown, not pass", ac.judge(dict(good_m, pos_err_mm=0.124), T)[:2] == ("unknown", "offset_uncertain"))
check("judge: offset well inside passes", ac.judge(dict(good_m, pos_err_mm=0.100), T)[0] == "pass")
check("judge: angle beyond the tolerance fails", ac.judge(dict(good_m, ang_err_deg=7.0), T)[:2] == ("fail", "rotated"))
check("judge: angle at the tolerance is unknown", ac.judge(dict(good_m, ang_err_deg=4.9), T)[:2] == ("unknown", "rotated_uncertain"))
check("judge: a sigma that is None or NaN makes the check uncertain, never ok",
      ac.judge(dict(good_m, pos_sigma_mm=None), T)[:2] == ("unknown", "offset_uncertain")
      and ac.judge(dict(good_m, ang_sigma_deg=float("nan")), T)[:2] == ("unknown", "rotated_uncertain"))
check("judge: a bad size fails", ac.judge(dict(good_m, size="bad"), T)[:2] == ("fail", "size_mismatch"))
check("judge: an undetermined size is unknown", ac.judge(dict(good_m, size="undetermined"), T)[:2] == ("unknown", "size_undetermined"))
check("judge: a shape the model does not explain is a review, not a failure", ac.judge(dict(good_m, shape_ok=False), T)[:2] == ("unknown", "shape_residual"))
check("judge: a failure outranks an uncertainty (offset bad + angle uncertain = fail)",
      ac.judge(dict(good_m, pos_err_mm=0.2, ang_err_deg=4.9), T)[:2] == ("fail", "offset"))
check("judge: the tolerance is the caller's: 0.05 mm turns 0.06 mm of error into a failure",
      ac.judge(dict(good_m, pos_err_mm=0.06), dict(T, pos_mm=0.05))[:2] == ("fail", "offset"))

# the same boundaries on pictures
J = sy.cam_J(29.0)
verd = {}
for err_mm in (0.100, 0.125, 0.145):
    r, truth = inspect(31, "0402", true=(err_mm, 0.0, 0.0), programmed_ang=0.0, shift=(0.4, -0.3))
    verd[err_mm] = (r["verdict"], r["code"])
check("0402 at 0.100 / 0.125 / 0.145 mm off (tolerance 0.125): pass / unknown / fail", verd == {0.100: ("pass", "ok"), 0.125: ("unknown", "offset_uncertain"), 0.145: ("fail", "offset")}, str(verd))
verd = {}
for deg in (3.0, 5.0, 8.0):
    r, truth = inspect(32, "0603", true=(0.0, 0.0, deg), programmed_ang=0.0, shift=(0.4, -0.3))
    verd[deg] = (r["verdict"], r["code"])
check("0603 at 3 / 5 / 8 degrees (tolerance 5): pass / unknown / fail", verd == {3.0: ("pass", "ok"), 5.0: ("unknown", "rotated_uncertain"), 8.0: ("fail", "rotated")}, str(verd))
r, truth = inspect(33, "0402", tol={"pos_mm": 0.05}, true=(0.07, 0.0, 0.0), programmed_ang=0.0, shift=(0.2, 0.2))
check("a stricter tolerance from the caller (0.05 mm) fails a part 0.07 mm off", r["verdict"] == "fail" and r["code"] == "offset" and r["tol"]["pos_mm"] == 0.05, str(r["tol"]))

# ---------------------------------------------------------------------------------------------
# 6. what must NEVER be passed
# ---------------------------------------------------------------------------------------------
never = []
t_never = time.time()
for pkg, seed in (("0201", 41), ("0402", 42), ("0603", 43), ("0805", 44)):
    Jn = sy.cam_J(29.0 if pkg != "0201" else 20.0)
    sh = (0.6 * (seed % 3 - 1) + 0.3, -0.5)
    never.append(("%s: nothing placed" % pkg, inspect(seed, pkg, J=Jn, absent=True, shift=sh, gain=1.05, offset=-4)))
    never.append(("%s: nothing placed, board also turned 0.15 deg and 0.05 %% bigger" % pkg,
                  inspect(seed + 1, pkg, J=Jn, absent=True, shift=sh, warp=(0.15, 1.0005), gain=0.96, offset=3)))
    never.append(("%s: turned 90 degrees" % pkg, inspect(seed + 2, pkg, J=Jn, true=(0.0, 0.0, 90.0), programmed_ang=0.0, shift=sh)))
    never.append(("%s: 0.45 mm off" % pkg, inspect(seed + 3, pkg, J=Jn, true=(0.0, 0.45, 0.0), programmed_ang=0.0, shift=sh)))
never.append(("0402 site, 0603 placed", inspect(51, "0402", placed_pkg="0603", shift=(0.5, 0.5))))
never.append(("0603 site, 0402 placed", inspect(52, "0603", placed_pkg="0402", shift=(0.5, 0.5))))
never.append(("0603 site, 0805 placed", inspect(53, "0603", placed_pkg="0805", shift=(0.5, 0.5))))
never.append(("0805 site, 0603 placed", inspect(54, "0805", placed_pkg="0603", shift=(0.5, 0.5))))
never.append(("0402 site, 0201 placed", inspect(55, "0402", placed_pkg="0201", shift=(0.5, 0.5))))
never.append(("0402 site, a tombstone (0.5 x 0.5 mm) standing there",
              inspect(56, "0402", absent=True, shift=(0.4, 0.2), extra_post=[sy.chip_dict("0402", 0, 0, 0, L=0.5, W=0.5, term=0.12)])))
for name, (r, truth) in never:
    check("never passed: %s -> %s %s" % (name, r["verdict"], r["code"]), r["verdict"] == "fail",
          "present %s, evidence %s" % (r["present"], (r.get("evidence") or {}).get("ratio")))
check("the failures name their reason: empty sites are 'missing', a turned part 'rotated', an offset part 'offset'",
      all(r["code"] == "missing" for n, (r, t) in never if "nothing placed" in n)
      and all(r["code"] == "rotated" for n, (r, t) in never if "turned 90" in n)
      and all(r["code"] == "offset" for n, (r, t) in never if "0.45 mm off" in n),
      str([(n, r["code"]) for n, (r, t) in never if "nothing placed" in n or "turned" in n or "off" in n.split(":")[-1]][:20]))
check("a wrong-sized part is caught as a size (or an unexplained part), never as 'ok'",
      all(r["code"] in ("size_mismatch", "wrong_part", "offset", "rotated", "missing") for n, (r, t) in never if "placed" in n and "nothing" not in n))
print("      (never-pass set took %.0f s)" % (time.time() - t_never))

# an unlisted neighbour (a part placed next to the site that the caller did not list) is never a pass either
nbr = [{"x": 1.3, "y": 0.0, "ang": 0.0, "pkg": "0402"}, {"x": 0.0, "y": -1.1, "ang": 90.0, "pkg": "0402"}]
bad_unl = []
for k in range(4):
    r, truth = inspect(60 + k, "0402", absent=True, neighbours=nbr, nbs_override=[], shift=(0.3 * k - 0.4, 0.2), programmed_ang=0.0)
    bad_unl.append(r["verdict"])
check("an empty site with two UNLISTED placed neighbours is never passed (%s)" % ",".join(bad_unl), "pass" not in bad_unl)

# ---------------------------------------------------------------------------------------------
# 7. neighbours, bare boards, bad input
# ---------------------------------------------------------------------------------------------
r, truth = inspect(71, "0402", true=(0.02, 0.01, 1.0), programmed_ang=0.0, shift=(0.7, 0.3), neighbours=nbr)
check("two placed neighbours 0.8 mm away, LISTED: the part is measured to %.1f um and passes" % pos_err_um(r, truth),
      r["verdict"] == "pass" and pos_err_um(r, truth) < 5.0)
r, truth = inspect(72, "0402", absent=True, programmed_ang=0.0, shift=(0.7, 0.3), neighbours=nbr)
check("the same site EMPTY with the neighbours listed is 'missing', not the neighbour mistaken for the part", r["verdict"] == "fail" and r["code"] in ("missing", "wrong_part"), r["code"])
r, truth = inspect(73, "0402", true=(0.0, 0.0, 0.0), programmed_ang=0.0, shift=(0.5, 0.5), flat=True, noise=1.5)
check("a bare soldermask board (nothing to register on) is 'unknown', never a verdict on a guess",
      r["verdict"] == "unknown" and r["code"] == "registration_failed", "%s %s" % (r["code"], r["registration"]["why"]))
r, truth = inspect(74, "0402", absent=True, programmed_ang=0.0, shift=(0.9, -0.6), flat=True, noise=1.5)
check("... and an EMPTY bare-soldermask site is not passed either (the pads' ghost looks like a part: that is why)", r["verdict"] != "pass", "%s %s" % (r["verdict"], r["code"]))
r, truth = inspect(75, "0402", true=(0, 0, 0), programmed_ang=0.0, shift=(28.0, 0.0))
check("a board 28 px from where it was is not measured as if it were registered (never pass)", r["verdict"] != "pass", "%s %s" % (r["verdict"], r["code"]))
ref, post, part, nbs, truth = sy.pair(76, "0402", J, true=(0, 0, 0), programmed_ang=0.0)
cases = {
    "different sizes": ac.inspect_part(ref, post[:-3, :], part, {"J_px_per_mm": J}),
    "a NaN in the picture": ac.inspect_part(ref, np.where(np.arange(post.size).reshape(post.shape) == 500, np.nan, post.astype(float)), part, {"J_px_per_mm": J}),
    "a singular camera": ac.inspect_part(ref, post, part, {"J_px_per_mm": [[1, 2], [2, 4]]}),
    "no camera": ac.inspect_part(ref, post, part, {}),
    "a 1-D picture": ac.inspect_part(ref[0], post[0], part, {"J_px_per_mm": J}),
    "a bad cam offset": ac.inspect_part(ref, post, part, {"J_px_per_mm": J}, cam_offset_mm=(float("nan"), 0.0)),
    "no rot_deg number": ac.inspect_part(ref, post, dict(part, rot_deg=None), {"J_px_per_mm": J}),
}
check("bad input is 'unknown / bad_input', never a crash and never a pass: " + ", ".join(sorted(cases)),
      all(c["verdict"] == "unknown" and c["code"] == "bad_input" for c in cases.values()), str({k: c["code"] for k, c in cases.items()}))
check("an unsupported package is 'unknown / package_unsupported'", ac.inspect_part(ref, post, dict(part, pkg="SOT-23"), {"J_px_per_mm": J})["code"] == "package_unsupported")
tiny = ac.inspect_part(ref[80:140, 80:140], post[80:140, 80:140], part, {"J_px_per_mm": J})
check("a crop too small to hold the part's window is 'unknown / crop_too_small'", tiny["verdict"] == "unknown" and tiny["code"] == "crop_too_small", tiny["code"])
check("every answer carries the schema, the part's ref and k, and the tolerances it was judged against",
      all(c["schema"] == ac.SCHEMA and c["ref"] == part["ref"] and c["k"] == 1 for c in cases.values()))

# ---------------------------------------------------------------------------------------------
# 8. determinism, speed
# ---------------------------------------------------------------------------------------------
ref, post, part, nbs, truth = sy.pair(81, "0402", J, true=(0.03, 0.0, 2.0), programmed_ang=0.0, shift=(0.9, -0.4), gain=1.04, offset=-3)
t0 = time.time()
ra = ac.inspect_part(ref, post, part, {"J_px_per_mm": J})
dt = time.time() - t0
rb = ac.inspect_part(ref.copy(), post.copy(), dict(part), {"J_px_per_mm": J.copy()})
check("the same two pictures give the same answer to the last digit (no RNG anywhere)", json.dumps(ra, sort_keys=True) == json.dumps(rb, sort_keys=True))
check("one 0402 at 29 um/px is inspected in %.2f s (limit 6 s: a 300-part board is then minutes, overlapped with the head's moves)" % dt, dt < 6.0)

# ---------------------------------------------------------------------------------------------
# 9. the board
# ---------------------------------------------------------------------------------------------
def pr(ref_, k_, verdict, code="ok", ang=None):
    return {"ref": ref_, "k": k_, "verdict": verdict, "code": code, "angle": ang}


allp = [pr("R%d" % i, 1, "pass") for i in range(5)]
exp = [{"ref": "R%d" % i, "k": 1} for i in range(5)]
check("board_verdict: every expected part passed -> accept", ac.board_verdict(allp, exp)["verdict"] == "accept")
bv = ac.board_verdict(allp[:4] + [pr("R4", 1, "fail", "missing")], exp)
check("board_verdict: one failed part -> reject, and it is named", bv["verdict"] == "reject" and bv["failed"] == [{"ref": "R4", "k": 1, "code": "missing"}], str(bv["failed"]))
bv = ac.board_verdict(allp[:4] + [pr("R4", 1, "unknown", "weak_evidence")], exp)
check("board_verdict: an unknown (and no failure) -> review, never accept", bv["verdict"] == "review" and bv["counts"]["unknown"] == 1)
bv = ac.board_verdict(allp[:4], exp)
check("board_verdict: a part nobody inspected keeps the board from being accepted", bv["verdict"] == "review" and bv["not_inspected"] == [{"ref": "R4", "k": 1}], str(bv["verdict"]))
check("board_verdict: no parts at all is review, never accept", ac.board_verdict([], [])["verdict"] == "review" and ac.board_verdict(None)["verdict"] == "review")
bv = ac.board_verdict(allp + [pr("X1", 1, "pass")], exp)
check("board_verdict: a result for a part that is not on the list is reported, and does not make the board", bv["unexpected"] == [{"ref": "X1", "k": 1}] and bv["verdict"] == "accept")
bv = ac.board_verdict(allp[:4] + [pr("R4", 1, "fail", "missing"), pr("R3", 1, "unknown", "x")], exp)
check("board_verdict: a failure outranks an unknown", bv["verdict"] == "reject")
two = [pr("C1", 1, "pass"), pr("C1", 2, "fail", "offset")]
check("board_verdict: the same ref on two placements (k) are two parts", ac.board_verdict(two, [{"ref": "C1", "k": 1}, {"ref": "C1", "k": 2}])["verdict"] == "reject")
turned = [pr("R%d" % i, 1, "fail", "rotated", {"error_deg": 90.0 + (i - 3) * 0.5}) for i in range(6)]
check("convention_hint: most angle errors near 90 degrees suggest the long-axis convention is wrong",
      ac.convention_hint(turned)["suspect"] is True)
check("convention_hint: scattered errors do not", ac.convention_hint([pr("R%d" % i, 1, "pass", "ok", {"error_deg": e}) for i, e in enumerate([0.5, -1, 2, 0.1, 40, 70])])["suspect"] is False)
check("convention_hint: five or fewer measurements are too few to say", ac.convention_hint(turned[:3])["suspect"] is False)

print()
print("%.1f s" % (time.time() - T_START))
print("FAILED: " + ", ".join(fails) if fails else "all checks passed")
sys.exit(1 if fails else 0)
