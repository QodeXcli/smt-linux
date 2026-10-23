"""Tests for the tip's candidate selection (vision_core.detect_tip_why / detect_tip / settle_cause) and the WHY it gives.

Run both ways, as scripts/test_vision_core.py is:
    python3 -I scripts/test_tip_select.py
    <a python with OpenCV 4.x> -I scripts/test_tip_select.py

WHAT IS TESTED: the bottom camera's frame (Mono8, 1280x1024) seen as in a phone photo of the Studio's live view: a bright field, a
dark disc (the nozzle's face) with a bright bore, and a LARGER SOFT RING OR ARC not concentric with the disc. The old rule dismissed
any candidate whose box lay inside another's as "a hole", so the ring swallowed the tip; the ring was fitted instead, with edge
points taken half from the tip and half from the ring, and its centre wandered 15-60 px between frames.

WHAT IS NOT TESTED, and cannot be from here: that the real machine's frames look like these. Every image is SYNTHETIC; every size
(the disc's 59 px radius, the ring's 150 px) was read off a phone photo of a monitor, and the real scale (3.75 or 29.2 um/px) is
unmeasured. A green run says the selection rule does what it is meant to on these scenes; it says nothing about the machine and
is not a safety function. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device
monitoring; no guard interlock; no controller- or drive-enforced travel limit; Y1/Y2 racking undetected; the boards acknowledge
nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.

Nothing here opens a socket, a camera or a file.
"""
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)

import cv2
import numpy as np

import vision_core as vc
import vision_session as vsess

print("python %s | cv2 %s | numpy %s" % (sys.version.split()[0], cv2.__version__, np.__version__))

fails = []


def check(name, cond, info=""):
    ok = bool(cond() if callable(cond) else cond)
    print(("PASS  " if ok else "FAIL  ") + name + ("   [" + info + "]" if info else ""))
    if not ok:
        fails.append(name)


W, H = 1280, 1024
CX, CY = (W - 1) / 2.0, (H - 1) / 2.0


def cover(sd):
    return np.clip(sd + 0.5, 0.0, 1.0)


def band_gain(width, sigma):
    """Peak of a Gaussian-blurred 1-D band of unit height and `width`: erf(w / (2 sqrt 2 sigma))."""
    return 1.0 if not sigma or sigma <= 0 else math.erf(width / (2.0 * math.sqrt(2.0) * sigma))


def scene(blur_tip=1.0, ring=True, blur_ring=None, ring_peak=(55.0, 15.0), ring_uniform=None, disc_depth=65.0, R=59.0,
          bore_r=16.0, bore_level=236.0, bore_off=(8.7, 10.0), field=215.0, shift=(0.0, 0.0), noise=2.0, seed=0, disc_at=(0.0, 0.0),
          ring_semi=(150.0, 135.0), ring_wobble=0.06, ring_off=(-14.0, -9.0)):
    """A bright field, a dark disc of radius R with a bright bore, and (ring) a soft band round it: an egg of semi-axes (150, 135)
    px, 9 px wide, centre (-14, -9) px from the disc's, tilted 20 deg, darker on its left than on its right (ring_peak = the
    OBSERVED depth after blur, left and right), or the same all round (ring_uniform). The ring is blurred more than the disc."""
    tx, ty = CX + disc_at[0] + shift[0], CY + disc_at[1] + shift[1]
    base = np.full((H, W), field, np.float32)
    x0, x1, y0, y1 = int(max(0, tx - 235)), int(min(W, tx + 235)), int(max(0, ty - 215)), int(min(H, ty + 215))
    yy, xx = np.mgrid[y0:y1, x0:x1].astype(np.float32)
    win = base[y0:y1, x0:x1].copy()
    d = np.hypot(xx - tx, yy - ty)
    win -= (disc_depth * cover(R - d)).astype(np.float32)
    cb = cover(bore_r - np.hypot(xx - (tx + bore_off[0]), yy - (ty + bore_off[1])))
    win = win * (1 - cb) + bore_level * cb
    if blur_tip and blur_tip > 0:
        win = cv2.GaussianBlur(win, (0, 0), blur_tip, borderType=cv2.BORDER_REPLICATE)
    if ring:
        rc = (tx + ring_off[0], ty + ring_off[1])
        th = np.arctan2(yy - rc[1], xx - rc[0])
        t0 = math.radians(20.0)
        a, b = ring_semi
        rho = (a * b) / np.sqrt((b * np.cos(th - t0)) ** 2 + (a * np.sin(th - t0)) ** 2) * (1.0 + ring_wobble * np.cos(3 * th + 0.7))
        bl = (2.0 * blur_tip if blur_tip else 0.0) if blur_ring is None else blur_ring
        band = cover(4.5 - np.abs(np.hypot(xx - rc[0], yy - rc[1]) - rho))
        att = band_gain(9.0, bl)
        left = 0.5 * (1.0 - np.cos(th))
        depth = np.full_like(th, ring_uniform) if ring_uniform is not None else ring_peak[1] + (ring_peak[0] - ring_peak[1]) * left
        layer = (depth / att * band).astype(np.float32)
        if bl and bl > 0:
            layer = cv2.GaussianBlur(layer, (0, 0), bl, borderType=cv2.BORDER_REPLICATE)
        win -= layer
    base[y0:y1, x0:x1] = win
    rng = np.random.default_rng(seed)
    img = base + (rng.normal(0.0, noise, base.shape).astype(np.float32) if noise else 0.0)
    return np.clip(np.rint(img), 0, 255).astype(np.uint8)


def err(tip, dx=0.0, dy=0.0):
    return 99.0 if tip is None else math.hypot(tip["u"] - (CX + dx), tip["v"] - (CY + dy))


def triples(sigma, n=6, **kw):
    """n frames of one scene, each with its own noise and a +-0.05 px jitter of the disc, as the task's frames; returns the tips."""
    rng = np.random.default_rng(900 + int(sigma * 10))
    out, truth = [], []
    for k in range(n):
        j = rng.uniform(-0.05, 0.05, 2)
        out.append(vc.detect_tip(scene(blur_tip=sigma, shift=(j[0], j[1]), seed=100 * k + int(sigma * 10), **kw)))
        truth.append((CX + j[0], CY + j[1]))
    return out, truth


# ---------------------------------------------------------------------------------------
# S1: the tip wins over a soft ring round it, at every defocus
# ---------------------------------------------------------------------------------------
for sg in (1.0, 3.0, 6.0, 10.0):
    tips, truth = triples(sg)
    es = [99.0 if t is None else math.hypot(t["u"] - q[0], t["v"] - q[1]) for t, q in zip(tips, truth)]
    rs = [t["r_px"] for t in tips if t is not None]
    lim_c, lim_r = (0.3, 0.03) if sg <= 6.0 else (0.6, 0.04)      # a very soft edge is read a little wide (r 60.5 at sigma 10)
    check("S1 ring+tip, blur sigma %g px: the disc is found in every frame (centre < %g px, radius within %g %% of 59)" % (sg, lim_c, 100 * lim_r),
          all(t is not None for t in tips) and max(es) < lim_c and all(abs(r - 59.0) < lim_r * 59.0 for r in rs),
          "worst centre %.3f px, radius %.2f..%.2f" % (max(es), min(rs) if rs else -1, max(rs) if rs else -1))
tips6, _ = triples(6.0)
sp6 = vc.settle([(t["u"], t["v"]) for t in tips6[:3]], 0.15)[1]
sp6b = vc.settle([(t["u"], t["v"]) for t in tips6[3:]], 0.15)[1]
check("S1 the old '14.8 px' failure: at blur sigma 6 two triples of frames differ by well under a pixel (old rule: 15-28 px)",
      max(sp6, sp6b) < 1.0, "spreads %.3f, %.3f px" % (sp6, sp6b))
t1, _ = triples(1.0)
check("S1 a sharp tip is settled by the same 0.15 px as ever", vc.settle([(t["u"], t["v"]) for t in t1[:3]], 0.15)[2]
      and vc.settle([(t["u"], t["v"]) for t in t1[3:]], 0.15)[2])

# the ring alone swallows nothing: the disc is not "a hole" of the ring
tip, why = vc.detect_tip_why(scene(blur_tip=1.0, seed=3))
check("S1 why: a found tip says ok, with how many candidates it saw and how many qualified, and its edge width",
      tip is not None and why["code"] == "ok" and why["n_cands"] >= 2 and why["n_ok"] >= 1 and why["edge_w_px"] is not None,
      str({k: v for k, v in why.items() if k != "cands"}))
check("S1 the tip carries n_edge, edge_w_px and soft as well as the old keys", tip is not None
      and all(k in tip for k in ("u", "v", "r_px", "edge_rms_px", "polarity", "sharpness", "n_edge", "edge_w_px", "soft")))

# the bore is still a hole, not a tip, at every defocus
bores = []
for sg in (0.8, 3.0, 8.0):
    t = vc.detect_tip(scene(blur_tip=sg, ring=False, seed=7))
    bores.append(None if t is None else (round(t["r_px"], 1), t["polarity"]))
check("S1 a dark disc with a bright bore: the disc, not the bore (dark, r 59), sharp or soft", all(b is not None and b[1] == "dark" and abs(b[0] - 59.0) < 3.0 for b in bores), str(bores))

# ---------------------------------------------------------------------------------------
# S2: soft is flagged and measured
# ---------------------------------------------------------------------------------------
t_sharp = vc.detect_tip(scene(blur_tip=1.0, ring=False, seed=11))
t_soft = vc.detect_tip(scene(blur_tip=8.0, ring=False, seed=12))
check("S2 edge_w_px: a sharp edge reads 2-3 px and is not soft; sigma 8 reads about 17 px (0.8-0.9 of the ideal 20.5) and is soft",
      t_sharp is not None and t_soft is not None and 1.8 < t_sharp["edge_w_px"] < 3.2 and not t_sharp["soft"]
      and 13.0 < t_soft["edge_w_px"] < 22.0 and t_soft["soft"],
      "%s / %s" % (None if t_sharp is None else round(t_sharp["edge_w_px"], 2), None if t_soft is None else round(t_soft["edge_w_px"], 2)))
t_small = vc.detect_tip(scene(blur_tip=0.8, ring=False, R=7.0, bore_r=2.0, bore_off=(1.0, 1.0), disc_depth=100.0, seed=13))
check("S2 a SMALL sharp tip (r 7 px) is not called soft though its edge is a fifth of its radius (TIP_SOFT_MIN_PX)",
      t_small is not None and not t_small["soft"] and t_small["edge_w_px"] < vc.TIP_SOFT_MIN_PX, str(None if t_small is None else (round(t_small["r_px"], 1), round(t_small["edge_w_px"], 2))))

# ---------------------------------------------------------------------------------------
# S3: a machine-readable WHY, never a bare None
# ---------------------------------------------------------------------------------------
rng = np.random.default_rng(5)
noise_frame = np.clip(np.rint(200 + rng.normal(0, 2, (H, W))), 0, 255).astype(np.uint8)
lamp_off = np.clip(np.rint(20 + rng.normal(0, 2, (H, W))), 0, 255).astype(np.uint8)
codes = {}
codes["saturated"] = vc.detect_tip_why(np.full((H, W), 255, np.uint8))
codes["flat"] = vc.detect_tip_why(lamp_off)
codes["flat_noise"] = vc.detect_tip_why(noise_frame)
codes["contrast"] = vc.detect_tip_why(scene(blur_tip=1.0, ring=False, disc_depth=55.0, noise=10.0, seed=8))
codes["faint_flat"] = vc.detect_tip_why(scene(blur_tip=1.0, ring=False, disc_depth=4.0, bore_level=215.0, seed=8))
codes["not_round"] = vc.detect_tip_why(scene(blur_tip=1.0, disc_depth=0.0, bore_level=215.0, blur_ring=1.5, ring_uniform=40.0, seed=3))
codes["ring_only"] = codes["not_round"]
codes["no_edge_or_not_round"] = vc.detect_tip_why(scene(blur_tip=45.0, ring=False, seed=7))
codes["ambiguous"] = vc.detect_tip_why(scene(blur_tip=8.0, blur_ring=8.0, ring_uniform=60.0, ring_semi=(150.0, 150.0), ring_wobble=0.0, ring_off=(-8.0, -6.0), seed=4))
check("S3 why saturated: an all-255 frame is saturated, not 'no tip'", codes["saturated"][0] is None and codes["saturated"][1]["code"] == "saturated"
      and codes["saturated"][1]["sat_frac"] >= 0.99)
check("S3 why flat: lamp off (20 DN + noise) and an empty bright field (200 DN + noise 2) are flat, not not_round, though thousands of specks pass the coarse stage",
      codes["flat"][0] is None and codes["flat"][1]["code"] == "flat" and codes["flat_noise"][0] is None and codes["flat_noise"][1]["code"] == "flat"
      and codes["flat"][1]["n_cands"] > 100, "%s / %s" % (codes["flat"][1]["code"], codes["flat"][1]["n_cands"]))
check("S3 why flat: a round disc only 4 DN deep in a window with nothing else in it is flat - nothing in the window could pass the contrast gate",
      codes["faint_flat"][0] is None and codes["faint_flat"][1]["code"] == "flat")
check("S3 why contrast: a disc 55 DN deep (its bore 74 DN) in noise of 10 DN (the gate is 8 sigma, about 83 DN) is found as round circles and refused for its contrast, with the figures",
      codes["contrast"][0] is None and codes["contrast"][1]["code"] == "contrast" and codes["contrast"][1]["contrast"] < codes["contrast"][1]["min"]
      and codes["contrast"][1]["noise"] > 0, str({k: v for k, v in codes["contrast"][1].items() if k != "cands"}))
check("S3 why: a thin ring and no tip (a step-less band, 40 DN deep) is no tip: None, and it is not called flat (the band is structure)",
      codes["not_round"][0] is None and codes["not_round"][1]["code"] in ("not_round", "contrast", "no_edge", "no_circle")
      and (codes["not_round"][1]["code"] != "not_round" or "best" in codes["not_round"][1]),
      str({k: v for k, v in codes["not_round"][1].items() if k != "cands"}))
check("S3 why on a tip blurred past recognition (sigma 45 px): None with a code that says soft or not round, never ok",
      codes["no_edge_or_not_round"][0] is None and codes["no_edge_or_not_round"][1]["code"] in ("no_edge", "not_round", "no_circle", "contrast", "touches_edge"),
      codes["no_edge_or_not_round"][1]["code"])
check("S3 why ambiguous: a tip and a ring round it, both round with a step (sigma 8), is refused as ambiguous with both radii - not guessed",
      codes["ambiguous"][0] is None and codes["ambiguous"][1]["code"] == "ambiguous" and codes["ambiguous"][1]["r_in"] < 70.0 < codes["ambiguous"][1]["r_out"],
      str({k: v for k, v in codes["ambiguous"][1].items() if k != "cands"}))
check("S3 every why is a code plus plain numbers (JSON-able)", all(w["code"] and isinstance(w["code"], str) for _t, w in codes.values())
      and len(__import__("json").dumps(codes["ambiguous"][1])) > 10)
try:
    vc.detect_tip_why(noise_frame, (float("nan"), 100.0), 40)
    nan_ok = False
except ValueError as e:
    nan_ok = str(e) == "non_finite_sample"
check("S3 a non-finite near_px still raises ValueError('non_finite_sample'), as detect_tip always did", nan_ok)
check("S3 detect_tip is detect_tip_why's first answer", vc.detect_tip(scene(blur_tip=1.0, seed=9)) is not None
      and vc.detect_tip(np.full((H, W), 255, np.uint8)) is None)

# measure_tip carries the code to its callers
m = vsess.measure_tip(np.full((H, W), 255, np.uint8), None, None, 3)
m2 = vsess.measure_tip(scene(blur_tip=1.0, ring=False, disc_depth=55.0, noise=10.0, seed=8), None, None, 2)
m3 = vsess.measure_tip(scene(blur_tip=1.0, seed=9), None, None, 1)
check("S3 measure_tip: tip_not_found with detail {n, why}; contrast keeps its figures; a good tip still passes the gate",
      m["ok"] is False and m["reason"] == "tip_not_found" and m["detail"]["n"] == 3 and m["detail"]["why"] == "saturated"
      and m2["detail"]["why"] == "contrast" and all(k in m2["detail"] for k in ("contrast", "noise", "min")) and m3["ok"] and m3["contrast"] > 10 * m3["noise"],
      str(m2["detail"])[:200])

# ---------------------------------------------------------------------------------------
# S4: settle_cause, from the results alone
# ---------------------------------------------------------------------------------------
def res(u, v, r, w=2.4, rms=0.1, pol="dark"):
    return {"u": u, "v": v, "r_px": r, "edge_rms_px": rms, "polarity": pol, "edge_w_px": w}


flip = [res(640.0, 512.0, 59.0), res(651.0, 523.0, 125.0, rms=9.0, w=None), res(630.0, 500.0, 124.0, rms=11.0, w=None)]
cand = vc.settle_cause(flip)
check("S4 settle_cause: a radius that jumps 59 -> 125 -> 124 is 'candidate' - the detector changed its mind, nothing vibrates",
      cand["cause"] == "candidate" and cand["dr_rel"] > 0.5 and len(cand["frames"]) == 3 and cand["frames"][1]["r_px"] == 125.0)
check("S4 settle_cause: a polarity change alone is 'candidate'", vc.settle_cause([res(1, 1, 59.0), res(1.3, 1, 59.1, pol="bright"), res(1, 1.2, 59.0)])["cause"] == "candidate")
check("S4 settle_cause: a fit that is not round (rms 4 px on r 59) is 'candidate' even if the radii agree",
      vc.settle_cause([res(1, 1, 59.0), res(1.3, 1, 59.1, rms=4.0), res(1, 1.2, 59.0)])["cause"] == "candidate")
check("S4 settle_cause: the same sharp circle in every frame and a spread is 'moving'", vc.settle_cause([res(100.0, 100.0, 59.0), res(100.6, 100.0, 59.1), res(100.2, 100.3, 59.0)])["cause"] == "moving")
check("S4 settle_cause: the same circle with a soft edge (20 px wide on r 59) is 'soft_edge', whatever the spread",
      vc.settle_cause([res(100.0, 100.0, 59.0, w=20.0), res(100.5, 100.0, 59.1, w=21.0), res(100.2, 100.3, 59.0, w=22.0)])["cause"] == "soft_edge")
check("S4 settle_cause: an edge between sharp and soft (10 px on r 59), or no width at all, is 'undecided' - not claimed as movement",
      vc.settle_cause([res(100.0, 100.0, 59.0, w=10.0), res(100.2, 100.0, 59.1, w=10.0), res(100.1, 100.3, 59.0, w=10.0)])["cause"] == "undecided"
      and vc.settle_cause([res(100.0, 100.0, 59.0, w=None), res(100.2, 100.0, 59.1, w=None)])["cause"] == "undecided")
check("S4 settle_cause: a SMALL sharp tip (r 7, edge 2 px, rms 0.4 px) that moves is 'moving' - its rms is under the 0.5 px floor, not 'not round'",
      vc.settle_cause([res(100.0, 100.0, 7.0, w=2.0, rms=0.4), res(100.6, 100.0, 7.0, w=2.0, rms=0.4), res(100.2, 100.3, 7.1, w=2.0, rms=0.4)])["cause"] == "moving")
check("S4 settle_cause: nothing that is not a tip result (a dots result, an empty list, a number) is explained",
      vc.settle_cause([]) is None and vc.settle_cause([{"n": 3}]) is None and vc.settle_cause([1, 2]) is None)

# end to end: the SAME results the service would hold - real detections of alternating scenes
alt = [vc.detect_tip(scene(blur_tip=1.0, ring=False, seed=21)), vc.detect_tip(scene(blur_tip=1.0, ring=False, R=30.0, bore_r=8.0, disc_at=(40.0, 25.0), seed=22)),
       vc.detect_tip(scene(blur_tip=1.0, ring=False, seed=23))]
ca = vc.settle_cause(alt)
check("S4 end to end: three real detections of two different discs (r 59 and r 30) are 'candidate' with their own radii listed",
      ca is not None and ca["cause"] == "candidate" and sorted(round(f["r_px"]) for f in ca["frames"]) == [30, 59, 59], str(ca and [f["r_px"] for f in ca["frames"]]))
real_moving = [vc.detect_tip(scene(blur_tip=1.0, ring=False, shift=(dx, 0.0), seed=30 + k)) for k, dx in enumerate((0.0, 0.5, 0.2))]
cm = vc.settle_cause(real_moving)
check("S4 end to end: the same sharp disc 0.5 px apart is 'moving'", cm is not None and cm["cause"] == "moving" and cm["dr_rel"] < 0.02, str(cm and cm["cause"]))

print("\n%d failed" % len(fails) if fails else "\nall passed")
sys.exit(1 if fails else 0)
