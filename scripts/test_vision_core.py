"""Synthetic tests for vision_core.py (plan0201, commit C1): T1-T18 - and, at the end, the pure parts
of vision_session's B3 (commit C6): plan_axes, nozzle_axis and propose_offsets, on plain numbers.

Run both ways - the machine PC has OpenCV 4.x, this repo's own python may have 5.x:
    python3 -I scripts/test_vision_core.py
    <a python with OpenCV 4.x> -I scripts/test_vision_core.py

Every image is synthetic (scripts/vision_synth.py) with a known truth, so every number here is
an error against that truth. Nothing opens a socket, a camera or a file outside a subprocess
that imports vision_core with cv2 and numpy stubbed out (T17).
"""
import ast
import json
import math
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, HERE)

import cv2
import numpy as np

import vision_core as vc
import vision_synth as vs

print("python %s | cv2 %s | numpy %s" % (sys.version.split()[0], cv2.__version__, np.__version__))

fails = []
T_START = time.time()


def check(name, cond, info=""):
    print(("PASS  " if cond else "FAIL  ") + name + ("   [" + info + "]" if info else ""))
    if not cond:
        fails.append(name)


def nearest(P, truth):
    """Index of, and distance to, the nearest true point for each measured point."""
    d2 = ((P[:, None, :] - truth[None, :, :]) ** 2).sum(axis=2)
    k = d2.argmin(axis=1)
    return k, np.sqrt(d2[np.arange(len(P)), k])


def integer_frame(ij, IJ):
    """The fixed integer map ij = Q.IJ + o that index_lattice's own frame must be in."""
    X = np.column_stack([IJ, np.ones(len(IJ))])
    sol = np.linalg.lstsq(X, ij.astype(float), rcond=None)[0]
    Q, o = np.rint(sol[:2].T), np.rint(sol[2])
    return Q, o, bool((np.rint(IJ @ Q.T + o) == ij).all())


TW, TH = 3072, 2048          # top camera
BW, BH = 1280, 1024          # bottom camera
C_TOP = np.array([(TW - 1) / 2.0, (TH - 1) / 2.0])
C_BOT = np.array([(BW - 1) / 2.0, (BH - 1) / 2.0])


# ---------------------------------------------------------------------------------------
# T1-T5: dots on the top camera
# ---------------------------------------------------------------------------------------
def plate_image_test(polarity, **kw):
    M = vs.cam_matrix(16.0, 0.7, aniso=1.0004)       # true mm/px: 16.000 and 16.0064 um
    img, IJ, px = vs.render_dots(TW, TH, M, (0.237, -0.411), k1=2e-3, polarity=polarity, seed=3, **kw)
    det = vc.detect_blobs(img)
    lat = vc.index_lattice(det["points"], TW, TH)
    ij, mask = lat
    P, ij = det["points"][mask], ij[mask]
    k, err = nearest(P, px)
    fit = vc.fit_plate(P, ij, 1.0, TW, TH)
    aff = vc.fit_plate(P, ij, 1.0, TW, TH, deg=1)
    dec = vc.decompose_2x2(fit["J_mm_per_px"])
    sx_err = abs(dec["sx"] * 1000.0 / 16.0 - 1.0)
    sy_err = abs(dec["sy"] * 1000.0 / (16.0 * 1.0004) - 1.0)
    _, _, same_frame = integer_frame(ij, IJ[k])
    # Dots wholly inside the frame (detect_blobs drops any that touch the border, by design).
    rad = 0.25 / 0.016 + 2.0
    n_inside = int(((px[:, 0] > rad) & (px[:, 0] < TW - 1 - rad) & (px[:, 1] > rad) & (px[:, 1] < TH - 1 - rad)).sum())
    return {"det": det, "P": P, "ij": ij, "err": err, "fit": fit, "aff": aff, "sx_err": sx_err, "sy_err": sy_err,
            "frame_ok": same_frame, "n": len(P), "n_true": n_inside}


t = time.time()
r1 = plate_image_test("bright")
c_rms = float(np.sqrt((r1["err"] ** 2).mean()))
check("T1 dots: centroid rms < 0.035 px", c_rms < 0.035, "%.4f px over %d dots, max %.3f" % (c_rms, r1["n"], r1["err"].max()))
check("T1 dots: every dot indexed, in one consistent frame", r1["frame_ok"] and r1["n"] >= r1["n_true"],
      "%d indexed, %d rendered clear of the border" % (r1["n"], r1["n_true"]))
check("T1 dots: degree chosen = 3", r1["fit"]["deg"] == 3, "deg %d, hull %.2f" % (r1["fit"]["deg"], r1["fit"]["hull_frac"]))
check("T1 dots: fit rms < 1 um", r1["fit"]["rms_um"] < 1.0, "%.3f um, max %.3f um" % (r1["fit"]["rms_um"], r1["fit"]["max_um"]))
check("T1 dots: scale error < 5e-5", max(r1["sx_err"], r1["sy_err"]) < 5e-5, "x %.1e, y %.1e" % (r1["sx_err"], r1["sy_err"]))
check("T1 dots: the affine fit sees the distortion (rms > 5 um)", r1["aff"]["rms_um"] > 5.0,
      "affine %.2f um; cubic distortion over the hull %.1f um" % (r1["aff"]["rms_um"], r1["fit"]["distortion_max_um"]))
print("      (T1 %.1f s)" % (time.time() - t))

t = time.time()
r2 = plate_image_test("bright", vignette=0.3, defocus=2.0, dust=40)
check("T2 degraded (vignette 30 %, defocus 2 px, 40 specks): robust rms < 1.5 um", r2["fit"]["rms_um"] < 1.5,
      "%.3f um over %d dots, max %.2f um" % (r2["fit"]["rms_um"], r2["fit"]["n"], r2["fit"]["max_um"]))
check("T2 degraded: at least one dust-pulled dot rejected", r2["fit"]["rejected"] >= 1, "%d rejected" % r2["fit"]["rejected"])
print("      (T2 %.1f s)" % (time.time() - t))

t = time.time()
r3 = plate_image_test("dark")
c3 = float(np.sqrt((r3["err"] ** 2).mean()))
check("T3 dark dots: polarity found", r3["det"]["polarity"] == "dark", r3["det"]["polarity"])
check("T3 dark dots: same results as T1",
      c3 < 0.035 and r3["fit"]["deg"] == 3 and r3["fit"]["rms_um"] < 1.0 and max(r3["sx_err"], r3["sy_err"]) < 5e-5
      and r3["aff"]["rms_um"] > 5.0 and r3["frame_ok"],
      "centroid %.4f px, rms %.3f um, scale %.1e/%.1e, affine %.2f um" % (c3, r3["fit"]["rms_um"], r3["sx_err"], r3["sy_err"], r3["aff"]["rms_um"]))
print("      (T3 %.1f s)" % (time.time() - t))

M4 = vs.cam_matrix(3.75, 0.7, aniso=1.0004)
img4, IJ4, px4 = vs.render_dots(BW, BH, M4, (0.3, -0.2), k1=0.0, seed=4)
d4 = vc.detect_blobs(img4)
ij4, m4 = vc.index_lattice(d4["points"], BW, BH)
f4 = vc.fit_plate(d4["points"][m4], ij4[m4], 1.0, BW, BH)
dec4 = vc.decompose_2x2(f4["J_mm_per_px"])
e4 = max(abs(dec4["sx"] * 1000 / 3.75 - 1), abs(dec4["sy"] * 1000 / (3.75 * 1.0004) - 1))
check("T4 sparse grid at 3.75 um/px: degree drops to 1", f4["deg"] == 1, "%d dots, deg %d" % (f4["n"], f4["deg"]))
check("T4 sparse grid: scale error < 2e-4", e4 < 2e-4, "%.1e" % e4)

probe = np.array([C_TOP, [-60.0, -60.0], [TW + 80.0, TH / 2.0]])
_, inside = vc.apply_poly(r1["fit"]["model"], probe, flag=True)
check("T5 a point outside the dot hull is flagged", list(inside) == [True, False, False], str(list(inside)))


# ---------------------------------------------------------------------------------------
# T6-T7: plate session (point level: the image path is T1-T3's; this is the session maths)
# ---------------------------------------------------------------------------------------
def session_points(Mcam, Tk, rng, k1=2e-3, yaw_rad=0.0, pitch=1.0, plate_half=25, noise_px=0.015, margin=-20):
    """What detect_blobs returns at one pose, with T1's measured centroid noise (0.015 px),
    in shuffled order. yaw turns the camera about its own centre for this pose only. margin: how
    far inside the frame a dot centre must be (a dot cut by the border is not detected)."""
    Mp = vs.rot(math.degrees(yaw_rad)) @ Mcam if yaw_rad else Mcam
    IJ, px = vs.dot_grid(TW, TH, Mp, Tk, k1, pitch, plate_half=plate_half, margin=margin)
    order = rng.permutation(len(px))
    return IJ[order], px[order] + rng.normal(0.0, noise_px, (len(px), 2))


def run_session(A_true, poses, rng, yaw_per_mm_y=0.0, displace_at=None, displace=(0.0, 0.0), um=16.0, **plate):
    """Plays the plate session the way vision_session will: index pose 0, bootstrap poses
    predicted from T_0, then predictions from an affine fit to the poses so far. plate:
    session_points' plate and noise keywords (a dense 1 mm plate unless given)."""
    Mcam = vs.cam_matrix(um, 181.3)
    pitch = float(plate.get("pitch", 1.0))
    t0 = np.array([0.31, -0.22])
    obs, T_hist, G_hist = [], [], []
    report = {"frames": [], "checks": [], "T": T_hist, "G": G_hist}
    model0 = None
    for k, g in enumerate(poses):
        g = np.asarray(g, float)
        Tk = A_true @ g + t0 + rng.normal(0.0, 0.002, 2)
        if displace_at == k:
            Tk = Tk + np.asarray(displace, float)
        IJ, P = session_points(Mcam, Tk, rng, yaw_rad=yaw_per_mm_y * 1e-6 * g[1], **plate)
        if k == 0:
            ij, mask = vc.index_lattice(P, TW, TH)
            P, ij, IJ = P[mask], ij[mask], IJ[mask]
            f0 = vc.fit_plate(P, ij, pitch, TW, TH)
            report["fit0"] = f0
            model0 = f0["model"]
            T = vc.apply_poly(model0, C_TOP[None, :])[0]
            Q, o, ok0 = integer_frame(ij, IJ)
            report["Q"], report["o"] = Q, o
            report["frames"].append(ok0)
        else:
            if len(G_hist) < 3:
                T_pred, moved = T_hist[0], float(np.hypot(*(g - G_hist[0])))
            else:
                f = vc.fit_affine(np.array(G_hist), np.array(T_hist))
                T_pred, moved = f["M"] @ g + f["t"], None
            ij, T, err = vc.assign_to_session(P, model0, C_TOP, T_pred, pitch)
            ok, reason, detail = vc.check_assignment(T, T_pred, err, pitch, moved_mm=moved)
            report["checks"].append((k, ok, reason, detail))
            report["frac_max"] = max(report.get("frac_max", 0.0), float(err.max()) if err.size else 0.0)
            if not ok:
                report["stopped_at"] = k
                return None, report
            keep = err <= 0.3
            P, ij, IJ = P[keep], ij[keep], IJ[keep]
            report["frames"].append(bool((np.rint(IJ @ report["Q"].T + report["o"]) == ij).all()))
        obs.append({"g": g, "P": P, "ij": ij})
        T_hist.append(T)
        G_hist.append(g)
    return obs, report


rng6 = np.random.default_rng(6)
sx_t, sy_t, q_t, phi_t = 1.0030, 0.9980, 1.2e-4, 0.9
A_true = vs.rot(phi_t) @ np.array([[sx_t, sy_t * math.sin(q_t)], [0.0, sy_t * math.cos(q_t)]])
boot = [(0, 0), (0.3, 0), (0, 0.3), (2, 0), (0, 2)]
grid = []
for j, y in enumerate((-16, -8, 0, 8, 16)):
    xs = (-16, -8, 0, 8, 16) if j % 2 == 0 else (16, 8, 0, -8, -16)
    grid += [(x, y) for x in xs]
poses = boot + grid + [(0, 0)]          # plan_plate ends where it began: the repeat figure
t = time.time()
obs, rep = run_session(A_true, poses, rng6)
check("T6 session: 30 poses and the return to the start, every pose indexed and accepted",
      obs is not None and len(obs) == 31 and all(c[1] for c in rep["checks"]), "%d poses" % (0 if obs is None else len(obs)))
check("T6 session: every dot's index agrees with the truth at every pose", all(rep["frames"]),
      "%d of %d poses" % (sum(rep["frames"]), len(rep["frames"])))
sess = vc.solve_plate_session(obs, 1.0, TW, TH)
gs = vc.gantry_scale_report(sess["A"], sess["A_sigma"], (500.0, 500.0))
check("T6 session: scales recovered within 5e-5", abs(gs["scale_x"] - sx_t) < 5e-5 and abs(gs["scale_y"] - sy_t) < 5e-5,
      "x %.6f (true %.4f, sigma %.1e), y %.6f (true %.4f, sigma %.1e)" % (gs["scale_x"], sx_t, gs["sigma_x"], gs["scale_y"], sy_t, gs["sigma_y"]))
check("T6 session: non-orthogonality within 0.15 mrad", abs(gs["nonortho_mrad"] - q_t * 1000) < 0.15,
      "%.3f mrad (true %.3f)" % (gs["nonortho_mrad"], q_t * 1000))
# 0.12 mrad sits inside that tolerance of zero, so the check above would pass a solver that never
# saw the skew. 1 mrad does not: this one shows the figure is measured, not merely small.
A_q = vs.rot(phi_t) @ np.array([[sx_t, sy_t * math.sin(1e-3)], [0.0, sy_t * math.cos(1e-3)]])
obs_q, _ = run_session(A_q, poses, np.random.default_rng(36))
gs_q = vc.gantry_scale_report(vc.solve_plate_session(obs_q, 1.0, TW, TH)["A"], None, 500.0)
check("T6 session: an injected 1 mrad non-orthogonality reads 1 mrad within 0.15", abs(gs_q["nonortho_mrad"] - 1.0) < 0.15,
      "%.3f mrad" % gs_q["nonortho_mrad"])
check("T6 session: ppm_suggested = ppm / scale, report only", abs(gs["ppm_suggested"][0] - 500 / gs["scale_x"]) < 1e-9 and not gs["mirrored"],
      "%.3f / %.3f pulses/mm" % tuple(gs["ppm_suggested"]))
cam = vc.cam_preview_matrix(sess["J_mm_per_px"], sess["A"])
ana = -np.linalg.inv(vs.cam_matrix(16.0, 181.3)) @ A_true / 3.2
camM = np.array([[cam["xx"], cam["yx"]], [cam["xy"], cam["yy"]]])
rel = float(np.abs(camM - ana).max() / np.abs(ana).max())
check("T6 session: cam_preview within 0.5 % of the analytic d(px)/d(g)", rel < 0.005,
      "xx %.3f xy %.3f yx %.3f yy %.3f, worst %.2e" % (cam["xx"], cam["xy"], cam["yx"], cam["yy"], rel))
check("T6 session: intrinsic, gantry and repeat figures honest",
      sess["intrinsic_rms_um"] < 1.0 and 1.0 < sess["gantry_rms_um"] < 4.0 and sess["repeat_um"] is not None and sess["repeat_um"] < 10.0,
      "intrinsic %.2f um, gantry %.2f um, repeat %.2f um (2 um per axis injected)"
      % (sess["intrinsic_rms_um"], sess["gantry_rms_um"], sess["repeat_um"] if sess["repeat_um"] is not None else -1))

# Yaw indicator: inject 6 urad per mm of Y and read it back (report-only figure).
obs_y, _ = run_session(A_true, poses, np.random.default_rng(16), yaw_per_mm_y=6.0)
sy_ = vc.solve_plate_session(obs_y, 1.0, TW, TH)
check("T6 session: yaw indicator reads an injected 6 urad/mm slope", abs(sy_["yaw_slope_urad_per_mm_y"] - 6.0) < 1.0,
      "%.2f urad/mm (none injected above: %.2f)" % (sy_["yaw_slope_urad_per_mm_y"], sess["yaw_slope_urad_per_mm_y"]))

for label, A_b in (("plate turned 90 deg", vs.rot(90.9) @ np.diag([sx_t, sy_t])),
                   ("mirrored A", vs.rot(phi_t) @ np.diag([sx_t, -sy_t]))):
    obs_b, rep_b = run_session(A_b, boot, np.random.default_rng(26))
    check("T6 bootstrap with %s: indices correct at every pose" % label,
          obs_b is not None and all(rep_b["frames"]) and len(rep_b["frames"]) == len(boot), str(rep_b["frames"]))
    if obs_b is not None and label == "mirrored A":
        A_est = vc.fit_affine(np.array(rep_b["G"]), np.array(rep_b["T"]))["M"]
        check("T6 bootstrap with mirrored A: the mirror shows in A_est", bool(np.linalg.det(A_est) < 0), "det %.3f" % np.linalg.det(A_est))
print("      (T6 %.1f s)" % (time.time() - t))

# T7: poses that land 0.6 pitch beyond their prediction - at the first pose predicted from
# A_est (the plain 0.3-pitch rule) and at a bootstrap pose (the commanded-distance rule).
t7 = []
for at, disp in ((3, (0.6, 0.0)), (3, (0.0, 0.6)), (1, (0.6, 0.0)), (1, (0.0, 0.6))):
    obs7, rep7 = run_session(A_true, boot, np.random.default_rng(7), displace_at=at, displace=disp)
    c7 = [c for c in rep7["checks"] if c[0] == at]
    t7.append(obs7 is None and rep7.get("stopped_at") == at and bool(c7) and c7[0][2] == "index_ambiguous")
check("T7 a pose 0.6 pitch beyond the prediction gives index_ambiguous (predicted and bootstrap poses)", all(t7), str(t7))
# Controls, judged at the displaced pose itself (a plate that moved 50 um at pose 1 still spoils
# A_est, and a later pose is right to stop on it).
ctl = []
for at, disp in ((3, (0.2, 0.0)), (1, (0.05, 0.0))):
    obs7b, rep7b = run_session(A_true, boot, np.random.default_rng(7), displace_at=at, displace=disp)
    c7b = [c for c in rep7b["checks"] if c[0] == at]
    ctl.append(bool(c7b) and c7b[0][1] and len(rep7b["frames"]) > at and rep7b["frames"][at])
check("T7 control: 0.2 pitch off a prediction, 0.05 off a bootstrap move: accepted, indices right", all(ctl), str(ctl))

# T6b: the plate bought for the machine, a DEVision HC9-36-1.5 - 9 x 9 dots at a 3 mm pitch, so
# at most 81 at a pose, under the 100 a cubic needs in one image. The joint fit's P0 is shared by
# every pose, so its degree comes from the session's lens dots and union hull, not from one pose:
# the cubic a ~1 % barrel lens needs. 16 um/px is the vendor's Mark.tup figure, unmeasured, so the
# same session runs again with a field 1.5x smaller. Centroid noise 0.05 px; gantry scale +0.3 % /
# -0.3 %, 1 mrad of squareness, the plate turned 3.7 deg; poses as plan_plate lays them out for a
# 36 mm plate (+-11.52 mm). A dot cut by the image's edge is not detected, hence the margin.
t = time.time()
A_hc9 = vs.rot(3.7) @ np.array([[1.003, 0.997 * math.sin(1e-3)], [0.0, 0.997 * math.cos(1e-3)]])
H9 = 0.32 * 36.0
v9 = [-H9, -H9 / 2.0, 0.0, H9 / 2.0, H9]
poses9 = [(0, 0), (0.9, 0), (0, 0.9), (2, 0), (0, 2)] + [(x, y) for j, y in enumerate(v9)
                                                         for x in (v9 if j % 2 == 0 else v9[::-1])] + [(0, 0)]
for um9 in (16.0, 16.0 / 1.5):
    plate9 = {"pitch": 3.0, "plate_half": 4, "noise_px": 0.05, "k1": vs.corner_k1(TW, TH, -0.01),
              "margin": -(0.75 / (um9 / 1000.0) + 2.0)}
    obs9, rep9 = run_session(A_hc9, poses9, np.random.default_rng(19), um=um9, **plate9)
    tag = "HC9 at %.2f um/px" % um9
    n9 = [len(o["P"]) for o in obs9] if obs9 is not None else [0]
    check("T6b %s: every pose indexed right, at most 81 dots each (%d..%d), index error under 0.3 pitch (%.3f)"
          % (tag, min(n9), max(n9), rep9.get("frac_max", 9.0)),
          obs9 is not None and all(rep9["frames"]) and len(obs9) == 31 and max(n9) <= 81 and rep9["frac_max"] < 0.3)
    if obs9 is None:
        continue
    s9 = vc.solve_plate_session(obs9, 3.0, TW, TH)
    g9 = vc.gantry_scale_report(s9["A"], s9["A_sigma"], 500.0)
    sig9 = max(g9["sigma_x"], g9["sigma_y"])
    check("T6b %s: the joint fit is a cubic - from %d lens dots over %.2f of the frame, not the %d a pose sees"
          % (tag, s9["lens_dots"], s9["hull_frac"], int(np.median(n9))),
          s9["deg"] == 3 and s9["lens_dots"] == sum(s9["dots_per_pose"]) - 31 + 1 and sum(s9["dots_per_pose"]) == s9["n_dots"]
          and s9["hull_frac"] > 0.6 and vc.choose_degree(int(np.median(n9)), s9["hull_frac"]) == 2)
    # In the session's own sigma: its 2 um of gantry scatter per pose leaves about 5e-5 in scale and
    # 0.07 mrad in squareness, so a fixed 1e-4 / 0.15 mrad would be 2 sigma - a seed's luck. Over 12
    # seeds at this start, both fields, the worst was 2.1 sigma in scale and 1.7 in squareness.
    sq9 = 1000.0 * math.hypot(g9["sigma_x"], g9["sigma_y"])
    check("T6b %s: intrinsic rms at the centroid noise (< 1.5 um); scales (1.003 / 0.997) and squareness (1 mrad) within 4"
          " sigma of the session's own" % tag,
          s9["intrinsic_rms_um"] < 1.5 and abs(g9["scale_x"] - 1.003) < 4 * g9["sigma_x"]
          and abs(g9["scale_y"] - 0.997) < 4 * g9["sigma_y"] and abs(g9["nonortho_mrad"] - 1.0) < 4 * sq9,
          "rms %.2f um, max %.2f um; scales %.6f / %.6f (sigma %.1e / %.1e); %.3f mrad (sigma %.3f)"
          % (s9["intrinsic_rms_um"], s9["intrinsic_max_um"], g9["scale_x"], g9["scale_y"], g9["sigma_x"], g9["sigma_y"],
             g9["nonortho_mrad"], sq9))
    # At 16 um/px each pose's dots are a 24 mm block that the grid moves across the frame, so the
    # barrel a quadratic leaves differs from pose to pose and leaks into the T_k - into the gantry
    # scale. With the smaller field the plate fills every pose's frame and the leak mostly cancels.
    q9 = vc.solve_plate_session(obs9, 3.0, TW, TH, deg=2)
    gq9 = vc.gantry_scale_report(q9["A"], None, 500.0)
    leak9 = max(abs(gq9["scale_x"] - 1.003), abs(gq9["scale_y"] - 0.997))
    check("T6b %s: the quadratic the per-pose median chose cannot carry the barrel - rms over 5 um%s"
          % (tag, ", and a gantry scale off by over 3 of the cubic's sigma (%.1e > %.1e)" % (leak9, 3 * sig9) if um9 == 16.0 else ""),
          q9["intrinsic_rms_um"] > 5.0 and (um9 != 16.0 or leak9 > 3 * sig9),
          "quadratic rms %.1f um, scale errors %.1e / %.1e" % (q9["intrinsic_rms_um"], gq9["scale_x"] - 1.003, gq9["scale_y"] - 0.997))
print("      (T6b %.1f s)" % (time.time() - t))


# ---------------------------------------------------------------------------------------
# T8-T10: the nozzle tip
# ---------------------------------------------------------------------------------------
def J_bottom(um, rot_deg=178.6, mirror=True, shear=0.0, aniso=1.0):
    J = (1000.0 / um) * vs.rot(rot_deg)
    if mirror:
        J = J @ np.diag([1.0, -1.0])
    return J @ np.array([[1.0, shear], [0.0, aniso]])


TIP_LIT = (180.0, 30.0)      # a lit metal tip on the dark field: 150 DN of contrast
TIP_DARK = (20.0, 170.0)     # a dark tip against a bright field

t = time.time()
rng8 = np.random.default_rng(8)
worst8, n8 = 0.0, 0
for um in (29.2, 3.75):
    J8 = J_bottom(um)
    for bore in (0.0, 0.15):
        for lev, bg in (TIP_LIT, TIP_DARK):
            for rep in range(2):
                ref = C_BOT + rng8.uniform(-60, 60, 2)
                cm = rng8.uniform(-0.05, 0.05, 2)
                img = vs.render_scene(BW, BH, J8, ref, vs.tip_shapes(cm, bore=bore, level=lev), bg=bg, noise=3.0, blur=0.8,
                                      seed=int(rng8.integers(1 << 30)))
                truth = ref + J8 @ cm
                tip = vc.detect_tip(img, truth + rng8.uniform(-8, 8, 2), int(0.6 * 1000 / um) + 20)
                e = 99.0 if tip is None else math.hypot(tip["u"] - truth[0], tip["v"] - truth[1])
                pol_ok = tip is not None and tip["polarity"] == ("bright" if lev > bg else "dark")
                worst8, n8 = max(worst8, e if pol_ok else 99.0), n8 + 1
check("T8 tip: disc and ring, both polarities, 29.2 and 3.75 um/px: centre error < 0.05 px", worst8 < 0.05,
      "worst %.4f px over %d renders (blur 0.8 px, noise 3 DN)" % (worst8, n8))
# Thin-walled rings at 3.75 um/px: the rays start 0.6 r out, inside the bore, so the half level
# has to come from the tip's own grey level rather than from where the rays start.
J8t = J_bottom(3.75)
worst8t, worst8r = 0.0, 0.0
for bore in (0.28, 0.32):
    for lev, bg in (TIP_LIT, TIP_DARK):
        ref = C_BOT + rng8.uniform(-60, 60, 2)
        cm = rng8.uniform(-0.05, 0.05, 2)
        img = vs.render_scene(BW, BH, J8t, ref, vs.tip_shapes(cm, bore=bore, level=lev), bg=bg, noise=3.0, blur=0.8,
                              seed=int(rng8.integers(1 << 30)))
        truth = ref + J8t @ cm
        tip = vc.detect_tip(img, truth + rng8.uniform(-8, 8, 2), int(0.6 * 1000 / 3.75) + 20)
        worst8t = max(worst8t, 99.0 if tip is None else math.hypot(tip["u"] - truth[0], tip["v"] - truth[1]))
        worst8r = max(worst8r, 99.0 if tip is None else abs(tip["r_px"] - 200.0 / 3.75))
check("T8 thin rings (bore/OD 0.7 and 0.8) at 3.75 um/px, both polarities: centre < 0.05 px, radius < 0.5 px",
      worst8t < 0.05 and worst8r < 0.5, "worst centre %.4f px, radius %.3f px" % (worst8t, worst8r))
try:
    vc.detect_tip(img, (float("nan"), 100.0), 40)
    nan_tip = None
except ValueError as e:
    nan_tip = str(e)
check("T8 a non-finite near_px raises non_finite_sample", nan_tip == "non_finite_sample", str(nan_tip))
print("      (T8 %.1f s)" % (time.time() - t))


def tip_at(J, p0, g, um, seed, runout=(0.008, -0.004), W=BW, H=BH):
    sh = vs.tip_shapes(np.asarray(g) + np.asarray(runout), bore=0.15, level=TIP_LIT[0])
    return vs.render_scene(W, H, J, p0, sh, bg=TIP_LIT[1], noise=3.0, blur=0.8, seed=seed)


t = time.time()
for um in (29.2, 3.75):
    J9 = J_bottom(um, rot_deg=174.0, shear=0.001)
    p0 = C_BOT + np.array([12.3, -7.7])
    rng9 = np.random.default_rng(9)
    srch = int(0.6 * 1000 / um) + 20
    G, PX = [], []
    for g in [(0.0, 0.0), (0.1, 0.0), (0.0, 0.1)]:
        img = tip_at(J9, p0, g, um, len(G))
        tp = vc.detect_tip(img, p0 + J9 @ np.array(g), srch)
        G.append(g)
        PX.append((tp["u"], tp["v"]))
    J_est = vc.fit_affine(np.array(G), np.array(PX))["M"]
    half = min(2.0, 0.25 * min(BW, BH) / float(np.linalg.norm(J_est, 2)))
    for gy in np.linspace(-half, half, 5):
        for gx in np.linspace(-half, half, 5):
            g = np.array([gx, gy])
            g_true = g + rng9.normal(0.0, 0.0015, 2)          # 1.5 um gantry repeatability
            img = tip_at(J9, p0, g_true, um, len(G))
            tp = vc.detect_tip(img, p0 + J_est @ g, srch)
            G.append(tuple(g))
            PX.append((tp["u"], tp["v"]))
    tg = vc.fit_tip_grid(G, PX)
    relJ = float(np.abs(tg["J"] - J9).max() / np.abs(J9).max())
    check("T9 tip grid at %.2f um/px (mirrored J, 0.1 %% shear): J relative error < 1e-3" % um, relJ < 1e-3,
          "%.1e; half-span %.2f mm, rms %.3f px, %.3f um/px" % (relJ, half, tg["rms_px"], tg["um_per_px"]))
    check("T9 tip grid at %.2f um/px: mirror reported" % um, tg["mirrored"] and tg["J_sigma"] is not None)
    if um == 29.2:
        # The page drives the 640x512 preview with bcam_*; its signs must match what the
        # preview actually does when the gantry moves.
        bc = vc.bcam_preview_matrix(tg["J"])
        prev = []
        for g in [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)]:
            small = vs.downscale(tip_at(J9, p0, g, um, 7), 2).astype(np.uint8)
            near = (p0 + J9 @ np.array(g) - 0.5) / 2.0
            tp = vc.detect_tip(small, near, srch // 2)
            prev.append(np.array([tp["u"], tp["v"]]))
        fd = {"xx": prev[1][0] - prev[0][0], "xy": prev[1][1] - prev[0][1], "yx": prev[2][0] - prev[0][0], "yy": prev[2][1] - prev[0][1]}
        signs = all(np.sign(fd[k]) == np.sign(bc[k]) for k in fd)
        mag = max(abs(fd[k] - bc[k]) / max(abs(bc[k]), 1.0) for k in fd)
        check("T9 bcam_preview signs match a finite difference on 640x512 renders", signs and mag < 0.05,
              " ".join("%s %+.2f/%+.2f" % (k, bc[k], fd[k]) for k in ("xx", "xy", "yx", "yy")))
print("      (T9 %.1f s)" % (time.time() - t))

t = time.time()
J10 = J_bottom(29.2)
a10 = C_BOT + np.array([5.2, -3.1])
axis_true = vc.px_to_mm(J10, a10 - C_BOT)
for label, rho, angles in (("runout 12 um", 0.012, [45 * k for k in range(8)]),
                           ("runout 0", 0.0, [45 * k for k in range(8)]),
                           ("a dropped R step (duplicated angle)", 0.012, [0, 45, 90, 90, 135, 180, 225, 270])):
    pts = []
    for k, ang in enumerate(angles):
        ph = math.radians(40.0 - ang)
        sh = vs.tip_shapes((rho * math.cos(ph), rho * math.sin(ph)), bore=0.15, level=TIP_LIT[0])
        img = vs.render_scene(BW, BH, J10, a10, sh, bg=TIP_LIT[1], noise=3.0, blur=0.8, seed=100 + k)
        tp = vc.detect_tip(img, a10, 40)
        pts.append(vc.px_to_mm(J10, np.array([tp["u"], tp["v"]]) - C_BOT))
    axis, r, rms = vc.axis_from_points(pts)
    e = float(np.hypot(*(axis - axis_true))) * 1000
    ok = e < 3.0 and math.isfinite(r) and (abs(r * 1000 - rho * 1000) < 3.0)
    check("T10 axis from 8 angles, %s: axis error < 3 um at 29.2 um/px" % label, ok,
          "axis %.2f um, runout %.2f um (true %.0f), rms %.2f um" % (e, r * 1000, rho * 1000, rms * 1000))
# Point level, where a circle alone is ill conditioned: runout at or below the noise, 2-3 um of
# noise per point, with and without dropped steps. A circle through such points can land
# millimetres away; the axis must stay at the noise's own scale.
rng10 = np.random.default_rng(10)
p99_10, worst10 = 0.0, 0.0
for angs in ([45 * k for k in range(8)], [0, 45, 90, 90, 135, 180, 225, 270], [0, 45, 45, 90, 90, 135, 180, 225]):
    a_r = np.radians(angs)
    for rho in (0.0, 0.002, 0.006):
        for sig in (0.002, 0.003):
            errs = []
            for _ in range(300):
                P = rho * np.column_stack([np.cos(a_r + 0.7), np.sin(a_r + 0.7)]) + rng10.normal(0.0, sig, (8, 2))
                errs.append(float(np.hypot(*vc.axis_from_points(P)[0])) / sig)
            p99_10, worst10 = max(p99_10, float(np.percentile(errs, 99))), max(worst10, max(errs))
check("T10 axis at point level, runout 0..6 um, 2-3 um noise, 0-2 dropped steps: p99 < 3 sigma, worst < 5 sigma",
      p99_10 < 3.0 and worst10 < 5.0, "p99 %.2f sigma, worst %.2f sigma over 5400" % (p99_10, worst10))
print("      (T10 %.1f s)" % (time.time() - t))


# ---------------------------------------------------------------------------------------
# T11-T13: a 0201 on the nozzle
# ---------------------------------------------------------------------------------------
def chip_scene(J, a_px, v, ang, rho_phase, seed, L=0.60, Wd=0.30, term=0.15, um=29.2, tip_level=80.0):
    rho = 0.012
    sh = vs.tip_shapes((rho * math.cos(rho_phase), rho * math.sin(rho_phase)), level=tip_level) + vs.chip_shapes(v, ang, L, Wd, term)
    return vs.render_scene(BW, BH, J, a_px, sh, seed=seed)


t = time.time()
# The tip at 80 DN (0.26 of the terminals' contrast over the 25 DN field) and at T8's lit 180 DN
# (0.74): a lit metal tip is what the bottom camera actually sees.
for um, ntr, lim_c, tip_lev in ((29.2, 100, 10.0, 80.0), (3.75, 50, 1.0, 80.0), (29.2, 100, 10.0, TIP_LIT[0]), (3.75, 50, 1.0, TIP_LIT[0])):
    rng11 = np.random.default_rng(11)
    J11 = J_bottom(um, shear=0.002, aniso=1.0015)
    a11 = C_BOT + np.array([15.3, -9.8])
    ce, ae, bad = [], [], []
    for trial in range(ntr):
        v = rng11.normal(0.0, 0.05, 2)
        ang = rng11.uniform(-10, 10) + rng11.choice([0.0, 90.0])
        img = chip_scene(J11, a11, v, ang, rng11.uniform(0, 2 * math.pi), trial, tip_level=tip_lev)
        r = vc.measure_chip(img, a11, J11, "0201")
        if not r["ok"]:
            bad.append(r["reason"])
            continue
        ce.append(float(np.hypot(*vc.px_to_mm(J11, np.array([r["u"], r["v"]]) - (a11 + J11 @ v)))) * 1000)
        ae.append(abs(vc.wrap(vc.image_angle_to_machine(r["theta_img_deg"], J11) - ang, 180)))
    p99c = float(np.percentile(ce, 99)) if ce else 99.0
    p99a = float(np.percentile(ae, 99)) if ae else 99.0
    check("T11 0201 with the 0.40 mm tip at %.0f DN visible, %d parts at %.2f um/px: p99 centre < %g um" % (tip_lev, ntr, um, lim_c),
          not bad and p99c < lim_c, "p99 %.2f um, max %.2f, failures %s" % (p99c, max(ce) if ce else 99, bad))
    if um == 29.2:
        check("T11 0201 at 29.2 um/px, tip at %.0f DN: p99 angle < 1.5 deg" % tip_lev, p99a < 1.5,
              "p99 %.3f deg, max %.3f" % (p99a, max(ae) if ae else 99))
# A tip as bright as the terminals cannot be told from them. At 3.75 um/px it must be refused,
# never measured (at 29.2 um/px it is only partly refused - see measure_chip's docstring).
J11b = J_bottom(3.75, shear=0.002, aniso=1.0015)
a11b = C_BOT + np.array([15.3, -9.8])
rng11b = np.random.default_rng(111)
seen = []
for trial in range(12):
    v = rng11b.normal(0.0, 0.05, 2)
    r = vc.measure_chip(chip_scene(J11b, a11b, v, rng11b.uniform(-10, 10), rng11b.uniform(0, 2 * math.pi), 300 + trial,
                                   tip_level=235.0), a11b, J11b, "0201")
    seen.append(r["reason"] if not r["ok"] else "MEASURED")
check("T11 a tip as bright as the terminals at 3.75 um/px is refused, never measured", "MEASURED" not in seen, str(seen))
print("      (T11 %.1f s)" % (time.time() - t))

J12 = J_bottom(29.2)
a12 = C_BOT + np.array([15.3, -9.8])
tip12 = vs.tip_shapes((0.01, 0.0))
rejects = [
    ("a tombstone gives terminals_not_found", tip12 + vs.tombstone_shapes((0.03, -0.02), 20.0), "terminals_not_found"),
    ("two parts give extra_material", tip12 + vs.chip_shapes((0.0, -0.22), 5.0) + vs.chip_shapes((0.02, 0.23), -3.0), "extra_material"),
    ("an empty nozzle gives terminals_not_found", tip12, "terminals_not_found"),
    ("an 0402 where 0201 is expected gives terminal_spacing", tip12 + vs.chip_shapes((0.02, 0.01), 8.0, L=1.0, W=0.5, term=0.25),
     "terminal_spacing"),
]
for label, sh, want in rejects:
    r = vc.measure_chip(vs.render_scene(BW, BH, J12, a12, sh, seed=12), a12, J12, "0201")
    check("T12 " + label, (not r["ok"]) and r["reason"] == want, "%s %s" % (r["reason"], r["detail"]))
# Two parts pressed together merge terminal for terminal; they pass the pair test as one wide
# part, and the size bound is what refuses them - with the width it measured, so the page can
# say why.
r = vc.measure_chip(vs.render_scene(BW, BH, J12, a12, tip12 + vs.chip_shapes((0.0, -0.16), 0.0) + vs.chip_shapes((0.0, 0.16), 0.0), seed=12),
                    a12, J12, "0201")
okb, why, det = vc.correction_bounds_ok({"rotate_deg": 0.0}, dict(r, v_mm=(0.0, 0.0)), "0201")
check("T12 two touching parts give size_mismatch, width measured at more than 1.3 W, and the bound agrees",
      (not r["ok"]) and r["reason"] == "size_mismatch" and r["wid_mm"] is not None and r["wid_mm"] > 1.3 * 0.30
      and (not okb) and why == "size_mismatch", "%s W %s / %s %s" % (r["reason"], r["wid_mm"], why, det))
# Size comes from the terminals, so neither a dark body nor a wider tip may push a good part
# out of the size bound.
for label, sh in (("a dark body (50 DN)", tip12 + vs.chip_shapes((0.02, 0.01), 8.0, body=50.0)),
                  ("a 0.50 mm tip at 120 DN", vs.tip_shapes((0.01, 0.0), od=0.50, level=120.0) + vs.chip_shapes((0.02, 0.01), 8.0))):
    r = vc.measure_chip(vs.render_scene(BW, BH, J12, a12, sh, seed=12), a12, J12, "0201")
    okb = bool(r["ok"]) and vc.correction_bounds_ok({"rotate_deg": 0.0}, dict(r, v_mm=(0.0, 0.0)), "0201")[0]
    check("T12 a nominal 0201 with %s: measured, L and W within 10 %%, inside the size bound" % label,
          okb and abs(r["len_mm"] / 0.60 - 1) < 0.10 and abs(r["wid_mm"] / 0.30 - 1) < 0.10,
          "%s L %s W %s" % (r["reason"], r["len_mm"], r["wid_mm"]))

t = time.time()
rng13 = np.random.default_rng(13)
J13 = J_bottom(29.2, shear=0.002, aniso=1.0015)
a13 = C_BOT + np.array([-21.7, 13.4])
axis13 = vc.px_to_mm(J13, a13 - C_BOT)
worst_axis, worst_v, worst_th, sig_seen = 0.0, 0.0, 0.0, []
for trial in range(12):
    v0 = rng13.normal(0.0, 0.06, 2)
    ang0 = rng13.uniform(-10, 10)
    sgn = 1.0 if trial % 2 == 0 else -1.0                  # k_R sign
    scale = 1.0 + (0.01 if trial % 4 < 2 else -0.01)      # +-1 % R scale error
    ph = rng13.uniform(0, 2 * math.pi)
    views = []
    for k in range(3):
        phi = sgn * 90.0 * scale * k
        img = chip_scene(J13, a13, vc.rot(phi) @ v0, ang0 + phi, ph + math.radians(phi), 1000 + 3 * trial + k)
        views.append(vc.measure_chip(img, a13, J13, "0201"))
    for kr in (None, sgn * vc.K_R_DEFAULT):              # turn direction found, then given
        part = vc.part_from_views(views, J13, "0201", k_r=kr)
        if not part["ok"]:
            worst_axis = 99.0
            print("      trial %d k_r %s: %s %s" % (trial, kr, part["reason"], part.get("detail")))
            continue
        phi2 = sgn * 180.0 * scale
        worst_axis = max(worst_axis, float(np.hypot(*(part["axis_mm"] - axis13))) * 1000)
        worst_v = max(worst_v, float(np.hypot(*(part["v_mm"] - vc.rot(phi2) @ v0))) * 1000)
        worst_th = max(worst_th, abs(vc.wrap(part["theta_meas_deg"] - (ang0 + phi2), 180)))
        sig_seen.append(part["sigma_um"])
check("T13 part_from_views: random v, k_R sign +-, +-1 % R scale, mirrored J, with and without k_r: axis error < 3 um", worst_axis < 3.0,
      "axis %.2f um, v %.2f um, angle %.2f deg; sigma %.2f..%.2f um" % (worst_axis, worst_v, worst_th, min(sig_seen or [0]), max(sig_seen or [0])))
v0, ang0 = np.array([0.04, -0.03]), 4.0
vw = [vc.measure_chip(chip_scene(J13, a13, vc.rot(90.0 * k) @ v0, ang0 + 90.0 * k, 0.3 + math.radians(90 * k), 2000 + k), a13, J13, "0201")
      for k in range(3)]
p_same = vc.part_from_views([vw[0], vw[0], vw[2]], J13, "0201")
check("T13 view 1 == view 0 gives r_not_turned", (not p_same["ok"]) and p_same["reason"] == "r_not_turned", "%s %s" % (p_same["reason"], p_same.get("detail")))
L15 = 0.15 + 1.15 * 0.45                                   # terminal spacing 15 % longer in view 1
vw15 = [vw[0], vc.measure_chip(chip_scene(J13, a13, vc.rot(90.0) @ v0, ang0 + 90.0, 0.3 + math.pi / 2, 2001, L=L15), a13, J13, "0201"), vw[2]]
p15 = vc.part_from_views(vw15, J13, "0201")
check("T13 spacing changed by 15 % gives views_disagree", vw15[1]["ok"] and (not p15["ok"]) and p15["reason"] == "views_disagree",
      "%s %s" % (p15["reason"], p15.get("detail")))
p_ok = vc.part_from_views(vw, J13, "0201")
check("T13 the same three views unchanged are accepted", p_ok["ok"], str(p_ok.get("reason")))

# A well-centred pick - the normal case - is where a circle through three centres falls apart.
worst_small, why_small = 0.0, []
for trial in range(15):
    rho, d = rng13.uniform(0.0, 0.006), rng13.uniform(0, 2 * math.pi)
    v0 = rho * np.array([math.cos(d), math.sin(d)])
    ang0, ph = rng13.uniform(-10, 10), rng13.uniform(0, 2 * math.pi)
    vws = [vc.measure_chip(chip_scene(J13, a13, vc.rot(90.0 * k) @ v0, ang0 + 90.0 * k, ph + math.radians(90 * k), 3000 + 3 * trial + k),
                           a13, J13, "0201") for k in range(3)]
    pp = vc.part_from_views(vws, J13, "0201")
    if not pp["ok"]:
        why_small.append(pp["reason"])
        continue
    worst_small = max(worst_small, float(np.hypot(*(pp["v_mm"] - vc.rot(180.0) @ v0))) * 1000)
check("T13 rendered parts with |v| <= 6 um: all accepted, v error < 3 um", not why_small and worst_small < 3.0,
      "worst %.2f um, refused %s" % (worst_small, why_small))


def raised_pv(views, k_r):
    try:
        vc.part_from_views(views, J13, "0201", k_r=k_r)
    except ValueError:
        return True
    return False


def views_at_point_level(v0, ang0, sig_um, rng, slip_mm=(0.0, 0.0)):
    """Three measure_chip-shaped views of a part at v0, 2 um-class noise on each centre, nothing
    rendered: the fit's own conditioning, apart from the image. slip_mm moves the part in view 2."""
    out = []
    for k in range(3):
        m = vc.rot(90.0 * k) @ v0 + rng.normal(0.0, sig_um / 1000.0, 2) + (np.asarray(slip_mm) if k == 2 else 0.0)
        p = C_BOT + J13 @ m
        dvec = J13 @ np.array([math.cos(math.radians(ang0 + 90.0 * k)), math.sin(math.radians(ang0 + 90.0 * k))])
        out.append({"ok": True, "u": p[0], "v": p[1], "theta_img_deg": vc.wrap(math.degrees(math.atan2(dvec[1], dvec[0])), 180),
                    "sep_mm": 0.45, "len_mm": 0.60, "wid_mm": 0.30, "area_ratio": 1.0, "n_pairs": 1,
                    "sigma_px": sig_um / 29.2, "image": {"w": BW, "h": BH}})
    return out


rng13p = np.random.default_rng(113)
ep, refused_p = [], 0
for trial in range(2000):
    rho, d = rng13p.uniform(0.0, 0.008), rng13p.uniform(0, 2 * math.pi)
    v0 = rho * np.array([math.cos(d), math.sin(d)])
    pp = vc.part_from_views(views_at_point_level(v0, 5.0, 2.0, rng13p), J13, "0201")
    if not pp["ok"]:
        refused_p += 1
        continue
    ep.append(float(np.hypot(*(pp["v_mm"] - vc.rot(180.0) @ v0))) * 1000)
check("T13 point level, |v| 0..8 um, 2 um per axis per view: all accepted, p99 < 5 um, worst < 8 um",
      refused_p == 0 and float(np.percentile(ep, 99)) < 5.0 and max(ep) < 8.0,
      "p99 %.2f um, worst %.2f um, refused %d of 2000" % (float(np.percentile(ep, 99)), max(ep), refused_p))

# sigma_um is calibrated (SIGMA_V_SCALE): on T13's scene the true error's variance must match
# the variance sigma claims, to within a factor 2 either way. The statistic is the ratio of the
# means (mean |e|^2 / 2 over mean sigma^2) - the mean of the per-part ratios is not 1 even for a
# perfect sigma, because each sigma comes from 4 degrees of freedom.
rng13c = np.random.default_rng(213)
e2, s2, refused_c = [], [], []
for trial in range(120):
    v0, ang0, ph = rng13c.normal(0.0, 0.06, 2), rng13c.uniform(-10, 10), rng13c.uniform(0, 2 * math.pi)
    vws = [vc.measure_chip(chip_scene(J13, a13, vc.rot(90.0 * k) @ v0, ang0 + 90.0 * k, ph + math.radians(90 * k), 4000 + 3 * trial + k),
                           a13, J13, "0201") for k in range(3)]
    pp = vc.part_from_views(vws, J13, "0201")
    if not pp["ok"]:
        refused_c.append(pp["reason"])
        continue
    dv = (pp["v_mm"] - vc.rot(180.0) @ v0) * 1000.0
    e2.append(float(dv @ dv) / 2.0)
    s2.append(pp["sigma_um"] ** 2)
vr = float(np.mean(e2)) / float(np.mean(s2)) if e2 else 99.0
check("T13 sigma_um is calibrated: true error variance / claimed variance within 0.5..2", not refused_c and 0.5 <= vr <= 2.0,
      "%.2f over %d parts (rms error %.2f um per axis, rms sigma %.2f um), refused %s"
      % (vr, len(e2), math.sqrt(np.mean(e2)) if e2 else -1, math.sqrt(np.mean(s2)) if s2 else -1, refused_c))

# A part that slides 0.1 mm on the tip before view 2, in 200 directions: the sigma gate refuses
# every one when the turn direction is known (a measured k_R). Without it, a slide of ~2.8 |v|
# in one direction is what the other turn direction predicts - part_from_views says so, and the
# case here is chosen on that blind spot to show k_r is what closes it.
rng13s = np.random.default_rng(313)
slid = []
for trial in range(200):
    d = rng13s.uniform(0, 2 * math.pi)
    sl = vc.part_from_views(views_at_point_level(rng13s.normal(0.0, 0.06, 2), 5.0, 2.0, rng13s,
                                                 slip_mm=(0.1 * math.cos(d), 0.1 * math.sin(d))), J13, "0201", k_r=17.778)
    if sl["ok"] or sl["reason"] != "views_disagree" or not sl["sigma_um"] > vc.SIGMA_V_MAX_UM:
        slid.append((trial, sl["reason"], round(sl["sigma_um"], 1)))
blind = views_at_point_level(np.array([0.03, -0.02]), 5.0, 2.0, np.random.default_rng(313), slip_mm=(0.1, 0.0))
sb_free, sb_kr = vc.part_from_views(blind, J13, "0201"), vc.part_from_views(blind, J13, "0201", k_r=17.778)
check("T13 a 0.1 mm slide before view 2, 200 directions, k_R sign known: every one views_disagree (sigma gate)",
      not slid and (not sb_kr["ok"]) and sb_kr["reason"] == "views_disagree",
      "missed %s; blind-spot case: free %s %.1f um, with k_r %s %.1f um"
      % (slid, sb_free["reason"], sb_free["sigma_um"], sb_kr["reason"], sb_kr["sigma_um"]))
check("T13 part_from_views refuses a k_r of 0 or NaN", raised_pv(views_at_point_level(np.zeros(2), 5.0, 2.0, rng13s), 0.0)
      and raised_pv(views_at_point_level(np.zeros(2), 5.0, 2.0, rng13s), float("nan")))
nan_vw = [dict(vw[0]), vw[1], vw[2]]
nan_vw[0]["u"] = float("nan")
try:
    vc.part_from_views(nan_vw, J13, "0201")
    nan_pv = None
except ValueError as e:
    nan_pv = str(e)
check("T13 a NaN in an 'ok' view raises non_finite_sample", nan_pv == "non_finite_sample", str(nan_pv))
print("      (T13 %.1f s)" % (time.time() - t))


# ---------------------------------------------------------------------------------------
# T14-T15: the correction algebra and the R scale
# ---------------------------------------------------------------------------------------
rng14 = np.random.default_rng(14)
worst_pos, worst_ang, worst_coupling, max_delta, quant_ok = 0.0, 0.0, 0.0, 0.0, True
for trial in range(2000):
    J = rng14.uniform(3, 300) * vs.rot(rng14.uniform(-180, 180)) @ np.diag([1.0, rng14.choice([-1.0, 1.0])]) \
        @ np.array([[1.0, rng14.uniform(-0.01, 0.01)], [0.0, rng14.uniform(0.98, 1.02)]])
    a_px = C_BOT + rng14.uniform(-200, 200, 2)
    v = rng14.uniform(-0.3, 0.3, 2)
    th = rng14.uniform(-180, 180)
    target = rng14.uniform(-360, 360)
    k_r = rng14.choice([-1.0, 1.0]) * rng14.uniform(5, 40)
    # What the camera sees: the part centre and its direction, through J.
    p_px = a_px + J @ v
    d_img = J @ np.array([math.cos(math.radians(th)), math.sin(math.radians(th))])
    th_img = math.degrees(math.atan2(d_img[1], d_img[0]))
    v_m = vc.px_to_mm(J, p_px - a_px)
    th_m = vc.image_angle_to_machine(th_img, J)
    corr = vc.place_correction(v_m, th_m, target, k_r)
    d_act = corr["r_steps"] / k_r
    landed = vc.rot(d_act) @ v + corr["gantry_add_mm"]                 # part centre minus the axis's target
    worst_pos = max(worst_pos, float(np.hypot(*landed)))
    worst_ang = max(worst_ang, abs(vc.wrap(th + d_act - target, 180)) - 0.5 / abs(k_r))
    max_delta = max(max_delta, abs(corr["rotate_deg"]))
    quant_ok = quant_ok and abs(corr["rotate_deg_actual"] - d_act) < 1e-12 and corr["r_steps"] == int(round(corr["rotate_deg"] * k_r))
    cost = float(np.hypot(*(vc.rot(d_act) @ v - v)))
    worst_coupling = max(worst_coupling, abs(cost - 2 * math.hypot(*v) * abs(math.sin(math.radians(d_act) / 2))))
check("T14 applying the correction lands the part on target to 1e-9 mm", worst_pos < 1e-9, "worst %.1e mm over 2000" % worst_pos)
check("T14 the angle lands inside the step quantisation", worst_ang < 1e-9, "worst excess %.1e deg" % worst_ang)
check("T14 |delta| <= 90 and r_steps = round(delta k_R)", max_delta <= 90.0 and quant_ok, "max %.3f deg" % max_delta)
check("T14 ignoring the coupling costs exactly 2|v| sin(delta/2)", worst_coupling < 1e-12, "worst %.1e mm" % worst_coupling)
ex = vc.place_correction((0.080, 0.0), 3.0, 90.0, 1e9)
check("T14 worked example: v = 80 um, 3 deg -> 90 deg gives gantry (-4.2, -79.9) um",
      abs(ex["rotate_deg"] - 87.0) < 1e-9 and abs(ex["gantry_add_mm"][0] * 1000 + 4.19) < 0.01 and abs(ex["gantry_add_mm"][1] * 1000 + 79.89) < 0.01,
      "(%.2f, %.2f) um" % tuple(ex["gantry_add_mm"] * 1000))

rng15 = np.random.default_rng(15)
steps = [800 * k for k in range(8)] + [0]
for k_true in (-17.81, 17.778):
    th0 = rng15.uniform(-90, 90)
    theta = [vc.wrap(th0 + s / k_true + rng15.normal(0, 0.1), 180) for s in steps]
    rs = vc.r_scale_from_turns(steps, theta)
    check("T15 r_scale_from_turns: k_R = %+.3f recovered with its sign, within 0.5 %%" % k_true,
          rs["ok"] and abs(rs["k_r"] / k_true - 1) < 0.005,
          "k_R %+.3f, rms %.3f deg, closure %+.3f deg" % (rs["k_r"], rs["angle_rms_deg"], rs["closure_deg"]))
theta_drop = list(theta)
theta_drop[3] = theta_drop[2]
rs_drop = vc.r_scale_from_turns(steps, theta_drop)
check("T15 a dropped step gives r_not_turned", (not rs_drop["ok"]) and rs_drop["reason"] == "r_not_turned", str(rs_drop["detail"]))
# The return move (-5600 steps) dropped, or cut short at half: the forward line is clean, so only
# the closure can see it.
theta_ret = list(theta)
theta_ret[-1] = theta_ret[-2]
rs_ret = vc.r_scale_from_turns(steps, theta_ret)
check("T15 a dropped return move gives r_not_turned on the return", (not rs_ret["ok"]) and rs_ret["reason"] == "r_not_turned"
      and rs_ret["detail"]["k"] == len(steps) - 2, "%s %s closure %s" % (rs_ret["reason"], rs_ret["detail"], rs_ret["closure_deg"]))
theta_half = list(theta)
theta_half[-1] = vc.wrap(th0 + 2800 / k_true + 0.05, 180)
rs_half = vc.r_scale_from_turns(steps, theta_half)
check("T15 a return move cut short at half gives r_not_turned", (not rs_half["ok"]) and rs_half["reason"] == "r_not_turned",
      "%s %s closure %s" % (rs_half["reason"], rs_half["detail"], rs_half["closure_deg"]))


# ---------------------------------------------------------------------------------------
# T16-T18: what the module may use, how it imports, how records are named
# ---------------------------------------------------------------------------------------
SRC = os.path.join(ROOT, "vision_core.py")
ALLOWED = {"GaussianBlur", "threshold", "connectedComponentsWithStats"}
RNG_MODULES = {"random", "secrets", "importlib"}
RNG_NAMES = {"random", "default_rng", "RandomState", "Generator", "SystemRandom", "urandom", "seed", "__import__"}


def audit(text):
    """(cv2 attributes used, cv2 breaches, RNG breaches) of a module's source, parsed. Every use of
    the name cv2 must be the object of a whitelisted attribute - so getattr(cv2, ...), c = cv2, or
    passing cv2 along are breaches too, as are aliased or from-imports of it."""
    tree = ast.parse(text)
    used, bad_cv2, bad_rng, attr_ids = set(), [], [], set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id == "cv2":
            used.add(node.attr)
            attr_ids.add(id(node.value))
            if not (node.attr in ALLOWED or node.attr.startswith("THRESH_") or node.attr.startswith("CC_STAT_")):
                bad_cv2.append("cv2.%s line %d" % (node.attr, node.lineno))
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and node.id == "cv2" and id(node) not in attr_ids:
            bad_cv2.append("bare cv2 line %d" % node.lineno)
        if isinstance(node, ast.Import):
            for a in node.names:
                if a.name.split(".")[0] == "cv2" and a.asname not in (None, "cv2"):
                    bad_cv2.append("import cv2 as %s" % a.asname)
                if a.name.split(".")[0] in RNG_MODULES or a.name.startswith("numpy.random"):
                    bad_rng.append("import %s line %d" % (a.name, node.lineno))
        if isinstance(node, ast.ImportFrom) and node.module:
            if node.module.split(".")[0] == "cv2":
                bad_cv2.append("from %s import line %d" % (node.module, node.lineno))
            if node.module.split(".")[0] in RNG_MODULES or node.module.startswith("numpy.random"):
                bad_rng.append("from %s import line %d" % (node.module, node.lineno))
            for a in node.names:
                if a.name in RNG_NAMES:
                    bad_rng.append("from %s import %s line %d" % (node.module, a.name, node.lineno))
        if isinstance(node, ast.Attribute) and node.attr in RNG_NAMES:
            bad_rng.append("%s line %d" % (node.attr, node.lineno))
        if isinstance(node, ast.Name) and node.id in RNG_NAMES:
            bad_rng.append("%s line %d" % (node.id, node.lineno))
    return used, bad_cv2, bad_rng


used, bad_cv2, bad_rng = audit(open(SRC, encoding="utf-8").read())
check("T16 cv2 whitelist (parsed): GaussianBlur, threshold, connectedComponentsWithStats, THRESH_*, CC_STAT_*",
      not bad_cv2 and used, "used %s; other %s" % (sorted(used), bad_cv2))
check("T16 no RNG in vision_core", not bad_rng, str(bad_rng))
# The audit itself must catch what it is for, or the two checks above prove nothing.
breaches = ["import random\n", "import secrets\n", "import numpy.random\n", "from numpy.random import default_rng\n",
            "from random import random\n", "import numpy as np\nr = np.random.default_rng(1)\n", "import os\nb = os.urandom(4)\n",
            "m = __import__('random')\n", "import cv2\nf = getattr(cv2, 'imread')\n", "import cv2\nc = cv2\nc.imread('x')\n",
            "import cv2 as c\n", "from cv2 import GaussianBlur\n", "import cv2\nx = cv2.imread('x')\n"]
missed = [b for b in breaches if not any(audit(b)[1:])]
clean = "import cv2\nimport numpy as np\nx = cv2.GaussianBlur\ny = cv2.THRESH_OTSU + cv2.CC_STAT_AREA\n"
check("T16 the audit flags every listed breach and passes a clean whitelist use", not missed and not any(audit(clean)[1:]),
      "missed %s; clean %s" % (missed, audit(clean)[1:]))

stub = ("import sys, types\n"
        "sys.modules['cv2'] = types.ModuleType('cv2')\n"
        "sys.modules['numpy'] = types.ModuleType('numpy')\n"
        "sys.path.insert(0, %r)\n"
        "import vision_core\n"
        "print('imported', vision_core.SCHEMA, sorted(vision_core.PACKAGES))\n") % ROOT
pr = subprocess.run([sys.executable, "-I", "-c", stub], stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
check("T17 vision_core imports with empty stub cv2 and numpy modules", pr.returncode == 0 and "smt-vcal/1" in pr.stdout,
      pr.stdout.strip() or (pr.stderr.strip().splitlines() or [""])[-1])

body = {"kind": "bottom_map", "result": {"J": np.array([[-34.2, 0.8], [0.8, 34.1]]), "rms_px": 0.031, "mirrored": True,
                                         "n": np.int64(28)}, "image": {"w": 1280, "h": 1024}, "nozzle": 1}
same = {"nozzle": 1, "image": {"h": 1024, "w": 1280}, "result": {"n": 28, "mirrored": True, "rms_px": 0.031,
                                                                   "J": [[-34.2, 0.8], [0.8, 34.1]]}, "kind": "bottom_map"}
changed = {"nozzle": 1, "image": {"h": 1024, "w": 1280}, "result": {"n": 28, "mirrored": True, "rms_px": 0.032,
                                                                      "J": [[-34.2, 0.8], [0.8, 34.1]]}, "kind": "bottom_map"}
id1, id2, id3 = vc.record_id("bottom_map", body), vc.record_id("bottom_map", same), vc.record_id("bottom_map", changed)
check("T18 record_id is stable for the same content (key order, numpy vs list)", id1 == id2 and id1 == vc.record_id("bottom_map", body), id1)
check("T18 record_id changes when one field changes", id1 != id3, "%s vs %s" % (id1, id3))
check("T18 record_id format kind-<16 hex>", id1.startswith("bottom_map-") and len(id1.split("-")[-1]) == 16
      and all(ch in "0123456789abcdef" for ch in id1.split("-")[-1]))
check("T18 canonical_json writes a non-finite number as null", vc.canonical_json({"x": float("nan")}) == b'{"x":null}')

# Odds and ends the session code leans on.
try:
    vc.fit_affine([(0, 0), (1, 1), (2, 2), (3, 3)], [(0, 0), (1, 0), (2, 0), (3, 0)])
    refused = None
except ValueError as e:
    refused = str(e)
check("extra fit_affine refuses collinear points (singular_system)", refused == "singular_system", str(refused))
mean, spread, ok = vc.settle([(10.0, 5.0), (10.1, 5.0), (10.05, 5.05)], 0.15)
check("extra settle: spread is peak to peak", ok and abs(spread - 0.1) < 1e-12 and abs(mean[0] - 10.05) < 1e-12, "%.3f" % spread)
check("extra choose_degree thresholds", (vc.choose_degree(100, 0.40), vc.choose_degree(99, 0.9), vc.choose_degree(40, 0.1), vc.choose_degree(39, 0.9)) == (3, 2, 2, 1))


def raised(fn, *a, **kw):
    """The ValueError message fn raises, or None if it returns."""
    try:
        fn(*a, **kw)
    except ValueError as e:
        return str(e)
    return None


# One tip view in 8 pulled 10 um out (a speck on the tip): a plain 3 x rms rule cannot reject it,
# because a lone outlier among 8 sits at most sqrt(8) = 2.8 rms out; the robust sigma does.
a_o = np.radians(np.arange(8) * 45.0 + 10.0)
P_o = 0.012 * np.column_stack([np.cos(a_o), np.sin(a_o)]) + np.random.default_rng(6).normal(0.0, 0.0003, (8, 2))
P_o[3] += 0.010 * np.array([math.cos(a_o[3]), math.sin(a_o[3])])
(cx_o, cy_o), r_o, _ = vc.fit_circle(P_o)
check("extra fit_circle rejects a lone 10 um outlier among 8 points (0.3 um noise): centre < 1 um",
      math.hypot(cx_o, cy_o) * 1000 < 1.0 and abs(r_o * 1000 - 12.0) < 1.0, "centre %.2f um, r %.2f um" % (math.hypot(cx_o, cy_o) * 1000, r_o * 1000))

# The same singular rule as smt-vision/src/nine_point.rs, recomputed here from its source
# (|det N| <= EPS . scale^3): nine points around (640, 512), +-100 px along u, a minor spread
# along v. Python and Rust must accept and refuse the same sets.
def rust_refuses(src):
    u, v = src[:, 0], src[:, 1]
    N = np.array([[u @ u, u @ v, u.sum()], [u @ v, v @ v, v.sum()], [u.sum(), v.sum(), float(len(u))]])
    det = float(np.linalg.det(N))
    scale = max(abs(float(u @ u)) + abs(float(v @ v)) + float(len(u)), 1.0)
    return (not math.isfinite(det)) or abs(det) <= sys.float_info.epsilon * scale ** 3


parity = []
for spread in (1e-3, 0.1, 0.3, 1.0, 3.0):
    src = np.column_stack([640.0 + np.linspace(-100, 100, 9), 512.0 + spread * np.array([1, -1, 1, -1, 1, -1, 1, -1, 1])])
    py_refuses = raised(vc.fit_affine, src, src * 0.0292) == "singular_system"
    parity.append((spread, py_refuses, rust_refuses(src)))
check("extra fit_affine refuses exactly what nine_point.rs refuses", all(p[1] == p[2] for p in parity) and parity[1][1] and not parity[2][1],
      str(parity))

# Degenerate maps raise singular_system instead of returning a huge or meaningless figure.
g9 = [(x, y) for y in (-1.0, 0.0, 1.0) for x in (-1.0, 0.0, 1.0)]
frozen = [(640.0 + 1e-9 * k, 512.0) for k in range(9)]                  # the camera never saw the tip move
check("extra fit_tip_grid on a frozen frame raises singular_system", raised(vc.fit_tip_grid, g9, frozen) == "singular_system",
      str(raised(vc.fit_tip_grid, g9, frozen)))
obs_line = [dict(o, g=(float(o["g"][0]), 0.0)) for o in obs]
check("extra solve_plate_session with every pose on one line raises singular_system",
      raised(vc.solve_plate_session, obs_line, 1.0, TW, TH) == "singular_system", str(raised(vc.solve_plate_session, obs_line, 1.0, TW, TH)))
obs_empty = list(obs)
obs_empty[7] = dict(obs[7], P=np.zeros((0, 2)), ij=np.zeros((0, 2)))
check("extra solve_plate_session with a pose that found no dots raises too_few_samples",
      raised(vc.solve_plate_session, obs_empty, 1.0, TW, TH) == "too_few_samples", str(raised(vc.solve_plate_session, obs_empty, 1.0, TW, TH)))
check("extra px_to_mm through a singular J raises singular_system",
      raised(vc.px_to_mm, [[34.2, 68.4], [17.1, 34.2]], (1.0, 1.0)) == "singular_system")

# NaN never passes a gate: each one refuses or raises, none returns ok.
part_ok = {"n_pairs": 1, "len_mm": 0.60, "wid_mm": 0.30, "area_ratio": 0.95, "v_mm": (0.01, 0.0)}
nan = float("nan")
gates = [("v", {"rotate_deg": 0.0}, dict(part_ok, v_mm=(nan, nan))), ("rotate", {"rotate_deg": nan}, part_ok),
         ("L", {"rotate_deg": 0.0}, dict(part_ok, len_mm=nan)), ("W", {"rotate_deg": 0.0}, dict(part_ok, wid_mm=nan)),
         ("area_ratio", {"rotate_deg": 0.0}, dict(part_ok, area_ratio=nan))]
leaks = [name for name, corr, part in gates if vc.correction_bounds_ok(corr, part, "0201")[0]]
check("extra correction_bounds_ok refuses a NaN in v, the rotation, L, W or the area ratio",
      not leaks and vc.correction_bounds_ok({"rotate_deg": 0.0}, part_ok, "0201")[0], "passed: %s" % leaks)
check("extra place_correction raises non_finite_sample on a NaN offset or angle",
      raised(vc.place_correction, (nan, 0.0), 0.0, 90.0, 17.778) == "non_finite_sample"
      and raised(vc.place_correction, (0.0, 0.0), nan, 90.0, 17.778) == "non_finite_sample"
      and raised(vc.place_correction, (0.0, 0.0), 0.0, float("inf"), 17.778) == "non_finite_sample")
ca_nan = vc.check_assignment(np.array([nan, nan]), np.array([0.0, 0.0]), np.full(10, nan), 1.0)
ca_mv = vc.check_assignment(np.array([0.3, 0.0]), np.array([0.0, 0.0]), np.zeros(10), 1.0, moved_mm=nan)
check("extra check_assignment refuses a NaN pose, NaN index errors or a NaN commanded move",
      ca_nan[:2] == (False, "index_ambiguous") and ca_mv[:2] == (False, "index_ambiguous"), "%s %s" % (ca_nan[:2], ca_mv[:2]))

# ---------------------------------------------------------------------------------------
# C6: B3's plan, one nozzle's axis and the offsets they give (vision_session.plan_axes,
#     nozzle_axis, propose_offsets). Pure: no image, no rig, no session.
# ---------------------------------------------------------------------------------------
import vision_session as vsess  # noqa: E402

LIM6 = {"x_min_safe_mm": 20.0, "x_max_safe_mm": 660.0, "y_min_safe_mm": 20.0, "y_max_safe_mm": 500.0}


def b3_status(z1=600, unhomed=(), down=None, homed=True, x=300.0, y=250.0):
    """/api/status as a B3 begin sees it: nozzle 1 down z1 steps (100 per mm), `down` {n: steps}."""
    zh = {"z_%d" % n: 0 for n in range(1, 13)}
    zh["z_1"] = z1
    for n, s in (down or {}).items():
        zh["z_%d" % n] = s
    return {"x": x, "y": y, "datum_id": "d6", "datum_source": "home", "z_homed": homed, "z_unhomed": list(unhomed),
            "z_heights": zh, "r_steps": {"r_%d" % n: 0 for n in range(1, 13)}, "limits": dict(LIM6), "nozzle_count": 12,
            "z_cfg": {"z_pulses_per_mm": 100.0}, "armed": True}


# Offsets as nozzle-calibration.json holds them, in the nozzle_1 frame (nozzle 1 at 0, 0).
CAL6 = {"offset_frame": "nozzle_1",
        "nozzles": {str(n): {"offset_x_mm": round(-15.0 * (n - 1) + 0.13 * n, 3), "offset_y_mm": round(0.07 * n - 0.07, 3)}
                    for n in range(1, 13)}}
CAL6["nozzles"]["1"] = {"offset_x_mm": 0.0, "offset_y_mm": 0.0}


def walk(ops, status):
    """Play a plan's Z, R and moves on the status's beliefs: per move its length and the nozzles
    believed down when it starts (an unhomed nozzle is unknown, not down); per nozzle the net R,
    every R command, and the deepest Z; the beliefs at the end."""
    unh = set(status["z_unhomed"])
    z = {n: status["z_heights"]["z_%d" % n] / 100.0 for n in range(1, 13)}
    pos = (status["x"], status["y"])
    moves, net_r, rs, deepest = [], {}, {}, {}
    for op in ops:
        if op["op"] == "z":
            z[op["nozzle"]] = op["mm"]
            deepest[op["nozzle"]] = max(deepest.get(op["nozzle"], 0.0), op["mm"])
        elif op["op"] == "r":
            net_r[op["nozzle"]] = net_r.get(op["nozzle"], 0) + op["steps"]
            rs.setdefault(op["nozzle"], []).append(op["steps"])
        elif op["op"] == "moveto":
            moves.append((math.hypot(op["x"] - pos[0], op["y"] - pos[1]), sorted(n for n, v in z.items() if v > 0 and n not in unh)))
            pos = (op["x"], op["y"])
    return moves, net_r, rs, deepest, z


def refused(fn, *a, **kw):
    """The reason id of the vision_session.Refusal fn raises, or None."""
    try:
        fn(*a, **kw)
    except vsess.Refusal as r:
        return r.reason
    return None


st6 = b3_status(down={7: 300})          # nozzle 7 left 3 mm down by an earlier command
ops6, info6 = vsess.plan_axes(st6, CAL6, {})
moves6, net6, rs6, deep6, zend6 = walk(ops6, st6)
check("C6 plan_axes: lamp on first, nozzle 7 (down 3 mm) raised and waited for before anything moves, nozzle 1 measured"
      " where it stands (no move before its first view), every op numbered with a why",
      ops6[0]["op"] == "light" and ops6[0]["cam"] == "lower" and ops6[1] == dict(ops6[1], op="z", nozzle=7, mm=0.0)
      and ops6[2]["op"] == "wait" and ops6[3]["op"] == "measure" and ops6[3]["nozzle"] == 1 and ops6[3]["stage"] == "locate"
      and all(op["i"] == k and op["why_fa"] for k, op in enumerate(ops6)) and info6["order"] == [1, 3, 4, 6],
      str([(o["op"], o.get("nozzle")) for o in ops6[:5]]))
check("C6 plan_axes raises Z before every move longer than 2 mm - and before every shorter one: no nozzle is believed"
      " down when any move starts", len(moves6) == 3 and all(not down for _L, down in moves6)
      and all(L > 2.0 for L, _d in moves6), str(moves6))
check("C6 plan_axes: net R per nozzle is 0 - 7 turns of +800, then one of -5600", net6 == {1: 0, 3: 0, 4: 0, 6: 0}
      and all(rs6[n] == [800] * 7 + [-5600] for n in (1, 3, 4, 6)), str(rs6))
check("C6 plan_axes: every nozzle is up again at the end of the plan (beliefs)", all(v == 0.0 for v in zend6.values()),
      str({n: v for n, v in zend6.items() if v}))
deep_ok = []
for win, want in ((None, 6.5), (0.3, 6.25), ([-1.0, 1.0], 7.0), ([-0.5, 0.25], 6.25)):
    o, inf = vsess.plan_axes(st6, CAL6, {} if win is None else {"focus_window_mm": win})
    _m, _n, _r, dp, _z = walk(o, st6)
    lo, hi = (-1.0, 0.5) if win is None else ((-1.0, win) if not isinstance(win, list) else tuple(win))
    sweep = [op["mm"] for op in o if op["op"] == "z" and op["nozzle"] == 3][1:-2]     # after z_ref, before focus and up
    expect = [round(6.0 + 0.25 * k, 4) for k in range(int(math.ceil(lo / 0.25)), int(math.floor(hi / 0.25 + 1e-9)) + 1)]
    deep_ok.append((win, max(dp.values()), max(dp.values()) <= 6.0 + hi + 1e-9 and max(dp.values()) == want and sweep == expect))
check("C6 plan_axes: no Z target deeper than z_ref + the window (0.5 by default, 0.3 stops at the 0.25 step above it, 1.0,"
      " 0.25); the sweep runs from z_ref - 1.0 (or the window's top) in 0.25 mm steps", all(d[2] for d in deep_ok), str(deep_ok))
o_w, _i = vsess.plan_axes(st6, CAL6, {})
sweep3 = [op["mm"] for op in o_w if op["op"] == "z" and op["nozzle"] == 3]
check("C6 plan_axes: nozzle 3 goes to z_ref, sweeps 5.0 .. 6.5 mm in 0.25 steps, to its focus (z_ref until measured), up",
      sweep3 == [6.0, 5.0, 5.25, 5.5, 5.75, 6.0, 6.25, 6.5, 6.0, 0.0], str(sweep3))
stU = b3_status(unhomed=[2], down={2: 450})
oU, iU = vsess.plan_axes(stU, CAL6, {"nozzles": [1, 2, 3, 4, 6]})
check("C6 plan_axes: an unhomed nozzle is skipped (nozzle_unhomed) - never lowered, raised or turned - and the run goes on",
      iU["skipped"] == {2: "nozzle_unhomed"} and iU["order"] == [1, 3, 4, 6]
      and not any(op.get("nozzle") == 2 for op in oU) and len([op for op in oU if op["op"] == "measure"]) == 4 * 17,
      str(iU["skipped"]))
st_l = b3_status(down={})
o_l, i_l = vsess.plan_axes(st_l, CAL6, {"nozzles": [3, 4]})
mv_l, _n, _r, _d, _z = walk(o_l, st_l)
check("C6 plan_axes without nozzle 1: nozzle 1 (down at the reference depth) is raised before the first move",
      [(op["op"], op.get("nozzle"), op.get("mm")) for op in o_l[1:3]] == [("z", 1, 0.0), ("wait", None, None)]
      and all(not d for _L, d in mv_l) and i_l["order"] == [3, 4], str(o_l[:4]))
G6 = (300.0, 250.0)
stations = [(op["x"], op["y"]) for op in ops6 if op["op"] == "moveto"]
want = [(round(G6[0] - CAL6["nozzles"][str(n)]["offset_x_mm"], 4), round(G6[1] - CAL6["nozzles"][str(n)]["offset_y_mm"], 4)) for n in (3, 4, 6)]
LEG = {"nozzles": {k: {"offset_x_mm": v["offset_x_mm"] + 41.5, "offset_y_mm": v["offset_y_mm"] - 7.25} for k, v in CAL6["nozzles"].items()}}
LEG["nozzles"]["1"]["offset_source"] = "imprint (legacy)"
o_g, i_g = vsess.plan_axes(st6, LEG, {})
check("C6 plan_axes: the other nozzles at G - (seed_n - seed_1), from the calib; a file still in the legacy top-camera frame"
      " (nozzle 1 not 0) gives the same stations", stations == want and i_g["seed_frame"] == "top_camera_legacy"
      and [(op["x"], op["y"]) for op in o_g if op["op"] == "moveto"] == want
      and [(op["x"], op["y"]) for op in vsess.plan_axes(st6, CAL6, {}, G=(301.0, 249.5))[0] if op["op"] == "moveto"]
      == [(round(x + 1.0, 4), round(y - 0.5, 4)) for x, y in want], str(stations) + " / " + str(want))
CAL_no4 = {"offset_frame": "nozzle_1", "nozzles": {k: v for k, v in CAL6["nozzles"].items() if k != "4"}}
check("C6 plan_axes refuses: nozzle 1 not lowered (z_1 = 0) or no head reset -> ref_focus_not_set; nozzle 1 unhomed ->"
      " nozzle_unhomed; a nozzle with no offset in the calib (or no calib) -> nozzle_no_offset; a window 1.5 mm deep, a"
      " nozzle 13, a repeated nozzle -> bad_request",
      (refused(vsess.plan_axes, b3_status(z1=0), CAL6, {}), refused(vsess.plan_axes, b3_status(homed=False), CAL6, {}),
       refused(vsess.plan_axes, b3_status(unhomed=[1]), CAL6, {}), refused(vsess.plan_axes, st6, CAL_no4, {}),
       refused(vsess.plan_axes, st6, None, {}), refused(vsess.plan_axes, st6, CAL6, {"focus_window_mm": 1.5}),
       refused(vsess.plan_axes, st6, CAL6, {"nozzles": [1, 13]}), refused(vsess.plan_axes, st6, CAL6, {"nozzles": [1, 3, 3]}))
      == ("ref_focus_not_set", "ref_focus_not_set", "nozzle_unhomed", "nozzle_no_offset", "nozzle_no_offset",
          "bad_request", "bad_request", "bad_request"))

# One nozzle's axis from 8 views through a mirrored bottom map: exact on exact data.
J6 = (1000.0 / 29.2) * vs.rot(178.6) @ np.diag([1.0, -1.0])
c6 = C_BOT
g_star = np.array([312.345, 251.678])      # the pose that puts the axis on the image centre
gv = np.array([312.1, 251.9])              # where the views are taken
rho, ph0 = 0.018, 30.0                     # runout 18 um, its machine angle at the first view


def view_at(k, g=gv, step_deg=45.0):
    off = rho * np.array([math.cos(math.radians(ph0 + step_deg * k)), math.sin(math.radians(ph0 + step_deg * k))])
    t = c6 + J6 @ (g - g_star + off)       # the tip, off from the axis: the pose that centres it is g_star - off
    return {"u": float(t[0]), "v": float(t[1]), "g": [float(g[0]), float(g[1])], "r_steps": 800 * k}


ax6 = vsess.nozzle_axis([view_at(k) for k in range(8)], J6, c6, (300.0, 250.0), closure=view_at(0))
check("C6 nozzle_axis on 8 exact views through a mirrored map: axis pose, runout, phase at the first view (r_steps 0),"
      " 45 deg per turn, closure 0, axis pixel",
      np.abs(ax6["axis_pose"] - g_star).max() < 1e-9 and abs(ax6["runout_um"] - 18.0) < 1e-6 and abs(ax6["phase_deg"] - 30.0) < 1e-6
      and ax6["phase_r_steps"] == 0 and abs(ax6["step_deg"] - 45.0) < 1e-6 and ax6["closure_um"] < 1e-6 and ax6["n_angles"] == 8
      and ax6["fit"] == "circle" and np.abs(ax6["axis_px"] - (c6 + J6 @ (gv - g_star))).max() < 1e-6,
      "%s %.4f %.4f" % (ax6["axis_pose"], ax6["runout_um"], ax6["phase_deg"]))

# The offsets: g_n* for each nozzle, nozzle 2 skipped, nozzle 1 the reference.
g_n = {1: (310.25, 251.5), 3: (340.31, 251.43), 4: (355.22, 251.62), 6: (385.4, 251.33)}
res6 = {"nozzles": {str(n): {"axis_pose": list(g), "focus_z_steps": 600 + n, "runout_um": 5.0 * n, "phase_deg": 10.0 * n}
                    for n, g in g_n.items()}}
res6["nozzles"]["2"] = {"skipped": "nozzle_unhomed"}
prop6 = vsess.propose_offsets(res6, "d6")
cc = prop6["bottom_camera_center"]
check("C6 propose_offsets: the nozzle_1 frame - centre = g_1*, off_1 exactly 0, 0, and centre - off_n == g_n* for every n",
      prop6["offset_frame"] == "nozzle_1" and (cc["x_mm"], cc["y_mm"]) == g_n[1]
      and prop6["nozzles"]["1"]["offset_x_mm"] == 0.0 and prop6["nozzles"]["1"]["offset_y_mm"] == 0.0
      and all(abs(cc["x_mm"] - prop6["nozzles"][str(n)]["offset_x_mm"] - g[0]) < 1e-9
              and abs(cc["y_mm"] - prop6["nozzles"][str(n)]["offset_y_mm"] - g[1]) < 1e-9 for n, g in g_n.items()),
      json.dumps(prop6))
check("C6 propose_offsets: a skipped nozzle is not proposed; focus, runout and phase go with each nozzle; the datum is named",
      sorted(prop6["nozzles"]) == ["1", "3", "4", "6"] and prop6["nozzles"]["4"] == dict(prop6["nozzles"]["4"], focus_z_steps=604,
                                                                                         wobble_um=20.0, wobble_phase_deg=40.0)
      and prop6["datum_id"] == "d6")
no1 = {"nozzles": {k: v for k, v in res6["nozzles"].items() if k != "1"}}
sk1 = {"nozzles": dict(res6["nozzles"], **{"1": {"skipped": "focus_not_found"}})}
check("C6 propose_offsets: no proposal without nozzle 1 in the run, or with nozzle 1 skipped (reference_nozzle_missing)",
      vsess.propose_offsets(no1) is None and vsess.propose_offsets(sk1) is None)

# The C5 planners move the gantry and raise nozzles, and plan0201 section 8 says the standing residuals
# go in their docstrings. A docstring that loses one of these words fails here, so the residual cannot
# drop out of the text unseen. The words are matched after whitespace is folded, since the docstrings
# are wrapped.
RESIDUAL_WORDS = ("single-channel", "EDM", "guard interlock", "Y1/Y2 racking", "travel limit", "106r", "Z lift")
resid_missing = {f: [w for w in RESIDUAL_WORDS if w not in " ".join(getattr(vsess, f).__doc__.split())]
                 for f in ("plan_plate", "plan_tip_grid")}
check("C5 plan_plate and plan_tip_grid docstrings state the standing residuals: a single-channel E-stop, no EDM, no guard "
      "interlock, racking undetected, no controller or drive travel limit, and 106r's effect on a Z lift unproven",
      not any(resid_missing.values()), json.dumps(resid_missing))

# C5: plan_plate and plan_tip_grid move the gantry and raise nozzles, and plan0201 section 8 says the standing residuals
# go in their docstrings. Each sentence below must be in both docstrings, after whitespace is folded (the docstrings
# are wrapped), so a reworded or dropped residual fails here instead of leaving the text unseen.
C5_RESIDUAL_SENTENCES = (
    "The E-stop is single-channel and needs a person",
    "there is no EDM and no guard interlock",
    "Y1/Y2 racking is undetected",
    "no controller or drive enforces a travel limit",
    "no software stop is proven to reach the head board's Z lifts",
    "the effect of 106r on a Z lift is unproven",
)
c5_missing = {f: [s for s in C5_RESIDUAL_SENTENCES if s not in " ".join(getattr(vsess, f).__doc__.split())]
              for f in ("plan_plate", "plan_tip_grid")}
check("C5 plan_plate and plan_tip_grid docstrings state every standing residual in full: the E-stop, no EDM, no guard "
      "interlock, racking undetected, no controller or drive travel limit, no stop proven to reach a Z lift, and 106r unproven",
      not any(c5_missing.values()), repr(c5_missing))

# C6: B3's planner, its per-nozzle ops, the session that runs them (and the jog it asks for) and the writer of
# its offsets move the gantry, lower nozzles, turn R or write the nozzle file, so each names every standing
# residual in its docstring: the E-stop is single-channel and needs a person, there is no EDM and no guard
# interlock, Y1/Y2 racking is undetected, no controller or drive enforces a travel limit, the boards acknowledge
# nothing, and 106r's effect on a Z lift is unproven. Each word must be there, after whitespace is folded.
C6_RESIDUAL_WORDS = ("single-channel", "needs a person", "EDM", "guard interlock", "racking", "travel limit",
                     "acknowledge", "106r")
C6_RESIDUAL_DOCS = {
    "plan_axes": vsess.plan_axes,
    "axes_nozzle_ops": vsess.axes_nozzle_ops,
    "AxesSession": vsess.AxesSession,
    "AxesSession.on_measure_failure": vsess.AxesSession.on_measure_failure,
    "propose_offsets": vsess.propose_offsets,
}
c6_missing = {name: [w for w in C6_RESIDUAL_WORDS if w not in " ".join((obj.__doc__ or "").split())]
              for name, obj in C6_RESIDUAL_DOCS.items()}
check("C6 plan_axes, axes_nozzle_ops, AxesSession, its on_measure_failure (the jog) and propose_offsets state every standing "
      "residual: the single-channel E-stop that needs a person, no EDM, no guard interlock, racking undetected, no travel limit "
      "enforced by a controller or drive, the boards acknowledge nothing, and 106r unproven",
      not any(c6_missing.values()), repr(c6_missing))

# The nozzle-tip autofocus (session kind focus) plans and decides every Z move of one nozzle, in steps, over the bottom camera,
# and raises the others, so each function that plans, bounds, words, decides or ends a move names every standing residual in
# its docstring - the six sentences of C5 (the first letter's case is folded: some start a sentence, some do not) and the
# C6 words. A docstring that loses one fails here, so the residual cannot drop out of the text unseen.
FOCUS_RESIDUAL_DOCS = {
    "focus_params": vsess.focus_params,
    "focus_envelope": vsess.focus_envelope,
    "focus_move_ops": vsess.focus_move_ops,
    "plan_focus": vsess.plan_focus,
    "FocusSession": vsess.FocusSession,
    "FocusSession._checked": vsess.FocusSession._checked,
    "FocusSession._accept": vsess.FocusSession._accept,
    "FocusSession._fail": vsess.FocusSession._fail,
    "FocusSession._scan_ops": vsess.FocusSession._scan_ops,
    "FocusSession._estimate_ops": vsess.FocusSession._estimate_ops,
    "FocusSession._restore_ops": vsess.FocusSession._restore_ops,
    "FocusSession._after_depth": vsess.FocusSession._after_depth,
    "FocusSession._after_verify": vsess.FocusSession._after_verify,
    "FocusSession._preconditions": vsess.FocusSession._preconditions,
    "_raise_ops": vsess._raise_ops,
    "FocusScan": vc.FocusScan,
    "FocusScan.first_z": vc.FocusScan.first_z,
    "FocusScan.feed": vc.FocusScan.feed,
}
focus_missing = {name: [s for s in C5_RESIDUAL_SENTENCES if s.lower() not in " ".join((obj.__doc__ or "").split()).lower()]
                 + [w for w in C6_RESIDUAL_WORDS if w not in " ".join((obj.__doc__ or "").split())]
                 for name, obj in FOCUS_RESIDUAL_DOCS.items()}
check("focus: focus_params, focus_envelope, focus_move_ops, plan_focus, _raise_ops, FocusSession and the methods that plan or decide its Z moves "
      "(_preconditions, _checked, _scan_ops, _estimate_ops, _restore_ops, _accept, _after_depth, _after_verify, _fail), and FocusScan with first_z and feed, "
      "state every standing residual in full: the single-channel E-stop that needs a person, no EDM, no guard interlock, racking "
      "undetected, no controller or drive travel limit, the boards acknowledge nothing, no stop proven to reach a Z lift, and 106r unproven",
      not any(focus_missing.values()), repr(focus_missing))


# The list above is not left to memory: the functions that plan or decide a Z move are FOUND in the source (ast), so a NEW one fails here until its
# docstring is registered above (or, for the other kinds' emitters, until somebody has classified it below). What is found:
#   - in vision_session.py, every function that builds a Z op (_op("z", ...)), and, inside the focus group (FocusSession's members, focus_*, plan_focus and
#     the two private helpers of it), every function that calls a Z-building one, focus_move_ops or _replace_after, or calls one of those in turn;
#   - in vision_core.py, every public method of FocusScan (the only ways to learn the next depth: first_z, feed).
def _ast_functions(path):
    """{qualified name: (the names it calls, whether it builds a Z op)} for every function and method of a module (nested ones as well)."""
    with open(path, encoding="utf-8") as fh:
        tree = ast.parse(fh.read(), filename=path)
    found = {}

    def visit(node, prefix, in_class):
        for ch in ast.iter_child_nodes(node):
            if isinstance(ch, ast.ClassDef):
                visit(ch, prefix + ch.name + ".", True)
            elif isinstance(ch, (ast.FunctionDef, ast.AsyncFunctionDef)):
                calls, builds_z = set(), False
                for n in ast.walk(ch):
                    if isinstance(n, ast.Call):
                        fn = n.func
                        name = fn.attr if isinstance(fn, ast.Attribute) else getattr(fn, "id", None)
                        calls.add(name)
                        if name == "_op" and n.args and isinstance(n.args[0], ast.Constant) and n.args[0].value == "z":
                            builds_z = True
                    elif isinstance(n, ast.Dict):
                        for k, v in zip(n.keys, n.values):
                            if isinstance(k, ast.Constant) and k.value == "op" and isinstance(v, ast.Constant) and v.value == "z":
                                builds_z = True
                props = [d for d in ch.decorator_list if isinstance(d, ast.Name) and d.id == "property"]
                found[prefix + ch.name] = (calls, builds_z, bool(props))
                visit(ch, prefix + ch.name + ".", False)

    visit(tree, "", False)
    return found


def _z_deciders(funcs):
    """The focus group's functions that plan or decide a Z move: the seeds (they build a Z op or call focus_move_ops / _replace_after) and, to a
    fixed point, whoever calls one of them."""
    group = {q: v for q, v in funcs.items() if q.startswith("FocusSession") or q.startswith("focus_") or q in ("plan_focus", "_focus_measure_op", "_focus_why_scan")}
    deciding = {q for q, (calls, builds_z, _p) in group.items() if builds_z or calls & {"focus_move_ops", "_replace_after"}}
    grew = True
    while grew:
        grew = False
        names = {q.split(".")[-1] for q in deciding}
        for q, (calls, _z, _p) in group.items():
            if q not in deciding and calls & names:
                deciding.add(q)
                grew = True
    return deciding


vsess_funcs = _ast_functions(vsess.__file__)
found_deciders = _z_deciders(vsess_funcs)
# the other kinds' builders of a Z op (the gantry-moving kinds, the part kinds): classified, not claimed - their residual statements are the C5 / C6
# checks above and the part kinds' own tests
OTHER_KINDS_Z_BUILDERS = {"_axes_head", "_axes_tail", "AxesSession._raise_now", "_part_head_ops"}
found_emitters = {q for q, (_c, builds_z, _p) in vsess_funcs.items() if builds_z}
unclassified = sorted(q for q in found_emitters | found_deciders if q not in FOCUS_RESIDUAL_DOCS and q not in OTHER_KINDS_Z_BUILDERS)
check("focus: every function of vision_session.py that builds a Z op, and every focus function that plans or decides a Z move (found by ast: it "
      "builds one, calls focus_move_ops or _replace_after, or calls such a function), is in FOCUS_RESIDUAL_DOCS (docstring checked above) or is "
      "classified as another kind's builder - a new one fails here until somebody has decided",
      len(found_deciders) >= 8 and not unclassified, "unclassified: %s; found %d deciders" % (unclassified, len(found_deciders)))
check("... and the discovery finds what the hand-picked list was written for (focus_move_ops, plan_focus, _checked, _scan_ops, _estimate_ops, _restore_ops, "
      "_after_depth, _fail, _accept, _preconditions), so it is not an empty net",
      {"focus_move_ops", "plan_focus", "FocusSession._checked", "FocusSession._scan_ops", "FocusSession._estimate_ops", "FocusSession._restore_ops",
       "FocusSession._after_depth", "FocusSession._fail", "FocusSession._accept", "FocusSession._preconditions"} <= found_deciders,
      str(sorted(found_deciders)))
vc_funcs = _ast_functions(vc.__file__)
scan_public = sorted(q for q, (_c, _z, is_prop) in vc_funcs.items()
                     if q.startswith("FocusScan.") and q.count(".") == 1 and not q.split(".")[1].startswith("_") and not is_prop)
check("focus: every public method of FocusScan (the ways to learn the next depth) is in FOCUS_RESIDUAL_DOCS: a new one fails here until its docstring states the residuals",
      scan_public == ["FocusScan.feed", "FocusScan.first_z"] and all(q in FOCUS_RESIDUAL_DOCS for q in scan_public), str(scan_public))

# C6 review: the Z scale is never assumed, a tip is seen to turn only above the floor and on a circle, a still tip
# gives no offset, R's residual is stated where a run ends, and the first measured tip's expected pixel moves by J.
def zcfg(st, cfg):
    """The status with its z_cfg replaced by cfg (None removes it)."""
    s = dict(st)
    s.pop("z_cfg", None)
    if cfg is not None:
        s["z_cfg"] = cfg
    return s


ZC_BAD = [zcfg(st6, None), zcfg(st6, {}), zcfg(st6, {"z_pulses_per_mm": 0.0}), zcfg(st6, {"z_pulses_per_mm": -100.0}),
          zcfg(st6, {"z_pulses_per_mm": "100"}), zcfg(st6, {"z_pulses_per_mm": True}),
          zcfg(st6, {"z_pulses_per_mm": float("nan")})]
zc_reasons = [refused(vsess.plan_axes, s, CAL6, {}) for s in ZC_BAD]
check("C6 review: plan_axes refuses every Z scale that is not a positive number (missing, zero, negative, a string, a boolean,"
      " NaN) with z_scale_unknown - it never assumes 100 pulses/mm",
      zc_reasons == ["z_scale_unknown"] * len(ZC_BAD), str(zc_reasons))
ops_s, info_s = vsess.plan_axes(zcfg(st6, {"z_pulses_per_mm": 250.0}), CAL6, {})
check("C6 review: plan_axes takes its depths from the status's scale (600 steps at 250 per mm is 2.4 mm), reports the scale"
      " used and no assumed flag",
      abs(info_s["z_ref_mm"] - 2.4) < 1e-9 and info_s["z_ppm"] == 250.0 and "z_ppm_assumed" not in info_s
      and abs(next(op for op in ops_s if op["op"] == "z" and op["nozzle"] == 3)["mm"] - 2.4) < 1e-9, str(info_s["z_ref_mm"]))
st_ncfg0 = zcfg(b3_status(z1=0), None)
check("C6 review: _raise_ops refuses a nozzle the status believes down when there is no Z scale (z_scale_unknown), and needs"
      " no scale when every nozzle is up",
      refused(vsess._raise_ops, zcfg(st6, None)) == "z_scale_unknown" and vsess._raise_ops(st_ncfg0) == [],
      str(refused(vsess._raise_ops, zcfg(st6, None))))
with open(vsess.__file__, encoding="utf-8") as fh:
    vsess_src = fh.read()
check("C6 review: vision_session carries no 100 pulses/mm fallback for the Z scale ('or 100.0') and no z_ppm_assumed flag",
      "or 100.0" not in vsess_src and "z_ppm_assumed" not in vsess_src, "found" if ("or 100.0" in vsess_src or "z_ppm_assumed" in vsess_src) else "")

TURN_TRUTH = [(("circle", 3.0), True), (("circle", 2.99), False), (("circle", 18.0), True), (("circle", 0.0), False),
              (("mean", 50.0), False), (("circle", None), False), (("circle", float("nan")), False),
              (("circle", True), False), (("circle", "18"), False)]
check("C6 review: _turned needs a circle and a tip spread of at least AXES_TURN_FLOOR_UM (3 um; the floor itself counts): a"
      " mean fit, a spread under the floor, or a missing, NaN, boolean or string spread is not turned",
      vsess.AXES_TURN_FLOOR_UM == 3.0 and all(vsess._turned(*args) == want for args, want in TURN_TRUTH),
      str([(a, vsess._turned(*a), w) for a, w in TURN_TRUTH if vsess._turned(*a) != w]))


def still_view(k, g=gv, step_deg=45.0):
    """A view of a tip that R does not turn: the same position at every angle (no runout)."""
    t = c6 + J6 @ (g - g_star)
    return {"u": float(t[0]), "v": float(t[1]), "g": [float(g[0]), float(g[1])], "r_steps": 800 * k}


ax_still = vsess.nozzle_axis([still_view(k) for k in range(8)], J6, c6, (300.0, 250.0), closure=still_view(0))
check("C6 review: nozzle_axis of 8 views of a still tip: fit mean, runout 0, tip_spread_um 0, and _turned refuses it",
      ax_still["fit"] == "mean" and ax_still["runout_um"] == 0.0 and ax_still["tip_spread_um"] < 1e-6
      and not vsess._turned(ax_still["fit"], ax_still["tip_spread_um"]), str(ax_still["tip_spread_um"]))
check("C6 review: nozzle_axis of the 18 um runout: tip_spread_um is the runout (18.0 um) and _turned accepts it",
      abs(ax6["tip_spread_um"] - 18.0) < 1e-6 and vsess._turned(ax6["fit"], ax6["tip_spread_um"]), str(ax6["tip_spread_um"]))
res_m3 = {"nozzles": dict(res6["nozzles"])}
res_m3["nozzles"]["3"] = dict(res6["nozzles"]["3"], fit="mean")
pm3 = vsess.propose_offsets(res_m3, "d6")
check("C6 review: propose_offsets leaves out a nozzle whose fit is the mean (nozzle 3); the others keep their offsets",
      pm3 is not None and sorted(pm3["nozzles"]) == ["1", "4", "6"]
      and abs(pm3["nozzles"]["4"]["offset_x_mm"] - (g_n[1][0] - g_n[4][0])) < 1e-9, json.dumps(pm3))
res_m1 = {"nozzles": dict(res6["nozzles"])}
res_m1["nozzles"]["1"] = dict(res6["nozzles"]["1"], fit="mean")
check("C6 review: propose_offsets proposes nothing when nozzle 1's fit is the mean (there is no reference axis)",
      vsess.propose_offsets(res_m1) is None)

ex6 = vsess.AxesSession.__new__(vsess.AxesSession)     # the expected-pixel formula alone, no rig
ex6.J = np.array([[30.0, 1.0], [-0.5, 29.0]])
ex6.ref = {"nozzle": 3, "px": (400.0, 300.0), "g1": (340.0, 250.0)}      # nozzle 3 first; its G is 340, 250
ex6.G = (341.0, 249.0)
check("C6 review: _expected_px moves the first measured tip by J for the gantry's move from its own G (the reference need"
      " not be nozzle 1)", np.allclose(ex6._expected_px(), np.array([400.0, 300.0]) + ex6.J @ np.array([1.0, -1.0])),
      str(ex6._expected_px()))
ex6.ref = {"nozzle": 1, "px": (400.0, 300.0), "g1": (300.0, 250.0)}
ex6.G = (300.0, 250.0)
check("C6 review: _expected_px is the reference's own pixel when the gantry has not moved", np.allclose(ex6._expected_px(),
      [400.0, 300.0]), str(ex6._expected_px()))

C6_R_WORDS = ("last angle it was sent", "R return")
c6r_missing = {name: [w for w in C6_R_WORDS if w not in " ".join((obj.__doc__ or "").split())]
               for name, obj in {"plan_axes": vsess.plan_axes, "AxesSession": vsess.AxesSession}.items()}
check("C6 review: plan_axes and AxesSession say where R is left when a run ends part-way: at the last angle it was sent, up to"
      " 7 x steps from zero, with no R return", not any(c6r_missing.values()), repr(c6r_missing))

# ---------------------------------------------------------------------------------------
# C7: a part on the nozzle (vision_session's part kinds, and correction_bounds_ok's skew bound).
#     Pure: the plans on plain numbers and the bounds on synthetic parts. The FakeRig sessions,
#     the service answers and the evidence rows are in test_camera_v2.py.
# ---------------------------------------------------------------------------------------
PK7 = vc.PACKAGES["0201"]
CALIB_C7 = {"offset_frame": "nozzle_1", "bottom_camera_center": {"x_mm": 300.0, "y_mm": 250.0, "set_by_operator": True},
            "nozzles": {"1": {"offset_x_mm": 0.0, "offset_y_mm": 0.0, "focus_z_steps": 600, "calibrated": True},
                        "3": {"offset_x_mm": -30.3, "offset_y_mm": 0.2, "focus_z_steps": 620, "calibrated": True}}}
RUN7 = {"run_uid": "RUN-C7", "ref": "R12", "board": "2", "feeder": "17", "attempt": 1}


def part7(theta, v=(0.05, 0.0), n_pairs=1, L=None, Wd=None):
    """A part's measured numbers as part_from_views gives them: a 0201 of the package's size."""
    return {"n_pairs": n_pairs, "len_mm": PK7["L"] if L is None else L, "wid_mm": PK7["W"] if Wd is None else Wd,
            "area_ratio": 1.0, "v_mm": v, "theta_meas_deg": theta}


# The skew bound: with expected_deg the bound is on the part's skew from its pick angle, not on the
# correction's rotation (a target 90 deg from the pick is an ordinary placement).
corr90 = vc.place_correction((0.05, 0.0), 12.0, 102.0, -17.81)
okS, whyS, detS = vc.correction_bounds_ok(corr90, part7(12.0), "0201", expected_deg=12.0)
check("C7 bounds: a target 90 deg off the pick with the part skewed 0 deg from its pick is ok, on the skew basis",
      okS and whyS is None and detS.get("basis") == "skew" and abs(detS["a"]) < 1.0, str((okS, whyS, detS)))
okB, whyB, detB = vc.correction_bounds_ok(corr90, part7(12.0 + PK7["dtheta_max"] + 5.0), "0201", expected_deg=12.0)
check("C7 bounds: a part skewed beyond dtheta_max from its pick is angle_too_large, with the skew and the limit named",
      (not okB) and whyB == "angle_too_large" and detB["basis"] == "skew" and abs(detB["a"] - (PK7["dtheta_max"] + 5.0)) < 0.2
      and detB["lim"] == PK7["dtheta_max"] and detB["expected_deg"] == 12.0, str((okB, whyB, detB)))
okW, whyW, detW = vc.correction_bounds_ok(corr90, part7(179.0), "0201", expected_deg=-179.0)
check("C7 bounds: the skew wraps mod 180 (179 deg against -179 deg is 2 deg of skew, ok)",
      okW and abs(detW["a"] + 2.0) < 1e-9, str((okW, whyW, detW)))
check("C7 bounds: a NaN pick angle or a NaN measured angle raises non_finite_sample, never passes",
      raised(vc.correction_bounds_ok, corr90, part7(12.0), "0201", None, None, float("nan")) == "non_finite_sample"
      and raised(vc.correction_bounds_ok, corr90, part7(float("nan")), "0201", None, None, 12.0) == "non_finite_sample")
okO, whyO, detO = vc.correction_bounds_ok(corr90, part7(12.0, v=(0.30, 0.0)), "0201", expected_deg=12.0)
check("C7 bounds: an off-axis part (0.3 mm, limit 0.25) is off_axis whatever its skew", (not okO) and whyO == "off_axis"
      and detO["lim"] == PK7["d_max"], str((okO, whyO, detO)))
okL, whyL, detL = vc.correction_bounds_ok({"rotate_deg": 25.0}, part7(12.0), "0201")
okL2 = vc.correction_bounds_ok({"rotate_deg": 19.0}, part7(12.0), "0201")[0]
check("C7 bounds: with no expected_deg the old rule stands: the correction's rotation within dtheta_max, and no more",
      (not okL) and whyL == "angle_too_large" and okL2 and "basis" not in detL, str((okL, whyL, detL)))

# plan_part on plain numbers: the station, the Z, S90, the executor rules, and the refusals before motion.
PR7 = vsess.part_params({"nozzle": 1, "pkg": "0201", "target_deg": 10.0})
ops7, info7 = vsess.plan_part(b3_status(z1=0), CALIB_C7, PR7, -17.81, "rc-7")
zops7 = [op for op in ops7 if op["op"] == "z" and op["nozzle"] == 1]
check("C7 plan: nozzle 1 goes to focus less T (6.00 - 0.23 = 5.77 mm), after the lamp and before its first measure",
      abs(zops7[-1]["mm"] - 5.77) < 1e-9 and info7["focus_z_steps"] == 600 and ops7[0]["op"] == "light"
      and [op["op"] for op in ops7].index("z") < [op["op"] for op in ops7].index("measure"),
      str([(op["op"], op.get("mm")) for op in ops7[:6]]))
ops_s, info_s = vsess.plan_part(b3_status(z1=0, x=300.04, y=250.0), CALIB_C7, PR7, -17.81, "rc-7")
ops_m, info_m = vsess.plan_part(b3_status(z1=0, x=300.10, y=250.0), CALIB_C7, PR7, -17.81, "rc-7")
check("C7 plan: the gantry stays where it is when its station is within 0.05 mm, and moves when it is not",
      not any(op["op"] == "moveto" for op in ops_s) and info_s["moved"] is False
      and any(op["op"] == "moveto" and op["x"] == 300.0 and op["y"] == 250.0 for op in ops_m) and info_m["moved"] is True,
      str([op for op in ops_m if op["op"] == "moveto"]))
check("C7 plan: S90 = round(90 x 17.81) = 1603 steps from the measured k_R (not assumed), and the plan says so",
      [op["steps"] for op in ops7 if op["op"] == "r"] == [1603, 1603] and info7["s90_steps"] == 1603
      and info7["k_r_assumed"] is False and info7["k_r"] == -17.81,
      str([op["steps"] for op in ops7 if op["op"] == "r"]))
opsF, infoF = vsess.plan_part(b3_status(z1=0), CALIB_C7, PR7, None, None)
check("C7 plan: with no measured k_R the factory 1600 steps are used, flagged k_r_assumed",
      [op["steps"] for op in opsF if op["op"] == "r"] == [1600, 1600] and infoF["k_r_assumed"] is True
      and infoF["k_r"] == vc.K_R_DEFAULT, str(infoF))
PRS = vsess.part_params({"nozzle": 1, "pkg": "0201", "target_deg": 10.0, "executor": "server", "run": RUN7})
check("C7 plan: the server executor with no measured k_R is refused r_cal_missing, before anything moves",
      refused(vsess.plan_part, b3_status(z1=0), CALIB_C7, PRS, None, None) == "r_cal_missing")
check("C7 plan: the server executor with a measured k_R plans, and no part plan holds an ask op (page or server)",
      refused(vsess.plan_part, b3_status(z1=0), CALIB_C7, PRS, -17.81, "rc-7") is None
      and not any(op["op"] == "ask" for op in vsess.plan_part(b3_status(z1=0), CALIB_C7, PRS, -17.81, "rc")[0])
      and not any(op["op"] == "ask" for op in ops7), "")
st_noz = b3_status(z1=0)
st_noz.pop("z_cfg")
check("C7 plan (C6 finding, still blocking): no Z scale -> z_scale_unknown; the part is never lowered by a guessed scale",
      refused(vsess.plan_part, st_noz, CALIB_C7, PR7, -17.81, "rc-7") == "z_scale_unknown"
      and refused(vsess.plan_part, dict(b3_status(z1=0), z_cfg={"z_pulses_per_mm": 0.0}), CALIB_C7, PR7, -17.81, "rc") == "z_scale_unknown")
check("C7 plan: a nozzle with no focus, or not marked calibrated, is nozzle_not_measured",
      refused(vsess.plan_part, b3_status(z1=0), {"bottom_camera_center": CALIB_C7["bottom_camera_center"],
              "nozzles": {"1": {"offset_x_mm": 0.0, "offset_y_mm": 0.0, "calibrated": True}}}, PR7, -17.81, "rc") == "nozzle_not_measured"
      and refused(vsess.plan_part, b3_status(z1=0), dict(CALIB_C7, nozzles={"1": dict(CALIB_C7["nozzles"]["1"], calibrated=False)}),
                  PR7, -17.81, "rc") == "nozzle_not_measured")
check("C7 plan: a focus lower than the part's own thickness is refused (bad_request), it would sit above its focus",
      refused(vsess.plan_part, b3_status(z1=0), dict(CALIB_C7, nozzles={"1": dict(CALIB_C7["nozzles"]["1"], focus_z_steps=10)}),
              PR7, -17.81, "rc") == "bad_request")
check("C7 plan: no bottom camera centre is nozzle_no_offset (the station would be a guess); an unhomed head is z_unknown",
      refused(vsess.plan_part, b3_status(z1=0), {"nozzles": CALIB_C7["nozzles"]}, PR7, -17.81, "rc") == "nozzle_no_offset"
      and refused(vsess.plan_part, dict(b3_status(z1=0), z_homed=False), CALIB_C7, PR7, -17.81, "rc") == "z_unknown")

# part_turns: 8 angle views and a closure; 7 turns of the steps and one of -5600 back (net 0).
PT7 = vsess.part_turns_params({"nozzle": 1, "pkg": "0201"})
opsT, infoT = vsess.plan_part_turns(b3_status(z1=0), CALIB_C7, PT7)
check("C7 plan: part_turns turns R 7 times by 800 and once by -5600 (net 0), with 9 measures and no ask",
      [op["steps"] for op in opsT if op["op"] == "r"] == [800] * 7 + [-5600]
      and sum(op["op"] == "measure" for op in opsT) == 9 and not any(op["op"] == "ask" for op in opsT),
      str([op["steps"] for op in opsT if op["op"] == "r"]))

# part_verify: the R turn, the gantry out and back; refused before anything moves when too large.
PVg = {"nozzle": 1, "pkg": "0201", "g0": [300.0, 250.0], "gantry_add_mm": [0.10, -0.06], "axis_mm": [300.1, 249.94],
       "v_mm": [0.05, 0.0], "target_deg": 10.0, "r_steps": -169, "rotate_deg_actual": 9.49, "theta_meas_deg": 0.5,
       "bottom_map_id": "bm-7", "datum_id": "d7", "verdict": "ok", "r_steps_at_check": 0}
pvp = vsess.part_verify_params({"part": PVg})
opsV = vsess.plan_part_verify(b3_status(z1=577), pvp["part"], pvp)
kinds = [(op["op"], op.get("stage")) for op in opsV if op["op"] in ("measure", "moveto", "r")]
check("C7 plan: part_verify turns R by r_steps, measures, moves the gantry by gantry_add to g0 + add, measures, and back to g0",
      kinds == [("r", None), ("measure", "verify_rot"), ("moveto", None), ("measure", "verify_xy"), ("moveto", None)]
      and [op for op in opsV if op["op"] == "moveto"][0]["x"] == round(300.0 + 0.10, 4)
      and [op for op in opsV if op["op"] == "moveto"][-1]["x"] == 300.0 and not any(op["op"] == "ask" for op in opsV),
      str(kinds))
PVz = dict(PVg, r_steps=0, rotate_deg_actual=0.0)
check("C7 plan: a zero rotation sends no R datagram at all", not any(op["op"] == "r" for op in vsess.plan_part_verify(
      b3_status(z1=577), vsess.part_verify_params({"part": PVz})["part"], vsess.part_verify_params({"part": PVz}))), "")
check("C7 part_verify bounds: a gantry move over 0.4 mm is part_move_too_large (gantry), before anything moves",
      refused(vsess.part_verify_params, {"part": dict(PVg, gantry_add_mm=[0.5, 0.0])}) == "part_move_too_large")
check("C7 part_verify bounds: a rotation over 1700 steps is part_move_too_large (rotation)",
      refused(vsess.part_verify_params, {"part": dict(PVg, r_steps=-1800)}) == "part_move_too_large")
check("C7 part_verify bounds: a part whose verdict was not ok is bad_request (verdict_not_ok), not verified",
      refused(vsess.part_verify_params, {"part": dict(PVg, verdict="reject", reason="off_axis")}) == "bad_request")
check("C7 part_verify: a part with no r_steps_at_check (the R angle its check measured at) is bad_request, never a guessed 0",
      refused(vsess.part_verify_params, {"part": {k: v for k, v in PVg.items() if k != "r_steps_at_check"}}) == "bad_request")

# The R scale from the 8-view plan (noise-free): k_R exactly, and its sign from the turns.
steps8 = [800 * k for k in range(8)] + [0]
for k8 in (-17.81, 17.778):
    th8 = [vc.wrap(12.0 + s / k8, 180) for s in steps8]
    rs8 = vc.r_scale_from_turns(steps8, th8)
    check("C7 r_scale_from_turns on the 8-view plan: k_R = %+.3f exactly (the sign from the turns), angle rms and closure 0"
          % k8, rs8["ok"] and abs(rs8["k_r"] - k8) < 1e-4 and rs8["angle_rms_deg"] < 1e-4 and abs(rs8["closure_deg"]) < 1e-4,
          "k_R %r, rms %r, closure %r" % (rs8.get("k_r"), rs8.get("angle_rms_deg"), rs8.get("closure_deg")))

print()
print("%.1f s" % (time.time() - T_START))
print("FAILED: " + ", ".join(fails) if fails else "all checks passed")
sys.exit(1 if fails else 0)
